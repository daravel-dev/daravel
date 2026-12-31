import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/store_contract.dart';

/// `DARAVEL_TEST_PG=postgres://user:secret@127.0.0.1:5432/db` and
/// `DARAVEL_TEST_MYSQL=mysql://user:secret@127.0.0.1:3306/db` add the
/// PostgreSQL and MySQL runs of the contract, as the core's suites do.
final String? pgUrl = Platform.environment['DARAVEL_TEST_PG'];
final String? mysqlUrl = Platform.environment['DARAVEL_TEST_MYSQL'];

Map<String, String> mysqlEnv(String url) {
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');
  return {
    'DB_CONNECTION': 'mysql',
    'DB_HOST': uri.host,
    'DB_PORT': '${uri.hasPort ? uri.port : 3306}',
    'DB_DATABASE': uri.pathSegments.isEmpty ? '' : uri.pathSegments.first,
    'DB_USERNAME': user.first,
    'DB_PASSWORD': user.length > 1 ? user[1] : '',
  };
}

void main() {
  final runs = <String, Map<String, String> Function()>{
    'database, SQLite file': () => {
      'DB_CONNECTION': 'sqlite',
      'DB_DATABASE': p.join(
        Directory.systemTemp.createTempSync('horizon_db_store_').path,
        'db.sqlite',
      ),
    },
    if (pgUrl != null && pgUrl!.isNotEmpty)
      'database, PostgreSQL': () => {
        'DB_CONNECTION': 'pgsql',
        'DB_URL': pgUrl!,
      },
    if (mysqlUrl != null && mysqlUrl!.isNotEmpty)
      'database, MySQL': () => mysqlEnv(mysqlUrl!),
  };

  for (final MapEntry(key: name, value: env) in runs.entries) {
    late Application app;
    horizonStoreContract(
      name,
      () async {
        app = Application.configure(basePath: Directory.systemTemp.path)
            .withEnv({'APP_ENV': 'testing', ...env()})
            .withLogLevel(LogLevel.critical)
            .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
            .create();
        await app.boot();
        await app.run(() async {
          // A fresh set of tables each time, on a shared server too.
          final schema = await Schema.builder();
          await const CreateHorizonTables().down(schema);
          await const CreateHorizonTables().up(schema);
        });
        final store = DatabaseHorizonStore(
          app.container.make<DatabaseManager>(),
        )..snapshotLag = Duration.zero;
        return (
          store: store as HorizonStore,
          setNow: (DateTime at) => Clock.travelTo(at),
          settle: store.flush,
        );
      },
      tearDownStore: () async {
        Clock.restore();
        await app.run(
          () async => const CreateHorizonTables().down(await Schema.builder()),
        );
        await app.shutdown();
      },
    );

    // Two workers flush the same job at once (failed on one, retried at
    // once on the other): neither sees the other's row before it commits.
    // Only a server with several connections can show it, not SQLite.
    test('$name: two stores flushing the same job at once lose no other '
        'record, and the newest one wins', () async {
      Application open() =>
          Application.configure(basePath: Directory.systemTemp.path)
              .withEnv({'APP_ENV': 'testing', ...env()})
              .withLogLevel(LogLevel.critical)
              .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
              .create();
      final first = open();
      final second = open();
      await first.boot();
      await second.boot();
      addTearDown(() async {
        await first.run(
          () async => const CreateHorizonTables().down(await Schema.builder()),
        );
        await first.shutdown();
        await second.shutdown();
      });
      await first.run(() async {
        final schema = await Schema.builder();
        await const CreateHorizonTables().down(schema);
        await const CreateHorizonTables().up(schema);
      });
      DatabaseHorizonStore store(Application app) => DatabaseHorizonStore(
        app.container.make<DatabaseManager>(),
        flushEvery: const Duration(hours: 1),
        appMetrics: app.container.make<AppMetrics>(),
      );
      final a = store(first);
      final b = store(second);
      final now = DateTime.now().millisecondsSinceEpoch;
      RecordedJob job(String uuid, String status, int at) => RecordedJob(
        uuid: uuid,
        name: 'SendInvoice',
        queue: 'default',
        status: status,
        at: at,
      );
      for (var round = 0; round < 10; round++) {
        for (var i = 0; i < 99; i++) {
          await a.record(job('a$round-$i', 'completed', now));
          await b.record(job('b$round-$i', 'completed', now));
        }
        // The same job: failed on the first, completed later on the
        // second.
        await a.record(job('x$round', 'failed', now));
        await b.record(job('x$round', 'completed', now + 1));
        await Future.wait([a.flush(), b.flush()]);
      }
      final rows = await first.run(() => DB.table('horizon_jobs').count());
      expect(rows, 10 * (99 + 99 + 1), reason: 'no batch dropped');
      for (var round = 0; round < 10; round++) {
        expect((await a.job('x$round'))?.status, 'completed');
      }
      double dropped(Application app) => app.container
          .make<AppMetrics>()
          .registry
          .counter('horizon_store_dropped_total', '')
          .value({'store': 'database', 'reason': 'error'});
      expect(dropped(first) + dropped(second), 0);
    }, skip: name.contains('SQLite') ? 'one connection: no race' : null);

    // The schedulers of two machines may ask at once: rounds with and
    // without a cursor from before.
    test(
      '$name: two snapshots at once count each job once',
      () async {
        final settings = env();
        Application open() =>
            Application.configure(basePath: Directory.systemTemp.path)
                .withEnv({'APP_ENV': 'testing', ...settings})
                .withLogLevel(LogLevel.critical)
                .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
                .create();
        final apps = [open(), open()];
        for (final app in apps) {
          await app.boot();
        }
        addTearDown(() async {
          await apps.first.run(
            () async =>
                const CreateHorizonTables().down(await Schema.builder()),
          );
          for (final app in apps) {
            await app.shutdown();
          }
        });
        final stores = [
          for (final app in apps)
            DatabaseHorizonStore(
              app.container.make<DatabaseManager>(),
              flushEvery: const Duration(hours: 1),
            )..snapshotLag = const Duration(milliseconds: 1),
        ];
        // The next one counts what the one before it saw.
        Future<void> snapshotLater() async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await stores.first.snapshot();
        }

        final counted = <int>[];
        for (var round = 0; round < 6; round++) {
          await apps.first.run(() async {
            final schema = await Schema.builder();
            await const CreateHorizonTables().down(schema);
            await const CreateHorizonTables().up(schema);
          });
          if (round.isOdd) {
            await stores.first.snapshot();
          }
          for (var i = 0; i < 10; i++) {
            await stores.first.record(
              RecordedJob(
                uuid: '$round-$i',
                name: 'SendInvoice',
                queue: 'default',
                status: 'completed',
                at: DateTime.now().millisecondsSinceEpoch - 1000,
              ),
            );
          }
          await stores.first.flush();
          if (round < 4) {
            await snapshotLater();
          }
          await Future.wait([for (final store in stores) store.snapshot()]);
          await snapshotLater();
          await snapshotLater();
          final queues =
              (await stores.last.metrics())['queues']! as Map<String, Object?>;
          counted.add(
            [
              for (final point in queues['default']! as List<Object?>)
                (point! as Map)['count'] as int,
            ].fold(0, (a, b) => a + b),
          );
        }
        expect(counted, List.filled(6, 10));
      },
      timeout: const Timeout(Duration(minutes: 2)),
      skip: name.contains('SQLite')
          ? 'one isolate: the connection that waits for the lock blocks '
                'the one that has it'
          : null,
    );

    // The trim is two statements per table (ids with LIMIT, then a delete
    // by id): DELETE … LIMIT is not portable, so each dialect runs it.
    test('$name: each write trims at most trimBatch old rows; prune trims '
        'all', () async {
      final trimmed = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({'APP_ENV': 'testing', ...env()})
          .withLogLevel(LogLevel.critical)
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .create();
      await trimmed.boot();
      addTearDown(() async {
        Clock.restore();
        await trimmed.run(
          () async => const CreateHorizonTables().down(await Schema.builder()),
        );
        await trimmed.shutdown();
      });
      await trimmed.run(() async {
        final schema = await Schema.builder();
        await const CreateHorizonTables().down(schema);
        await const CreateHorizonTables().up(schema);
      });
      Future<int> rows() => trimmed.run(() => DB.table('horizon_jobs').count());
      final start = DateTime.utc(2026, 11, 12, 9);
      Clock.travelTo(start);
      final store = DatabaseHorizonStore(
        trimmed.container.make<DatabaseManager>(),
        trimBatch: 2,
        trimEvery: Duration.zero,
        flushEvery: const Duration(hours: 1),
      );
      RecordedJob at(String uuid, String status) => RecordedJob(
        uuid: uuid,
        name: 'SendInvoice',
        queue: 'default',
        status: status,
        at: Clock.now().millisecondsSinceEpoch,
      );
      for (var i = 0; i < 5; i++) {
        await store.record(at('old$i', 'completed'));
      }
      await store.record(at('oldfail', 'failed'));
      await store.flush();
      expect(await rows(), 6);
      Clock.travelTo(start.add(const Duration(minutes: 61)));
      await store.record(at('new', 'completed'));
      await store.flush();
      expect(await rows(), 5, reason: '2 trimmed by the write');
      // The 3 old jobs left; the 5 rows in horizon_job_counts stay for the
      // snapshots, two and a half times as long.
      expect(await store.prune(), 3);
      expect(await rows(), 2, reason: 'new, and the failed one kept');
      Clock.travelTo(start.add(const Duration(minutes: 151)));
      expect(await store.prune(), 6, reason: 'those 5, and the job new');
    });

    /// An application on a fresh set of tables, closed after the test.
    Future<Application> fresh() async {
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({'APP_ENV': 'testing', ...env()})
          .withLogLevel(LogLevel.critical)
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .create();
      await app.boot();
      addTearDown(() async {
        await app.run(
          () async => const CreateHorizonTables().down(await Schema.builder()),
        );
        await app.shutdown();
      });
      await app.run(() async {
        final schema = await Schema.builder();
        await const CreateHorizonTables().down(schema);
        await const CreateHorizonTables().up(schema);
      });
      return app;
    }

    double dropped(Application app) => app.container
        .make<AppMetrics>()
        .registry
        .counter('horizon_store_dropped_total', '')
        .value({'store': 'database', 'reason': 'error'});

    test('$name: a name, queue, tag or uuid longer than its column is cut '
        'to fit, and its batch is written', () async {
      final app = await fresh();
      final store = DatabaseHorizonStore(
        app.container.make<DatabaseManager>(),
        flushEvery: const Duration(hours: 1),
        appMetrics: app.container.make<AppMetrics>(),
      );
      final long = 'n' * 300;
      final tag = 'tag:${'t' * 300}';
      final uuid = 'u' * 300;
      await store.monitor(tag);
      final now = DateTime.now().millisecondsSinceEpoch;
      for (var i = 0; i < 4; i++) {
        await store.record(
          RecordedJob(
            uuid: 'ok$i',
            name: 'SendInvoice',
            queue: 'default',
            status: 'completed',
            at: now,
          ),
        );
      }
      await store.record(
        RecordedJob(
          uuid: uuid,
          name: long,
          queue: long,
          status: 'completed',
          at: now,
          tags: [tag],
        ),
      );
      await store.flush();
      expect(dropped(app), 0);
      expect(await app.run(() => DB.table('horizon_jobs').count()), 5);
      final row = (await app.run(
        () => DB.table('horizon_jobs').where('uuid', 'like', 'uuu%').first(),
      ))!;
      for (final column in ['uuid', 'name', 'queue']) {
        final value = row[column]! as String;
        expect(value.runes.length, DatabaseHorizonStore.columnWidth);
        expect(value, endsWith('…'), reason: column);
      }
      // The record keeps the whole values; lookups by them still work.
      final found = (await store.job(uuid))!;
      expect(found.name, long);
      expect(found.queue, long);
      expect((await store.tagged(tag)).single.uuid, uuid);
      expect(await store.monitored(), [
        {'tag': DatabaseHorizonStore.fit(tag), 'count': 1},
      ]);
      expect((await store.rates(long))['per_second'], 1 / 60);
      await store.unmonitor(tag);
      expect(await store.monitored(), isEmpty);
      // A cut keeps whole characters (code points), not half of a pair.
      final emoji = '😀' * 300;
      expect(DatabaseHorizonStore.fit(emoji).runes.length, 255);
      expect(DatabaseHorizonStore.fit(emoji), startsWith('😀' * 254));
    });

    test('$name: a record the database refuses costs only itself; three in '
        'a row and the rest of the batch is dropped', () async {
      final app = await fresh();
      final store = DatabaseHorizonStore(
        app.container.make<DatabaseManager>(),
        flushEvery: const Duration(hours: 1),
        appMetrics: app.container.make<AppMetrics>(),
      );
      // `status` is varchar(16). A longer one updating a job's row is
      // refused by PostgreSQL and by MySQL in strict mode (MySQL's INSERT
      // IGNORE only truncates a new row, with a warning); SQLite keeps it.
      final refuses = !name.contains('SQLite');
      final now = DateTime.now().millisecondsSinceEpoch;
      var at = now;
      RecordedJob job(String uuid, String status) => RecordedJob(
        uuid: uuid,
        name: 'SendInvoice',
        queue: 'default',
        status: status,
        at: at,
      );
      final bad = 'x' * 40;
      // Every job is there first, so each record below updates its row.
      for (final uuid in 'abcdefghij'.split('')) {
        await store.record(job(uuid, 'reserved'));
      }
      await store.flush();
      at++;
      for (final (uuid, status) in [
        ('a', 'completed'),
        ('b', bad),
        ('c', 'completed'),
        ('d', 'completed'),
      ]) {
        await store.record(job(uuid, status));
      }
      await store.flush();
      expect(
        await app.run(
          () => DB.table('horizon_jobs').where('status', 'completed').count(),
        ),
        3,
      );
      expect(dropped(app), refuses ? 1 : 0);
      for (final (uuid, status) in [
        ('e', 'completed'),
        ('f', bad),
        ('g', bad),
        ('h', bad),
        ('i', 'completed'),
        ('j', 'completed'),
      ]) {
        await store.record(job(uuid, status));
      }
      await store.flush();
      // e written; f, g, h refused in a row: the store is taken as failing
      // and i, j are dropped with them.
      expect(
        await app.run(
          () => DB.table('horizon_jobs').where('status', 'completed').count(),
        ),
        refuses ? 4 : 6,
      );
      expect(dropped(app), refuses ? 1 + 5 : 0);
    });
  }
}
