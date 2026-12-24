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

  test('a write that answers with rows after its time may be saved', () async {
    // The rows of `RETURNING`: the server has not said that it stopped it.
    answerWhenStopped();
    await open();
    await expectLater(
      driver.select('INSERT INTO t VALUES (?) RETURNING n', [7]),
      throwsA(
        isA<StatementTimeoutException>()
            .having((e) => e.isUnanswered, 'isUnanswered', isTrue)
            .having(driver.mayStillRun, 'mayStillRun', isTrue),
      ),
    );
  });

  test('a write whose OK comes with the end of the connection', () async {
    await open();
    server.answer = (value, right) {
      // The bytes go out, and then the connection is closed.
      scheduleMicrotask(server.drop);
      return MySqlReply.ok();
    };
    expect(await driver.execute('INSERT INTO t VALUES (?)', [7]), 0);
  });

  test('a COMMIT whose OK comes with the end of the connection', () async {
    await open();
    server.other = (_, text) {
      if (text == 'COMMIT') {
        scheduleMicrotask(server.drop);
        return MySqlReply.ok();
      }
      return null;
    };
    var runs = 0;
    await driver.transaction((tx) async {
      runs++;
      await tx.select('SELECT ? AS n', [1]);
    });
    expect(runs, 1);
  });

  test('a value that cannot be sent fails its own statement only', () async {
    await open();
    final got = await driver.transaction(
      (tx) => Future.wait([
        for (final value in [1, Object(), 2, _Throws(), 3])
          tx
              .select('SELECT ? AS n', [value])
              .then<Object?>(
                (rows) => rows.single['n'],
                onError: (Object error) => 'refused',
              ),
      ]),
    );
    expect(got, [1, 'refused', 2, 'refused', 3]);
    expect((await driver.select('SELECT ? AS n', [4])).single['n'], 4);
  });
}

final class _Throws {
  Object toJson() => throw StateError('no');

  @override
  String toString() => throw StateError('no');
}
