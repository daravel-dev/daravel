import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

RecordedJob job(String uuid, {String status = 'completed', DateTime? at}) =>
    RecordedJob(
      uuid: uuid,
      name: 'SendInvoice',
      queue: 'default',
      status: status,
      at: (at ?? Clock.now()).millisecondsSinceEpoch,
      durationMs: 5,
    );

/// The rules of the `database` store beyond the shared contract: nothing
/// lost silently, writes outside the job's transaction, bounded tables.
void main() {
  test('HORIZON_STORE=redis without withRedis() stops the boot with a '
      'configuration error, rather than falling back to process', () async {
    final app = redisWithoutRedis();
    await expectLater(
      app.boot(),
      throwsA(
        isA<ConfigException>().having(
          (e) => e.message,
          'message',
          contains('HORIZON_STORE=redis'),
        ),
      ),
    );
  });

  late Directory dir;
  late Application app;
  late DatabaseManager db;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('horizon_db_rules_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': p.join(dir.path, 'db.sqlite'),
          'METRICS_ENABLED': 'true',
        })
        .withLogLevel(LogLevel.critical)
        .withMigrations(const [CreateHorizonTables()])
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    db = app.container.make<DatabaseManager>();
  });
  tearDown(() async {
    Clock.restore();
    await app.shutdown();
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows may still hold the file.
    }
  });

  Future<int> rows(String table) => app.run(() => DB.table(table).count());

  double dropped(String reason) => app.container
      .make<AppMetrics>()
      .registry
      .counter('horizon_store_dropped_total', '')
      .value({'store': 'database', 'reason': reason});

  test(
    'a full buffer drops the oldest records, counted, never silently',
    () async {
      final store = DatabaseHorizonStore(
        db,
        maxBuffered: 3,
        batchSize: 100,
        flushEvery: const Duration(hours: 1),
        appMetrics: app.container.make<AppMetrics>(),
      );
      for (var i = 0; i < 5; i++) {
        await store.record(job('j$i'));
      }
      expect(dropped('overflow'), 2);
      await store.flush();
      final kept = await store.recent('completed');
      expect([for (final j in kept) j.uuid], ['j4', 'j3', 'j2']);
    },
  );

  test('a write the database refuses is dropped, counted', () async {
    final store = DatabaseHorizonStore(
      db,
      flushEvery: const Duration(hours: 1),
      appMetrics: app.container.make<AppMetrics>(),
    );
    await app.run(() => Schema.dropIfExists('horizon_jobs'));
    await store.record(job('a'));
    await store.flush();
    expect(dropped('error'), 1);
  });

  test(
    "a record made inside the job's transaction is written outside it: "
    'the transaction rolled back, the job is still recorded as failed',
    () async {
      final store = DatabaseHorizonStore(
        db,
        flushEvery: const Duration(milliseconds: 50),
      );
      await app.run(() async {
        try {
          await DB.transaction(() async {
            await store.record(job('a', status: 'failed'));
            throw StateError('the job failed');
          });
        } on StateError {
          // Rolled back.
        }
      });
      // The timer flushes in the root zone, after the rollback.
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (await rows('horizon_jobs') == 0 &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect((await store.job('a'))?.status, 'failed');
    },
  );

  test(
    'a flush started inside a transaction does not join it (SQLite, one '
    'connection: it waits for the transaction, then fails, counted)',
    () async {
      final store = DatabaseHorizonStore(
        db,
        flushEvery: const Duration(hours: 1),
        appMetrics: app.container.make<AppMetrics>(),
      );
      await app.run(() async {
        await DB.transaction(() async {
          await store.record(job('a'));
          await store.flush();
        });
      });
      // Had it joined the transaction, the row would be there (committed).
      expect(await rows('horizon_jobs'), 0);
      expect(dropped('error'), 1);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'a flush waiting for the database never holds the worker: recording '
    'returns at once, and the batch is written once the database is free',
    () async {
      final store = DatabaseHorizonStore(
        db,
        flushEvery: const Duration(milliseconds: 20),
      );
      final isHeld = Completer<void>();
      final release = Completer<void>();
      // Another holder of the one SQLite connection.
      final holding = app.run(
        () => DB.transaction(() async {
          await DB.table('horizon_monitored_tags').get();
          isHeld.complete();
          await release.future;
        }),
      );
      await isHeld.future;
      final isWaiting = Completer<void>();
      addTearDown(
        db.obstruct((_, {required holdsConnection}) async {
          if (!isWaiting.isCompleted) {
            isWaiting.complete();
          }
        }),
      );
      var recorded = 0;
      Future<void> record(int jobs) async {
        for (var i = 0; i < jobs; i++) {
          await store.record(job('j$recorded'));
          recorded++;
        }
      }

      await record(1);
      // The timer's flush comes to the database, and waits there.
      await isWaiting.future;
      // The job path never waits for the write. In turns of the event loop, as
      // a clock counts a machine that halts.
      unawaited(record(49));
      await pumpEventQueue();
      expect(recorded, 50);
      release.complete();
      await holding;
      await store.flush();
      expect(await rows('horizon_jobs'), 50, reason: 'nothing dropped');
    },
  );

  test('jobs recorded while a write hangs leave nothing waiting on it but the '
      'buffer, which is bounded', () async {
    final store = DatabaseHorizonStore(
      db,
      batchSize: 1,
      maxBuffered: 10,
      flushEvery: const Duration(hours: 1),
    );
    final isHeld = Completer<void>();
    final release = Completer<void>();
    // Another holder of the one SQLite connection.
    final holding = app.run(
      () => DB.transaction(() async {
        await DB.table('horizon_monitored_tags').get();
        isHeld.complete();
        await release.future;
      }),
    );
    await isHeld.future;
    await store.record(job('first'));
    // What listens to a future registers its callback in its zone.
    var listeners = 0;
    runZoned(
      () {
        for (var i = 0; i < 1000; i++) {
          unawaited(store.record(job('j$i')));
        }
      },
      zoneSpecification: ZoneSpecification(
        registerUnaryCallback: <R, T>(self, parent, zone, f) {
          listeners++;
          return parent.registerUnaryCallback(zone, f);
        },
      ),
    );
    expect(listeners, lessThan(10));
    release.complete();
    await holding;
    await store.flush();
    expect(await rows('horizon_jobs'), 11, reason: 'the first and the last');
  });

  group('what a snapshot counts', () {
    final start = DateTime.utc(2026, 12, 29, 12);
    late DatabaseHorizonStore master;
    setUp(() => master = DatabaseHorizonStore(db));

    Future<void> commit(int id, int second) => app.run(
      () => DB.table('horizon_job_counts').insert({
        'id': id,
        'uuid': 'job-$id',
        'status': 'completed',
        'name': 'SendInvoice',
        'queue': 'default',
        'at': start.millisecondsSinceEpoch + second * 1000,
      }),
    );
    Future<List<Object?>> snapshotAt(int second) async {
      Clock.travelTo(start.add(Duration(seconds: second)));
      await master.snapshot();
      final queues = (await master.metrics())['queues']! as Map;
      return [
        for (final point in queues['default'] as List? ?? const <Object?>[])
          (point as Map)['count'],
      ];
    }

    test('is what the one before it saw: a worker may not have committed yet '
        'what comes before the newest rows, however old its jobs', () async {
      await commit(1, 0);
      await snapshotAt(300);
      // Two workers write at once, long after the end of their jobs, and the
      // one with the lower id commits last.
      await commit(3, 580);
      await snapshotAt(600);
      await commit(2, 580);
      await snapshotAt(900);
      expect(await snapshotAt(1200), [1, 2, 0]);
    });

    test('is nothing right after another one: what that one saw may lack '
        'rows still', () async {
      await commit(2, 0);
      await snapshotAt(300);
      await commit(4, 599);
      await snapshotAt(600);
      expect(await snapshotAt(603), [1, 0]);
      await commit(3, 599);
      expect(await snapshotAt(900), [1, 0, 2]);
    });

    test('is there still for one that is taken each hour', () async {
      await commit(1, 100);
      await snapshotAt(3600);
      await commit(2, 3700);
      await snapshotAt(7200);
      // As the workers do while they write, and `horizon:prune`.
      Clock.travelTo(start.add(const Duration(seconds: 10790)));
      await master.prune();
      expect(await snapshotAt(10800), [1, 1]);
    });

    test('is not what a release without a cursor has counted', () async {
      await commit(1, 99);
      await app.run(
        () => DB.table('horizon_snapshots').insert([
          for (final (kind, key) in [
            ('job', 'SendInvoice'),
            ('queue', 'default'),
          ])
            {
              'kind': kind,
              'key': key,
              'taken_at': start.millisecondsSinceEpoch + 100 * 1000,
              'count': 1,
            },
        ]),
      );
      await commit(2, 103);
      await snapshotAt(105);
      await snapshotAt(120);
      expect(await snapshotAt(420), [1, 0, 1, 0]);
    });

    test('begins anew when the table was emptied', () async {
      await commit(7, 0);
      await snapshotAt(300);
      await snapshotAt(600);
      await app.run(() => DB.table('horizon_job_counts').delete());
      await snapshotAt(900);
      await commit(1, 1000);
      await snapshotAt(1200);
      expect(await snapshotAt(1500), [1, 0, 0, 1]);
    });
  });

  test('a snapshot counts a job that a worker wrote after the one before it, '
      'whenever the job ended', () async {
    final workers = DatabaseHorizonStore(
      db,
      flushEvery: const Duration(hours: 1),
    );
    final master = DatabaseHorizonStore(db);
    final start = DateTime.utc(2026, 12, 29, 12);
    Clock.travelTo(start);
    await workers.record(job('seed'));
    await workers.flush();
    Clock.travelTo(start.add(const Duration(seconds: 20)));
    await master.snapshot();
    // It ends just before the next snapshot, and is written just after it.
    Clock.travelTo(start.add(const Duration(seconds: 299)));
    await workers.record(job('late'));
    Clock.travelTo(start.add(const Duration(seconds: 300)));
    await master.snapshot();
    await workers.flush();
    Clock.travelTo(start.add(const Duration(seconds: 600)));
    await master.snapshot();
    Clock.travelTo(start.add(const Duration(seconds: 900)));
    await master.snapshot();
    final metrics = await master.metrics();
    for (final (kind, key) in [
      ('jobs', 'SendInvoice'),
      ('queues', 'default'),
    ]) {
      final series = metrics[kind]! as Map<String, Object?>;
      expect(series.keys, [key]);
      expect(
        [for (final point in series[key]! as List) (point as Map)['count']],
        [1, 0, 1],
        reason: kind,
      );
    }
  });

  test('a prune deletes no job that was recorded again since it looked: a '
      'failed job retried at last stays listed as completed', () async {
    final store = DatabaseHorizonStore(
      db,
      flushEvery: const Duration(hours: 1),
      trimEvery: const Duration(hours: 1),
    );
    // Another worker's store, whose write comes between the prune's look
    // and its delete.
    final other = DatabaseHorizonStore(
      db,
      flushEvery: const Duration(hours: 1),
      trimEvery: const Duration(hours: 1),
    );
    for (final each in [store, other]) {
      await each.record(job('first'));
      await each.flush(); // Trims now, and not again for an hour.
    }
    final now = DateTime.now();
    await store.record(
      job('a', status: 'failed', at: now.subtract(const Duration(days: 8))),
    );
    await store.flush();
    expect((await store.job('a'))?.status, 'failed');
    await other.record(job('a', at: now));
    var statements = 0;
    addTearDown(
      db.obstruct((_, {required holdsConnection}) async {
        if (++statements == 2) {
          await other.flush();
        }
      }),
    );
    await store.prune();
    expect((await store.job('a'))?.status, 'completed');
  });

  test(
    'close writes what is buffered; later records are dropped, counted',
    () async {
      final store = DatabaseHorizonStore(
        db,
        flushEvery: const Duration(hours: 1),
        appMetrics: app.container.make<AppMetrics>(),
      );
      await store.record(job('a'));
      await store.close();
      expect(await rows('horizon_jobs'), 1);
      await store.record(job('b'));
      // Its own reason: a full buffer and a closed store are different
      // problems to whoever reads the metric.
      expect(dropped('closed'), 1);
      expect(dropped('overflow'), 0);
    },
  );
}

/// A top-level factory, as `withHorizon(createApp:)` needs.
Application redisWithoutRedis() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'HORIZON_STORE': 'redis',
        })
        .withLogLevel(LogLevel.critical)
        .withHorizon(createApp: redisWithoutRedis)
        .create();
