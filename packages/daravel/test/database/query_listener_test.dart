import 'dart:io';

import 'package:daravel/daravel.dart';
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
}

/// A pooled driver of another package, from before [PoolWaitTeller].
final class _OtherDriver implements DatabaseDriver {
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
