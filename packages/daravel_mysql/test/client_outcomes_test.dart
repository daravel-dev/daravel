// What the client tells its caller of a command, in the uses that the driver of
// this package does not make of it.
import 'dart:async';

import 'package:daravel/daravel.dart' show UnknownCommitException;
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_mysql/src/wire/mysql_dart.dart' as my;
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

void main() {
  late FakeMySql server;

  setUp(() async {
    server = await FakeMySql.start();
    addTearDown(server.close);
  });

  Future<my.MySQLConnection> connect() async {
    final connection = await my.MySQLConnection.createConnection(
      host: '127.0.0.1',
      port: server.port,
      userName: 'u',
      password: 'p',
      secure: false,
    );
    await connection.connect();
    addTearDown(() => connection.getSocket().destroy());
    return connection;
  }

  test('a pool that tries again does not when nobody knows whether the '
      'transaction is saved', () async {
    final pool = my.MySQLConnectionPool(
      host: '127.0.0.1',
      port: server.port,
      userName: 'u',
      password: 'p',
      maxConnections: 1,
      secure: false,
      retryOptions: my.MySQLPoolRetryOptions(
        maxAttempts: 3,
        delay: Duration.zero,
        retryIf: (_) => true,
      ),
    );
    addTearDown(pool.close);
    server.other = (_, text) => text == 'COMMIT' ? MySqlReply.hangUp : null;
    var runs = 0;
    await expectLater(
      pool.transactional((tx) async {
        runs++;
        await tx.execute('UPDATE t SET n = n - 1');
      }),
      throwsA(isA<UnknownCommitException>()),
    );
    expect(runs, 1);
  });

  test('a stream of several statements fails with the error of a later one, '
      'when the first gave no rows', () async {
    final connection = await connect();
    const more = 2 | 8; // Autocommit, and another result follows.
    server.other = (_, text) => switch (text) {
      'DO 1; DO 2; DO 3' => [
        ...MySqlReply.ok(1, more, 1),
        ...MySqlReply.ok(2, more),
        ...MySqlReply.error(1062, 'Duplicate entry', 3),
      ],
      'DO 1; DO 2' => [...MySqlReply.ok(1, more, 1), ...MySqlReply.ok(2, 2, 5)],
      _ => null,
    };
    await expectLater(
      connection.execute('DO 1; DO 2; DO 3', null, true),
      throwsA(isA<MySQLServerException>()),
    );
    final result = await connection.execute('DO 1; DO 2', null, true);
    expect(result.affectedRows, BigInt.one);
    final one = await connection.execute('DO 4', null, true);
    expect(one.affectedRows, BigInt.zero);
  });

  test('a write whose time went by in the queue is not sent, though others '
      'with a limit ran before it', () async {
    final connection = await connect();
    server.beforeText = (text) =>
        Future.delayed(Duration(milliseconds: text == 'DO 1' ? 20 : 200));
    final before = [
      connection.execute('DO 1'),
      connection.execute('DO 2', null, false, const Duration(seconds: 1)),
    ];
    for (final it in before) {
      it.ignore();
    }
    await expectLater(
      connection.executeClosingAfter(
        'DO 3',
        null,
        const Duration(milliseconds: 80),
        () => TimeoutException('late'),
      ),
      throwsA(isA<TimeoutException>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(server.texts, isNot(contains('DO 3')));
  });
}
