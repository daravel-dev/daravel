import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_mysql/src/wire/mysql_dart.dart'
    show MySQLConnection, PreparedStmt;
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// A server that keeps no more statements (`max_prepared_stmt_count`, over all
/// its connections) refuses to prepare another. The driver closes the half of
/// its own that was not used for longest, and asks once more.
void main() {
  late FakeMySql server;
  late MySqlDriver driver;

  setUp(() async {
    server = await FakeMySql.start();
    addTearDown(server.close);
    driver = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      maxConnections: 1,
      statementTimeoutMode: StatementTimeoutMode.client,
    );
    addTearDown(driver.close);
    await driver.connect();
  });

  /// Runs the statement of this name.
  Future<void> run(String name) async {
    final rows = await driver.select('SELECT ? AS n, "$name"', [7]);
    expect(rows.single['n'], 7);
  }

  int prepared(String name) =>
      server.prepared.where((text) => text.contains('"$name"')).length;

  test('one that is used all the time stays prepared', () async {
    await run('often');
    server.statementRoom = server.statements.length + 4;
    for (var i = 0; i < 20; i++) {
      await run('once $i');
      await run('often');
    }
    expect(prepared('often'), 1);
    expect(server.statements.length, lessThanOrEqualTo(server.statementRoom));
  });

  test('one that was closed for its age is not counted on for room', () async {
    addTearDown(() => PreparedStmt.debugMaxAge = null);
    for (final name in ['old', 'b', 'c']) {
      await run(name);
    }
    // Others have taken the room meanwhile, that of the old one too.
    server.statementRoom = server.statements.length - 2;
    PreparedStmt.debugMaxAge = Duration.zero;
    await run('old');
    expect(prepared('old'), 2);
  });

  test('what was to go next is forgotten with the statements', () async {
    final connection = await MySQLConnection.createConnection(
      host: '127.0.0.1',
      port: server.port,
      userName: 'u',
      password: 'p',
      secure: false,
      autoPreparedStatementCacheCapacity: 4,
    );
    await connection.connect();
    addTearDown(() => connection.getSocket().destroy());
    // More than it keeps: the others that are old are queued to go as well.
    Future<void> fill(String name, int count) async {
      for (var i = 0; i < count; i++) {
        await connection.execute('SELECT ? AS n, "$name $i"', [7]);
      }
      expect(connection.autoPreparedCacheQueued, greaterThan(0));
    }

    await fill('a', 6);
    server.statementRoom = server.statements.length;
    await connection.execute('SELECT ? AS n, "one more"', [7]);
    expect(connection.autoPreparedCacheQueued, 0, reason: 'no room');

    server.statementRoom = 1 << 30;
    await fill('b', 3);
    await connection.execute("SET SESSION sql_mode = ''");
    expect(connection.autoPreparedCacheQueued, 0, reason: 'another mode');
  });
}
