import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;
import 'package:test/test.dart';

/// `DB.listen` (Laravel's `DB::listen`): every query of the builder, raw
/// SQL, schema and transactions reaches the listeners.
void main() {
  late Application app;

  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .create();
    await app.boot();
  });
  tearDown(() => app.shutdown());

  test('reports SQL, bindings, duration and connection', () async {
    await app.run(() async {
      final events = <QueryExecuted>[];
      await Schema.create('posts', (t) {
        t.id();
        t.string('title');
      });
      DB.listen(events.add);

      await DB.table('posts').insert({'title': 'Hello'});
      await DB.table('posts').where('title', 'Hello').get();
      await DB.select('SELECT count(*) AS n FROM posts');
      await DB.transaction(() async {
        await DB.table('posts').insert({'title': 'In tx'});
      });

      final sql = events.map((e) => e.sql).toList();
      expect(sql.where((s) => s.startsWith('INSERT')), hasLength(2));
      expect(sql.where((s) => s.startsWith('SELECT')), hasLength(2));
      final where = events.firstWhere((e) => e.sql.contains('WHERE'));
      expect(where.bindings, ['Hello']);
      expect(where.connectionName, 'sqlite');
      expect(where.time, isA<Duration>());
    });
  });

  test('what a listener throws is told as it is, for the query has '
      'run', () async {
    await app.run(() async {
      await DB.statement('CREATE TABLE keys (id INTEGER PRIMARY KEY)');
      final heard = <String>[];
      final unique = SqliteException(
        extendedResultCode: 2067,
        message: 'of the table of the listener',
      );
      for (final error in <Object>[
        const FormatException('metrics'),
        unique,
        StateError('metrics'),
      ]) {
        final removes = [
          DB.listen((_) => throw error),
          DB.listen((event) => heard.add(event.sql)),
        ];
        final StackTrace trace;
        try {
          await DB.statement('INSERT INTO keys DEFAULT VALUES');
          fail('no error');
        } on Object catch (thrown, stack) {
          expect(thrown, same(error));
          trace = stack;
        } finally {
          for (final remove in removes) {
            remove();
          }
        }
        expect('$trace', contains('query_listener_test.dart'));
      }
      expect(heard, hasLength(3), reason: 'those behind it hear of it too');
      expect(await DB.table('keys').count(), 3);
    });
  });

  test('one function registered twice is told twice, and each stops for '
      'itself', () async {
    await app.run(() async {
      final db = app.container.make<DatabaseManager>();
      var queries = 0;
      var transactions = 0;
      void query(QueryExecuted _) => queries++;
      void transaction(TransactionEvent _) => transactions++;
      final stops = [DB.listen(query), DB.listen(query)];
      final ends = [
        db.listenTransactions(transaction),
        db.listenTransactions(transaction),
      ];

      Future<(int, int)> heard() async {
        queries = transactions = 0;
        await DB.select('SELECT 1');
        final ofQuery = queries;
        await DB.transaction(() async {});
        return (ofQuery, transactions);
      }

      final (_, both) = await heard();
      expect(queries, greaterThan(0));
      stops.first();
      stops.first();
      ends.first();
      ends.first();
      expect(await heard(), (1, both ~/ 2), reason: 'the other one stays');
      stops.last();
      ends.last();
      expect(await heard(), (0, 0));
    });
  });

  test('no listeners, no wrapping', () async {
    await app.run(() async {
      // Errors are always translated; listening wraps only with listeners.
      Future<QueryExecutor> inner() async =>
          ((await App.make<DatabaseManager>().executor())
                  as QueryExceptionExecutor)
              .inner;
      expect(await inner(), isNot(isA<ListeningQueryExecutor>()));
      DB.listen((_) {});
      expect(await inner(), isA<ListeningQueryExecutor>());
      App.make<DatabaseManager>().forgetListeners();
    });
  });

  test('a driver that only fills the probe is heard by who asks for the '
      'waits', () async {
    final db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'other',
        connections: {
          'other': ConnectionConfig(driver: 'other', database: 'x'),
        },
      ),
      drivers: {'other': (_, _) => _OtherDriver()},
    );
    addTearDown(db.closeAll);
    final waits = <Duration>[];
    final stop = db.listenPoolWaits(waits.add);
    await db.select('SELECT 1');
    await db.statement('no wait');
    await db.transaction(() => db.select('SELECT 2'));
    expect(waits, [const Duration(milliseconds: 7)]);
    db.forgetListeners();
    await db.select('SELECT 3');
    expect(waits, hasLength(2), reason: 'it is no query listener');
    stop();
    await db.select('SELECT 4');
    expect(waits, hasLength(2));
  });

  group('who asks for the waits', () {
    late DatabaseManager db;
    late _TellingDriver telling;

    setUp(() {
      telling = _TellingDriver();
      db = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'telling',
          connections: {
            'telling': ConnectionConfig(driver: 'telling', database: 'x'),
            'other': ConnectionConfig(driver: 'other', database: 'x'),
          },
        ),
        drivers: {
          'telling': (_, _) => telling,
          'other': (_, _) => _OtherDriver(),
        },
      );
      addTearDown(db.closeAll);
    });

    test('is asked outside the probe and the held work of the query', () async {
      await db.select('SELECT 1');
      Object? probe = 'not asked';
      Object? held = 'not asked';
      db.listenPoolWaits((_) {
        probe = PoolWaitProbe.current;
        held = Zone.current[#daravel.txHeld];
        PoolWaitProbe.current?.waited = Duration.zero;
      });
      final seen = <QueryExecuted>[];
      db.listen(seen.add);
      // As work that a transaction holds its end for.
      await runZoned(
        () => db.select('SELECT 2'),
        zoneValues: {#daravel.txHeld: Object()},
      );
      expect(probe, isNull);
      expect(held, isNull);
      expect(seen.single.poolWait, const Duration(milliseconds: 3));
    });

    test('does not fail the query, and the next one is asked too', () async {
      final waits = <Duration>[];
      db.listenPoolWaits((_) => throw StateError('listener'));
      db.listenPoolWaits(waits.add);
      expect(await db.select('SELECT 1'), isEmpty);
      expect(await db.select('SELECT 1', const [], 'other'), isEmpty);
      expect(waits, hasLength(2));
    });

    test('is told each wait once, also when a listener closes the '
        'connections', () async {
      final waits = <Duration>[];
      db.listenPoolWaits(waits.add);
      db.listen((_) => unawaited(db.closeAll()));
      await db.select('SELECT 1');
      expect(waits, hasLength(1));
    });

    test('twice with the same function is told twice, and each stops for '
        'itself', () async {
      final waits = <Duration>[];
      final first = db.listenPoolWaits(waits.add);
      final add = waits.add;
      final a = db.listenPoolWaits(add);
      final b = db.listenPoolWaits(add);
      first();
      await db.select('SELECT 1');
      expect(waits, hasLength(2));
      a();
      a();
      await db.select('SELECT 1');
      expect(waits, hasLength(3));
      b();
      await db.select('SELECT 1');
      expect(waits, hasLength(3));
      expect(telling.queryWaited, isNull);
    });
  });

  test('two queries that fail one right after the other, the first without a '
      'trace, both reach who awaits them in turn', () async {
    final failing = _Failing();
    final guarded = QueryExceptionExecutor(failing, 'other', null);
    for (final (first, second) in [
      (StackTrace.empty, StackTrace.current),
      (StackTrace.current, StackTrace.empty),
      (StackTrace.empty, StackTrace.empty),
    ]) {
      failing.answers.clear();
      final queries = [guarded.select('a'), guarded.select('b')];
      // Both under way before either is told.
      scheduleMicrotask(
        () =>
            failing.answers[0].completeError(const FormatException('1'), first),
      );
      scheduleMicrotask(
        () => failing.answers[1].completeError(
          const FormatException('2'),
          second,
        ),
      );
      Future<StackTrace> whoAwaits(Future<Object?> query, String sql) async {
        try {
          await query;
        } on QueryException catch (error, stack) {
          expect(error.sql, sql);
          return stack;
        }
        fail('no error');
      }

      final traces = [
        await whoAwaits(queries[0], 'a'),
        await whoAwaits(queries[1], 'b'),
      ];
      if (identical(first, StackTrace.empty)) {
        expect('${traces[0]}', contains('whoAwaits'));
      }
      if (identical(second, StackTrace.empty)) {
        expect('${traces[1]}', contains('whoAwaits'));
      }
    }
  });
}

final class _Failing implements QueryExecutor {
  final List<Completer<List<Map<String, Object?>>>> answers = [];

  @override
  SqlDialect get dialect => SqlDialect.sqlite;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) {
    final answer = Completer<List<Map<String, Object?>>>.sync();
    answers.add(answer);
    return answer.future;
  }

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) async =>
      0;

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) async => null;
}

/// A pooled driver that tells its waits.
final class _TellingDriver extends _OtherDriver implements PoolWaitTeller {
  @override
  void Function(Duration waited)? queryWaited;

  @override
  String get name => 'telling';

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) async {
    const waited = Duration(milliseconds: 3);
    PoolWaitProbe.current?.waited = waited;
    queryWaited?.call(waited);
    return const [];
  }
}

/// A pooled driver of another package, from before [PoolWaitTeller].
base class _OtherDriver implements DatabaseDriver {
  @override
  String get name => 'other';

  @override
  bool get isConnected => true;

  @override
  SqlDialect get dialect => SqlDialect.sqlite;

  @override
  Future<void> connect() async {}

  @override
  Future<void> close() async {}

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) async {
    PoolWaitProbe.current?.waited = const Duration(milliseconds: 7);
    return const [];
  }

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) async =>
      0;

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) async => null;

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      body(_InTransaction());
}

final class _InTransaction implements QueryExecutor {
  @override
  SqlDialect get dialect => SqlDialect.sqlite;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) async => const [];

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) async =>
      0;

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) async => null;
}
