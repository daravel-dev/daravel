import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_mysql/src/wire/mysql_dart.dart' as my;
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// `max_statement_time` of MariaDB, which now and then stops a statement that
/// it still plans without an error: a `SELECT` has found nothing then, and an
/// `UPDATE` no row (measured on 11.8, when the server stood still for longer).
/// Only its counter tells. The server here does as it is told.
void main() {
  const limit = Duration(milliseconds: 200);
  const asks = MySqlReply.asksHits;
  late FakeMySql server;
  late MySqlDriver driver;
  late my.MySQLConnection connection;

  /// What the server's counter says, and of which session; and the time that
  /// the statements with a 7 take: each other is quick.
  late int hits;
  late int session;
  late Duration time;

  int asked() => server.texts.where((text) => text == asks).length;

  /// [behind] is the server that a second connection reaches, the one for a
  /// KILL; the first one is with `one`.
  Future<void> open({
    SqlDialect dialect = SqlDialect.mysql,
    String version = '11.8.10-MariaDB-ubu2404',
    String behind = 'one',
  }) async {
    server.version = version;
    server.other = (_, text) => switch (text) {
      asks => MySqlReply.hits(hits, session: session),
      'SELECT VERSION() AS v' => MySqlReply.texts({'v': version}),
      _ when text.contains('CONNECTION_ID() AS id') => MySqlReply.texts({
        'id': '1',
        'user': 'u',
      }),
      _ when text.contains('@@server_u') => MySqlReply.texts({
        's': server.connections == 1 ? 'one' : behind,
      }),
      _ => null,
    };
    driver = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      maxConnections: 1,
      connectTimeout: const Duration(seconds: 1),
      queryTimeout: limit,
      statementTimeoutMode: StatementTimeoutMode.server,
      dialect: dialect,
      sharedReads: 0,
      onConnectionOpen: (opened) async => connection = opened,
    );
    await driver.connect();
  }

  setUp(() async {
    hits = 0;
    session = 1;
    time = limit * 1.2;
    server = await FakeMySql.start();
    server.before = (value) =>
        Future<void>.delayed(value == 7 ? time : Duration.zero);
    server.beforeText = (text) =>
        Future<void>.delayed(text.endsWith('= 7') ? time : Duration.zero);
  });
  tearDown(() async {
    await driver.close();
    await server.close();
  });

  final stopped = isA<StatementTimeoutException>()
      .having((e) => e.code, 'code', 1969)
      .having((e) => e.timeout, 'timeout', limit)
      .having((e) => e.isUnanswered, 'isUnanswered', isFalse);

  const select = 'SELECT ? AS n';
  const update = 'UPDATE t SET n = n + 1 WHERE id = ?';
  const call = 'CALL p(?)';
  const script = 'UPDATE t SET n = 1; DELETE FROM t WHERE id = 7';

  /// Which the client sends another way: what it has prepared may not hold.
  const other = "UPDATE t SET n = 1; SET sql_mode = ''; SELECT 7 = 7";

  /// The server has nothing but this for a statement with a 7.
  void answer(List<int> reply) =>
      server.answer = (value, right) => value == 7 ? reply : right;

  /// Has [sql] prepared, so that the next one goes out at once.
  Future<void> prepare(String sql) => driver.execute(sql, [1]);

  for (final isPrepared in [false, true]) {
    final how = isPrepared ? 'prepared before' : 'for the first time';

    test('a read that was stopped is told so, $how', () async {
      await open();
      if (isPrepared) {
        await prepare(select);
      }
      hits = 1;
      await expectLater(driver.select(select, [7]), throwsA(stopped));
      expect(asked(), 1);
      // The connection is as good as after an error of the server.
      expect((await driver.select(select, [2])).single['n'], 2);
      expect(server.connections, 1);
    });

    test('an UPDATE that was stopped is told so, $how', () async {
      await open();
      answer(MySqlReply.ok());
      if (isPrepared) {
        await prepare(update);
      }
      hits = 1;
      await expectLater(driver.execute(update, [7]), throwsA(stopped));
      expect(asked(), 1);
    });

    test('one that only took long has its answer, $how: the session may have '
        'a longer limit of its own', () async {
      await open();
      if (isPrepared) {
        await prepare(select);
      }
      expect((await driver.select(select, [7])).single['n'], 7);
      expect(asked(), 1);
    });
  }

  for (final comment in ['', '/* a job\n of two */ ', '--\n', '-- a\n#b\n']) {
    test('one without bindings is, behind ${jsonEncode(comment)}', () async {
      await open();
      hits = 1;
      await expectLater(
        driver.execute('${comment}DELETE FROM t WHERE id = 7'),
        throwsA(stopped),
      );
    });
  }

  test('the clock of the server may be the faster one', () async {
    await open();
    hits = 1;
    time = limit * 0.95;
    await expectLater(driver.select(select, [7]), throwsA(stopped));
  });

  test('nobody asks after an answer in time', () async {
    await open();
    hits = 1;
    time = Duration.zero;
    expect((await driver.select(select, [7])).single['n'], 7);
    expect(asked(), 0);
  });

  test(
    'a DELETE … RETURNING may have been stopped when it has no rows',
    () async {
      await open();
      const delete = 'DELETE FROM t WHERE id = ? RETURNING n';
      hits++;
      expect((await driver.select(delete, [7])).single['n'], 7);
      answer(MySqlReply.none());
      expect(await driver.select(delete, [7]), isEmpty);
      hits++;
      await expectLater(driver.select(delete, [7]), throwsA(stopped));
    },
  );

  for (final sql in [
    'SELECT n INTO @n FROM t WHERE id = ?',
    'INSERT INTO t SELECT n FROM u WHERE id = ?',
    'REPLACE INTO t SELECT n FROM u WHERE id = ?',
  ]) {
    test('one that has put nothing there may: $sql', () async {
      await open();
      answer(MySqlReply.ok(1, 2, 1));
      hits++;
      expect(await driver.execute(sql, [7]), 1);
      answer(MySqlReply.ok());
      expect(await driver.execute(sql, [7]), 0);
      hits++;
      await expectLater(driver.execute(sql, [7]), throwsA(stopped));
    });
  }

  test('a CALL may in any case: it says OK, whatever became of the statements '
      'of its procedure', () async {
    await open();
    answer(MySqlReply.ok(1, 2, 1));
    hits++;
    await expectLater(driver.execute(call, [7]), throwsA(stopped));
    expect(await driver.execute(call, [7]), 1);
  });

  // The counter also goes up for one that was hit at its very end.
  test('one that says that it is done is, and the next one is not taken for '
      'it', () async {
    await open();
    for (final (sql, reply) in [
      (update, MySqlReply.ok(1, 2, 1)),
      ('ALTER TABLE t COMMENT ?', MySqlReply.ok()),
      // Rows, those of RETURNING.
      ('INSERT INTO t VALUES (?) RETURNING n', MySqlReply.row([7])),
    ]) {
      answer(reply);
      hits++;
      await driver.execute(sql, [7]);
      answer(MySqlReply.ok());
      await driver.execute(call, [7]);
    }
  });

  test('so is a script, whose statements have the time each', () async {
    await open();
    answer(MySqlReply.ok());
    await prepare(call);
    for (final text in [script, other]) {
      hits++;
      await driver.unprepared(text);
      await driver.execute(call, [7]);
      await driver.transaction((tx) async {
        await tx.select(select, [1]);
        hits++;
        await (tx as UnpreparedExecutor).unprepared(text);
        await tx.execute(call, [7]);
      });
      expect(server.texts.where((sent) => sent == text), hasLength(2));
    }
  });

  // Most are told, some with the error of a sort that ended; and sooner with a
  // limit that the application has set.
  for (final (code, part) in [
    (1969, 1.2),
    (1969, 0.3),
    (1317, 1.2),
    (1034, 1.2),
  ]) {
    test('one that was told with $code after $part of the limit is not taken '
        'for one of the next', () async {
      await open();
      server
        ..fails.add(7)
        ..killError = (code, 'interrupted');
      time = limit * part;
      hits++;
      await expectLater(
        driver.select(select, [7]),
        throwsA(
          code == 1969
              ? stopped
              : isA<MySQLServerException>().having(
                  (e) => e.errorCode,
                  '',
                  code,
                ),
        ),
      );
      expect(asked(), 1);
      time = limit * 1.2;
      answer(MySqlReply.ok());
      expect(await driver.execute(call, [7]), 0);
      expect(await driver.execute(update, [7]), 0);
    });
  }

  test('a transaction goes on behind an error that came as late', () async {
    await open();
    server
      ..fails.add(7)
      ..killError = (1205, 'Lock wait timeout exceeded');
    await driver.transaction((tx) async {
      await expectLater(
        tx.execute(update, [7]),
        throwsA(
          isA<MySQLServerException>().having((e) => e.errorCode, '', 1205),
        ),
      );
      expect((await tx.select(select, [2])).single['n'], 2);
    });
    expect(asked(), 1);
    expect(server.texts.last, 'COMMIT');
  });

  test('those that were told before do not count again', () async {
    await open();
    hits = 1;
    await expectLater(driver.select(select, [7]), throwsA(stopped));
    expect((await driver.select(select, [7])).single['n'], 7);
    hits = 2;
    await expectLater(driver.select(select, [7]), throwsA(stopped));
  });

  for (final (what, change) in [
    ('has gone down (FLUSH STATUS)', () => hits = 1),
    ('is that of another session (a proxy)', () => [session = 2, hits = 5]),
  ]) {
    for (final (sql, isBelieved) in [(call, true), (update, false)]) {
      test('a count that $what tells nothing of $sql', () async {
        await open();
        hits = 3;
        await expectLater(driver.select(select, [7]), throwsA(stopped));
        change();
        answer(MySqlReply.ok());
        final running = driver.execute(sql, [7]);
        if (isBelieved) {
          expect(await running, 0);
        } else {
          await expectLater(running, throwsA(stopped));
        }
      });
    }
  }

  test('nor does one behind a question that was hit itself', () async {
    await open();
    final usual = server.beforeText;
    server.beforeText = (text) =>
        text == asks ? Future<void>.delayed(limit * 0.95) : usual(text);
    expect((await driver.select(select, [7])).single['n'], 7);
    hits = 1;
    answer(MySqlReply.ok());
    expect(await driver.execute(call, [7]), 0);
  });

  test('a transaction ends without its COMMIT, also when nobody waited for the '
      'UPDATE', () async {
    await open();
    answer(MySqlReply.ok());
    hits = 1;
    await expectLater(
      driver.transaction((tx) async => tx.execute(update, [7])),
      throwsA(stopped),
    );
    hits = 2;
    await expectLater(
      driver.transaction((tx) async {
        await tx.select(select, [1]);
        tx.execute(update, [7]).ignore();
      }),
      throwsA(isA<Exception>()),
    );
    expect(server.texts, isNot(contains('COMMIT')));
    expect(asked(), 2);
  });

  // An error in place of the number, no answer, and the end of the connection.
  for (final (silence, connections) in [
    (MySqlReply.error(1193, 'Unknown'), 1),
    (MySqlReply.ok(), 1),
    (const <int>[], 2),
    (MySqlReply.hangUp, 2),
  ]) {
    test('where the server does not say, only one that is done is believed: '
        '$silence', () async {
      await open();
      final other = server.other;
      server.other = (command, text) =>
          text == asks ? silence : other(command, text);
      final watch = Stopwatch()..start();
      answer(MySqlReply.ok(1, 2, 1));
      // A CALL may have done its work.
      expect(await driver.execute(call, [7]), 1);
      expect((await driver.select(select, [2])).single['n'], 2);
      expect(server.connections, connections);
      answer(MySqlReply.ok());
      await expectLater(
        driver.transaction((tx) => tx.execute(update, [7])),
        throwsA(isA<StatementTimeoutException>()),
      );
      expect((await driver.select(select, [2])).single['n'], 2);
      expect(watch.elapsed, lessThan(const Duration(seconds: 15)));
      expect(server.texts, isNot(contains('COMMIT')));
    });
  }

  group('where the server refuses to say,', () {
    Future<void> refused() async {
      await open();
      final usual = server.other;
      server.other = (command, text) =>
          text == asks ? MySqlReply.error(1193, '') : usual(command, text);
    }

    test('rows that say that something was found are believed', () async {
      await refused();
      expect((await driver.select(select, [7])).single['n'], 7);
      answer(MySqlReply.row([0, null, 1], names: ['a', 'b', 'c']));
      expect((await driver.select(select, [7])).single['c'], 1);
      final usual = server.other;
      server.other = (command, text) => text.endsWith('= 7')
          ? MySqlReply.texts({'n': '0.05'})
          : usual(command, text);
      final sum = await driver.select('SELECT sum(n) AS n FROM t WHERE id = 7');
      expect(sum.single['n'], '0.05');
      expect(asked(), 3);
    });

    // It has never been seen to be stopped without an error.
    test('and so is an INSERT', () async {
      await refused();
      answer(MySqlReply.ok());
      const insert = 'INSERT IGNORE INTO t VALUES (?)';
      expect(await driver.execute(insert, [7]), 0);
      expect(asked(), 1);
    });

    test('and none, or only zeros and NULLs, are not', () async {
      await refused();
      for (final reply in [
        MySqlReply.none(),
        MySqlReply.row([0]),
        MySqlReply.row([null]),
        MySqlReply.row([0, null], names: ['a', 'b']),
        // The client makes these rows itself.
        MySqlReply.row([0, 0], names: ['a', 'a']),
      ]) {
        answer(reply);
        await expectLater(driver.select(select, [7]), throwsA(stopped));
      }
      final usual = server.other;
      for (final value in ['0', '0.00', '']) {
        server.other = (command, text) => text.endsWith('= 7')
            ? MySqlReply.texts({'n': value})
            : usual(command, text);
        await expectLater(
          driver.select('SELECT sum(n) AS n FROM t WHERE id = 7'),
          throwsA(stopped),
        );
      }
    });
  });

  // It has 3 s to say it, and a statement 5 s beyond its limit.
  group('an answer is not lost when the server says nothing behind it:', () {
    Future<void> silent() async {
      await open();
      time = const Duration(milliseconds: 2500);
      final usual = server.other;
      server.other = (command, text) =>
          text == asks ? const [] : usual(command, text);
    }

    test('that of an UPDATE', () async {
      await silent();
      await prepare(update);
      answer(MySqlReply.ok(1, 2, 1));
      expect(await driver.execute(update, [7]), 1);
      expect((await driver.select(select, [2])).single['n'], 2);
      expect(server.connections, 2);
    });

    test('that of a COMMIT', () async {
      await silent();
      server.beforeText = (text) =>
          Future<void>.delayed(text == 'COMMIT' ? time : Duration.zero);
      await driver.transaction((tx) => tx.execute(update, [1]));
      expect((await driver.select(select, [2])).single['n'], 2);
      expect(server.connections, 2);
    });
  });

  test(
    'nor when the time of a request ends before the count is there',
    () async {
      await open();
      final usual = server.beforeText;
      server.beforeText = (text) =>
          text == asks ? Future<void>.delayed(limit * 2) : usual(text);
      answer(MySqlReply.ok(1, 2, 1));
      time = limit * 0.95;
      await prepare(update);
      final token = CancellationToken()
        // ignore: invalid_use_of_internal_member
        ..expireIn(limit * 1.9, 'the request');
      // ignore: invalid_use_of_internal_member
      expect(await token.run(() => driver.execute(update, [7])), 1);
      expect([asked(), server.kills, server.connections], [1, 0, 1]);
    },
  );

  for (final (what, behind, kills) in [
    ('there may be no KILL', 'another', 0),
    ('the count never comes', 'one', 1),
  ]) {
    test('nor when it ends before the answer, and $what', () async {
      await open(behind: behind);
      final (usual, delay) = (server.other, server.beforeText);
      server
        ..other = ((command, text) =>
            text == asks && kills == 1 ? const [] : usual(command, text))
        ..beforeText = ((text) => switch (text) {
          asks => Future<void>.delayed(limit),
          // The first of what decides about a KILL.
          _ when kills == 0 && text.contains('@@server_u') =>
            Future<void>.delayed(limit * 0.9),
          _ => delay(text),
        });
      answer(MySqlReply.ok(1, 2, 1));
      await prepare(update);
      final token = CancellationToken()
        // ignore: invalid_use_of_internal_member
        ..expireIn(limit * 0.8, 'the request');
      // ignore: invalid_use_of_internal_member
      expect(await token.run(() => driver.execute(update, [7])), 1);
      expect([asked(), server.kills, server.connections], [1, kills, 2]);
    });
  }

  test('nor when the server cannot be asked any more', () async {
    await open();
    hits = 1;
    // Closed from outside, between the columns and the rows of an answer.
    final rows = my.RowsWanted(
      collect: (_, _, {required binary}) {
        connection.getSocket().destroy();
        return null;
      },
    );
    server.other = (_, text) => MySqlReply.texts({'n': '5'});
    const sql = 'SELECT n FROM t WHERE id = 7';
    final got = await connection.execute(sql, null, false, null, true, rows);
    expect(got.rows.single.colAt(0), '5');
    expect(connection.connected, isFalse);
  });

  test('the connection is not closed once the server has said it', () async {
    await open();
    await driver.select(select, [7]);
    time = const Duration(milliseconds: 3300);
    expect((await driver.select(select, [7])).single['n'], 7);
    expect([asked(), server.connections], [2, 1]);
  });

  test('MySQL always gives its error: it is not asked', () async {
    await open(version: '8.4.13');
    expect((await driver.select(select, [7])).single['n'], 7);
    expect(asked(), 0);
  });

  test('a `mariadb` connection is one', () async {
    await open(dialect: SqlDialect.mariadb, version: '11.8.10');
    hits = 1;
    await expectLater(driver.select(select, [7]), throwsA(stopped));
  });
}
