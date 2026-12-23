import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../database/support/test_databases.dart' show ownPostgresDatabase;
import '../support/broken_level_locks.dart';
import 'debounce_lock_test.dart' show databaseEnvironment;

/// Locks that take their time, as a store does that is far away.
final class _Slow implements CacheStore {
  final MemoryStore _inner = MemoryStore();

  @override
  StateScope get scope => _inner.scope;
  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    final taken = await _inner.acquireLock(name, owner, ttl);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    return taken;
  }

  @override
  Future<bool> releaseLock(String name, String owner) =>
      _inner.releaseLock(name, owner);

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('broken_locks_'));
  tearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows may still hold a file.
    }
  });

  Future<Application> boot(
    Map<String, String> environment, {
    CacheStore? slow,
  }) async {
    ConnectionConfig sqlite(String name) => ConnectionConfig(
      driver: 'sqlite',
      database: p.join(dir.path, '$name.sqlite'),
      options: const {'busy_timeout': 300},
    );
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'QUEUE_CONNECTION': 'database',
          ...environment,
        })
        .withDatabaseConnection('main', (_) => sqlite('main'))
        .withDatabaseConnection('legacy', (_) => sqlite('legacy'))
        .withDatabaseConnection('locks', (_) => sqlite('locks'))
        .withCacheStore(
          'locks',
          (c) => DatabaseStore(c.make<DatabaseManager>(), connection: 'locks'),
        )
        .withCacheStore('slow', (_) => slow ?? MemoryStore())
        .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
        .withJobs(brokenLevelJobs)
        .create();
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().fresh();
      await const CreateCacheTable().up(await Schema.builder('locks'));
    });
    return app;
  }

  Map<String, String> sqlite(String store) => {
    'DB_CONNECTION': 'main',
    'QUEUE_UNIQUE_LOCK_STORE': store,
  };

  for (final store in ['process', 'file', 'locks']) {
    group(
      'sqlite, the $store store:',
      () => brokenLevelLockTests(() => boot(sqlite(store))),
    );
  }

  // One connection, which the broken transaction holds: no dispatch inside it
  // can take a lock there.
  test('sqlite, the database store of the broken transaction: the dispatch '
      'fails, and is not skipped', () async {
    final app = await boot(sqlite('database'));
    addTearDown(app.shutdown);
    await app.run(() async {
      Future<int> queued() => app.container
          .make<QueueManager>()
          .connection('database')
          .size('default');
      await expectLater(
        DB.transaction(() async {
          await breakTransaction();
          for (var i = 0; i < 2; i++) {
            await expectLater(
              DB.transaction(
                () => Queue.dispatch(const Only('7')),
                connection: 'legacy',
              ),
              throwsA(
                isA<QueryException>().having(
                  (e) => '${e.previous}',
                  'previous',
                  contains('database is locked'),
                ),
              ),
            );
          }
        }),
        throwsStateError,
      );
      expect(await queued(), 0);
      await Queue.dispatch(const Only('7'));
      expect(await queued(), 1, reason: 'no lock was left behind');
    });
  });

  test('a push that fails in the broken transaction gives the lock back '
      'at once', () async {
    final app = await boot(sqlite('process'));
    addTearDown(app.shutdown);
    await app.run(() async {
      final locks = app.container.make<QueueManager>().lockStore!;
      final name = QueueLockKeys.unique(const Only('7').displayName, '7');
      await expectLater(
        DB.transaction(() async {
          await breakTransaction();
          await expectLater(
            Queue.dispatch(const Only('7')).beforeCommit(),
            throwsA(anything),
          );
          expect(await locks.lock(name).currentOwner(), isNull);
        }),
        throwsStateError,
      );
    });
  });

  test('a body that waits for a dispatch of the savepoint that broke it '
      'ends', () async {
    final app = await boot(sqlite('slow'), slow: _Slow());
    addTearDown(app.shutdown);
    await app.run(() async {
      await expectLater(
        DB.transaction(() async {
          late Future<Object?> dispatched;
          await expectLater(
            DB.transaction(() async {
              dispatched = Future.value(Queue.dispatch(const Only('7')));
              await Future<void>.delayed(const Duration(milliseconds: 20));
              await DB.unprepared('ROLLBACK');
              throw const FormatException('the savepoint');
            }),
            throwsFormatException,
          );
          await dispatched;
        }),
        throwsStateError,
      );
      await Queue.dispatch(const Only('7'));
      expect(
        await app.container
            .make<QueueManager>()
            .connection('database')
            .size('default'),
        1,
      );
    });
  }, timeout: const Timeout(Duration(seconds: 10)));

  // At the end of the broken transaction the callback comes first, the old
  // lock's release after it.
  test('a lock taken anew before the release that waited stays', () async {
    final app = await boot(sqlite('database'));
    addTearDown(app.shutdown);
    await app.run(() async {
      final manager = app.container.make<QueueManager>();
      await expectLater(
        DB.transaction(() async {
          await DB.transaction(() async {
            DB.afterRollback(() async => Queue.dispatch(const Only('7')));
            await Queue.dispatch(const Only('7'));
            await DB.unprepared('ROLLBACK');
            throw const FormatException('the savepoint');
          });
        }),
        throwsFormatException,
      );
      expect(await manager.connection('database').size('default'), 1);
      final name = QueueLockKeys.unique(const Only('7').displayName, '7');
      expect(await manager.lockStore!.lock(name).currentOwner(), isNotNull);
      await Queue.dispatch(const Only('7'));
      expect(await manager.connection('database').size('default'), 1);
    });
  });

  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url != null && url.isNotEmpty) {
    group('pgsql,', () {
      late String own;
      setUpAll(() async {
        own = await ownPostgresDatabase(url, 'broken_level_locks');
      });
      for (final store in ['process', 'database', 'locks']) {
        group(
          'the $store store:',
          () => brokenLevelLockTests(
            () => boot({
              ...databaseEnvironment('pgsql', own),
              'QUEUE_UNIQUE_LOCK_STORE': store,
            }),
          ),
        );
      }
    }, tags: 'integration');
  }
}
