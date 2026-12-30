import 'dart:async';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/database_driver.dart' show PgReadHistory;
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_mysql/src/wire/exception.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/far_away.dart';
import 'support/fake_mysql.dart';
import 'support/given_up.dart';

/// `DB_MYSQL_SHARED_READS` in the driver, with a server that does as it is
/// told: who goes out with whom, and what each gets.
void main() {
  const sql = 'SELECT ? AS n';
  late FakeMySql server;
  late MySqlDriver driver;
  final warnings = <String>[];

  MySqlDriver make({
    int pool = 1,
    int shared = 4,
    Duration? timeout,
    Duration connectTimeout = const Duration(seconds: 2),
    StatementTimeoutMode mode = StatementTimeoutMode.client,
  }) => MySqlDriver(
    host: '127.0.0.1',
    port: server.port,
    database: 'd',
    username: 'u',
    password: 'p',
    maxConnections: pool,
    sharedReads: shared,
    connectTimeout: connectTimeout,
    queryTimeout: timeout ?? const Duration(seconds: 20),
    statementTimeoutMode: mode,
    onWarning: warnings.add,
    metrics: MetricsRegistry(),
  );

  // It only read, so the driver says that nothing of it is saved.
  final lostWithOthers = isA<DatabaseUnreachableException>().having(
    (error) => error.previous,
    'previous',
    isA<BatchLostException>(),
  );

  Future<Object?> read(int value) async =>
      (await driver.select(sql, [value])).single['n'];

  /// Waits until [isSo], ten seconds at most: what is expected then says what
  /// is missing.
  Future<void> until(bool Function() isSo) async {
    final watch = Stopwatch()..start();
    while (!isSo() && watch.elapsed < const Duration(seconds: 10)) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  /// A statement that took long, as when this machine halts, goes alone for so
  /// long.
  Future<void> rest() => Future<void>.delayed(
    const Duration(microseconds: PgReadHistory.restTime) * 1.1,
  );

  /// Lets the statement run once, and says whether it was short.
  Future<bool> wasShort() async {
    final watch = Stopwatch()..start();
    await read(0);
    return watch.elapsedMicroseconds <= PgReadHistory.doubtfulTime;
  }

  /// Lets the statement run until it was short, five times at most.
  Future<void> runShort() async {
    for (var i = 0; i < 5 && !await wasShort(); i++) {
      await rest();
    }
  }

  /// Opens [made], and lets the statement run once on each connection.
  Future<void> open(MySqlDriver made) async {
    driver = made;
    await driver.connect();
    final watch = Stopwatch()..start();
    await Future.wait([for (var i = 0; i < made.maxConnections; i++) read(0)]);
    if (watch.elapsedMicroseconds > PgReadHistory.maxTime) {
      await rest();
    }
    await runShort();
    server.asked.clear();
    server.reads = 0;
  }

  setUp(() async {
    server = await FakeMySql.start();
    warnings.clear();
  });
  tearDown(() async {
    server.before = (_) async {};
    await driver.close();
    await server.close();
  });

  /// Holds the answer to 0 until it is told to give it.
  Completer<void> hold() {
    final held = Completer<void>();
    server.before = (value) => value == 0 ? held.future : Future.value();
    return held;
  }

  test('reads that wait go out together, in the order they came', () async {
    await open(make());
    final held = hold();
    final answers = [for (var i = 0; i < 10; i++) read(i)];
    await until(() => server.asked.isNotEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(server.asked, [0]);
    held.complete();
    expect(await Future.wait(answers), [for (var i = 0; i < 10; i++) i]);
    expect(server.asked, [
      0, //
      ...[1, 2, 3, 4, null], ...[5, 6, 7, 8, null], 9,
    ]);
  });

  test('each tells how long it waited, once', () async {
    await open(make());
    final waits = <Duration>[];
    driver.queryWaited = waits.add;
    final held = hold();
    final answers = [for (var i = 0; i < 5; i++) read(i)];
    await Future<void>.delayed(const Duration(milliseconds: 20));
    held.complete();
    await Future.wait(answers);
    expect(server.asked, [0, 1, 2, 3, 4, null]);
    expect(waits, hasLength(5));
    waits.sort();
    expect(waits.first, Duration.zero);
    expect(waits[1], greaterThan(const Duration(milliseconds: 15)));
  });

  test('a listener of the waits that throws fails no query', () async {
    await open(make());
    for (final (error, says) in [
      (StateError('metrics'), 'metrics'),
      (_Unspeakable(), '_Unspeakable'), // It cannot even be told.
    ]) {
      driver.queryWaited = (_) => throw error;
      warnings.clear();
      expect(await read(1), 1, reason: 'on a free connection');
      expect(warnings, [contains(says)]);
      warnings.clear();
      final held = hold();
      final answers = [for (var i = 0; i < 4; i++) read(i)];
      final writes = driver.execute('UPDATE a SET b = 1');
      held.complete();
      expect(await Future.wait(answers), [0, 1, 2, 3], reason: 'one waited');
      await writes;
      expect(warnings, hasLength(5));
      expect(warnings, everyElement(contains(says)));
    }
  });

  test('without the setting each goes alone', () async {
    await open(make(shared: 0));
    expect(server.texts, isNot(contains(contains('aurora'))));
    final held = hold();
    final answers = [for (var i = 0; i < 4; i++) read(i)];
    held.complete();
    await Future.wait(answers);
    expect(server.asked, [0, 1, 2, 3]);
  });

  test('a transaction that waits has its turn', () async {
    await open(make());
    final held = hold();
    final order = <String>[];
    final all = [
      read(0),
      read(1),
      driver.transaction((tx) async {
        order.add('transaction');
        await tx.select(sql, [50]);
      }),
      for (var i = 2; i < 9; i++) read(i),
    ];
    held.complete();
    await Future.wait(all);
    // 2 to 4 went with 1, and the transaction before those behind them.
    expect(server.asked, [
      0,
      ...[1, 2, 3, 4, null],
      50,
      ...[5, 6, 7, 8, null],
    ]);
    expect(order, ['transaction']);
  });

  test('others than short, plain reads with bindings go alone', () async {
    await open(make());
    Future<void> alone(Future<void> Function() other) async {
      final held = hold();
      server.asked.clear();
      final all = [read(0), other(), read(1)];
      held.complete();
      await Future.wait(all);
      expect(server.asked, isNot(contains(null)));
    }

    // Prepared on the connection, so that this is not the reason.
    for (final other in ['$sql FOR UPDATE', 'SELECT sleep(?) AS n']) {
      await driver.select(other, [7]);
      await alone(() => driver.select(other, [7]));
    }
    await alone(() => driver.execute(sql, [7]));
    await alone(() => driver.select('SELECT 1'));
    // Not yet known to be short.
    await alone(() => driver.select('SELECT ? AS m', [7]));
  });

  test('a read that was slow goes alone for a while', () async {
    await open(make());
    server.before = (value) => value == 5
        ? Future<void>.delayed(const Duration(milliseconds: 150))
        : Future<void>.value();
    await read(5);
    server.asked.clear();
    await Future.wait([for (var i = 10; i < 14; i++) read(i)]);
    expect(server.asked, [10, 11, 12, 13]);
  });

  test('a read that takes a few milliseconds each time goes alone', () async {
    const slow = 'SELECT ? AS slow';
    driver = make();
    await driver.connect();
    server.before = (value) async {
      if (value == 100) {
        await Future<void>.delayed(const Duration(milliseconds: 3));
      }
    };
    // The first run of all counts as the way to the server and back, until a
    // shorter one shows how long that takes.
    await driver.select(slow, [100]);
    for (var i = 0; i < 3; i++) {
      await read(0);
    }
    for (var i = 0; i < 15; i++) {
      await driver.select(slow, [100]);
    }
    server.asked.clear();
    await Future.wait([
      read(0),
      read(1),
      driver.select(slow, [100]),
      read(2),
      read(3),
    ]);
    // All of a batch wait for its slowest.
    expect(server.asked, [
      0,
      ...[1, 2, 3, null],
      100,
    ]);
  });

  test('an error is the one of its own caller', () async {
    await open(make());
    server.answer = (value, right) =>
        value == 2 ? MySqlReply.error(1213, 'Deadlock') : right;
    final held = hold();
    final answers = [
      for (var i = 0; i < 5; i++)
        read(i).then<Object?>((n) => n, onError: (Object error) => error),
    ];
    held.complete();
    final got = await Future.wait(answers);
    expect(got[2], isA<MySQLServerException>());
    expect([...got]..removeAt(2), [0, 1, 3, 4]);
    expect(server.connections, 1);
  });

  test('a connection that is lost fails all on it, and nothing more', () async {
    await open(make());
    final held = hold();
    final answers = [
      for (var i = 0; i < 7; i++)
        read(i).then<Object?>((n) => n, onError: (Object error) => error),
    ];
    held.complete();
    server.answer = (value, right) {
      if (value == 2) {
        server.drop();
      }
      return right;
    };
    final got = await Future.wait(answers);
    expect(got.first, 0);
    expect(got.sublist(1, 5), everyElement(lostWithOthers));
    expect(got.sublist(5), [5, 6]);
    // 2 was not sent again.
    expect(server.asked.where((value) => value == 2), hasLength(1));
    expect(server.connections, 2);
  });

  test('an answer too many never goes to a neighbour', () async {
    await open(make());
    final held = hold();
    server.answer = (value, right) => value == 1
        ? [
            ...right,
            ...MySqlReply.row([99]),
          ]
        : right;
    final answers = [
      for (var i = 0; i < 6; i++)
        read(i).then<Object?>((n) => n, onError: (Object error) => error),
    ];
    held.complete();
    final got = await Future.wait(answers);
    expect(got.first, 0);
    expect(got.sublist(1, 5), everyElement(lostWithOthers));
    expect(got.last, 5);
  });

  test('who waits too long is told alone, and nobody is killed', () async {
    await open(make());
    final held = hold();
    final slow = Completer<void>();
    final got = <int, Object?>{};
    final token = CancellationToken();
    Future<void> note(int i, Future<Object?> answer) async {
      try {
        got[i] = await answer;
      } on Object catch (error) {
        got[i] = error;
      }
    }

    final all = [
      note(0, read(0)),
      note(1, read(1)),
      note(2, token.run(() => read(2))),
      note(3, read(3)),
    ];
    server.before = (value) => switch (value) {
      0 => held.future,
      1 => slow.future,
      _ => Future<void>.value(),
    };
    // It has to be sent before its time is up.
    // ignore: invalid_use_of_internal_member
    token.expireIn(const Duration(milliseconds: 60), 'too late');
    held.complete();
    await until(() => got.containsKey(2));
    expect(got.keys, [0, 2]);
    expect(got[2], isA<Exception>());
    slow.complete();
    await Future.wait(all);
    expect([got[1], got[3]], [1, 3]);
    expect(server.texts, isNot(contains(contains('KILL'))));
    expect(server.connections, 1);
  });

  group('one that took as long as the server lets it', () {
    const limit = Duration(milliseconds: 1500);
    const asks = MySqlReply.asksHits;
    const mariaDb = '11.8.10-MariaDB';
    final late = isA<StatementTimeoutException>();

    /// What 1 to 4 got, of which the first run of each of [slow] took that
    /// part of the limit, and with [isEmpty] had no row, as that of each of
    /// [empty]. The server's count is [hits] then, or refused. The second run
    /// of each of [again] takes that part, and 3 is asked for by [work3].
    Future<Map<int, Object?>> run(
      Map<int, double> slow, {
      String version = mariaDb,
      int? hits = 0,
      bool isEmpty = false,
      Set<int> empty = const {},
      Map<int, double> again = const {},
      CancellationToken? work3,
    }) async {
      server.other = (_, text) => switch (text) {
        'SELECT VERSION() AS v' => MySqlReply.texts({'v': version}),
        asks when hits == null => MySqlReply.error(1193, ''),
        asks => MySqlReply.hits(hits!),
        _ => null,
      };
      await open(make(timeout: limit, mode: StatementTimeoutMode.server));
      final left = {...slow};
      final cut = <int>{...empty};
      server
        ..before = (value) {
          if (server.asked.where((asked) => asked == value).length > 1) {
            return Future<void>.delayed(limit * (again[value] ?? 0));
          }
          final part = left.remove(value);
          if (part != null && isEmpty) {
            cut.add(value!);
          }
          return Future<void>.delayed(limit * (part ?? 0));
        }
        ..answer = (value, right) =>
            cut.remove(value) ? MySqlReply.none() : right;
      final got = <int, Object?>{};
      Future<void> note(int value) async {
        try {
          got[value] = value == 3 && work3 != null
              ? await work3.run(() => read(value))
              : await read(value);
        } on Object catch (error) {
          got[value] = error;
        }
      }

      await Future.wait([read(0), for (var i = 1; i <= 4; i++) note(i)]);
      expect([driver.poolUsage()!.inUse, driver.inFlight], [0, 0]);
      expect(server.connections, 1);
      return got;
    }

    int asked() => server.texts.where((text) => text == asks).length;

    for (final (part, version) in [
      (0.92, mariaDb),
      (1.2, mariaDb),
      (1.2, '8.4.13'),
    ]) {
      test('keeps its answer when it was not hit, after $part of it: '
          '$version', () async {
        final got = await run({2: part}, version: version);
        expect(got, {1: 1, 2: 2, 3: 3, 4: 4});
        expect(server.asked.nonNulls, [0, 1, 2, 3, 4]);
        expect(asked(), version == mariaDb ? 1 : 0);
        expect(driver.poolUsage()!.readsSentAgain, 0);
        // And so does one that runs alone.
        server.before = (value) =>
            Future<void>.delayed(value == 9 ? limit * 0.92 : Duration.zero);
        expect(await read(9), 9);
      });
    }

    for (final part in [0.92, 1.2]) {
      test('and when nobody says whether it was, after $part', () async {
        expect(await run({2: part}, hits: null), {1: 1, 2: 2, 3: 3, 4: 4});
        expect(server.asked.nonNulls, [0, 1, 2, 3, 4]);
      });
    }

    for (final (what, hits, isEmpty) in [
      ('it was hit', 1, false),
      ('it was hit, and has found nothing', 1, true),
      ('nobody says so, and it has found nothing', null, true),
    ]) {
      Future<Map<int, Object?>> after(double part) =>
          run({2: part}, hits: hits, isEmpty: isEmpty);

      test('runs once more, alone, when $what', () async {
        expect(await after(0.92), {1: 1, 2: 2, 3: 3, 4: 4});
        expect(server.asked.nonNulls, [0, 1, 2, 3, 4, 2]);
        expect(server.reads, 3, reason: 'the four in one batch');
      });

      test('is told so, alone, when $what, with no time left', () async {
        expect(await after(1.2), {1: 1, 2: late, 3: 3, 4: 4});
        expect(server.asked.nonNulls, [0, 1, 2, 3, 4]);
      });
    }

    test('may have been another behind it, which found nothing then: both run '
        'once more', () async {
      expect(await run({1: 0.92}, hits: 1, empty: {3}), {
        1: 1,
        2: 2,
        3: 3,
        4: 4,
      });
      expect(server.asked.nonNulls, [0, 1, 2, 3, 4, 1, 3]);
    });

    test('leaves one behind it that found nothing the time to run once more, '
        'though it has none left itself', () async {
      expect(await run({1: 1.2}, hits: 1, empty: {3}), {
        1: late,
        2: 2,
        3: 3,
        4: 4,
      });
      expect(server.asked.nonNulls, [0, 1, 2, 3, 4, 3]);
    });

    test('and that one waits for its second run no longer than the work it is '
        'of may take', () async {
      final work = CancellationToken();
      // ignore: invalid_use_of_internal_member
      work.expireIn(limit * 1.4, 'the request');
      final got = await run(
        {1: 1.05},
        hits: 1,
        empty: {2, 3},
        again: {2: 0.9},
        work3: work,
      );
      expect(got, {1: late, 2: 2, 3: isA<MySQLTimeoutException>(), 4: 4});
      // Told while 2 still ran.
      expect(got.keys.toList().sublist(2), [3, 2]);
      expect(server.asked.nonNulls, [0, 1, 2, 3, 4, 2]);
    });

    for (final (hits, last) in [(1, 3), (2, late)]) {
      test('is not taken for another that was told: $hits hit', () async {
        server
          ..fails.add(2)
          ..killError = (1969, 'max_statement_time exceeded');
        expect(await run({2: 0.92, 3: 0.92}, hits: hits), {
          1: 1,
          2: late.having((error) => error.code, 'code', 1969),
          3: last,
          4: 4,
        });
        expect(server.asked.nonNulls, [0, 1, 2, 3, 4]);
        expect(asked(), 1);
      });
    }
  });

  // The time of the batch is up while that question is open. It ends once all
  // the same, and the connection comes back.
  test('a batch that nobody waits for any more ends once, though the server is '
      'asked about its limit just then and never answers', () async {
    server.other = (_, text) => text == 'SELECT VERSION() AS v'
        ? MySqlReply.texts({'v': '11.8.10-MariaDB'})
        : null;
    await open(
      make(
        timeout: const Duration(milliseconds: 600),
        connectTimeout: const Duration(seconds: 20),
        mode: StatementTimeoutMode.server,
      ),
    );
    var asks = 0;
    server.other = (_, text) => switch (text) {
      MySqlReply.asksHits => ++asks == 1 ? const [] : MySqlReply.hits(0),
      _ => null,
    };
    // The batch has the 100 ms of its readers and five seconds; the question,
    // three seconds of its own. So it is open when those five are over, with a
    // second and a half to spare on either side for a machine that halts.
    server.before = (value) => value == 2 && asks == 0
        ? Future<void>.delayed(const Duration(milliseconds: 3600))
        : Future<void>.value();
    final first = read(0);
    final late = [
      for (var i = 1; i <= 4; i++)
        expectLater(
          (CancellationToken()
                // ignore: invalid_use_of_internal_member
                ..expireIn(const Duration(milliseconds: 100), 'too late'))
              .run(() => read(i)),
          throwsA(isA<MySQLTimeoutException>()),
        ),
    ];
    await first;
    await Future.wait(late);
    expect(await read(7), 7);
    expect(asks, 1);
    expect([driver.poolUsage()!.inUse, driver.inFlight], [0, 0]);
  });

  group('a read that takes long, with others in its batch,', () {
    const mariaDb = '11.8.10-MariaDB';

    /// Two connections. 2 and, with [second], 3 take until a KILL or [free].
    /// 3 is asked for by [work3].
    Future<(Map<int, Object?>, Future<void>, Completer<void>)> run({
      int pool = 2,
      bool second = false,
      bool heeds = true,
      int? cuts,
      int? room,
      Duration connectTimeout = const Duration(seconds: 2),
      Duration? timeout,
      String version = '8.4.13',
      CancellationToken? work3,
    }) async {
      server.room = room ?? server.room;
      server.version = version;
      server.other = (_, text) {
        if (text.contains('CONNECTION_ID() AS id')) {
          return MySqlReply.texts({'id': '1', 'user': 'u'});
        }
        return text.contains('@@server_uu') ? MySqlReply.text('one') : null;
      };
      await open(
        make(pool: pool, connectTimeout: connectTimeout, timeout: timeout),
      );
      final free = Completer<void>(), heads = Completer<void>();
      // Whoever still waits for it would see the KILLs of the next test.
      addTearDown(() => free.isCompleted ? null : free.complete());
      // The other connections are free once the batch is on its way: were
      // all free at once, they would divide the four reads.
      final others = Completer<void>();
      var isFirst = true;
      final killed = <int>{};
      server.before = (value) async {
        if (value == 0) {
          final head = isFirst || room == 1 ? heads : others;
          isFirst = false;
          return head.future;
        }
        if (!others.isCompleted) {
          others.complete();
        }
        if (value == 2 || second && value == 3) {
          final kills = server.kills;
          while (!free.isCompleted && !killed.contains(value)) {
            if (heeds && server.kills > kills) {
              killed.add(value!);
              if (cuts == null) {
                server.fails.add(value);
                return;
              }
              final right = server.answer;
              server.answer = (value, answer) {
                if (value != cuts) {
                  return answer;
                }
                server.answer = right;
                return MySqlReply.row([0]);
              };
              return;
            }
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
          if (killed.contains(value)) {
            await free.future;
          }
        }
      };
      final got = <int, Object?>{};
      Future<void> note(int value) async {
        try {
          got[value] = value == 3 && work3 != null
              ? await work3.run(() => read(value))
              : await read(value);
        } on Object catch (error) {
          got[value] = error;
        }
      }

      final zeros = [for (var i = 0; i < pool; i++) read(0)];
      final all = [...zeros, for (var i = 1; i <= 4; i++) note(i)];
      heads.complete();
      if (pool > 1 && room == null) {
        // One that ends soon elsewhere, which those above did not when this
        // machine halted: then the driver takes the server to be slow, and
        // stops nobody.
        Future<void> endSoon() async {
          for (var i = 0; i < 50 && !await wasShort(); i++) {}
        }

        all.add(Future.wait(zeros).then((_) => endSoon()));
      }
      return (got, Future.wait(all), free);
    }

    test('is stopped while there is room elsewhere, and runs once more, alone: '
        'they do not wait for it', () async {
      final (got, all, free) = await run();
      await until(() => got.length == 3);
      // Long enough for one more KILL.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(got, {1: 1, 3: 3, 4: 4});
      free.complete();
      await all;
      expect(got[2], 2);
      expect(server.kills, 1);
      expect(server.asked.where((value) => value == 2), hasLength(2));
      expect(server.asked.where((value) => value == 3), hasLength(1));
      expect(driver.poolUsage()!.readsSentAgain, 1);
      expect([driver.poolUsage()!.inUse, driver.inFlight], [0, 0]);
    });

    for (final (code, text) in [
      // MySQL 5.7 and 8.0, while it sorts; MariaDB 10.6, at times.
      (1028, 'Sort aborted: Query execution was interrupted'),
      (1034, 'Create index by sort failed'),
    ]) {
      test('runs once more whatever the server calls it: $code', () async {
        final (got, all, free) = await run();
        server.killError = (code, text);
        while (server.asked.where((value) => value == 2).length < 2 &&
            got[2] == null) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
        free.complete();
        await all;
        expect(got, {1: 1, 2: 2, 3: 3, 4: 4});
        expect(driver.poolUsage()!.readsSentAgain, 1);
      });
    }

    // MariaDB gives a statement that is stopped while it is planned the answer
    // to nothing, at times: no rows, or 0 for a count. It gives no error.
    for (final (cut, what) in [(2, 'it'), (3, 'the one behind it')]) {
      test('and whose KILL ends $what with the answer to nothing: nobody gets '
          'that, and it is the last to run once more', () async {
        final (got, all, free) = await run(cuts: cut, version: mariaDb);
        await until(() => got.length == 3);
        expect(got, {1: 1, 3: 3, 4: 4});
        free.complete();
        await all;
        expect(got[2], 2);
        expect(server.kills, 1);
        // Not the one that had its answer before.
        expect(server.asked.where((value) => value == 1), hasLength(1));
        expect(driver.poolUsage()!.readsSentAgain, 3);
        expect([driver.poolUsage()!.inUse, driver.inFlight], [0, 0]);
      });
    }

    test('and another that does too: neither keeps the rest', () async {
      final (got, all, free) = await run(pool: 3, second: true);
      await until(() => got.length == 2);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(got, {1: 1, 4: 4});
      free.complete();
      await all;
      expect([got[2], got[3], server.kills], [2, 3, 2]);
    });

    test('is left alone when no other connection gets on', () async {
      final (got, all, free) = await run(pool: 1);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect([got.length, server.kills], [0, 0]);
      free.complete();
      await all;
      expect(got, {1: 1, 2: 2, 3: 3, 4: 4});
      expect(server.asked.where((value) => value == 2), hasLength(1));
    });

    test('is left alone when the server has no other connection to give: there '
        'is no room, though the pool may be larger', () async {
      final (got, all, free) = await run(room: 1);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      // The pool asked for a second one, and no KILL for another.
      expect([got.length, server.refused], [0, 1]);
      free.complete();
      await all;
      expect(got, {1: 1, 2: 2, 3: 3, 4: 4});
      expect(server.asked.where((value) => value == 2), hasLength(1));
    });

    test('and is only far away is left alone', () async {
      const trip = Duration(milliseconds: 80);
      var sent = 0;
      driver = MySqlDriver(
        host: '127.0.0.1',
        port: await farAway(server.port, trip, onSent: () => sent++),
        database: 'd',
        username: 'u',
        password: 'p',
        maxConnections: 2,
        sharedReads: 8,
        statementTimeoutMode: StatementTimeoutMode.client,
      );
      await driver.connect();
      var connections = 2;
      for (var round = 1; ; round++) {
        final heldUp = _HeldUp();
        for (var i = 0; i < 3; i++) {
          await Future.wait([read(1), read(2)]);
        }
        server.asked.clear();
        sent = 0;
        expect(await Future.wait([for (var i = 0; i < 40; i++) read(i)]), [
          for (var i = 0; i < 40; i++) i,
        ]);
        expect(server.asked.nonNulls, hasLength(40));
        expect(server.kills, 0);
        final longest = heldUp.stop();
        final isGood = sent < 20 && server.connections == connections;
        // When this machine halts, its reads take long for the driver too: they
        // go alone for a while, and that round shows nothing.
        if (isGood || longest < PgReadHistory.doubtfulTime || round == 5) {
          break;
        }
        await rest();
        connections = server.connections;
      }
      // One more would be for a KILL.
      expect(server.connections, connections);
      // Alone each would be sent after the answer before it: 40.
      expect(sent, lessThan(20));
    });

    for (final stopped in [1, 2]) {
      test('still has a connection for its second run, when others have all '
          'the rest for longer than a connection is waited for: '
          '$stopped of four', () async {
        final (got, all, free) = await run(
          second: stopped == 2,
          connectTimeout: const Duration(milliseconds: 700),
        );
        final end = Completer<void>();
        final others = <Future<void>>[];
        var gaveUp = 0;
        // As the last KILL comes, they stand in front of whoever comes next.
        final other = server.other;
        server.other = (command, text) {
          if (text.startsWith('KILL QUERY') && server.kills == stopped) {
            for (var i = 0; i < 4; i++) {
              others.add(
                driver
                    .transaction((_) => end.future)
                    .then<void>((_) {}, onError: (_) => gaveUp++),
              );
            }
          }
          return other(command, text);
        };
        while (others.isEmpty) {
          await driver.execute('UPDATE t SET a = 1');
        }
        // One of them has the other connection.
        await until(() => gaveUp == 3);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(gaveUp, 3);
        expect(got, {1: 1, if (stopped == 1) 3: 3, 4: 4});
        free.complete();
        await all;
        expect(got, {1: 1, 2: 2, 3: 3, 4: 4});
        end.complete();
        await Future.wait(others);
        expect(await read(7), 7);
        expect([driver.poolUsage()!.inUse, driver.inFlight], [0, 0]);
      });
    }

    test('and whose KILL is never answered has its answer, and theirs, and '
        'nobody else gets that connection', () async {
      final (got, all, free) = await run(heeds: false);
      final other = server.other;
      server.other = (command, text) =>
          text.startsWith('KILL QUERY') ? const [] : other(command, text);
      while (server.kills == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      // Longer than the KILL is waited for.
      await Future<void>.delayed(const Duration(milliseconds: 5300));
      expect(got, isEmpty);
      final before = server.connections;
      // More than there are connections, so that some wait as it goes.
      final others = [
        for (var i = 50; i < 54; i++)
          driver.transaction((tx) async {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return (await tx.select(sql, [i])).single['n'];
          }),
      ];
      await Future<void>.delayed(const Duration(milliseconds: 5));
      free.complete();
      await all;
      expect(got, {1: 1, 2: 2, 3: 3, 4: 4});
      expect(await Future.wait(others), [50, 51, 52, 53]);
      expect(await Future.wait([read(7), read(8)]), [7, 8]);
      expect(server.connections, before + 1);
      expect([driver.poolUsage()!.inUse, driver.inFlight], [0, 0]);
    });

    // The model of test_models/shared_reads: KillLost, NextUserSafe.
    for (final isSent in [true, false]) {
      test(
        'and whose KILL ${isSent ? 'was sent before its own connection '
                  'ended: it may still come, and nobody else gets that '
                  'connection' : 'was never sent keeps its connection'}',
        () async {
          final (got, all, free) = await run(heeds: false);
          final other = server.other;
          var asked = 0;
          server.other = (command, text) {
            if (text.startsWith('KILL QUERY')) {
              asked++;
              return MySqlReply.hangUp;
            }
            if (!isSent && text.contains('@@server_uu')) {
              asked++;
              return MySqlReply.texts({'s': 'another'});
            }
            return other(command, text);
          };
          while (asked == 0) {
            await Future<void>.delayed(const Duration(milliseconds: 2));
          }
          // The client has seen how it went.
          await Future<void>.delayed(const Duration(milliseconds: 100));
          final before = server.connections;
          free.complete();
          await all;
          expect(got, {1: 1, 2: 2, 3: 3, 4: 4});
          expect(await Future.wait([read(7), read(8)]), [7, 8]);
          expect(server.kills, isSent ? 1 : 0);
          expect(server.connections, before + (isSent ? 1 : 0));
          expect([driver.poolUsage()!.inUse, driver.inFlight], [0, 0]);
        },
      );
    }

    for (final heir in [false, true]) {
      test('and whose KILL is not answered is told in time that its time is '
          'up${heir ? ', and the one behind it as well' : ''}', () async {
        final (got, all, free) = await run(
          pool: heir ? 3 : 2,
          second: heir,
          timeout: const Duration(seconds: 1),
        );
        final watch = Stopwatch()..start();
        final other = server.other;
        server.other = (command, text) =>
            text.startsWith('KILL QUERY') && server.kills > (heir ? 1 : 0)
            ? const []
            : other(command, text);
        await all;
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
        expect([got[1], got[4]], [1, 4]);
        expect(got[2], isA<StatementTimeoutException>());
        expect(got[3], heir ? isA<StatementTimeoutException>() : 3);
        expect(server.asked.where((value) => value == 2), hasLength(1));

        // The place in the pool comes back, once the KILL is given up.
        free.complete();
        expect(await Future.wait([for (var i = 5; i < 9; i++) read(i)]), [
          for (var i = 5; i < 9; i++) i,
        ]);
        while (driver.inFlight > 0) {
          expect(watch.elapsed, lessThan(const Duration(seconds: 9)));
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(driver.poolUsage()!.inUse, 0);
        expect(await Future.wait([for (var i = 5; i < 9; i++) read(i)]), [
          for (var i = 5; i < 9; i++) i,
        ]);
      });
    }

    test('and waits for its second run is told in time, though the one in '
        'front of it takes longer', () async {
      final (got, all, free) = await run(
        pool: 3,
        second: true,
        timeout: const Duration(seconds: 1),
      );
      final watch = Stopwatch()..start();
      while (got[3] == null) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      expect(got[3], isA<StatementTimeoutException>());
      // This one has the connection, and the server does not heed its KILL.
      expect(got[2], isNull);
      free.complete();
      await all;
      expect(server.asked.where((value) => value == 3), hasLength(1));
      expect(await Future.wait([for (var i = 5; i < 9; i++) read(i)]), [
        for (var i = 5; i < 9; i++) i,
      ]);
      expect([driver.poolUsage()!.inUse, driver.inFlight], [0, 0]);
    });

    for (final isOver in [false, true]) {
      test(
        'one that waits for its second run waits as long as the work it is '
        'of may take${isOver ? ', unless that has ended in time' : ''}',
        () async {
          final work = CancellationToken();
          // ignore: invalid_use_of_internal_member
          work.expireIn(const Duration(seconds: 1), 'the request');
          final watch = Stopwatch()..start();
          final (got, all, free) = await run(
            pool: 3,
            second: true,
            work3: work,
          );
          // 2 has the connection, and the server does not heed its KILL.
          await until(
            () => server.asked.where((value) => value == 2).length == 2,
          );
          if (isOver) {
            expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
            // ignore: invalid_use_of_internal_member
            work.disarm();
            await Future<void>.delayed(const Duration(milliseconds: 1200));
            expect(got[3], isNull);
          } else {
            await until(() => got[3] != null);
            expect(got[3], isA<MySQLTimeoutException>());
          }
          expect(got[2], isNull);
          free.complete();
          await all;
          expect([got[2], if (isOver) got[3]], [2, if (isOver) 3]);
          expect(
            server.asked.where((value) => value == 3),
            hasLength(isOver ? 2 : 1),
          );
          expect([driver.poolUsage()!.inUse, driver.inFlight], [0, 0]);
        },
      );
    }

    /// How often 1 to 4 went out.
    List<int> times() => [
      for (var i = 1; i <= 4; i++)
        server.asked.where((value) => value == i).length,
    ];

    for (final version in ['8.4.13', mariaDb]) {
      test('and whose KILL is not heeded before the time of all is up: none '
          'runs once more, for nobody: $version', () async {
        final (got, all, free) = await run(
          heeds: false,
          timeout: const Duration(seconds: 1),
          version: version,
        );
        await until(() => got.length == 4);
        final late = isA<StatementTimeoutException>();
        expect(got, {for (var i = 1; i <= 4; i++) i: late});
        expect(server.kills, 1);
        free.complete();
        await all;
        await until(() => driver.inFlight == 0);
        expect(times(), [1, 1, 1, 1]);
        expect(driver.poolUsage()!.inUse, 0);
        expect(await Future.wait([for (var i = 5; i < 9; i++) read(i)]), [
          for (var i = 5; i < 9; i++) i,
        ]);
      });
    }

    test('and whose time was up on the server when the KILL came is told '
        'so', () async {
      server.killError = (3024, 'maximum statement execution time exceeded');
      final (got, all, _) = await run();
      await all;
      expect(
        got[2],
        isA<MySQLServerException>().having((e) => e.errorCode, 'code', 3024),
      );
      expect([got[1], got[3], got[4]], [1, 3, 4]);
      expect(times(), [1, 1, 1, 1]);
      expect([driver.poolUsage()!.inUse, driver.inFlight], [0, 0]);
    });

    test('and is stopped once more by somebody else is told so', () async {
      final (got, all, free) = await run();
      while (server.asked.where((value) => value == 2).length < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      server.fails.add(2);
      free.complete();
      await all;
      expect(
        got[2],
        isA<MySQLServerException>().having((e) => e.errorCode, 'code', 1317),
      );
      expect(server.asked.where((value) => value == 2), hasLength(2));
      expect(await read(7), 7);
    });

    test('is left alone when the reads elsewhere end no sooner: then the '
        'server is slow, and a KILL gives it more to do', () async {
      server.other = (_, text) {
        if (text.contains('CONNECTION_ID() AS id')) {
          return MySqlReply.texts({'id': '1', 'user': 'u'});
        }
        return text.contains('@@server_uu') ? MySqlReply.text('one') : null;
      };
      const pool = 4;
      await open(make(pool: pool));
      var turn = 0;
      server.before = (_) =>
          Future<void>.delayed(Duration(milliseconds: 110 + 7 * (turn++ % 5)));
      // Some that go alone, so that a connection is always just given back.
      final lone = [
        for (var i = 0; i < 8; i++)
          () async {
            for (var n = 0; n < 4; n++) {
              await driver.select('$sql FOR UPDATE', [100]);
            }
          }(),
      ];
      final reads = [for (var i = 1; i <= 4; i++) read(i)];
      expect(await Future.wait(reads), [1, 2, 3, 4]);
      await Future.wait(lone);
      expect(server.kills, 0);
      expect(server.asked.nonNulls, hasLength(4 + 32));
    });

    for (final (what, version, again) in [
      ('keeps its answer', '8.4.13', 0),
      (
        'runs once more too, as its answer may be that of one that was stopped',
        mariaDb,
        1,
      ),
    ]) {
      test('and whose KILL comes too late $what: $version', () async {
        final (got, all, free) = await run(heeds: false, version: version);
        while (server.kills == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
        free.complete();
        await all;
        expect(got, {1: 1, 2: 2, 3: 3, 4: 4});
        expect(times(), [1, for (var i = 2; i <= 4; i++) 1 + again]);
        expect(driver.poolUsage()!.readsSentAgain, 3 * again);
        expect(await read(5), 5);
      });
    }
  });

  test('a pool that is closed opens no connection for one that still '
      'waits', () async {
    await open(make(timeout: const Duration(milliseconds: 200)));
    final end = Completer<void>();
    final open_ = driver
        .transaction((_) => end.future)
        .then<void>((_) {}, onError: (_) {});
    final waits = read(1).then<Object?>((n) => n, onError: (Object e) => e);
    await driver.close(); // It waits no longer than for a query.
    expect(await waits, isA<DatabaseUnreachableException>());
    end.complete();
    await open_;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(server.open, 0);
  });

  test('nobody counts as waiting while a batch is under way', () async {
    await open(make());
    final held = hold();
    final all = [for (var i = 0; i < 4; i++) read(i)];
    final slow = Completer<void>();
    server.before = (value) => value == 0 ? held.future : slow.future;
    expect(driver.poolUsage()!.waiting, 3);
    held.complete();
    await all.first;
    await until(() => server.asked.contains(null));
    expect(server.asked, [0, 1, 2, 3, null]);
    expect([driver.poolUsage()!.waiting, driver.poolUsage()!.inUse], [0, 1]);
    slow.complete();
    await Future.wait(all);
    await Future<void>.delayed(Duration.zero);
    expect([driver.poolUsage()!.waiting, driver.inFlight], [0, 0]);
  });

  test(
    'close() waits for the connection of those that were too late',
    () async {
      // It waits no longer than for a query.
      await open(make(timeout: const Duration(milliseconds: 700)));
      final held = hold();
      final all = [for (var i = 0; i < 4; i++) read(i)];
      final slow = Completer<void>();
      server.before = (value) => value == 0 ? held.future : slow.future;
      held.complete();
      expect(await all.first, 0);
      for (final late in all.skip(1)) {
        await expectLater(late, throwsA(isA<StatementTimeoutException>()));
      }
      expect(server.reads, 2);
      final closed = driver.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      slow.complete();
      await closed;
      await until(() => server.open == 0);
      expect(server.open, 0);
    },
  );

  test('work that was given up while it waited is not sent', () async {
    await open(make());
    final held = hold();
    final token = CancellationToken();
    final answers = [
      read(0),
      read(1),
      token
          .run(() => read(2))
          .then<Object?>((n) => n, onError: (Object error) => error),
      read(3),
    ];
    token.cancel('gone');
    held.complete();
    final got = await Future.wait(answers);
    expect(got[2], isA<OperationCancelledException>());
    expect(server.asked, [0, 1, 3, null]);
  });

  for (final place in [1, 2, 3]) {
    test('one whose time is up when its turn comes hears of it alone, and the '
        'others get theirs: number $place', () async {
      await open(make());
      final held = hold();
      final work = CancellationToken();
      final answers = [read(0)];
      late final Future<Object?> tooLate;
      for (var i = 1; i < 4; i++) {
        i == place ? tooLate = work.run(() => read(i)) : answers.add(read(i));
      }
      // Nobody cancels it: the driver's own look at it is the first to see.
      // ignore: invalid_use_of_internal_member
      work.expireIn(Duration.zero, 'its time');
      held.complete();
      await expectLater(tooLate, throwsA(isA<OperationCancelledException>()));
      final others = [1, 2, 3]..remove(place);
      expect(await Future.wait(answers).timeout(const Duration(seconds: 9)), [
        0,
        ...others,
      ]);
      expect(server.asked, [0, ...others, null]);
      expect(await read(7), 7);
      expect([driver.poolUsage()!.waiting, driver.inFlight], [0, 0]);
    });
  }

  for (final place in [1, 2, 3]) {
    test('a read of a body on another connection that was given up while it '
        'waited is not sent, and the others are: number $place', () async {
      await open(make());
      final held = hold();
      final answers = [read(0)];
      late Future<Object?> given;
      for (var i = 1; i < 4; i++) {
        i == place
            ? given = await givenUp(() => read(i))
            : answers.add(read(i));
      }
      held.complete();
      await expectLater(given, throwsA(isA<TransactionTimeoutException>()));
      final others = [1, 2, 3]..remove(place);
      expect(await Future.wait(answers), [0, ...others]);
      expect(server.asked, [0, ...others, null]);
      expect(await read(7), 7);
    });
  }

  test('one that such a body must still do is sent with the others', () async {
    await open(make());
    final held = hold();
    final answers = [read(0), read(1)];
    final given = await givenUp(
      () => CancellationToken.uncancellable(() => read(2)),
    );
    answers.add(read(3));
    held.complete();
    expect(await given, 2);
    expect(await Future.wait(answers), [0, 1, 3]);
    expect(server.asked, [0, 1, 2, 3, null]);
  });

  test('a statement that is not prepared there is left behind', () async {
    await open(make(pool: 2));
    // On one of the two connections only.
    const other = 'SELECT ? AS m';
    await driver.select(other, [0]);
    server.asked.clear();
    final held = hold();
    final answers = [
      read(0),
      read(0),
      for (var i = 1; i < 5; i++) ...[
        read(i),
        driver.select(other, [i]).then((rows) => rows.single.values.single),
      ],
    ];
    held.complete();
    expect((await Future.wait(answers)).skip(2), [1, 1, 2, 2, 3, 3, 4, 4]);
  });

  test('one that was left behind has its whole time all the same', () async {
    const time = Duration(milliseconds: 750);
    await open(make(pool: 2, timeout: time));
    const other = 'SELECT ? AS m';
    await driver.select(other, [0]);
    server.asked.clear();
    // The other connection first, which does not know that statement.
    final held = Completer<void>(), batch = Completer<void>();
    final never = Completer<void>();
    server.before = (value) => switch (value) {
      0 => held.future,
      1 || 2 => batch.future,
      5 => never.future,
      _ => Future.value(),
    };
    final first = read(0);
    final end = Completer<void>();
    final alone = driver.transaction((_) => end.future);
    final pair = [read(1), read(2)];
    final left = driver.select(other, [5]);
    held.complete();
    await first;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    // Not sent before the pair is back, and never answered.
    final watch = Stopwatch()..start();
    final told = expectLater(left, throwsA(isA<StatementTimeoutException>()));
    batch.complete();
    expect(await Future.wait(pair), [1, 2]);
    await told;
    expect(watch.elapsed, greaterThanOrEqualTo(time));
    expect(server.asked, [0, 1, 2, null, 5]);
    end.complete();
    await alone;
  });

  group('what does not answer in order is refused at once:', () {
    Future<void> refused(String reason) async {
      driver = make();
      await expectLater(
        driver.connect(),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(contains('DB_MYSQL_SHARED_READS'), contains(reason)),
          ),
        ),
      );
      expect(driver.isConnected, isFalse);
    }

    test('ProxySQL closes the connection', () async {
      server.other = (command, _) {
        if (command == 0x7f) {
          server.drop();
        }
        return null;
      };
      await refused('in order');
    });

    test('MaxScale gives the error first', () async {
      var isFirst = false;
      server.other = (command, text) {
        if (text == 'SELECT 1' && server.texts.last == text && isFirst) {
          return MySqlReply.error(1047, 'Unknown command');
        }
        isFirst = text.contains('aurora');
        return command == 0x7f ? MySqlReply.text('1') : null;
      };
      await refused('in order');
    });

    test('no answer at all', () async {
      server.other = (command, _) => command == 0x7f ? [] : null;
      server.answer = (value, right) => value == null ? [] : right;
      await refused('in order');
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('Aurora', () async {
      server.other = (_, text) =>
          text.contains('aurora') ? MySqlReply.text('3.08.0') : null;
      await refused('Aurora');
    });
  });

  for (final (what, answer) in [
    (
      'Aurora',
      (int _, String text) =>
          text.contains('aurora') ? MySqlReply.text('3.08.0') : null,
    ),
    ('ProxySQL', null),
  ]) {
    test('after a failover to $what, sharing ends with a word', () async {
      await open(make());
      server.other =
          answer ??
          (command, _) {
            if (command == 0x7f) {
              server.drop();
            }
            return null;
          };
      server.drop();
      await expectLater(read(1), throwsA(anything));
      // Though it may also have ended the connection that was to find out.
      expect(await read(1), 1);
      server.asked.clear();
      final held = hold();
      final answers = [for (var i = 0; i < 4; i++) read(i)];
      held.complete();
      await Future.wait(answers);
      expect(server.asked, [0, 1, 2, 3]);
      expect(warnings, [contains('connection to itself from now on')]);
    });
  }

  /// Ends the connection at the next [times] checks, and then no more.
  void loseChecks(int times) {
    var left = times;
    server.other = (command, _) {
      if (command == 0x7f && left > 0) {
        left--;
        server.drop();
      }
      return null;
    };
  }

  test('a connection lost during its check says nothing about the server: '
      'another is asked, and reads go on sharing', () async {
    await open(make());
    loseChecks(1);
    server.drop();
    await expectLater(read(1), throwsA(anything));
    expect(await read(1), 1);
    expect(warnings, isEmpty);
    await runShort();
    server.asked.clear();
    final held = hold();
    final answers = [for (var i = 0; i < 4; i++) read(i)];
    held.complete();
    await Future.wait(answers);
    expect(warnings, isEmpty);
    expect(server.asked, [0, 1, 2, 3, null]);
  });

  test('nor is it a fault of the configuration when it is the first', () async {
    loseChecks(1);
    driver = make();
    await driver.connect();
    expect(await read(1), 1);
    expect(warnings, isEmpty);
  });

  group('by default, with the native engine,', () {
    MySqlDriver from({String? engine = 'native', String? reads}) {
      final container = Container()
        ..instance<Env>(Env.fromMap({'DARAVEL_ENGINE': ?engine}))
        ..instance<AppMetrics>(AppMetrics(MetricsRegistry()));
      Container.setRoot(container);
      addTearDown(() => Container.setRoot(null));
      return MySqlDriver.fromConfig(
        'mysql',
        ConnectionConfig(
          driver: 'mysql',
          database: 'd',
          host: '127.0.0.1',
          port: server.port,
          username: 'u',
          password: 'p',
          options: {
            'pool': 1,
            'shared_reads': reads,
            'connect_timeout': '4',
            'statement_timeout_mode': 'client',
          },
        ),
        onWarning: warnings.add,
      );
    }

    test('eight share; a number or 0 wins, and dart:io shares none', () {
      expect(
        [
          from(),
          from(reads: ''),
          from(reads: '0'),
          from(reads: '3'),
          from(engine: 'io'),
          from(engine: ''),
          from(engine: 'io', reads: '3'),
        ].map((made) => made.sharedReads),
        [8, 8, 0, 3, 0, 0, 3],
      );
      driver = make();
    });

    for (final (what, other) in [
      (
        'ProxySQL, which closes the connection',
        (int command, String _) {
          if (command == 0x7f) {
            server.drop();
          }
          return null;
        },
      ),
      (
        'Aurora',
        (int _, String text) =>
            text.contains('aurora') ? MySqlReply.text('3.08.0') : null,
      ),
      (
        'one that says nothing',
        (int command, String _) => command == 0x7f ? <int>[] : null,
      ),
    ]) {
      test('behind $what each goes alone, without a word', () async {
        server
          ..other = other
          ..answer = (value, right) =>
              value == null && what.startsWith('one') ? [] : right;
        await open(from());
        final held = hold();
        final answers = [for (var i = 0; i < 4; i++) read(i)];
        held.complete();
        expect(await Future.wait(answers), [0, 1, 2, 3]);
        expect(server.asked, [0, 1, 2, 3], reason: 'no PING behind any');
        expect(warnings, isEmpty);
      }, timeout: const Timeout(Duration(seconds: 20)));

      test('and after a failover to $what no query fails for it', () async {
        await open(from());
        server.drop();
        await expectLater(read(1), throwsA(anything));
        server
          ..other = other
          ..answer = (value, right) =>
              value == null && what.startsWith('one') ? [] : right;
        expect(await read(1), 1);
        expect(warnings, isEmpty);
      }, timeout: const Timeout(Duration(seconds: 20)));
    }

    test('zero, or a number, in the environment also holds for a connection '
        'that the application makes itself, from a URL', () {
      int reads(Map<String, String> values, [String more = '']) {
        final env = Env.fromMap({'DARAVEL_ENGINE': 'native', ...values});
        Container.setRoot(
          Container()
            ..instance<Env>(env)
            ..instance<AppMetrics>(AppMetrics(MetricsRegistry())),
        );
        addTearDown(() => Container.setRoot(null));
        return MySqlDriver.fromConfig(
          'legacy',
          ConnectionConfig.fromUrl('mysql://u:p@localhost/d$more'),
        ).sharedReads;
      }

      driver = make();
      expect(reads({}), 8);
      expect(reads({'DB_MYSQL_SHARED_READS': '0'}), 0);
      expect(reads({'DB_MYSQL_SHARED_READS': '3'}), 3);
      expect(reads({'DB_PGSQL_SHARED_READS': '0'}), 8);
      expect(reads({}, '?shared_reads=0'), 0);
      expect(reads({'DARAVEL_ENGINE': 'io'}), 0);
    });
  });

  test('the setting', () {
    driver = make();
    int read(Object? value) =>
        DatabaseConfig.mysqlSharedReadsOption(value, connection: 'mysql');
    expect([null, '', '0', '8', 8].map(read), [0, 0, 0, 8, 8]);
    for (final wrong in ['-1', 'x', '1.5', -2]) {
      expect(() => read(wrong), throwsA(isA<ConfigException>()));
    }
  });
}

/// How long this isolate was kept from its events, at most, until [stop], in
/// microseconds.
final class _HeldUp {
  _HeldUp() {
    _timer = Timer.periodic(const Duration(milliseconds: 2), (_) => _look());
  }

  late final Timer _timer;
  final Stopwatch _since = Stopwatch()..start();
  int _longest = 0;

  void _look() {
    _longest = max(_longest, _since.elapsedMicroseconds);
    _since.reset();
  }

  int stop() {
    _look();
    _timer.cancel();
    return _longest;
  }
}

/// An error that fails as somebody asks what it says.
final class _Unspeakable implements Exception {
  @override
  String toString() => throw StateError('missing context');
}
