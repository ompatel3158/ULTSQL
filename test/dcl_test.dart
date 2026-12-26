import 'package:flutter_test/flutter_test.dart';
import 'package:ultsql/src/engine/executor/interpreter.dart';
import 'dart:io';

void main() {
  late Database db;
  late Interpreter interpreter;
  final dbPath = 'test_dcl_db';

  setUp(() async {
    final dir = Directory(dbPath);
    if (dir.existsSync()) {
      dir.deleteSync(recursive: true);
    }
    db = Database(dbPath);
    await db.init();
    interpreter = Interpreter(db);
  });

  tearDown(() async {
    await db.close();
    final dir = Directory(dbPath);
    if (dir.existsSync()) {
      dir.deleteSync(recursive: true);
    }
  });

  test('GRANT, REVOKE, and SET USER privilege control flow', () async {
    // 1. Create table and configure password-protected admin account
    await interpreter.executeScript('CREATE TABLE t_perm(a INT, b TEXT);');
    await interpreter.executeScript("CREATE USER 'admin' WITH PASSWORD 'AdminSecret#1' ADMIN;");

    // 2. Default embedded session (no prior users) is admin (who can insert/select freely)
    await interpreter.executeScript("INSERT INTO t_perm VALUES (1, 'Admin Row');");
    final selectAdmin = await interpreter.executeScript('SELECT * FROM t_perm;');
    expect(selectAdmin.rows.length, 1);

    // 3. Switch to non-admin user 'guest'
    await interpreter.executeScript("SET USER 'guest';");
    expect(interpreter.currentUser, 'guest');

    // 3b. Unauthenticated privilege escalation back to admin MUST fail
    expect(
      () => interpreter.executeScript("SET USER 'admin';"),
      throwsA(predicate((e) => e.toString().contains('Permission denied'))),
    );
    expect(
      () => interpreter.executeScript("GRANT SELECT ON t_perm TO 'guest';"),
      throwsA(predicate((e) => e.toString().contains('Permission denied'))),
    );
    expect(
      () => interpreter.executeScript("SET ENGINE_OPTION 'autovacuum' = OFF;"),
      throwsA(predicate((e) => e.toString().contains('Permission denied'))),
    );

    // 4. Try select (should fail with permission denied)
    expect(
      () => interpreter.executeScript('SELECT * FROM t_perm;'),
      throwsA(predicate((e) => e.toString().contains('Permission denied'))),
    );

    // 5. Try insert (should fail with permission denied)
    expect(
      () => interpreter.executeScript("INSERT INTO t_perm VALUES (2, 'Guest Row');"),
      throwsA(predicate((e) => e.toString().contains('Permission denied'))),
    );

    // 6. Authenticate back as admin with password and GRANT select privilege to guest
    await interpreter.executeScript("SET USER 'admin' WITH PASSWORD 'AdminSecret#1';");
    await interpreter.executeScript("GRANT SELECT ON t_perm TO 'guest';");

    // 7. Switch back to guest and verify SELECT works but INSERT still fails
    await interpreter.executeScript("SET USER 'guest';");
    final selectGuestSuccess = await interpreter.executeScript('SELECT * FROM t_perm;');
    expect(selectGuestSuccess.rows.length, 1);
    expect(selectGuestSuccess.rows.first[1].toString(), 'Admin Row');

    expect(
      () => interpreter.executeScript("INSERT INTO t_perm VALUES (2, 'Guest Row 2');"),
      throwsA(predicate((e) => e.toString().contains('Permission denied'))),
    );

    // 8. Authenticate back as admin, GRANT INSERT, and verify guest can insert
    await interpreter.executeScript("SET USER 'admin' WITH PASSWORD 'AdminSecret#1';");
    await interpreter.executeScript("GRANT INSERT ON t_perm TO 'guest';");

    await interpreter.executeScript("SET USER 'guest';");
    final insertGuestSuccess = await interpreter.executeScript("INSERT INTO t_perm VALUES (2, 'Guest Row Success');");
    expect(insertGuestSuccess.message.contains('Error'), false);

    // 9. Verify the row was inserted
    final selectGuestSuccess2 = await interpreter.executeScript('SELECT * FROM t_perm;');
    expect(selectGuestSuccess2.rows.length, 2);

    // 10. Authenticate back as admin, REVOKE insert, and verify guest is blocked again
    await interpreter.executeScript("SET USER 'admin' WITH PASSWORD 'AdminSecret#1';");
    await interpreter.executeScript("REVOKE INSERT ON t_perm FROM 'guest';");

    await interpreter.executeScript("SET USER 'guest';");
    expect(
      () => interpreter.executeScript("INSERT INTO t_perm VALUES (3, 'Guest Row Blocked');"),
      throwsA(predicate((e) => e.toString().contains('Permission denied'))),
    );
  });
}
