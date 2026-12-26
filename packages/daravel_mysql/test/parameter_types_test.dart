import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// Each execution of a prepared statement names the types of its values, as
/// PDO does, also when they are those of the last time: a proxy may keep them
/// for the text of the query, which other statements have as well.
void main() {
  test('every execution has the types of its parameters', () async {
    final server = await FakeMySql.start();
    addTearDown(server.close);
    final db = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      maxConnections: 1,
      statementTimeoutMode: StatementTimeoutMode.client,
    );
    addTearDown(db.close);
    await db.connect();
    for (var n = 1; n <= 4; n++) {
      expect(await db.select('SELECT ? AS n', [n]), [
        {'n': n},
      ]);
    }
    await Future.wait([
      for (var n = 5; n <= 9; n++) db.select('SELECT ? AS n', [n]),
    ]);
    expect(server.asked, containsAll([for (var n = 1; n <= 9; n++) n]));
    expect(server.typed.length, greaterThanOrEqualTo(9));
    expect(server.typed, everyElement(isTrue));
  });
}
