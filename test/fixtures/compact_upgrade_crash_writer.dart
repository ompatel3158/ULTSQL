import 'dart:io';
import 'package:ultsql/src/engine/executor/interpreter.dart';
import 'package:ultsql/src/engine/executor/value.dart';

void main(List<String> args) async {
  if (args.length < 3) {
    stderr.writeln('Usage: dart compact_upgrade_crash_writer.dart <dbPath> <readyPath> <mode>');
    exit(1);
  }
  final dbPath = args[0];
  final readyPath = args[1];
  final mode = args[2];
  final readyFile = File(readyPath);

  final db = Database(dbPath, useWal: true);
  await db.init();
  final interp = Interpreter(db);

  if (mode == 'seed') {
    await interp.executeScript(
      'CREATE TABLE items (id INT PRIMARY KEY, k INT, label TEXT);',
    );
    final ps = db.prepare('INSERT INTO items VALUES (?, ?, ?);');
    ps.executeBatchSync([
      for (int i = 1; i <= 1200; i++) [DbInt(i), DbInt(i % 400), DbText('item_$i')],
    ]);
    await interp.executeScript('CREATE INDEX idx_k ON items(k);');
    await db.close();
    readyFile.writeAsStringSync('seeded\n', flush: true);
    return;
  }

  // Trigger a mid-transactional compact->standard B+Tree upgrade without committing,
  // flush dirty pages with UNDO WAL records to disk, then hold open until hard-killed.
  if (!db.getOrInitIndexSync('idx_k').isCompact) {
    stderr.writeln('Expected idx_k to start compact before upgrade');
    exit(2);
  }
  await interp.executeScript('BEGIN;');
  await interp.executeScript("INSERT INTO items VALUES (9001, 3000000000, 'upgrade_a');");
  await interp.executeScript("INSERT INTO items VALUES (9002, 3000000001, 'upgrade_b');");
  if (db.getOrInitIndexSync('idx_k').isCompact) {
    stderr.writeln('Expected idx_k to upgrade to standard after out-of-int32 key');
    exit(3);
  }
  db.cache.logAllDirtyPagesToWalSync();
  db.cache.flushAllSync();
  readyFile.writeAsStringSync('upgraded_uncommitted\n', flush: true);

  // Stay alive until killed by parent process.
  while (true) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}
