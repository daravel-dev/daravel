import 'dart:async';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// What the server has said counts: a write it has confirmed is done, also
/// past its time. The server here does as it is told.
void main() {
  late FakeMySql server;
  late MySqlDriver driver;

  Future<void> open() async {
    driver = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      maxConnections: 1,
      connectTimeout: const Duration(seconds: 1),
      queryTimeout: const Duration(seconds: 1),
      statementTimeoutMode: StatementTimeoutMode.client,
    );
    await driver.connect();
  }

  setUp(() async => server = await FakeMySql.start());
  tearDown(() async {
    await driver.close();
    await server.close();
  });

  /// Keeps the answer to 7 until the client stops the statement.
  void answerWhenStopped() {
    final stopped = Completer<void>();
    server.before = (value) async => value == 7 ? stopped.future : null;
    server.other = (_, text) {
      if (text == 'KILL QUERY 1') {
        stopped.complete();
      }
      // The session that a KILL may name is the one of the greeting.
      return text.startsWith('SELECT CONNECTION_ID()')
          ? MySqlReply.texts({'id': '1', 'user': 'u'})
          : null;
    };
  }

  test('a write that is confirmed after its time is a success', () async {
    answerWhenStopped();
    await open();
    server.answer = (value, right) => value == 7 ? MySqlReply.ok() : right;
    expect(await driver.execute('INSERT INTO t VALUES (?)', [7]), 0);
  });

  test('a read that is stopped has timed out, also with an answer', () async {
    // `SELECT SLEEP(5)` gives a row when it is killed.
    answerWhenStopped();
    await open();
    await expectLater(
      driver.select('SELECT ? AS n', [7]),
      throwsA(isA<StatementTimeoutException>()),
    );
  });
}
