import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import '../cache/crypto_security.dart';

enum RaftNodeRole { follower, candidate, leader }

String _hmacHex(String secret, String payload) {
  return Hmac(sha256, utf8.encode(secret))
      .convert(utf8.encode(payload))
      .toString();
}

bool _verifyHmacHex(String secret, String payload, String? signatureHex) {
  if (signatureHex == null || signatureHex.isEmpty) return false;
  final expected = _hmacHex(secret, payload);
  return CryptoSecurity.constantTimeEquals(
    utf8.encode(expected),
    utf8.encode(signatureHex),
  );
}

class RaftLogEntry {
  final int term;
  final int index;
  final String command;

  const RaftLogEntry({
    required this.term,
    required this.index,
    required this.command,
  });

  Map<String, dynamic> toJson() => {
    'term': term,
    'index': index,
    'command': command,
  };

  factory RaftLogEntry.fromJson(Map<String, dynamic> json) => RaftLogEntry(
    term: (json['term'] as num).toInt(),
    index: (json['index'] as num).toInt(),
    command: json['command'] as String,
  );
}

class RequestVoteArgs {
  final int term;
  final String candidateId;
  final int lastLogIndex;
  final int lastLogTerm;
  final String? signature;

  RequestVoteArgs({
    required this.term,
    required this.candidateId,
    required this.lastLogIndex,
    required this.lastLogTerm,
    this.signature,
  });

  String canonicalPayload() => 'RV|$term|$candidateId|$lastLogIndex|$lastLogTerm';

  RequestVoteArgs signed(String secret) => RequestVoteArgs(
    term: term,
    candidateId: candidateId,
    lastLogIndex: lastLogIndex,
    lastLogTerm: lastLogTerm,
    signature: _hmacHex(secret, canonicalPayload()),
  );

  bool verifySignature(String secret) =>
      _verifyHmacHex(secret, canonicalPayload(), signature);

  Map<String, dynamic> toJson() => {
    'term': term,
    'candidateId': candidateId,
    'lastLogIndex': lastLogIndex,
    'lastLogTerm': lastLogTerm,
    if (signature != null) 'signature': signature,
  };

  factory RequestVoteArgs.fromJson(Map<String, dynamic> json) =>
      RequestVoteArgs(
        term: (json['term'] as num).toInt(),
        candidateId: json['candidateId'] as String,
        lastLogIndex: (json['lastLogIndex'] as num).toInt(),
        lastLogTerm: (json['lastLogTerm'] as num).toInt(),
        signature: json['signature'] as String?,
      );
}

class RequestVoteReply {
  final int term;
  final bool voteGranted;
  final String? signature;

  RequestVoteReply({
    required this.term,
    required this.voteGranted,
    this.signature,
  });

  String canonicalPayload() => 'RVR|$term|$voteGranted';

  RequestVoteReply signed(String secret) => RequestVoteReply(
    term: term,
    voteGranted: voteGranted,
    signature: _hmacHex(secret, canonicalPayload()),
  );

  bool verifySignature(String secret) =>
      _verifyHmacHex(secret, canonicalPayload(), signature);

  Map<String, dynamic> toJson() => {
    'term': term,
    'voteGranted': voteGranted,
    if (signature != null) 'signature': signature,
  };

  factory RequestVoteReply.fromJson(Map<String, dynamic> json) =>
      RequestVoteReply(
        term: (json['term'] as num).toInt(),
        voteGranted: json['voteGranted'] as bool,
        signature: json['signature'] as String?,
      );
}

class AppendEntriesArgs {
  final int term;
  final String leaderId;
  final int prevLogIndex;
  final int prevLogTerm;
  final List<RaftLogEntry> entries;
  final int leaderCommit;
  final String? signature;

  AppendEntriesArgs({
    required this.term,
    required this.leaderId,
    required this.prevLogIndex,
    required this.prevLogTerm,
    required this.entries,
    required this.leaderCommit,
    this.signature,
  });

  String canonicalPayload() =>
      'AE|$term|$leaderId|$prevLogIndex|$prevLogTerm|$leaderCommit|${jsonEncode(entries.map((e) => e.toJson()).toList())}';

  AppendEntriesArgs signed(String secret) => AppendEntriesArgs(
    term: term,
    leaderId: leaderId,
    prevLogIndex: prevLogIndex,
    prevLogTerm: prevLogTerm,
    entries: entries,
    leaderCommit: leaderCommit,
    signature: _hmacHex(secret, canonicalPayload()),
  );

  bool verifySignature(String secret) =>
      _verifyHmacHex(secret, canonicalPayload(), signature);

  Map<String, dynamic> toJson() => {
    'term': term,
    'leaderId': leaderId,
    'prevLogIndex': prevLogIndex,
    'prevLogTerm': prevLogTerm,
    'entries': entries.map((e) => e.toJson()).toList(),
    'leaderCommit': leaderCommit,
    if (signature != null) 'signature': signature,
  };

  factory AppendEntriesArgs.fromJson(Map<String, dynamic> json) =>
      AppendEntriesArgs(
        term: (json['term'] as num).toInt(),
        leaderId: json['leaderId'] as String,
        prevLogIndex: (json['prevLogIndex'] as num).toInt(),
        prevLogTerm: (json['prevLogTerm'] as num).toInt(),
        entries: (json['entries'] as List)
            .map((e) => RaftLogEntry.fromJson(e as Map<String, dynamic>))
            .toList(),
        leaderCommit: (json['leaderCommit'] as num).toInt(),
        signature: json['signature'] as String?,
      );
}

class AppendEntriesReply {
  final int term;
  final bool success;
  final int matchIndex;
  final String? signature;

  AppendEntriesReply({
    required this.term,
    required this.success,
    required this.matchIndex,
    this.signature,
  });

  String canonicalPayload() => 'AER|$term|$success|$matchIndex';

  AppendEntriesReply signed(String secret) => AppendEntriesReply(
    term: term,
    success: success,
    matchIndex: matchIndex,
    signature: _hmacHex(secret, canonicalPayload()),
  );

  bool verifySignature(String secret) =>
      _verifyHmacHex(secret, canonicalPayload(), signature);

  Map<String, dynamic> toJson() => {
    'term': term,
    'success': success,
    'matchIndex': matchIndex,
    if (signature != null) 'signature': signature,
  };

  factory AppendEntriesReply.fromJson(Map<String, dynamic> json) =>
      AppendEntriesReply(
        term: (json['term'] as num).toInt(),
        success: json['success'] as bool,
        matchIndex: (json['matchIndex'] as num).toInt(),
        signature: json['signature'] as String?,
      );
}

/// Abstract network transport interface for Raft peer communication
abstract class RaftTransport {
  Future<RequestVoteReply> sendRequestVote(
    String peerId,
    RequestVoteArgs args,
  );
  Future<AppendEntriesReply> sendAppendEntries(
    String peerId,
    AppendEntriesArgs args,
  );
}

/// In-Memory cluster transport for testing and local multi-node coordination
class InMemoryRaftTransport implements RaftTransport {
  final Map<String, RaftClusterNode> nodes = {};

  void registerNode(RaftClusterNode node) {
    nodes[node.nodeId] = node;
  }

  @override
  Future<RequestVoteReply> sendRequestVote(
    String peerId,
    RequestVoteArgs args,
  ) async {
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
    final target = nodes[peerId];
    if (target == null) {
      return AppendEntriesReply(term: args.term, success: false, matchIndex: 0);
    }
    return target.handleAppendEntries(args);
  }
}

/// Lightweight Raft Node state machine for local simulations and tests.
class RaftNode {
  final String nodeId;
  RaftNodeRole role;
  int currentTerm;
  String? votedFor;

  RaftNode({
    required this.nodeId,
    this.role = RaftNodeRole.follower,
    this.currentTerm = 0,
    this.votedFor,
  });

  void becomeCandidate() {
    role = RaftNodeRole.candidate;
    currentTerm++;
    votedFor = nodeId;
  }

  void becomeLeader() {
    role = RaftNodeRole.leader;
  }

  void becomeFollower(int term) {
    role = RaftNodeRole.follower;
    currentTerm = term;
    votedFor = null;
  }

  bool requestVote(int term, String candidateId, int lastLogIndex, int lastLogTerm) {
    if (term > currentTerm) {
      becomeFollower(term);
    }
    if (term == currentTerm && (votedFor == null || votedFor == candidateId)) {
      votedFor = candidateId;
      return true;
    }
    return false;
  }
}

/// Distributed Raft Consensus Engine Node with optional durable state persistence
/// and HMAC-SHA256 RPC authentication.
class RaftClusterNode {
  final String nodeId;
  final List<String> peers;
  final RaftTransport transport;
  final void Function(RaftLogEntry entry)? onStateCommitted;
  final String? persistPath;
  final String? clusterSecret;
  final Uint8List? encryptionKey;
  final Uint8List? authKey;

  RaftNodeRole role = RaftNodeRole.follower;
  int currentTerm = 0;
  String? votedFor;
  final List<RaftLogEntry> log = [];

  int commitIndex = 0;
  int lastApplied = 0;

  final Map<String, int> nextIndex = {};
  final Map<String, int> matchIndex = {};

  Timer? _electionTimer;
  Timer? _heartbeatTimer;
  final Random _rng = Random();

  RaftClusterNode({
    required this.nodeId,
    required this.peers,
    required this.transport,
    this.onStateCommitted,
    this.persistPath,
    this.clusterSecret,
    this.encryptionKey,
    this.authKey,
  });

  bool get _hasSecret => clusterSecret != null && clusterSecret!.isNotEmpty;

  /// Persists `{currentTerm, votedFor, commitIndex, log}` atomically to [persistPath].
  void saveStateSync() {
    final path = persistPath;
    if (path == null || path.isEmpty || identical(0, 0.0)) return;
    final file = File(path);
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }
    final payload = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'nodeId': nodeId,
          'currentTerm': currentTerm,
          'votedFor': votedFor,
          'commitIndex': commitIndex,
          'log': log.map((e) => e.toJson()).toList(),
        }),
      ),
    );
    final tmpFile = File('$path.tmp');
    final bytes = (encryptionKey != null && authKey != null)
        ? CryptoSecurity.encryptEnvelopeBytes(
            payload,
            encryptionKey!,
            authKey!,
            'raft:state',
          )
        : payload;
    tmpFile.writeAsBytesSync(bytes, flush: true);
    try {
      if (file.existsSync()) file.deleteSync();
      tmpFile.renameSync(path);
    } catch (_) {
      file.writeAsBytesSync(bytes, flush: true);
      try {
        if (tmpFile.existsSync()) tmpFile.deleteSync();
      } catch (_) {}
    }
  }

  /// Loads durable Raft term/vote/log state from [persistPath] if present.
  void loadStateSync() {
    final path = persistPath;
    if (path == null || path.isEmpty || identical(0, 0.0)) return;
    final file = File(path);
    if (!file.existsSync()) return;
    final raw = file.readAsBytesSync();
    final plain = (encryptionKey != null && authKey != null)
        ? CryptoSecurity.decryptEnvelopeBytes(
            raw,
            encryptionKey!,
            authKey!,
            'raft:state',
            filePath: path,
          )
        : raw;
    final data = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
    currentTerm = (data['currentTerm'] as num?)?.toInt() ?? 0;
    votedFor = data['votedFor'] as String?;
    commitIndex = (data['commitIndex'] as num?)?.toInt() ?? 0;
    log.clear();
    final entries = data['log'] as List? ?? const [];
    for (final e in entries) {
      log.add(RaftLogEntry.fromJson(Map<String, dynamic>.from(e as Map)));
    }
    if (commitIndex > log.length) commitIndex = log.length;
  }

  void start() {
    loadStateSync();
    _resetElectionTimer();
  }

  void stop() {
    _electionTimer?.cancel();
    _heartbeatTimer?.cancel();
    saveStateSync();
  }

  int get lastLogIndex => log.isEmpty ? 0 : log.last.index;
  int get lastLogTerm => log.isEmpty ? 0 : log.last.term;

  void _resetElectionTimer() {
    _electionTimer?.cancel();
    final timeoutMs = 150 + _rng.nextInt(150);
    _electionTimer = Timer(Duration(milliseconds: timeoutMs), _startElection);
  }

  Future<void> _startElection() async {
    role = RaftNodeRole.candidate;
    currentTerm++;
    votedFor = nodeId;
    saveStateSync();
    int votesGranted = 1; // Vote for self
    _resetElectionTimer();

    final baseArgs = RequestVoteArgs(
      term: currentTerm,
      candidateId: nodeId,
      lastLogIndex: lastLogIndex,
      lastLogTerm: lastLogTerm,
    );
    final args = _hasSecret ? baseArgs.signed(clusterSecret!) : baseArgs;

    final futures = peers.map(
      (p) => transport
          .sendRequestVote(p, args)
          .catchError((_) => RequestVoteReply(term: currentTerm, voteGranted: false)),
    );
    final replies = await Future.wait(futures);

    if (role != RaftNodeRole.candidate) return;

    for (final reply in replies) {
      if (_hasSecret && !reply.verifySignature(clusterSecret!)) {
        continue;
      }
      if (reply.term > currentTerm) {
        _becomeFollower(reply.term);
        return;
      }
      if (reply.voteGranted) {
        votesGranted++;
      }
    }

    final totalNodes = peers.length + 1;
    final quorum = (totalNodes ~/ 2) + 1;
    if (votesGranted >= quorum) {
      _becomeLeader();
    }
  }

  void _becomeLeader() {
    role = RaftNodeRole.leader;
    _electionTimer?.cancel();

    for (final peer in peers) {
      nextIndex[peer] = lastLogIndex + 1;
      matchIndex[peer] = 0;
    }

    _sendHeartbeats();
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(
      const Duration(milliseconds: 50),
      (_) => _sendHeartbeats(),
    );
  }

  void _becomeFollower(int term) {
    role = RaftNodeRole.follower;
    currentTerm = term;
    votedFor = null;
    saveStateSync();
    _heartbeatTimer?.cancel();
    _resetElectionTimer();
  }

  Future<void> _sendHeartbeats() async {
    if (role != RaftNodeRole.leader) return;

    for (final peer in peers) {
      final pNext = nextIndex[peer] ?? (lastLogIndex + 1);
      final prevIndex = pNext - 1;
      int prevTerm = 0;
      if (prevIndex > 0 && prevIndex <= log.length) {
        prevTerm = log[prevIndex - 1].term;
      }

      final entriesToSend =
          pNext <= log.length ? log.sublist(pNext - 1) : <RaftLogEntry>[];

      final baseArgs = AppendEntriesArgs(
        term: currentTerm,
        leaderId: nodeId,
        prevLogIndex: prevIndex,
        prevLogTerm: prevTerm,
        entries: entriesToSend,
        leaderCommit: commitIndex,
      );
      final args = _hasSecret ? baseArgs.signed(clusterSecret!) : baseArgs;

      transport.sendAppendEntries(peer, args).then((reply) {
        if (_hasSecret && !reply.verifySignature(clusterSecret!)) {
          return;
        }
        if (reply.term > currentTerm) {
          _becomeFollower(reply.term);
          return;
        }
        if (role == RaftNodeRole.leader) {
          if (reply.success) {
            nextIndex[peer] = reply.matchIndex + 1;
            matchIndex[peer] = reply.matchIndex;
            _checkAndUpdateCommitIndex();
          } else {
            nextIndex[peer] = max(1, (nextIndex[peer] ?? 1) - 1);
          }
        }
      }).catchError((_) {});
    }
  }

  void _checkAndUpdateCommitIndex() {
    if (role != RaftNodeRole.leader) return;

    final totalNodes = peers.length + 1;
    final quorum = (totalNodes ~/ 2) + 1;
    bool changed = false;

    for (int n = commitIndex + 1; n <= log.length; n++) {
      if (log[n - 1].term == currentTerm) {
        int matchCount = 1; // self
        for (final peer in peers) {
          if ((matchIndex[peer] ?? 0) >= n) {
            matchCount++;
          }
        }
        if (matchCount >= quorum) {
          commitIndex = n;
          changed = true;
          _applyLogEntries();
        }
      }
    }
    if (changed) saveStateSync();
  }

  void _applyLogEntries() {
    while (commitIndex > lastApplied) {
      lastApplied++;
      final entry = log[lastApplied - 1];
      if (onStateCommitted != null) {
        onStateCommitted!(entry);
      }
    }
  }

  RequestVoteReply _signVoteReply(RequestVoteReply reply) =>
      _hasSecret ? reply.signed(clusterSecret!) : reply;

  AppendEntriesReply _signAppendReply(AppendEntriesReply reply) =>
      _hasSecret ? reply.signed(clusterSecret!) : reply;

  RequestVoteReply handleRequestVote(RequestVoteArgs args) {
    if (_hasSecret && !args.verifySignature(clusterSecret!)) {
      return _signVoteReply(
        RequestVoteReply(term: currentTerm, voteGranted: false),
      );
    }

    if (args.term > currentTerm) {
      _becomeFollower(args.term);
    }

    if (args.term < currentTerm) {
      return _signVoteReply(
        RequestVoteReply(term: currentTerm, voteGranted: false),
      );
    }

    final canVote = (votedFor == null || votedFor == args.candidateId);
    final isUpToDate = args.lastLogTerm > lastLogTerm ||
        (args.lastLogTerm == lastLogTerm && args.lastLogIndex >= lastLogIndex);

    if (canVote && isUpToDate) {
      votedFor = args.candidateId;
      saveStateSync();
      _resetElectionTimer();
      return _signVoteReply(
        RequestVoteReply(term: currentTerm, voteGranted: true),
      );
    }

    return _signVoteReply(
      RequestVoteReply(term: currentTerm, voteGranted: false),
    );
  }

  AppendEntriesReply handleAppendEntries(AppendEntriesArgs args) {
    if (_hasSecret && !args.verifySignature(clusterSecret!)) {
      return _signAppendReply(
        AppendEntriesReply(
          term: currentTerm,
          success: false,
          matchIndex: lastLogIndex,
        ),
      );
    }

    if (args.term < currentTerm) {
      return _signAppendReply(
        AppendEntriesReply(
          term: currentTerm,
          success: false,
          matchIndex: lastLogIndex,
        ),
      );
    }

    if (args.term > currentTerm || role == RaftNodeRole.candidate) {
      _becomeFollower(args.term);
    }

    _resetElectionTimer();

    if (args.prevLogIndex > 0) {
      if (log.length < args.prevLogIndex) {
        return _signAppendReply(
          AppendEntriesReply(
            term: currentTerm,
            success: false,
            matchIndex: log.length,
          ),
        );
      }
      if (log[args.prevLogIndex - 1].term != args.prevLogTerm) {
        return _signAppendReply(
          AppendEntriesReply(
            term: currentTerm,
            success: false,
            matchIndex: args.prevLogIndex - 1,
          ),
        );
      }
    }

    bool logChanged = false;
    int insertIndex = args.prevLogIndex;
    for (final entry in args.entries) {
      insertIndex++;
      if (insertIndex <= log.length) {
        if (log[insertIndex - 1].term != entry.term) {
          log.removeRange(insertIndex - 1, log.length);
          log.add(entry);
          logChanged = true;
        }
      } else {
        log.add(entry);
        logChanged = true;
      }
    }

    if (args.leaderCommit > commitIndex) {
      commitIndex = min(args.leaderCommit, log.length);
      logChanged = true;
      _applyLogEntries();
    }
    if (logChanged) saveStateSync();

    return _signAppendReply(
      AppendEntriesReply(
        term: currentTerm,
        success: true,
        matchIndex: log.length,
      ),
    );
  }

  /// Submits a write command to the cluster leader for replicated consensus commit
  Future<bool> executeReplicatedCommand(
    String command, {
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (role != RaftNodeRole.leader) {
      return false;
    }

    final entryIndex = log.length + 1;
    final entry = RaftLogEntry(
      term: currentTerm,
      index: entryIndex,
      command: command,
    );
    log.add(entry);
    saveStateSync();

    // Broadcast immediately to followers
    _sendHeartbeats();

    final sw = Stopwatch()..start();
    while (sw.elapsed < timeout) {
      if (commitIndex >= entryIndex) {
        return true;
      }
      await Future.delayed(const Duration(milliseconds: 10));
    }
    return false;
  }
}

class TwoPhaseCommitCoordinator {
  final Map<String, List<String>> _activeTransactions = {};
  final Map<String, String> _transactionStates = {};

  bool prepareTransaction(String txId, List<String> participants) {
    if (participants.isEmpty) return false;
    _activeTransactions[txId] = participants;
    _transactionStates[txId] = 'PREPARED';
    return true;
  }

  bool commitTransaction(String txId) {
    if (!_transactionStates.containsKey(txId) ||
        _transactionStates[txId] != 'PREPARED') {
      return false;
    }
    _transactionStates[txId] = 'COMMITTED';
    return true;
  }

  bool abortTransaction(String txId) {
    if (!_transactionStates.containsKey(txId)) return false;
    _transactionStates[txId] = 'ABORTED';
    return true;
  }

  String? getTransactionState(String txId) => _transactionStates[txId];
}
