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
}
