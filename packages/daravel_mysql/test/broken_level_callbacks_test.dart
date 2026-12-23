@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`
/// (MySQL or MariaDB); skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

final class Only extends Job {
  const Only(this.id);
  final String id;
  @override
  String get jobName => 'only';
  @override
  String? get uniqueId => id;
  @override
  Map<String, Object?> toJson() => {'id': id};
  @override
  Future<void> handle(JobContext ctx) async {}
}

final class _Log extends ServiceProvider {
  _Log(this.log);
  final MemoryHandler log;
  @override
  void register(Container container) =>
      container.instance<Logger>(Logger(handlers: [log]));
}

/// A deadlock in a savepoint ends the whole transaction, on the only
/// connection of the pool: a callback that waits for that connection must not
/// make the body wait for it, up to the ten seconds a query waits for one.
void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;
  group('callbacks of a level broken by a deadlock', skip: skip, () {
    late Directory dir;
    late Application app;
    late Application other;
    late MemoryHandler log;

    Application configured() => Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'QUEUE_CONNECTION': 'database',
          'DB_CONNECTION': 'mysql',
          'DB_URL': _url!,
          'DB_POOL_SIZE': '1',
        })
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withDatabaseConnection(
          'legacy',
          (_) => const ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        )
        .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
        .withProviders([_Log(log)])
        .withJobs([JobDefinition('only', (j) => Only(j['id']! as String))])
        .create();

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('daravel_broken_level_');
      log = MemoryHandler();
      other = configured();
      await other.boot();
      app = configured();
      await app.boot();
      await app.run(() async {
        await App.make<Migrator>().fresh();
        await DB.statement('DROP TABLE IF EXISTS broken_level');
        await DB.statement(
          'CREATE TABLE broken_level (id INT PRIMARY KEY, n INT NOT NULL) '
          'ENGINE=InnoDB',
        );
        await DB.table('broken_level').insert([
          for (var id = 1; id <= 60; id++) {'id': id, 'n': 0},
        ]);
        // MySQL counts the rows some time after the insert. Until then it takes
        // the table for empty and reads all of it for `id >= 10`: that waits
        // for row 1, which the test holds, instead of making a deadlock.
        await DB.statement('ANALYZE TABLE broken_level');
      });
    });
    tearDown(() async {
      await app.run(() => DB.statement('DROP TABLE IF EXISTS broken_level'));
      await app.shutdown();
      await other.shutdown();
      Container.setRoot(null);
      dir.deleteSync(recursive: true);
    });

    Future<int> set(DatabaseManager db, int id) =>
        db.table('broken_level').where('id', id).update({'n': 1});

    /// Fails with 1213 in the current transaction, which holds row 1: the
    /// other one has written more rows.
    Future<void> deadlock() async {
      final db = other.container.make<DatabaseManager>();
      final holding = Completer<void>();
      final theirs = Zone.root.run(
        () => db.transaction(() async {
          await db.table('broken_level').where('id', '>=', 10).update({'n': 7});
          await db.table('broken_level').where('id', 2).lockForUpdate().get();
          holding.complete();
          await db.table('broken_level').where('id', 1).lockForUpdate().get();
        }),
      );
      await holding.future;
      // Until they wait for row 1. Should they come second, it is a deadlock
      // all the same.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      try {
        await set(DB.manager, 2);
      } finally {
        await theirs;
      }
    }

    final deadlocked = throwsA(
      predicate<Object>((error) {
        final cause = error is QueryException ? error.previous : error;
        return cause is MySQLServerException && cause.errorCode == 1213;
      }, 'a deadlock'),
    );
    Future<int> queued() => app.container
        .make<QueueManager>()
        .connection('database')
        .size('default');
    Iterable<String> errors() => [
      for (final record in log.records)
        if (record.level == LogLevel.error) '${record.message} ${record.error}',
    ];
    const limit = Timeout(Duration(seconds: 8));

    test('a rollback callback can open a transaction, and the unique lock is '
        'given back', () async {
      await app.run(() async {
        final seen = <String>[];
        await expectLater(
          DB.transaction(() async {
            await set(DB.manager, 1);
            await DB.transaction(() async {
              DB.afterRollback(
                () => DB.transaction(() async {
                  final row = await DB.table('broken_level').find(1);
                  seen.add('n = ${row!['n']}');
                }),
              );
              await Queue.dispatch(const Only('a'));
              await deadlock();
            });
          }),
          deadlocked,
        );
        expect(seen, ['n = 0']);
        expect(errors(), isEmpty);
        await Queue.dispatch(const Only('a'));
        expect(await queued(), 1);
      });
    }, timeout: limit);

    test('with attempts, they run before the next one', () async {
      await app.run(() async {
        final seen = <String>[];
        var tries = 0;
        await DB.transaction(() async {
          seen.add('try ${++tries}');
          await set(DB.manager, 1);
          await DB.transaction(() async {
            DB.afterRollback(
              () => DB.transaction(() async => seen.add('callback')),
            );
            await Queue.dispatch(const Only('a'));
            if (tries == 1) {
              await deadlock();
            }
          });
        }, attempts: 2);
        expect(seen, ['try 1', 'callback', 'try 2']);
        expect(errors(), isEmpty);
        expect(await queued(), 1);
      });
    }, timeout: limit);

    test('what a transaction on another connection leaves for after its '
        'commit runs when the broken one has ended', () async {
      await app.run(() async {
        await expectLater(
          DB.transaction(() async {
            await set(DB.manager, 1);
            await expectLater(DB.transaction(deadlock), deadlocked);
            await DB.transaction(() async {
              await DB.afterCommit(
                () => DB.transaction(() => set(DB.manager, 5)),
              );
            }, connection: 'legacy');
          }),
          throwsA(anything),
        );
        expect((await DB.table('broken_level').find(5))!['n'], 1);
        expect((await DB.table('broken_level').find(1))!['n'], 0);
        expect(errors(), isEmpty);
      });
    }, timeout: limit);
  });
}
