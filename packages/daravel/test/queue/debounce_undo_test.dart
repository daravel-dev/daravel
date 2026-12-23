import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../database/support/test_databases.dart' show ownPostgresDatabase;
import '../support/debounce_undo.dart';
import 'debounce_lock_test.dart' show databaseEnvironment;

/// A store that calls [forgetting] before it forgets the start of a burst.
final class _Hooked implements CacheStore {
  final MemoryStore _inner = MemoryStore();
  Future<void> Function()? forgetting;

  @override
  StateScope get scope => _inner.scope;
  @override
  Future<Object?> get(String key) => _inner.get(key);
  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      _inner.put(key, value, ttl: ttl);
  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) =>
      _inner.add(key, value, ttl: ttl);
  @override
  Future<int> increment(String key, [int by = 1]) => _inner.increment(key, by);
  @override
  Future<bool> forget(String key) async {
    if (key.endsWith(':first_dispatched_at')) {
      final call = forgetting;
      forgetting = null;
      await call?.call();
    }
    return _inner.forget(key);
  }

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('debounce_undo_'));
  tearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows may still hold a file.
    }
  });

  Future<Application> boot(
    Map<String, String> environment, [
    ApplicationBuilder Function(ApplicationBuilder builder)? configure,
  ]) async {
    final builder = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'QUEUE_CONNECTION': 'database',
          ...environment,
        })
        .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
        .withJobs([JobDefinition('settle', (_) => const Settle())]);
    final app = (configure?.call(builder) ?? builder).create();
    await app.boot();
    await app.run(() => App.make<Migrator>().fresh());
    return app;
  }

  Map<String, String> sqlite(String store) => {
    'DB_CONNECTION': 'sqlite',
    'DB_DATABASE': p.join(dir.path, 'main.sqlite'),
    'QUEUE_UNIQUE_LOCK_STORE': store,
  };

  for (final store in ['process', 'memory', 'file', 'database']) {
    group(
      'the $store store:',
      () => debounceUndoTests(() => boot(sqlite(store))),
    );
  }

  group('the database store on a connection of its own:', () {
    debounceUndoTests(() async {
      final app = await boot(
        sqlite('locks'),
        (builder) => builder
            .withDatabaseConnection(
              'locks',
              (_) => ConnectionConfig(
                driver: 'sqlite',
                database: p.join(dir.path, 'locks.sqlite'),
              ),
            )
            .withCacheStore(
              'locks',
              (c) =>
                  DatabaseStore(c.make<DatabaseManager>(), connection: 'locks'),
            ),
      );
      await app.run(
        () async => const CreateCacheTable().up(await Schema.builder('locks')),
      );
      return app;
    });
  });

  test('one that joins the burst while its start is taken back', () async {
    Clock.fake(DateTime.utc(2026, 12, 22, 8));
    addTearDown(Clock.restore);
    final store = _Hooked();
    final app = await boot(
      sqlite('hooked'),
      (builder) => builder.withCacheStore('hooked', (_) => store),
    );
    addTearDown(app.shutdown);
    await app.run(() async {
      store.forgetting = () async => Queue.dispatch(const Settle());
      await expectLater(
        DB.transaction(() async {
          await Queue.dispatch(const Settle()).beforeCommit();
          throw const FormatException('rolled back');
        }),
        throwsFormatException,
      );
      expect(store.forgetting, isNull);
      Clock.travel(const Duration(seconds: 61));
      await Queue.dispatch(const Settle());
      final newest = await DB.table('jobs').orderByDesc('id').first();
      expect(
        newest!['available_at'],
        Clock.now().millisecondsSinceEpoch ~/ 1000,
      );
    });
  });

  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url != null && url.isNotEmpty) {
    group('pgsql, the database store:', () {
      late String own;
      setUpAll(() async {
        own = await ownPostgresDatabase(url, 'debounce_undo');
      });
      debounceUndoTests(() => boot(databaseEnvironment('pgsql', own)));
    }, tags: 'integration');
  }
}
