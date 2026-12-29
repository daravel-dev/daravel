// What waits for a server that has stopped answering ends, and so do the
// connections it was asked over: at the end of the pool, behind a commit, at a
// KILL.
import 'dart:async';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_mysql/src/wire/mysql_dart.dart' as my;
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// How [work] ended; it has [seconds] for it.
Future<Object?> _end(Future<Object?> work, {int seconds = 8}) => work
    .then<Object?>((value) => value, onError: (Object error) => error)
    .timeout(Duration(seconds: seconds), onTimeout: () => 'no end');

void main() {
  late FakeMySql server;

  MySqlDriver driver({
    int pool = 1,
    Duration queryTimeout = const Duration(milliseconds: 300),
    StatementTimeoutMode mode = StatementTimeoutMode.client,
  }) => MySqlDriver(
    host: '127.0.0.1',
    port: server.port,
    database: 'd',
    username: 'u',
    password: 'p',
    maxConnections: pool,
    connectTimeout: const Duration(seconds: 2),
    queryTimeout: queryTimeout,
    statementTimeoutMode: mode,
    onWarning: (_) {},
  );

  Future<MySqlDriver> open({
    int pool = 1,
    Duration queryTimeout = const Duration(milliseconds: 300),
    StatementTimeoutMode mode = StatementTimeoutMode.client,
  }) async {
    server = await FakeMySql.start();
    addTearDown(server.close);
    final db = driver(pool: pool, queryTimeout: queryTimeout, mode: mode);
    server.other = (_, text) =>
        text.contains('VERSION()') ? MySqlReply.texts({'v': '8.4.0'}) : null;
    await db.connect();
    return db;
  }

  /// The server sees a connection end a moment after the client ends it.
  Future<void> untilOpen(int count) async {
    for (var i = 0; i < 100 && server.open != count; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(server.open, count, reason: 'connections open');
  }

  my.MySQLConnectionPool wire({int max = 1}) => my.MySQLConnectionPool(
    host: '127.0.0.1',
    port: server.port,
    userName: 'u',
    password: 'p',
    maxConnections: max,
    secure: false,
  );

  test('a pool that is closed for good leaves no connection behind that waits '
      'for an answer, and nobody who waits for one', () async {
    server = await FakeMySql.start();
    addTearDown(server.close);
    final pool = wire();
    await pool.execute('SELECT 1');
    server.mutes = (_, text) => text == 'DO 7';
    final running = _end(pool.execute('DO 7'), seconds: 2);
    final waiting = _end(pool.execute('DO 8'), seconds: 2);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await pool.closeForGood();
    expect(await running, isA<Exception>());
    expect(await waiting, isA<Exception>());
    expect(server.texts, isNot(contains('DO 8')));
    await untilOpen(0);
  });

  test('a driver that is closed ends a statement the server does not answer, '
      'once the time to finish is up', () async {
    final db = await open(
      queryTimeout: const Duration(seconds: 1),
      mode: StatementTimeoutMode.server,
    );
    final transaction = _end(
      db.transaction((tx) async {
        server.mutes = (_, text) => text.startsWith('UPDATE');
        return tx.execute('UPDATE t SET n = 1');
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await db.close();
    expect(await transaction, isA<Exception>());
    await untilOpen(0);
  });

  test('those that have given up waiting for a connection are not kept until '
      'one is free', () async {
    server = await FakeMySql.start();
    addTearDown(server.close);
    final pool = wire();
    addTearDown(pool.close);
    final held = await pool.lend();
    for (var i = 0; i < 100; i++) {
      var isOver = false;
      unawaited(pool.lend(isOver: () => isOver));
      await Future<void>.delayed(Duration.zero);
      isOver = true;
    }
    expect(pool.waitingQty, lessThanOrEqualTo(1));
    final next = pool.lend();
    await pool.giveBack(held);
    await pool.giveBack(await next);
    expect(pool.waitingQty, 0);
  });
}
