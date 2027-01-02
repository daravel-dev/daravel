import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/query_executor.dart' show PoolWaitMetrics;
import 'package:daravel/src/foundation/wait_marks.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// A value whose own code runs a query while it is written.
final class _Asks {
  _Asks(this._ask);

  final Future<Object?> Function() _ask;

  int toJson() {
    _ask().ignore();
    return 1;
  }
}

/// The way of a query from `DB` to the driver: at once on an open connection.
void queryPathTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    await db.select('SELECT 1 AS x');
  });

  test('bindings that do not fit are the error of the future', () async {
    final wrong = db.select('SELECT ? AS x', const []);
    await expectLater(wrong, throwsA(anything));
    final many = db.select('SELECT 1 AS x', const [1]);
    await expectLater(many, throwsArgumentError);
    await expectLater(db.statement('SELECT 1', const [1]), throwsArgumentError);
  });

  test('a query of an open connection is under way when the call returns, '
      'in order', () async {
    expect(db.readyExecutor(), isNotNull);
    final done = <int>[];
    await Future.wait([
      for (var i = 0; i < 20; i++)
        db.select('SELECT $i AS x').then((rows) {
          expect(rows.single['x'], i);
          done.add(i);
        }),
    ]);
    expect(done..sort(), [for (var i = 0; i < 20; i++) i]);
  });

  test('a closed connection is opened again', () async {
    await db.closeAll();
    expect(db.readyExecutor(), isNull);
    expect(await db.select('SELECT 2 AS x'), [
      {'x': 2},
    ]);
  });

  test('captures and waits are seen once a zone has them', () async {
    final (rows, queries) = await db.captureQueries(
      () => db.select('SELECT 3 AS x'),
    );
    expect(rows, [
      {'x': 3},
    ]);
    expect(queries.single.sql, 'SELECT 3 AS x');
    expect(
      (await db.captureQueries(() async {
        await db.transaction(() => db.select('SELECT 4 AS x'));
      })).$2.map((q) => q.sql),
      contains('SELECT 4 AS x'),
    );
  });

  test('work that was given up starts no query', () async {
    final token = CancellationToken()..cancel('enough');
    await expectLater(
      token.run(() => db.select('SELECT 1 AS x')),
      throwsA(isA<OperationCancelledException>()),
    );
  });

  // What goes along with a query, whatever way it takes. The connection of the
  // query must be good for the next one after each of these.
  group('along with a query', () {
    bool isServer() => db.dialectOf() != SqlDialect.sqlite;
    String sleep(double seconds) => db.dialectOf() == SqlDialect.postgres
        ? 'SELECT pg_sleep($seconds)'
        : 'SELECT SLEEP($seconds)';
    const broken = 'SELECT x FROM no_such_table_of_the_path';

    Future<PoolUsage?> usage() async => switch (await db.connection()) {
      final PoolReportingDriver driver => driver.poolUsage(),
      _ => null,
    };

    Future<void> goesOn() async {
      // More than the pool has: none of its connections is lost or stuck.
      final rows = await Future.wait([
        for (var i = 0; i < 6; i++) db.select('SELECT $i AS x'),
      ]).timeout(const Duration(seconds: 5));
      expect([for (final row in rows) row.single['x']], [0, 1, 2, 3, 4, 5]);
      if (await usage() case final now?) {
        expect((now.inUse, now.waiting), (0, 0));
      }
    }

    // The connections count for the metrics when an application has them.
    setUp(() async {
      final container = Container()
        ..instance<AppMetrics>(AppMetrics(MetricsRegistry()))
        ..instance<PoolWaitMetrics>(PoolWaitMetrics((_) => (_) {}));
      await container.runBound(() async {
        db = open();
        addTearDown(db.closeAll);
        await db.select('SELECT 1 AS x');
      });
      if (isServer()) {
        expect(await usage(), isNotNull);
      }
    });

    // The same database with one connection, for which a call waits 1 s.
    DatabaseManager withOne() {
      final settings = db.config.connections[db.config.defaultConnection]!;
      final one = db.forConnection(
        db.config.defaultConnection,
        ConnectionConfig(
          driver: settings.driver,
          database: settings.database,
          host: settings.host,
          port: settings.port,
          username: settings.username,
          password: settings.password,
          options: {...settings.options, 'pool': 1, 'connect_timeout': 1},
        ),
      );
      addTearDown(one.closeAll);
      return one;
    }

    // Holds the one connection of [one] until the function given is called.
    Future<Future<void> Function()> hold(DatabaseManager one) async {
      final held = Completer<void>();
      final end = Completer<void>();
      final holding = one.transaction(() {
        held.complete();
        return end.future;
      });
      await held.future;
      return () {
        end.complete();
        return holding;
      };
    }

    Future<(Object, StackTrace)> askedByTheReport(String sql) async {
      try {
        await db.select(sql);
      } catch (error, stack) {
        return (error, stack);
      }
      fail('no error');
    }

    test('of queries that fail together, each error reaches whoever awaits '
        'them one after the other', () async {
      Future<void> allFail(List<Future<Object?>> calls, Matcher how) async {
        for (final call in calls) {
          await expectLater(call, throwsA(how));
        }
      }

      final token = CancellationToken()..cancel('enough');
      await token.run(
        () => allFail([
          for (var i = 0; i < 3; i++) db.select('SELECT 1'),
        ], isA<OperationCancelledException>()),
      );
      if (!isServer()) {
        return;
      }
      final one = withOne();
      Future<Object?> query() => one.select('SELECT 1 AS x');
      Future<Object?> transaction() => one.transaction(query);
      for (final calls in [
        [query, query, query],
        [query, transaction],
      ]) {
        final letGo = await hold(one);
        final waiting = allFail([
          for (final call in calls) call(),
        ], isA<PoolExhaustedException>());
        // Busy past the time of all: one timer then ends them in a row.
        final busy = Stopwatch()..start();
        while (busy.elapsedMilliseconds < 1100) {}
        await waiting;
        await letGo();
      }
    });

    test(
      'the values are those of the call, whatever becomes of the list',
      () async {
        for (var i = 0; i < 3; i++) {
          final values = <Object?>[1, 'one'];
          final query = db.select('SELECT ? AS a, ? AS b', values);
          values
            ..[0] = 2
            ..[1] = 'two';
          final row = (await query).single;
          expect(('${row['a']}', row['b']), ('1', 'one'), reason: 'run $i');
          final cleared = <Object?>['one'];
          final other = db.select('SELECT ? AS b', cleared);
          cleared.clear();
          expect(await other, [
            {'b': 'one'},
          ], reason: 'run $i');
        }
      },
    );

    test('work that was given up does not wait for a connection', () async {
      if (!isServer()) {
        return;
      }
      final one = withOne();
      final letGo = await hold(one);
      final token = CancellationToken()..cancel('enough');
      final watch = Stopwatch()..start();
      await expectLater(
        token.run(() => one.select('SELECT 1 AS x')),
        throwsA(isA<OperationCancelledException>()),
      );
      expect(watch.elapsedMilliseconds, lessThan(500));
      await letGo();
    });

    test('a statement that leaves a transaction open fails, and its '
        'connection is not given to the next', () async {
      if (!isServer()) {
        return;
      }
      for (var i = 0; i < 3; i++) {
        await expectLater(
          db.statement('START TRANSACTION'),
          throwsA(
            isA<Exception>().having(
              (e) => '$e',
              'text',
              contains('transaction open'),
            ),
          ),
        );
      }
      await goesOn();
    });

    test('an error names the query and the code that ran it', () async {
      for (var i = 0; i < 3; i++) {
        final (error, stack) = await askedByTheReport(broken);
        expect(
          error,
          isA<QueryException>()
              .having((e) => e.sql, 'sql', broken)
              .having((e) => e.connectionName, 'connectionName', isNotEmpty),
        );
        expect('$stack', contains('askedByTheReport'), reason: 'time $i');
      }
      await goesOn();
    });

    test('an error reaches only who runs the query, once', () async {
      final loose = <Object>[];
      final caught = <Object>[];
      await runZonedGuarded(() async {
        for (var i = 0; i < 2; i++) {
          await db
              .select(broken)
              .then<void>((_) {}, onError: (Object e) => caught.add(e));
        }
        unawaited(db.select(broken));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }, (error, _) => loose.add(error));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(caught, hasLength(2));
      expect(loose, [isA<QueryException>()], reason: 'the one left alone');
      await goesOn();
    });

    test('the code behind it runs in the zone it was called in', () async {
      final key = Object();
      final seen = <Object?>[];
      await Future.wait([
        for (var i = 0; i < 6; i++)
          runZoned(() async {
            await db.select('SELECT 1 AS x');
            seen.add(Zone.current[key]);
            await db
                .select(broken)
                .then<void>(
                  (_) {},
                  onError: (_) => seen.add(Zone.current[key]),
                );
          }, zoneValues: {key: i}),
      ]);
      expect(seen..sort((a, b) => (a! as int) - (b! as int)), [
        for (var i = 0; i < 6; i++) ...[i, i],
      ]);
    });

    test('a listener sees each that succeeds, with its time, from the query '
        'after it was added to the one before it was removed', () async {
      final seen = <QueryExecuted>[];
      await db.select('SELECT 1 AS x');
      final stop = db.listen(seen.add);
      await db.select('SELECT 2 AS x');
      await db.statement(isServer() ? sleep(0.05) : 'SELECT 3 AS x');
      await db.select(broken).then<void>((_) {}, onError: (_) {});
      stop();
      await db.select('SELECT 4 AS x');
      expect(seen, hasLength(2));
      expect(seen.first.sql, 'SELECT 2 AS x');
      expect(seen.first.poolWaitMeasured, isServer());
      if (isServer()) {
        expect(seen.last.time.inMilliseconds, inInclusiveRange(45, 1000));
      }
      await goesOn();
    });

    test('who asks for the waits alone gets that of each query that succeeds '
        'outside a transaction, and no query is wrapped for it', () async {
      final waits = <Duration>[];
      final stop = db.listenPoolWaits(waits.add);
      expect(
        (db.readyExecutor()! as QueryExceptionExecutor).inner,
        isNot(isA<ListeningQueryExecutor>()),
      );
      await db.select('SELECT 1 AS x');
      await db.statement('SELECT 2 AS x');
      await db.select(broken).then<void>((_) {}, onError: (_) {});
      await db.transaction(() => db.select('SELECT 3 AS x'));
      expect(waits, hasLength(isServer() ? 2 : 0));
      expect(waits, everyElement(lessThan(const Duration(milliseconds: 50))));

      waits.clear();
      if (isServer()) {
        // Two connections: the third waits for one of them.
        await Future.wait([for (var i = 0; i < 3; i++) db.select(sleep(0.1))]);
        waits.sort();
        expect(waits, hasLength(3));
        expect(waits.last.inMilliseconds, inInclusiveRange(80, 1000));
      }

      // Beside a listener, still once each.
      waits.clear();
      final seen = <QueryExecuted>[];
      final stopListening = db.listen(seen.add);
      await db.select('SELECT 4 AS x');
      expect(seen, hasLength(1));
      expect(waits, hasLength(isServer() ? 1 : 0));
      stopListening();

      // Also on a connection that is opened later, and no more after the end.
      waits.clear();
      await db.closeAll();
      await db.select('SELECT 5 AS x');
      expect(waits, hasLength(isServer() ? 1 : 0));
      stop();
      await db.select('SELECT 6 AS x');
      expect(waits, hasLength(isServer() ? 1 : 0));
    });

    test('who asks for the waits is told once the connection is back, and '
        'cannot make a written row look like a failure', () async {
      await db.statement('DROP TABLE IF EXISTS path_waits');
      addTearDown(() => db.statement('DROP TABLE IF EXISTS path_waits'));
      await db.statement('CREATE TABLE path_waits (id INTEGER PRIMARY KEY)');
      final driver = await db.connection();
      final inUse = <int>[];
      db.listenPoolWaits((_) {
        if (driver case final PoolReportingDriver pooled) {
          inUse.add(pooled.poolUsage()!.inUse);
        }
        throw StateError('listener');
      });
      expect(await db.statement('INSERT INTO path_waits VALUES (1)'), 1);
      // The long way too: the third waits for one of two connections.
      await Future.wait([
        for (var i = 2; i < 5; i++)
          db.statement('INSERT INTO path_waits VALUES ($i)'),
      ]);
      expect(await db.select('SELECT id FROM path_waits'), hasLength(4));
      if (isServer()) {
        expect(inUse, hasLength(5));
        expect(inUse.first, 0);
        expect(inUse.last, 0);
      }
      await goesOn();
    });

    test(
      'a listener that throws fails its query, not the connection',
      () async {
        final stop = db.listen((_) => throw StateError('listener'));
        await expectLater(db.select('SELECT 1 AS x'), throwsStateError);
        stop();
        await goesOn();
      },
    );

    test('a query that takes too long is told of and cancelled, and its '
        'connection is good again', () async {
      if (!isServer()) {
        return; // SQLite answers before anybody can cancel.
      }
      final watch = Stopwatch()..start();
      final token = CancellationToken()
        ..expireIn(const Duration(milliseconds: 150), 'late');
      await expectLater(
        token.run(() => db.select(sleep(5))),
        throwsA(isA<OperationCancelledException>()),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
      await goesOn();
    });

    test('a request that waits on a query says so, until it has it', () async {
      final container = Container();
      await container.runScoped<void>('request', (_) async {
        final scope = Scope.current!;
        for (final sql in ['SELECT 1 AS x', broken]) {
          final query = db.select(sql).then<void>((_) {}, onError: (_) {});
          expect(WaitMark.telling(scope)?.kind, WaitKind.query);
          await query;
          expect(WaitMark.telling(scope), isNull, reason: sql);
        }
      });
    });

    test('a value that asks the driver itself gets its own answer', () async {
      if (!isServer()) {
        return;
      }
      // Both connections are open, so that neither query has to wait.
      await goesOn();
      final driver = await db.connection();
      late final Future<Object?> inner;
      final value = _Asks(() => inner = driver.select(broken));
      final type = db.dialectOf() == SqlDialect.postgres ? 'TEXT' : 'CHAR';
      await Container().runScoped<void>('request', (_) async {
        final scope = Scope.current!;
        final outer = db.select('SELECT CAST(? AS $type) AS x', [
          {'a': value},
        ]);
        // What is behind the query around it is not done for this one, whose
        // error is as the driver has it.
        await expectLater(inner, throwsA(isNot(isA<QueryException>())));
        expect((await outer).single['x'], '{"a":1}');
        expect(WaitMark.telling(scope), isNull);
      });
      await goesOn();
    });

    test('in a transaction it is part of that, whatever ran before', () async {
      await expectLater(
        db.transaction(() async {
          final outside = await db.select('SELECT 1 AS x');
          expect(outside.single['x'], 1);
          expect(db.inTransaction, isTrue);
          await db.select(broken);
        }),
        throwsA(isA<QueryException>()),
      );
      await goesOn();
    });
  });
}

void main() => forEachDatabase(queryPathTests);
