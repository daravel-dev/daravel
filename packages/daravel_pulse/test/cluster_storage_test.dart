import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_pulse/daravel_pulse.dart';
import 'package:test/test.dart';

/// #691: Pulse data in the database (`PULSE_STORAGE_DRIVER=database`), so
/// that every server writes to one store, the dashboard of any server shows
/// them all, and a restart keeps the history. SQLite always; PostgreSQL and
/// MySQL with `DARAVEL_TEST_PG` and `DARAVEL_TEST_MYSQL`.
void main() {
  tearDown(() {
    Clock.restore();
    Container.setRoot(null);
  });

  group('recorder changes', () {
    test('only the minutes and buckets touched since the last take, and '
        'given back after a failed write', () {
      Clock.fake(DateTime.utc(2026, 12, 21, 8));
      final recorder = PulseRecorder(worker: 'w0');
      expect(recorder.instance, startsWith('w0#'));
      expect(recorder.instance, isNot(PulseRecorder(worker: 'w0').instance));
      void request(int ms) => recorder.recordRequest(
        method: 'GET',
        route: '/',
        status: 200,
        duration: Duration(milliseconds: ms),
        slow: ms >= 1000,
      );
      request(1500);
      final first = recorder.takeChanges();
      expect(first['instance'], recorder.instance);
      expect(first['worker'], 'w0');
      expect(first['minutes'], hasLength(1));
      expect(first['buckets'], hasLength(1));
      final none = recorder.takeChanges();
      expect(none['minutes'], isEmpty);
      expect(none['buckets'], isEmpty);
      expect(none['requests_total'], 1, reason: 'the status, always');

      Clock.travel(const Duration(minutes: 20));
      request(20);
      final later = recorder.takeChanges();
      expect(later['minutes'], hasLength(1));
      expect(later['buckets'], isEmpty, reason: 'no slow request: no group');
      recorder.giveBack(later);
      expect(recorder.takeChanges()['minutes'], hasLength(1));
    });
  });

  test('without a storage the changed marks stay bounded: they go with '
      'the data they mark', () {
    Clock.fake(DateTime.utc(2026, 12, 21));
    final recorder = PulseRecorder(worker: 'w0');
    // Thirty hours of a slow request a minute, never taken.
    for (var minute = 0; minute < 30 * 60; minute++) {
      recorder.recordRequest(
        method: 'GET',
        route: '/',
        status: 200,
        duration: const Duration(seconds: 2),
        slow: true,
      );
      Clock.travel(const Duration(minutes: 1));
    }
    recorder.report();
    expect(recorder.pendingChanges, lessThanOrEqualTo(24 * 60 + 24 * 6 + 2));
  });

  test("the dashboard's memory and workers are those of the servers still "
      'running', () {
    final now = DateTime.utc(2026, 12, 21, 12);
    Map<String, Object?> report(String worker, int memory, Duration ago) => {
      'worker': worker,
      'started_at': 0,
      'requests_total': 1,
      'in_flight': 0,
      'memory_bytes': memory,
      'reported_at': now.subtract(ago).millisecondsSinceEpoch,
      'minutes': const <Object?>[],
      'buckets': const <Object?>[],
    };
    final snapshot = PulseSnapshot.build(
      [
        report('a-dead', 999, const Duration(minutes: 30)),
        report('b-live', 5, const Duration(seconds: 3)),
      ],
      window: const Duration(hours: 1),
      now: now,
      liveSince: now.subtract(const Duration(minutes: 2)),
    );
    expect(snapshot['memory_bytes'], 5);
    expect(
      [for (final w in snapshot['workers']! as List) (w as Map)['name']],
      ['b-live'],
    );
  });

  test('a long server name is shortened to fit the instance column, and '
      'two names stay apart', () {
    final long = 'h' * 300;
    final a = PulseRecorder(worker: '$long/daravel-worker-1');
    final b = PulseRecorder(worker: '$long/daravel-worker-2');
    expect(a.worker.length, lessThanOrEqualTo(150));
    expect(a.instance.length, lessThanOrEqualTo(191));
    expect(a.worker, isNot(b.worker));
    expect(PulseRecorder(worker: 'web-1/w').worker, 'web-1/w');
  });

  group('sqlite', storageTests);
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  if (pg != null && pg.isNotEmpty) {
    group('pgsql', () => storageTests(databaseUrl: pg), tags: 'integration');
  }
  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (mysql != null && mysql.isNotEmpty) {
    group('mysql', () => storageTests(databaseUrl: mysql), tags: 'integration');
  }

  test(
    'the database storage on SQLite is refused at boot unless allowed',
    () async {
      final dir = Directory.systemTemp.createTempSync('daravel_pulse_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final app = Application.configure(basePath: dir.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': '${dir.path}/app.sqlite',
            'LOG_LEVEL': 'emergency',
            'PULSE_STORAGE_DRIVER': 'database',
          })
          .withPulse()
          .create();
      await expectLater(
        app.boot(),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(contains('SQLite'), contains('PULSE_STORAGE_ALLOW_SQLITE')),
          ),
        ),
      );
    },
  );

  test('an unknown storage driver is refused at boot', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_pulse_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'LOG_LEVEL': 'emergency',
          'PULSE_STORAGE_DRIVER': 'redis',
        })
        .withPulse()
        .create();
    await expectLater(
      app.boot(),
      throwsA(
        isA<ConfigException>().having(
          (e) => e.message,
          'message',
          allOf(contains('PULSE_STORAGE_DRIVER'), contains('database')),
        ),
      ),
    );
  });
}

void storageTests({String? databaseUrl}) {
  late Directory dir;
  final apps = <Application>[];

  setUp(() {
    dir = Directory.systemTemp.createTempSync('daravel_pulse_');
    Pulse.auth((_) => true);
  });
  tearDown(() async {
    Pulse.auth(null);
    for (final app in apps) {
      await app.shutdown();
    }
    apps.clear();
    dir.deleteSync(recursive: true);
  });

  /// A server of the cluster: its own application, the shared database.
  Future<Application> server({
    bool fresh = false,
    PulseStorage Function(Container container)? storage,
    Map<String, String> env = const {},
  }) async {
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          if (databaseUrl == null)
            'DB_DATABASE': '${dir.path}/app.sqlite'
          else
            'DB_URL': databaseUrl,
          'LOG_LEVEL': 'emergency',
          'PULSE_STORAGE_DRIVER': 'database',
          if (databaseUrl == null) 'PULSE_STORAGE_ALLOW_SQLITE': 'true',
          'PULSE_SLOW_REQUESTS_THRESHOLD': '0',
          'PULSE_SLOW_QUERIES_THRESHOLD': '0',
          ...env,
        })
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withBindings((container) {
          if (storage != null) {
            container.singleton<PulseStorage>(storage);
          }
        })
        .withPulse()
        .withMigrations(const [CreatePulseTables()])
        .withRouting(
          api: (router) => router.get(
            '/users/{id}',
            (Request request) => {'id': request.param<int>('id')},
          ),
        )
        .create();
    await app.boot();
    apps.add(app);
    if (fresh) {
      await app.run(() async {
        final schema = await Schema.builder();
        for (final table in CreatePulseTables.tables) {
          await schema.dropIfExists(table);
        }
        if (await schema.hasTable('migrations')) {
          await DB.table('migrations').delete();
        }
        await App.make<Migrator>().run();
      });
    }
    return app;
  }

  Future<int> get(Application app, String path) async =>
      (await app.handle(Request.fake(path: path))).status;

  Future<Map<String, Object?>> stats(Application app) async {
    final response = await app.handle(
      Request.fake(path: '/pulse/api/stats?period=1h'),
    );
    expect(response.status, 200);
    return jsonDecode(await response.bodyText()) as Map<String, Object?>;
  }

  int total(Map<String, Object?> data) =>
      (data['requests']! as Map<String, Object?>)['total']! as int;

  test('every server writes to one store, any dashboard shows them all, '
      'and a restart keeps the history', () async {
    final a = await server(fresh: true);
    final b = await server();
    for (final id in [1, 2, 3]) {
      expect(await get(a, '/api/users/$id'), 200);
    }
    for (final id in [4, 5]) {
      expect(await get(b, '/api/users/$id'), 200);
    }
    // Each dashboard writes what its server has not written yet first.
    expect(total(await stats(b)), 2);
    final both = await stats(a);
    expect(total(both), 5);
    final slow = (both['slow_requests']! as List).cast<Map<String, Object?>>();
    expect(slow.single['route'], '/api/users/{id}');
    expect(slow.single['count'], 5, reason: 'one group across servers');
    final workers = (both['workers']! as List).cast<Map<String, Object?>>();
    expect(workers, hasLength(2));
    expect(
      workers.first['name'],
      startsWith('${Platform.localHostname}/'),
      reason: 'the host name, then the isolate',
    );

    // A request after the last write: written when the server stops.
    expect(await get(a, '/api/users/6'), 200);
    await a.shutdown();
    apps.remove(a);
    final restarted = await server();
    final after = await stats(restarted);
    expect(total(after), 6);
    expect(
      (after['slow_requests']! as List).cast<Map<String, Object?>>().single,
      containsPair('count', 6),
      reason: 'a bucket written again replaces what its server wrote',
    );
    expect(
      [
        for (final query
            in (after['slow_queries']! as List).cast<Map<String, Object?>>())
          if ('${query['sql']}' case final sql
              when sql.contains('daravel_pulse_') &&
                  !sql.startsWith('DROP') &&
                  !sql.startsWith('CREATE'))
            sql,
      ],
      isEmpty,
      reason:
          "Pulse's own writes and reads are not the application's (the "
          "test's DROP and CREATE are)",
    );
    // Ten minutes on, the servers that stopped writing are not listed as
    // running, and what they recorded still counts.
    Clock.fake(DateTime.now().add(const Duration(minutes: 10)));
    final later = await stats(restarted);
    expect(total(later), 6);
    expect(later['workers'], hasLength(1));
  });

  test('an older write of a server does not replace a newer one, and a '
      'day later the data is gone', () async {
    final app = await server(fresh: true);
    await app.run(() async {
      Clock.fake(DateTime.utc(2026, 12, 21, 8));
      final storage = App.make<PulseStorage>();
      final recorder = PulseRecorder(worker: 'web-9/isolate');
      void request() => recorder.recordRequest(
        method: 'GET',
        route: '/x',
        status: 200,
        duration: const Duration(milliseconds: 5),
        slow: true,
      );
      request();
      final older = recorder.takeChanges();
      Clock.travel(const Duration(seconds: 5));
      request();
      final newer = recorder.takeChanges();
      // The minute and bucket both again, with the totals so far: the
      // older write, arriving last, changes nothing and says so.
      expect(await storage.store(newer), isTrue);
      expect(await storage.store(older), isFalse);

      Future<Map<String, Object?>> snapshot() async => PulseSnapshot.build(
        await storage.reports(
          from: Clock.now().subtract(const Duration(hours: 1)),
        ),
        window: const Duration(hours: 1),
        now: Clock.now(),
      );
      expect(total(await snapshot()), 2);

      Clock.travel(const Duration(hours: 25));
      await storage.store(recorder.takeChanges());
      final day = PulseSnapshot.build(
        await storage.reports(
          from: Clock.now().subtract(const Duration(hours: 24)),
        ),
        window: const Duration(hours: 24),
        now: Clock.now(),
      );
      expect(total(day), 0);
      expect(day['slow_requests'], isEmpty);
      expect(await DB.table('daravel_pulse_minutes').count(), 0);
      expect(await DB.table('daravel_pulse_entries').count(), 0);
    });
  });

  test('a clock stepping back loses no write', () async {
    final app = await server(fresh: true);
    await app.run(() async {
      Clock.fake(DateTime.utc(2026, 12, 21, 8));
      final storage = App.make<PulseStorage>();
      final recorder = PulseRecorder(worker: 'web-8/isolate');
      void request() => recorder.recordRequest(
        method: 'GET',
        route: '/x',
        status: 200,
        duration: const Duration(milliseconds: 5),
        slow: false,
      );
      request();
      expect(await storage.store(recorder.takeChanges()), isTrue);
      Clock.travel(const Duration(minutes: -10));
      request();
      expect(await storage.store(recorder.takeChanges()), isTrue);
      Clock.fake(DateTime.utc(2026, 12, 21, 8, 1));
      final snapshot = PulseSnapshot.build(
        await storage.reports(
          from: Clock.now().subtract(const Duration(hours: 1)),
        ),
        window: const Duration(hours: 1),
        now: Clock.now(),
      );
      expect(total(snapshot), 2);
    });
  });

  test('one write at a time: a write taken while another runs waits for '
      'it, and nothing is lost', () async {
    late _Gated gated;
    final app = await server(
      fresh: true,
      storage: (container) => gated = _Gated(
        DatabasePulseStorage(container.make<DatabaseManager>()),
      ),
    );
    expect(await get(app, '/api/users/1'), 200);
    final gate = gated.hold = Completer<void>();
    final first = app.handle(Request.fake(path: '/pulse/api/stats?period=1h'));
    await gated.entered.future;
    // Another minute, which the first write does not hold.
    Clock.fake(DateTime.now().add(const Duration(minutes: 2)));
    expect(await get(app, '/api/users/2'), 200);
    final second = app.handle(Request.fake(path: '/pulse/api/stats?period=1h'));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(gated.active, 1);
    gate.complete();
    expect((await first).status, 200);
    expect((await second).status, 200);
    expect(gated.most, 1, reason: 'never two writes at once');
    expect(total(await stats(app)), 2);
  });

  test('what a storage leaves out goes with the next write', () async {
    late _SkipOnce skipping;
    final app = await server(
      fresh: true,
      storage: (container) => skipping = _SkipOnce(
        DatabasePulseStorage(container.make<DatabaseManager>()),
      ),
    );
    expect(await get(app, '/api/users/1'), 200);
    await stats(app);
    expect(skipping.skipped, 1);
    expect(total(await stats(app)), 1);
  });

  test('a write that never ends does not hold the shutdown', () async {
    final app = await server(fresh: true, storage: (container) => _Hung());
    expect(await get(app, '/api/users/1'), 200);
    final watch = Stopwatch()..start();
    await app.shutdown();
    apps.remove(app);
    expect(watch.elapsed, lessThan(const Duration(seconds: 15)));
  }, timeout: const Timeout(Duration(seconds: 60)));

  test("Pulse's own transactions are not recorded as pool waits", () async {
    final app = await server(
      fresh: true,
      env: {'PULSE_POOL_WAIT_THRESHOLD': '0'},
    );
    await stats(app);
    final recorder = app.container.make<PulseRecorder>();
    await stats(app);
    expect(recorder.takeChanges()['buckets'], isEmpty);
  });

  test(
    'without the tables the dashboard shows this server, not a 500',
    () async {
      final app = await server();
      await app.run(() async {
        final schema = await Schema.builder();
        for (final table in CreatePulseTables.tables) {
          await schema.dropIfExists(table);
        }
      });
      expect(await get(app, '/api/users/1'), 200);
      expect(total(await stats(app)), 1);
    },
  );

  test('a server whose clock is ahead is counted', () async {
    final app = await server(fresh: true);
    final now = DateTime.now().toUtc();
    await app.run(() async {
      Clock.fake(now.add(const Duration(seconds: 40)));
      final recorder = PulseRecorder(worker: 'web-ahead/isolate');
      recorder.recordRequest(
        method: 'GET',
        route: '/x',
        status: 200,
        duration: const Duration(milliseconds: 5),
        slow: false,
      );
      await App.make<PulseStorage>().store(recorder.takeChanges());
    });
    Clock.fake(now);
    final data = await stats(app);
    expect(total(data), 1);
    expect(data['workers'], hasLength(2));
  });

  test('a long catch-up is written in pieces, and old rows are pruned in '
      'pieces by one isolate at a time', () async {
    final app = await server(fresh: true);
    await app.run(() async {
      final start = DateTime.utc(2026, 12, 21);
      Clock.fake(start);
      final recorder = PulseRecorder(worker: 'web-7/isolate');
      // A day of ten-minute buckets, each with 50 slow requests, queries
      // and jobs: more rows than one INSERT may bind.
      for (var b = 0; b < 144; b++) {
        Clock.fake(start.add(PulseRecorder.bucket * b));
        for (var i = 0; i < 50; i++) {
          recorder
            ..recordRequest(
              method: 'GET',
              route: '/r$i',
              status: 200,
              duration: const Duration(seconds: 2),
              slow: true,
            )
            ..recordQuery('SELECT $i', 'db', const Duration(seconds: 2))
            ..recordJob('Job$i', 'default', const Duration(seconds: 2));
        }
      }
      final storage = App.make<PulseStorage>();
      expect(await storage.store(recorder.takeChanges()), isTrue);
      expect(await DB.table('daravel_pulse_entries').count(), 144 * 150);

      // Old rows, more than one piece of them, and a second isolate.
      final old = Clock.now().subtract(const Duration(days: 3));
      await DB.table('daravel_pulse_minutes').insert([
        for (var i = 0; i < 2500; i++)
          {
            'instance': 'gone#1',
            'minute': old.millisecondsSinceEpoch ~/ 60000 - i,
            'requests': 1,
            'errors': 0,
            'slow': 0,
            'micros': 1,
          },
      ]);
      final other = DatabasePulseStorage(App.make<DatabaseManager>());
      final second = PulseRecorder(worker: 'web-6/isolate')
        ..recordRequest(
          method: 'GET',
          route: '/x',
          status: 200,
          duration: Duration.zero,
          slow: false,
        );
      expect(await other.store(second.takeChanges()), isTrue);
      expect(
        await DB
            .table('daravel_pulse_minutes')
            .where('instance', 'gone#1')
            .count(),
        2500,
        reason: 'the first isolate pruned this minute: the second waits',
      );
      Clock.travel(const Duration(minutes: 2));
      second.recordRequest(
        method: 'GET',
        route: '/x',
        status: 200,
        duration: Duration.zero,
        slow: false,
      );
      expect(await other.store(second.takeChanges()), isTrue);
      expect(
        await DB
            .table('daravel_pulse_minutes')
            .where('instance', 'gone#1')
            .count(),
        0,
      );
    });
  }, timeout: const Timeout(Duration(minutes: 3)));

  test(
    'inside a transaction of the application nothing is written: the '
    'changes are given back, and kept when that transaction rolls back',
    () async {
      final app = await server(fresh: true);
      await app.run(() async {
        final storage = App.make<PulseStorage>();
        final recorder = PulseRecorder(worker: 'web-5/isolate')
          ..recordRequest(
            method: 'GET',
            route: '/x',
            status: 200,
            duration: Duration.zero,
            slow: false,
          );
        final changes = recorder.takeChanges();
        await expectLater(
          DB.transaction(() async {
            expect(await storage.store(changes), isFalse);
            throw StateError('rolled back');
          }),
          throwsStateError,
        );
        recorder.giveBack(changes);
        expect(await storage.store(recorder.takeChanges()), isTrue);
        expect(
          await DB
              .table('daravel_pulse_minutes')
              .where('instance', recorder.instance)
              .count(),
          1,
        );
      });
    },
  );

  test('after the stop nothing is written: the publish timer is '
      'cancelled', () async {
    late _Counting counting;
    final app = await server(
      fresh: true,
      env: {'PULSE_PUBLISH_SECONDS': '1'},
      storage: (container) => counting = _Counting(
        DatabasePulseStorage(container.make<DatabaseManager>()),
      ),
    );
    expect(await get(app, '/api/users/1'), 200);
    await app.shutdown();
    apps.remove(app);
    final atStop = counting.stores;
    expect(atStop, 1, reason: 'the last write, at the stop');
    await Future<void>.delayed(const Duration(milliseconds: 1600));
    expect(counting.stores, atStop);
    // Nor before a dashboard read.
    await Pulse.reports(app.container);
    expect(counting.stores, atStop);
  });

  test('a dashboard whose storage write hangs still answers', () async {
    final app = await server(
      fresh: true,
      storage: (container) =>
          _HungWrite(DatabasePulseStorage(container.make<DatabaseManager>())),
    );
    expect(await get(app, '/api/users/1'), 200);
    final watch = Stopwatch()..start();
    await stats(app);
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a first write that finds its row made meanwhile by another write '
      'of its recorder answers false, and does not fail', () async {
    final app = await server(fresh: true);
    await app.run(() async {
      final storage = App.make<PulseStorage>();
      final recorder = PulseRecorder(worker: 'web-0/isolate')
        ..recordRequest(
          method: 'GET',
          route: '/x',
          status: 200,
          duration: Duration.zero,
          slow: false,
        );
      final changes = recorder.takeChanges();
      var updated = false;
      var raced = false;
      final db = App.make<DatabaseManager>();
      db.listen((QueryExecuted query) {
        if (!query.sql.contains('daravel_pulse_workers')) {
          return;
        }
        if (query.sql.startsWith('UPDATE')) {
          updated = true;
        } else if (updated && !raced && query.sql.startsWith('SELECT')) {
          // Between "no row" and the insert: the other write's insert.
          raced = true;
          // In a savepoint of its own: whichever insert comes second
          // fails without ending the other.
          unawaited(
            db
                .transaction(
                  () => db.table('daravel_pulse_workers').insert({
                    'instance': recorder.instance,
                    'worker': 'web-0/isolate',
                    'sequence': 99,
                    'started_at': 0,
                    'reported_at': 0,
                    'requests_total': 0,
                    'in_flight': 0,
                  }),
                )
                .then<void>((_) {}, onError: (Object _) {}),
          );
        }
      });
      final stored = await storage.store(changes);
      expect(raced, isTrue);
      expect(stored, isA<bool>());
      expect(
        await DB
            .table('daravel_pulse_workers')
            .where('instance', recorder.instance)
            .count(),
        1,
      );
    });
  });

  test('concurrent writes of one recorder keep the newest', () async {
    final app = await server(fresh: true);
    await app.run(() async {
      Clock.fake(DateTime.utc(2026, 12, 21, 9));
      final storage = App.make<PulseStorage>();
      final recorder = PulseRecorder(worker: 'web-4/isolate');
      final takes = <Map<String, Object?>>[];
      for (var i = 0; i < 16; i++) {
        recorder.recordRequest(
          method: 'GET',
          route: '/x',
          status: 200,
          duration: Duration.zero,
          slow: false,
        );
        takes.add(recorder.takeChanges());
      }
      expect(await storage.store(takes.first), isTrue);
      await Future.wait([
        for (final take in takes.skip(1).toList().reversed) storage.store(take),
      ]);
      final minute = await DB
          .table('daravel_pulse_minutes')
          .where('instance', recorder.instance)
          .first();
      expect(minute!['requests'], 16);
      final worker = await DB
          .table('daravel_pulse_workers')
          .where('instance', recorder.instance)
          .first();
      expect('${worker!['sequence']}', '16');
    });
  });

  test('a group too long for a TEXT column is shortened, and the rest of '
      'the write goes in', () async {
    final app = await server(fresh: true);
    await app.run(() async {
      final storage = App.make<PulseStorage>();
      final recorder = PulseRecorder(worker: 'web-3/isolate')
        ..recordRequest(
          method: 'GET',
          route: '/x',
          status: 200,
          duration: const Duration(seconds: 2),
          slow: true,
        )
        ..recordQuery('SELECT 1', 'db', const Duration(seconds: 2));
      final changes = recorder.takeChanges();
      final bucket =
          (changes['buckets']! as List).single as Map<String, Object?>;
      ((bucket['requests']! as List).single as Map<String, Object?>)['route'] =
          'é' * 100000;
      expect(await storage.store(changes), isTrue);
      final rows = await DB
          .table('daravel_pulse_entries')
          .where('instance', recorder.instance)
          .get();
      expect(rows, hasLength(2));
      for (final row in rows) {
        expect(
          utf8.encode('${row['data']}').length,
          lessThanOrEqualTo(DatabasePulseStorage.maxGroupBytes),
        );
      }
    });
  });

  test('a prune stops when its lease is taken over between pieces, and '
      'leases run from the time of the prune', () async {
    final app = await server(fresh: true);
    await app.run(() async {
      final db = App.make<DatabaseManager>();
      final start = DateTime.now().toUtc();
      Clock.fake(start);
      final recorder = PulseRecorder(worker: 'web-2/isolate')
        ..recordRequest(
          method: 'GET',
          route: '/x',
          status: 200,
          duration: Duration.zero,
          slow: false,
        );
      // Taken now, written ten minutes later.
      final changes = recorder.takeChanges();
      Clock.travel(const Duration(minutes: 10));
      final old = Clock.now().subtract(const Duration(days: 3));
      await DB.table('daravel_pulse_minutes').insert([
        for (var i = 0; i < 1200; i++)
          {
            'instance': 'gone#2',
            'minute': old.millisecondsSinceEpoch ~/ 60000 - i,
            'requests': 1,
            'errors': 0,
            'slow': 0,
            'micros': 1,
          },
      ]);
      var stolen = false;
      int? leaseUntil;
      db.listen((QueryExecuted query) {
        if (!stolen &&
            query.sql.startsWith('DELETE') &&
            query.sql.contains('daravel_pulse_minutes') &&
            RegExp(r'\bid["`]? IN').hasMatch(query.sql)) {
          stolen = true;
          unawaited(() async {
            leaseUntil = int.parse(
              '${(await DB.table('daravel_pulse_leases').first())!['expires_at']}',
            );
            await DB.table('daravel_pulse_leases').update({
              'holder': 'thief',
              'expires_at': 1 << 50,
            });
          }());
        }
      });
      expect(await App.make<PulseStorage>().store(changes), isTrue);
      expect(stolen, isTrue);
      expect(
        leaseUntil,
        greaterThanOrEqualTo(Clock.now().millisecondsSinceEpoch),
        reason: 'a minute from the prune, not from the take',
      );
      final left = await DB
          .table('daravel_pulse_minutes')
          .where('instance', 'gone#2')
          .count();
      expect(left, greaterThan(0), reason: 'the thief prunes the rest');
      expect(left, lessThan(1200));
    });
  });

  test(
    "the dashboard reads at most maxEntriesPerKind of a card's entries",
    () async {
      final app = await server(fresh: true);
      await app.run(() async {
        final start = DateTime.now().toUtc().subtract(
          const Duration(hours: 23),
        );
        final recorder = PulseRecorder(worker: 'web-1/isolate');
        for (var b = 0; b < 138; b++) {
          Clock.fake(start.add(PulseRecorder.bucket * b));
          for (var i = 0; i < 50; i++) {
            recorder.recordQuery('SELECT $i', 'db', const Duration(seconds: 2));
          }
        }
        final storage = App.make<PulseStorage>();
        expect(await storage.store(recorder.takeChanges()), isTrue);
        expect(
          await DB.table('daravel_pulse_entries').count(),
          greaterThan(DatabasePulseStorage.maxEntriesPerKind),
        );
        final reports = await storage.reports(
          from: Clock.now().subtract(const Duration(hours: 24)),
        );
        var entries = 0;
        for (final report in reports) {
          for (final bucket in report['buckets']! as List) {
            entries += ((bucket as Map)['queries'] as List?)?.length ?? 0;
          }
        }
        expect(entries, DatabasePulseStorage.maxEntriesPerKind);
      });
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test('the migration makes the tables on PULSE_DB_CONNECTION', () async {
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'LOG_LEVEL': 'emergency',
          'PULSE_STORAGE_DRIVER': 'database',
          'PULSE_STORAGE_ALLOW_SQLITE': 'true',
          'PULSE_DB_CONNECTION': 'pulse',
        })
        .withDatabaseConnection(
          'pulse',
          (env) => ConnectionConfig(
            driver: 'sqlite',
            database: '${dir.path}/pulse.sqlite',
          ),
        )
        .withPulse()
        .withMigrations(const [CreatePulseTables()])
        .create();
    await app.boot();
    apps.add(app);
    await app.run(() async {
      await App.make<Migrator>().run();
      final db = App.make<DatabaseManager>();
      final pulse = SchemaBuilder(await db.executor('pulse'));
      final main = SchemaBuilder(await db.executor());
      for (final table in CreatePulseTables.tables) {
        expect(await pulse.hasTable(table), isTrue, reason: table);
        expect(await main.hasTable(table), isFalse, reason: table);
      }
    });
  });
}

/// A storage whose first write waits for [hold], counting the writes that
/// run at once.
final class _Gated implements PulseStorage {
  _Gated(this.inner);

  final PulseStorage inner;
  Completer<void>? hold;
  final Completer<void> entered = Completer<void>();
  int active = 0;
  int most = 0;

  @override
  Future<bool> store(Map<String, Object?> changes) async {
    active++;
    if (active > most) {
      most = active;
    }
    try {
      if (hold case final gate?) {
        hold = null;
        if (!entered.isCompleted) {
          entered.complete();
        }
        await gate.future;
      }
      return await inner.store(changes);
    } finally {
      active--;
    }
  }

  @override
  Future<List<Map<String, Object?>>> reports({required DateTime from}) =>
      inner.reports(from: from);
}

/// A storage that never answers.
final class _Hung implements PulseStorage {
  @override
  Future<bool> store(Map<String, Object?> changes) => Completer<bool>().future;

  @override
  Future<List<Map<String, Object?>>> reports({required DateTime from}) =>
      Completer<List<Map<String, Object?>>>().future;
}

/// A storage that leaves out the first changes it is given.
final class _SkipOnce implements PulseStorage {
  _SkipOnce(this.inner);

  final PulseStorage inner;
  int skipped = 0;

  @override
  Future<bool> store(Map<String, Object?> changes) async {
    if (skipped == 0 && (changes['minutes']! as List).isNotEmpty) {
      skipped++;
      return false;
    }
    return inner.store(changes);
  }

  @override
  Future<List<Map<String, Object?>>> reports({required DateTime from}) =>
      inner.reports(from: from);
}

/// A storage counting its writes.
final class _Counting implements PulseStorage {
  _Counting(this.inner);

  final PulseStorage inner;
  int stores = 0;

  @override
  Future<bool> store(Map<String, Object?> changes) {
    stores++;
    return inner.store(changes);
  }

  @override
  Future<List<Map<String, Object?>>> reports({required DateTime from}) =>
      inner.reports(from: from);
}

/// A storage whose writes never end, and whose reads answer.
final class _HungWrite implements PulseStorage {
  _HungWrite(this.inner);

  final PulseStorage inner;

  @override
  Future<bool> store(Map<String, Object?> changes) => Completer<bool>().future;

  @override
  Future<List<Map<String, Object?>>> reports({required DateTime from}) =>
      inner.reports(from: from);
}
