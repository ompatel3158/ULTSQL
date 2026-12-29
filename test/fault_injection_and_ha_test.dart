import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:ultsql/src/engine/cache/crypto_security.dart';
import 'package:ultsql/src/engine/executor/interpreter.dart';
import 'package:ultsql/src/engine/network/raft_cluster.dart';

/// Partitionable Raft transport for testing leader failover, split-brain safety,
/// and quorum convergence across isolated network groups.
class _PartitionableRaftTransport implements RaftTransport {
  final Map<String, RaftClusterNode> nodes = {};
  final Set<String> isolated = {};

  void register(RaftClusterNode node) => nodes[node.nodeId] = node;

  bool _blocked(String peerId, String senderId) =>
      isolated.contains(peerId) || isolated.contains(senderId);

  @override
  Future<RequestVoteReply> sendRequestVote(
    String peerId,
    RequestVoteArgs args,
  ) async {
    if (_blocked(peerId, args.candidateId)) {
      return RequestVoteReply(term: args.term, voteGranted: false);
    }
    final target = nodes[peerId];
    if (target == null) {
      return RequestVoteReply(term: args.term, voteGranted: false);
    }
    return target.handleRequestVote(args);
  }

  @override
  Future<AppendEntriesReply> sendAppendEntries(
    String peerId,
    AppendEntriesArgs args,
  ) async {
    if (_blocked(peerId, args.leaderId)) {
      return AppendEntriesReply(term: args.term, success: false, matchIndex: 0);
    }
    final target = nodes[peerId];
    if (target == null) {
      return AppendEntriesReply(term: args.term, success: false, matchIndex: 0);
    }
    return target.handleAppendEntries(args);
  }
}

Future<RaftClusterNode?> _waitForLeader(
  List<RaftClusterNode> nodes, {
  Set<String> excludeIds = const {},
  Duration timeout = const Duration(seconds: 5),
}) async {
  final sw = Stopwatch()..start();
  while (sw.elapsed < timeout) {
    final leaders = nodes
        .where((n) => n.role == RaftNodeRole.leader && !excludeIds.contains(n.nodeId))
        .toList();
    if (leaders.isNotEmpty) return leaders.first;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  return null;
}

void main() {
  group('Fault Injection: WAL & Torn-Page Recovery', () {
    test('truncated uncommitted WAL tail and flipped CRC preserve committed rows', () async {
      final dir = Directory.systemTemp.createTempSync('ultsql_fi_wal_');
      try {
        // 1. Seed committed rows and flush cleanly
        final db = Database(dir.path, useWal: true);
        await db.init();
        final interp = Interpreter(db);
        await interp.executeScript('CREATE TABLE ledger (id INT PRIMARY KEY, amt INT);');
        await interp.executeScript('BEGIN; INSERT INTO ledger VALUES (1, 100); INSERT INTO ledger VALUES (2, 200); COMMIT;');
        await db.close();

        // 2. Append a torn/uncommitted partial WAL record + garbage bytes
        final walFile = File('${dir.path}/wal.log');
        final torn = BytesBuilder()
          ..addByte(2) // PAGE_RECORD
          ..add([0, 0, 0, 16, 0, 0, 0, 0]) // declared path len + pageId
          ..add([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02]); // truncated mid-frame
        walFile.writeAsBytesSync(torn.takeBytes(), flush: true);

        // 3. Reopen & verify committed rows survive and new writes work
        final db2 = Database(dir.path, useWal: true);
        await db2.init();
        final interp2 = Interpreter(db2);
        expect((await interp2.executeScript('SELECT COUNT(*) FROM ledger;')).rows.first.first.value, 2);
        expect((await interp2.executeScript('SELECT amt FROM ledger WHERE id = 2;')).rows.first.first.value, 200);
        await interp2.executeScript('INSERT INTO ledger VALUES (3, 300);');
        expect((await interp2.executeScript('SELECT COUNT(*) FROM ledger;')).rows.first.first.value, 3);
        await db2.close();
      } finally {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });

    test('torn/bit-flipped encrypted page fails closed with DatabaseIntegrityException', () async {
      final dir = Directory.systemTemp.createTempSync('ultsql_fi_enc_');
      try {
        const pw = 'FaultInjectSecret#1';
        final db = Database(dir.path, passphrase: pw, useWal: true);
        await db.init();
        final interp = Interpreter(db);
        await interp.executeScript('CREATE TABLE vault (id INT PRIMARY KEY, secret TEXT);');
        await interp.executeScript("INSERT INTO vault VALUES (1, 'top-secret-payload');");
        await db.close();

        // Flip a byte inside the encrypted table file
        final dbFile = File('${dir.path}/vault.db');
        final bytes = Uint8List.fromList(dbFile.readAsBytesSync());
        expect(bytes.length, greaterThan(64));
        bytes[32] ^= 0x55;
        dbFile.writeAsBytesSync(bytes, flush: true);

        final db2 = Database(dir.path, passphrase: pw, useWal: true);
        await db2.init();
        final interp2 = Interpreter(db2);
        await expectLater(
          () => interp2.executeScript('SELECT secret FROM vault WHERE id = 1;'),
          throwsA(isA<DatabaseIntegrityException>()),
        );
        await db2.close();
      } finally {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });

    test('reopened readOnly database rejects mutations while serving reads', () async {
      final dir = Directory.systemTemp.createTempSync('ultsql_fi_ro_');
      try {
        final db = Database(dir.path, useWal: true);
        await db.init();
        final interp = Interpreter(db);
        await interp.executeScript('CREATE TABLE ro_t (id INT PRIMARY KEY, v TEXT);');
        await interp.executeScript("INSERT INTO ro_t VALUES (1, 'keep');");
        await db.close();

        final ro = Database(dir.path, readOnly: true, useWal: true);
        await ro.init();
        final roInterp = Interpreter(ro);
        expect((await roInterp.executeScript('SELECT v FROM ro_t WHERE id = 1;')).rows.first.first.value, 'keep');
        await expectLater(
          () => roInterp.executeScript("INSERT INTO ro_t VALUES (2, 'nope');"),
          throwsA(isA<DatabaseReadOnlyException>()),
        );
        await ro.close();
      } finally {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });

    test('rollback of first insert on empty table truncates page 0 and clears stale lastPage', () async {
      final dir = Directory.systemTemp.createTempSync('ultsql_fi_rb0_');
      try {
        final db = Database(dir.path, useWal: true);
        await db.init();
        final interp = Interpreter(db);
        await interp.executeScript('CREATE TABLE rb0 (id INT, label TEXT);');
        await interp.executeScript("BEGIN; INSERT INTO rb0 VALUES (1, 'discard'); ROLLBACK;");
        expect((await interp.executeScript('SELECT COUNT(*) FROM rb0;')).rows.first.first.value, 0);
        await interp.executeScript("BEGIN; INSERT INTO rb0 VALUES (2, 'keep'); INSERT INTO rb0 VALUES (3, 'keep2'); COMMIT;");
        expect((await interp.executeScript('SELECT COUNT(*) FROM rb0;')).rows.first.first.value, 2);
        await db.close();

        final db2 = Database(dir.path, useWal: true);
        await db2.init();
        expect((await Interpreter(db2).executeScript('SELECT COUNT(*) FROM rb0;')).rows.first.first.value, 2);
        await db2.close();
      } finally {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });
  });

  group('HA: Multi-Node Raft Partition, Failover, Auth & Durable Restart', () {
    test('survives leader isolation, blocks minority writes, rejects forged RPCs, converges after heal & encrypted restart', () async {
      final dir = Directory.systemTemp.createTempSync('ultsql_raft_ha_');
      final transport = _PartitionableRaftTransport();
      const secret = 'raft-cluster-hmac-secret-v1';
      final encKey = CryptoSecurity.generateSalt(32);
      final authKey = CryptoSecurity.generateSalt(32);
      final applied = <String, List<String>>{
        'n1': [],
        'n2': [],
        'n3': [],
      };

      RaftClusterNode makeNode(String id, List<String> peers) => RaftClusterNode(
            nodeId: id,
            peers: peers,
            transport: transport,
            persistPath: '${dir.path}/$id.raft',
            clusterSecret: secret,
            encryptionKey: encKey,
            authKey: authKey,
            onStateCommitted: (e) => applied[id]!.add(e.command),
          );

      final n1 = makeNode('n1', ['n2', 'n3']);
      final n2 = makeNode('n2', ['n1', 'n3']);
      final n3 = makeNode('n3', ['n1', 'n2']);
      final all = [n1, n2, n3];
      for (final n in all) {
        transport.register(n);
        n.start();
      }

      try {
        // 1. Initial election & committed write
        final leader1 = await _waitForLeader(all);
        expect(leader1, isNotNull);
        final term1 = leader1!.currentTerm;
        expect(
          await leader1.executeReplicatedCommand('SET k1 = v1'),
          isTrue,
        );

        // 2. Unsigned / forged RequestVote must be rejected
        final forgedVote = n2.handleRequestVote(
          RequestVoteArgs(
            term: term1 + 100,
            candidateId: 'mallory',
            lastLogIndex: 999,
            lastLogTerm: 999,
          ),
        );
        expect(forgedVote.voteGranted, isFalse);

        // 3. Isolate initial leader (split-brain: {leader1} vs {majority})
        transport.isolated.add(leader1.nodeId);

        // Minority leader MUST NOT commit new writes without quorum
        final minorityOk = await leader1.executeReplicatedCommand(
          'SET minority = illegal',
          timeout: const Duration(milliseconds: 500),
        );
        expect(minorityOk, isFalse);

        // Majority MUST elect a new leader at a strictly higher term
        final leader2 = await _waitForLeader(all, excludeIds: {leader1.nodeId});
        expect(leader2, isNotNull);
        expect(leader2!.currentTerm, greaterThan(term1));

        // New majority leader commits writes cleanly
        expect(
          await leader2.executeReplicatedCommand('SET k2 = v2'),
          isTrue,
        );

        // 4. Heal partition — old leader must step down and never hold higher stale authority
        transport.isolated.clear();
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(leader1.role, RaftNodeRole.follower);
        expect(leader1.currentTerm, greaterThanOrEqualTo(leader2.currentTerm));
        expect(leader1.commitIndex, greaterThanOrEqualTo(leader2.commitIndex));

        // 5. Stop & restart from encrypted durable state files
        for (final n in all) {
          n.stop();
        }
        final restarted = makeNode(leader2.nodeId, leader2.peers);
        restarted.loadStateSync();
        expect(restarted.currentTerm, greaterThanOrEqualTo(leader2.currentTerm));
        expect(restarted.log.any((e) => e.command == 'SET k2 = v2'), isTrue);
      } finally {
        for (final n in all) {
          n.stop();
        }
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });
  });
}
