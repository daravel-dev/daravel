import 'dart:async';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// What the server has said counts: a write it has confirmed is done, also
/// past its time. The server here does as it is told.
void main() {
  late FakeMySql server;
  late MySqlDriver driver;

  const mariaDb = '11.8.10-MariaDB';

  Future<void> open({String version = '8.4.13'}) async {
    // Its greeting says it: nothing is asked for that.
    server.version = version;
    final other = server.other;
    server.other = (command, text) => text.contains('VERSION()')
        ? MySqlReply.error(1064, 'You have an error in your SQL syntax')
        : other(command, text);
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

  // MariaDB says OK of an UPDATE or a DELETE that is stopped while it is
  // planned, now and then, as if no row matched. It has changed nothing, and
  // neither has one that found none: so it is told as one that timed out.
  for (final sql in [
    'UPDATE t SET n = n + 1 WHERE id = ?',
    'DELETE FROM t WHERE id = ?',
    '/* of a job */ update t set n = n + 1 where id = ?',
  ]) {
    test('one that says after its time that it changed nothing may have been '
        'stopped: $sql', () async {
      answerWhenStopped();
      await open(version: mariaDb);
      server.answer = (value, right) => value == 7 ? MySqlReply.ok() : right;
      await expectLater(
        driver.execute(sql, [7]),
        throwsA(
          isA<StatementTimeoutException>()
              .having((e) => e.isUnanswered, 'isUnanswered', isFalse)
              .having(driver.mayStillRun, 'mayStillRun', isFalse),
        ),
      );
    });

    test('and one that says that it changed a row is done: $sql', () async {
      answerWhenStopped();
      await open(version: mariaDb);
      server.answer = (value, right) =>
          value == 7 ? MySqlReply.ok(1, 2, 1) : right;
      expect(await driver.execute(sql, [7]), 1);
    });

    test('so is one of MySQL, which gives its error when it stops one: '
        '$sql', () async {
      answerWhenStopped();
      await open();
      server.answer = (value, right) => value == 7 ? MySqlReply.ok() : right;
      expect(await driver.execute(sql, [7]), 0);
    });
  }

  test('a CALL that says OK after its time is done', () async {
    answerWhenStopped();
    await open(version: mariaDb);
    server.answer = (value, right) => value == 7 ? MySqlReply.ok() : right;
    expect(await driver.execute('CALL p(?)', [7]), 0);
  });

  test('a transaction is not committed without the UPDATE that nobody waited '
      'for and that was stopped', () async {
    answerWhenStopped();
    await open(version: mariaDb);
    server.answer = (value, right) => value == 7 ? MySqlReply.ok() : right;
    await expectLater(
      driver.transaction((tx) async {
        await tx.select('SELECT ? AS n', [1]);
        tx.execute('UPDATE t SET n = n + 1 WHERE id = ?', [7]).ignore();
      }),
      throwsA(isA<Exception>()),
    );
    expect(server.texts, isNot(contains('COMMIT')));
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
