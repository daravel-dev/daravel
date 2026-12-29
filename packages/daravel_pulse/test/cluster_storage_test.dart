import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_pulse/daravel_pulse.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;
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

  test('two long queries alike in their first 1000 characters are two '
      'groups: the key is a digest of the whole, the shown SQL is cut', () {
    final recorder = PulseRecorder(worker: 'web-1/isolate');
    final head = 'SELECT ${'x' * 1100}';
    recorder
      ..recordQuery('$head FROM a', 'db', const Duration(seconds: 2))
      ..recordQuery('$head FROM b', 'db', const Duration(seconds: 2))
      ..recordQuery('$head FROM b', 'db', const Duration(seconds: 2))
      ..recordStorm(
        method: 'GET',
        route: '/x',
        statement: '$head FROM a',
        count: 30,
        total: 30,
        duration: Duration.zero,
      )
      ..recordStorm(
        method: 'GET',
        route: '/x',
        statement: '$head FROM b',
        count: 30,
        total: 30,
        duration: Duration.zero,
      );
    final snapshot = PulseSnapshot.build(
      [recorder.report()],
      window: const Duration(hours: 1),
      now: Clock.now(),
    );
    final queries = (snapshot['slow_queries']! as List)
        .cast<Map<String, Object?>>();
    expect([for (final q in queries) q['count']]..sort(), [1, 2]);
    for (final q in queries) {
      expect((q['sql']! as String).length, 1001, reason: 'cut, with …');
    }
    expect(snapshot['query_storms'], hasLength(2));
    final bucket =
        (recorder.report()['buckets']! as List).single as Map<String, Object?>;
    for (final group in bucket['queries']! as List) {
      expect((group as Map)['key'], matches(RegExp(r'^[0-9a-f]{64}$')));
    }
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

  test("a driver of the application's own holds the storage", () async {
    final dir = Directory.systemTemp.createTempSync('daravel_pulse_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'LOG_LEVEL': 'emergency',
          'PULSE_STORAGE_DRIVER': 'database',
          'PULSE_DB_CONNECTION': 'own',
        })
        .withConfig<DatabaseConfig>(
          (env) =>
              DatabaseConfig.fromEnv(env, basePath: dir.path).withConnections({
                'own': ConnectionConfig(
                  driver: 'custom_sqlite',
                  database: '${dir.path}/app.sqlite',
                ),
              }),
        )
        .withDatabaseDriver('custom_sqlite', SqliteDriver.fromConfig)
        .withPulse()
        .create();
    await app.boot();
    await app.shutdown();
  });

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

  /// The settings of a [server] that records no query, for a test to which it
  /// matters what else is written, and when. With the thresholds below each
  /// is a slow one, those of the migrations too, and the application writes
  /// them to the same tables five seconds later.
  const recordsNoQuery = {
    'PULSE_SLOW_QUERIES_THRESHOLD': '600000',
    'PULSE_POOL_WAIT_THRESHOLD': '600000',
  };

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
          await DB
              .table('migrations')
              .where('migration', const CreatePulseTables().name)
              .delete();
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

  test("the log says that a table of Pulse is missing only when it is one of "
      'its own, and it is missing', () async {
    Future<String> said(String sql) async {
      final app = await server(
        fresh: true,
        env: const {'LOG_LEVEL': 'warning', 'LOG_CHANNEL': 'null'},
      );
      return app.run(() async {
        final logs = Log.spy();
        await DB.unprepared(sql);
        expect(await get(app, '/api/users/1'), 200);
        await stats(app);
        return logs.records.map((r) => r.message).join('\n');
      });
    }

    final column = await said(
      'ALTER TABLE daravel_pulse_minutes RENAME COLUMN micros TO renamed',
    );
    expect(column, contains('Pulse could not write to its storage'));
    expect(column, isNot(contains('CreatePulseTables')));
    if (databaseUrl == null) {
      final other = await said(
        'CREATE TRIGGER t AFTER INSERT ON daravel_pulse_minutes '
        'BEGIN INSERT INTO gone VALUES (1); END',
      );
      expect(other, contains('no such table: main.gone'));
      expect(other, isNot(contains('CreatePulseTables')));
    }
    expect(
      await said('DROP TABLE daravel_pulse_minutes'),
      allOf(contains('CreatePulseTables'), contains('dartisan migrate')),
    );
  });

  test('an older write of a server does not replace a newer one, and a '
      'day later the data is gone', () async {
    final app = await server(fresh: true, env: recordsNoQuery);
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
    final app = await server(fresh: true, env: recordsNoQuery);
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
    // The migrations are recorded too: on a slow server the timer has
    // written before the stop.
    final before = counting.stores;
    await app.shutdown();
    apps.remove(app);
    final atStop = counting.stores;
    expect(atStop, greaterThan(before), reason: 'the last write, at the stop');
    await Future<void>.delayed(const Duration(milliseconds: 1600));
    expect(counting.stores, atStop);
    // Nor before a dashboard read.
    await Pulse.reports(app.container);
    expect(counting.stores, atStop);
    // That read opened the database again, after the stop: closed, or
    // Windows keeps the file and the directory cannot be deleted.
    await app.container.make<DatabaseManager>().closeAll();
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

  test(
    'a dashboard whose storage read hangs answers with this isolate',
    () async {
      final app = await server(
        fresh: true,
        storage: (container) => _HungRead(),
      );
      expect(await get(app, '/api/users/1'), 200);
      final watch = Stopwatch()..start();
      expect(total(await stats(app)), 1);
      expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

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
      var raced = false;
      final db = App.make<DatabaseManager>();
      db.listen((QueryExecuted query) {
        if (!query.sql.contains('daravel_pulse_workers')) {
          return;
        }
        if (!raced && query.sql.startsWith('SELECT')) {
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

  /// Runs [body] while another connection holds [lock] in a transaction
  /// of its own, which ends with [last] after [hold].
  Future<T> whileLocked<T>(
    Application app,
    List<String> lock,
    Future<T> Function() body, {
    required Duration hold,
    List<String> last = const [],
  }) async {
    final locker = app.container.make<DatabaseManager>().forConnection(
      'locker',
      ConnectionConfig.fromUrl(databaseUrl!),
    );
    final locked = Completer<void>();
    final holding = locker.transaction(() async {
      for (final sql in lock) {
        await locker.statement(sql);
      }
      locked.complete();
      await Future<void>.delayed(hold);
      for (final sql in last) {
        await locker.statement(sql);
      }
    });
    try {
      await locked.future;
      return await body();
    } finally {
      await holding;
      await locker.closeAll();
    }
  }

  /// Makes the Pulse tables again, after a test dropped one.
  Future<void> remake(Application app) => app.run(() async {
    final schema = await Schema.builder();
    for (final table in CreatePulseTables.tables) {
      await schema.dropIfExists(table);
    }
    await DB
        .table('migrations')
        .where('migration', const CreatePulseTables().name)
        .delete();
    await App.make<Migrator>().run();
  });

  /// The storages a transaction of the application must be safe with:
  /// the database's own, and wrappers around it, one that forwards and one
  /// that swallows the errors of the reads.
  final storages = <String, PulseStorage Function(Container)?>{
    'the database storage': null,
    'a forwarding wrapper': (c) =>
        _Counting(DatabasePulseStorage(c.make<DatabaseManager>())),
    'a wrapper that swallows read errors': (c) =>
        _Swallowing(DatabasePulseStorage(c.make<DatabaseManager>())),
  };

  for (final MapEntry(key: label, value: storage) in storages.entries) {
    test('a read inside a transaction of the application waits for its '
        "savepoint to end: a read that fails after the dashboard's 5 s does "
        "not take the application's writes with it ($label)", () async {
      if (!(databaseUrl ?? '').startsWith('postgres')) {
        markTestSkipped('PostgreSQL ends a transaction on a failed statement');
        return;
      }
      final app = await server(fresh: true, storage: storage);
      addTearDown(() => remake(app));
      await app.run(() async {
        final schema = await Schema.builder();
        await schema.dropIfExists('pulse_orders');
        await schema.create('pulse_orders', (table) => table.id());
        addTearDown(() => app.run(() => schema.dropIfExists('pulse_orders')));
        await whileLocked(
          app,
          ['LOCK TABLE daravel_pulse_workers IN ACCESS EXCLUSIVE MODE'],
          // Past the dashboard's 2 s wait for its write and its 5 s read
          // deadline, with room to spare: a read given that deadline here
          // would have given up before the lock goes.
          hold: const Duration(seconds: 10),
          // The read waiting on it then fails.
          last: ['DROP TABLE daravel_pulse_workers'],
          () => DB.transaction(() async {
            await DB.table('pulse_orders').insert({'id': 1});
            // The last thing the transaction does: when the read returned
            // before its savepoint ended, the transaction ends meanwhile.
            await Pulse.reports(app.container);
          }),
        );
        expect(await DB.table('pulse_orders').count(), 1, reason: 'committed');
      });
    }, timeout: const Timeout(Duration(seconds: 60)));
  }

  /// Whether the MySQL server rolls a whole transaction back on a lock
  /// wait timeout and reads with locks; skips the test otherwise.
  Future<bool> rollsBackOnTimeout(Application app) async {
    final settings = (await app.run(
      () => DB.select(
        'SELECT @@global.innodb_rollback_on_timeout AS rollback_on_timeout, '
        '@@global.transaction_isolation AS isolation',
      ),
    )).single;
    if ('${settings['rollback_on_timeout']}' != '1' ||
        settings['isolation'] != 'SERIALIZABLE') {
      markTestSkipped(
        'needs a server started with --innodb-rollback-on-timeout=ON '
        '--transaction-isolation=SERIALIZABLE',
      );
      return false;
    }
    return true;
  }

  for (final MapEntry(key: label, value: storage) in storages.entries) {
    test('a read whose error ended the transaction of the application (MySQL '
        'with innodb_rollback_on_timeout) reaches the application: its '
        'commit does not pretend to succeed ($label)', () async {
      if (!(databaseUrl ?? '').startsWith('mysql')) {
        markTestSkipped('MySQL rolls back a whole transaction on a lock wait');
        return;
      }
      final app = await server(fresh: true, storage: storage);
      if (!await rollsBackOnTimeout(app)) {
        return;
      }
      // A row of this server for the lock to hold.
      expect(await get(app, '/api/users/1'), 200);
      await Pulse.reports(app.container);
      await app.run(() async {
        final schema = await Schema.builder();
        await schema.dropIfExists('pulse_orders');
        await schema.create('pulse_orders', (table) => table.id());
        addTearDown(() => app.run(() => schema.dropIfExists('pulse_orders')));
        var committed = false;
        await whileLocked(
          app,
          ['UPDATE daravel_pulse_workers SET in_flight = in_flight'],
          hold: const Duration(seconds: 4),
          () => expectLater(
            DB.transaction(() async {
              await DB.statement('SET SESSION innodb_lock_wait_timeout = 1');
              await DB.table('pulse_orders').insert({'id': 1});
              await Pulse.reports(app.container);
              await DB.manager.afterCommit(() => committed = true);
            }),
            throwsA(isA<PulseTransactionEndedException>()),
          ),
        );
        expect(committed, isFalse, reason: 'no after-commit callback');
        expect(await DB.table('pulse_orders').count(), 0);
      });
    }, timeout: const Timeout(Duration(seconds: 60)));
  }

  test("the dashboard's queue reads inside a transaction of the "
      'application, without the queue tables, leave that transaction '
      'usable (PostgreSQL)', () async {
    if (!(databaseUrl ?? '').startsWith('postgres')) {
      markTestSkipped('PostgreSQL ends a transaction on a failed statement');
      return;
    }
    final app = await server(
      fresh: true,
      env: {'QUEUE_CONNECTION': 'database'},
    );
    await app.run(() async {
      final schema = await Schema.builder();
      for (final table in ['pulse_orders', 'jobs', 'failed_jobs']) {
        await schema.dropIfExists(table);
      }
      await schema.create('pulse_orders', (table) => table.id());
      addTearDown(() => app.run(() => schema.dropIfExists('pulse_orders')));
      await DB.transaction(() async {
        await DB.table('pulse_orders').insert({'id': 1});
        final data = await stats(app);
        expect((data['queues']! as List).single, containsPair('size', null));
        await DB.table('pulse_orders').insert({'id': 2});
      });
      expect(await DB.table('pulse_orders').count(), 2, reason: 'committed');
    });
  });

  test(
    "a queue read whose error ended the application's transaction "
    '(MySQL with innodb_rollback_on_timeout) reaches the application',
    () async {
      if (!(databaseUrl ?? '').startsWith('mysql')) {
        markTestSkipped('MySQL rolls back a whole transaction on a lock wait');
        return;
      }
      final app = await server(
        fresh: true,
        env: {'QUEUE_CONNECTION': 'database'},
      );
      if (!await rollsBackOnTimeout(app)) {
        return;
      }
      await app.run(() async {
        final schema = await Schema.builder();
        for (final table in [
          'pulse_orders',
          'jobs',
          'job_batches',
          'failed_jobs',
        ]) {
          await schema.dropIfExists(table);
        }
        await const CreateJobsTable().up(schema);
        await schema.create('pulse_orders', (table) => table.id());
        addTearDown(
          () => app.run(() async {
            for (final table in [
              'pulse_orders',
              'jobs',
              'job_batches',
              'failed_jobs',
            ]) {
              await schema.dropIfExists(table);
            }
          }),
        );
        await DB.table('jobs').insert({
          'queue': 'default',
          'payload': '{}',
          'attempts': 0,
          'available_at': 0,
          'created_at': 0,
        });
        final reported = <Object>[];
        app.container.make<ExceptionHandler>().report<Object>(
          (error, stack, _) => reported.add(error),
        );
        int? status;
        var committed = false;
        await whileLocked(
          app,
          // Locks the rows in the queue index too, which the count reads.
          ['DELETE FROM jobs'],
          hold: const Duration(seconds: 4),
          () => expectLater(
            DB.transaction(() async {
              await DB.statement('SET SESSION innodb_lock_wait_timeout = 1');
              await DB.table('pulse_orders').insert({'id': 1});
              await DB.manager.afterCommit(() => committed = true);
              status = (await app.handle(
                Request.fake(path: '/pulse/api/stats?period=1h'),
              )).status;
            }),
            throwsStateError,
          ),
        );
        expect(committed, isFalse);
        // The dashboard did not answer with its fallback.
        expect(status, 500);
        expect(reported, contains(isA<PulseTransactionEndedException>()));
        expect(await DB.table('pulse_orders').count(), 0);
      });
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test('a dashboard read inside a transaction of the application, without '
      'the Pulse tables, leaves that transaction usable', () async {
    final app = await server();
    await app.run(() async {
      final schema = await Schema.builder();
      for (final table in CreatePulseTables.tables) {
        await schema.dropIfExists(table);
      }
      await schema.dropIfExists('pulse_probe');
      await schema.create('pulse_probe', (table) => table.id());
      expect(await get(app, '/api/users/1'), 200);
      await DB.transaction(() async {
        final reports = await Pulse.reports(app.container);
        expect(reports, hasLength(1), reason: "this isolate's own");
        // On PostgreSQL a failed statement would have ended it.
        await DB.table('pulse_probe').insert({'id': 1});
        expect(await DB.table('pulse_probe').count(), 1);
      });
      await schema.drop('pulse_probe');
    });
  });

  test('whether a read left the transaction usable is asked of the '
      "transaction, not of a query: a query listener that throws does not "
      "end the application's transaction", () async {
    final app = await server();
    await app.run(() async {
      final schema = await Schema.builder();
      for (final table in CreatePulseTables.tables) {
        await schema.dropIfExists(table);
      }
      await schema.dropIfExists('pulse_probe');
      await schema.create('pulse_probe', (table) => table.id());
      addTearDown(() => app.run(() => schema.dropIfExists('pulse_probe')));
      expect(await get(app, '/api/users/1'), 200);
      final probes = <String>[];
      DB.manager.listen((query) {
        if (query.sql.trim().toUpperCase() == 'SELECT 1') {
          probes.add(query.sql);
          throw StateError('a listener of the application failed');
        }
      });
      await DB.transaction(() async {
        // Fails: the Pulse tables are gone; the dashboard shows this
        // isolate alone, and the transaction goes on.
        expect(await Pulse.reports(app.container), hasLength(1));
        await DB.table('pulse_probe').insert({'id': 1});
      });
      expect(await DB.table('pulse_probe').count(), 1, reason: 'committed');
      expect(probes, isEmpty);
    });
  });

  if ((databaseUrl ?? '').startsWith('postgres')) {
    test('an already aborted transaction cannot establish the dashboard '
        'savepoint', () async {
      final app = await server(fresh: true);
      await app.run(() async {
        var committed = false;
        await expectLater(
          DB.transaction(() async {
            await DB.manager.afterCommit(() => committed = true);
            await expectLater(
              DB.select('SELECT 1 / 0'),
              throwsA(isA<QueryException>()),
            );
            await expectLater(
              Pulse.reports(app.container),
              throwsA(isA<PulseTransactionEndedException>()),
            );
          }),
          throwsStateError,
        );
        expect(committed, isFalse);
      });
    });
  }

  if ((databaseUrl ?? '').startsWith('mysql')) {
    for (final MapEntry(key: label, value: storage) in storages.entries) {
      test(
        'a dashboard deadlock retries the whole transaction ($label)',
        () async {
          final app = await server(
            fresh: true,
            storage: storage,
            // The reads of the storage take locks, as with FOR SHARE.
            env: {'DB_ISOLATION_LEVEL': 'SERIALIZABLE'},
          );
          // A row of this server for the other transaction to hold.
          expect(await get(app, '/api/users/1'), 200);
          await Pulse.reports(app.container);
          await app.run(() async {
            final schema = await Schema.builder();
            for (final name in ['pulse_orders', 'pulse_others']) {
              await schema.dropIfExists(name);
              await schema.create(name, (table) {
                table.id();
                table.integer('saved').defaultTo(0);
              });
              addTearDown(() => app.run(() => schema.dropIfExists(name)));
            }
            await DB.table('pulse_orders').insert({'id': 1});
            await DB.table('pulse_others').insert([
              for (var id = 1; id <= 50; id++) {'id': id},
            ]);
            final other = app.container.make<DatabaseManager>().forConnection(
              'other',
              ConnectionConfig.fromUrl(databaseUrl!),
            );
            addTearDown(other.closeAll);
            final ours = Completer<void>();
            final holding = Completer<void>();
            final theirs = other.transaction(() async {
              // The server ends the transaction that has written less.
              await other.statement('UPDATE pulse_others SET saved = 1');
              await other.statement(
                'UPDATE daravel_pulse_workers SET in_flight = in_flight + 1',
              );
              holding.complete();
              await ours.future;
              await other.statement('SELECT id FROM pulse_orders FOR UPDATE');
            });
            await holding.future;

            var attempts = 0;
            final callbacks = <String>[];
            final endings = <Object?>[];
            await DB.transaction(() async {
              final attempt = ++attempts;
              await DB.manager.afterCommit(
                () => callbacks.add('commit $attempt'),
              );
              DB.afterRollback(() => callbacks.add('rollback $attempt'));
              await DB.statement('UPDATE pulse_orders SET saved = saved + 1');
              await DB.table('pulse_orders').insert({'saved': attempt * 10});
              if (attempt > 1) {
                return;
              }
              ours.complete();
              try {
                await Pulse.reports(app.container);
              } on PulseTransactionEndedException catch (error) {
                endings.add(error.cause);
                rethrow;
              }
            }, attempts: 2);
            await theirs;

            // MariaDB has 1020 too, for a row changed since the snapshot.
            expect(endings.map((cause) => '$cause'), [contains('[1213]')]);
            expect(callbacks, ['rollback 1', 'commit 2']);
            expect(
              await DB.table('pulse_orders').orderBy('id').pluck('saved'),
              [1, 20],
              reason: 'the second attempt alone',
            );
          });
        },
        timeout: const Timeout(Duration(seconds: 60)),
      );
    }

    test('a storage that ends the transaction with a ROLLBACK of its own: it '
        'is not run again, also when the error is a deadlock', () async {
      final deadlock = QueryException(
        'sqlite', // The name of the default connection, whatever DB_URL says.
        'SELECT ...',
        const [],
        const MySQLServerException('Deadlock', 1213),
      );
      final app = await server(
        storage: (_) => _EndsTransaction(swallow: false, failure: deadlock),
      );
      await app.run(() async {
        var attempts = 0;
        final callbacks = <String>[];
        await expectLater(
          DB.transaction(() async {
            final attempt = ++attempts;
            await DB.manager.afterCommit(
              () => callbacks.add('commit $attempt'),
            );
            DB.afterRollback(() => callbacks.add('rollback $attempt'));
            await Pulse.reports(app.container);
          }, attempts: 2),
          throwsA(
            isA<PulseTransactionEndedException>().having(
              (error) => error.cause,
              'cause',
              same(deadlock),
            ),
          ),
        );
        expect(callbacks, ['rollback 1']);
      });
    });
  }

  if (databaseUrl == null) {
    test('a dashboard read that finds SQLite busy leaves the transaction '
        'open: it goes on, and is not run again', () async {
      final storage = _Busy();
      final app = await server(storage: (_) => storage);
      await app.run(() async {
        final schema = await Schema.builder();
        await schema.create('pulse_orders', (table) {
          table.id();
          table.integer('attempt');
        });
        var attempts = 0;
        final callbacks = <String>[];
        await DB.transaction(() async {
          final attempt = ++attempts;
          await DB.manager.afterCommit(() => callbacks.add('commit $attempt'));
          DB.afterRollback(() => callbacks.add('rollback $attempt'));
          await DB.table('pulse_orders').insert({'attempt': attempt});
          expect(
            await Pulse.reports(app.container),
            hasLength(1),
            reason: "this isolate's own",
          );
        }, attempts: 2);
        expect(storage.reads, 1);
        expect(callbacks, ['commit 1']);
        expect(await DB.table('pulse_orders').pluck('attempt'), [1]);
      });
    });
  }

  for (final swallow in [false, true]) {
    test(
      'a read that ended the transaction of the application throws '
      'PulseTransactionEndedException, with what ended it '
      '(${swallow ? 'a storage that swallows the error' : 'its error'})',
      () async {
        final storage = _EndsTransaction(swallow: swallow);
        final app = await server(storage: (_) => storage);
        expect(await get(app, '/api/users/1'), 200);
        await app.run(() async {
          final schema = await Schema.builder();
          await schema.dropIfExists('pulse_probe');
          await schema.create('pulse_probe', (table) => table.id());
          addTearDown(() => app.run(() => schema.dropIfExists('pulse_probe')));
          var committed = false;
          try {
            await DB.transaction(() async {
              await DB.table('pulse_probe').insert({'id': 1});
              await DB.manager.afterCommit(() => committed = true);
              await Pulse.reports(app.container);
            });
            fail('the read should have ended the transaction');
          } on PulseTransactionEndedException catch (error, stack) {
            expect(error.connections, [DB.manager.config.defaultConnection]);
            if (!swallow) {
              expect(error.cause, same(storage.failure));
              expect(stack.toString(), contains('_EndsTransaction.reports'));
            }
          }
          expect(committed, isFalse);
          expect(await DB.table('pulse_probe').count(), 0);
        });
      },
    );
  }

  test('a failing queue factory is resolved only once per size read', () async {
    final app = await server(env: {'QUEUE_CONNECTION': 'flaky'});
    final queues = app.container.make<QueueManager>();
    var calls = 0;
    queues.extend('flaky', () {
      if (++calls == 1) {
        throw StateError('unavailable');
      }
      return DatabaseQueue(app.container.make<DatabaseManager>());
    });
    await app.run(() async {
      final data = await DB.transaction(() => stats(app));
      expect((data['queues']! as List).single, containsPair('size', null));
      expect(calls, 1);
    });
  });

  test("a queue read that does not use the transaction's connection keeps "
      "the dashboard's deadline, inside a transaction too", () async {
    final app = await server(env: {'QUEUE_CONNECTION': 'hung'});
    app.container.make<QueueManager>().extend('hung', _HungQueue.new);
    expect(await get(app, '/api/users/1'), 200);
    await app.run(() async {
      for (final inTransaction in [false, true]) {
        final watch = Stopwatch()..start();
        Future<Map<String, Object?>> read() => stats(app);
        final data = inTransaction ? await DB.transaction(read) : await read();
        expect(
          (data['queues']! as List).single,
          containsPair('size', null),
          reason: 'in a transaction: $inTransaction',
        );
        expect(watch.elapsed, lessThan(const Duration(seconds: 12)));
        // The deadline ended it, not something else.
        expect(
          watch.elapsed,
          greaterThanOrEqualTo(const Duration(milliseconds: 4500)),
        );
      }
    });
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a queue driver of the application, here around the database '
      "queue, is read in a savepoint of the application's transaction, "
      'without the deadline', () async {
    final app = await server(env: {'QUEUE_CONNECTION': 'wrapped'});
    app.container.make<QueueManager>().extend(
      'wrapped',
      () => _SlowWrapper(app.container.make<QueueManager>(), 'database'),
    );
    expect(await get(app, '/api/users/1'), 200);
    await app.run(() async {
      final schema = await Schema.builder();
      for (final table in ['jobs', 'job_batches', 'failed_jobs']) {
        await schema.dropIfExists(table);
      }
      await const CreateJobsTable().up(schema);
      addTearDown(
        () => app.run(() async {
          for (final table in ['jobs', 'job_batches', 'failed_jobs']) {
            await schema.dropIfExists(table);
          }
        }),
      );
      _SlowWrapper.depths.clear();
      final data = await DB.transaction(() => stats(app));
      expect((data['queues']! as List).single, containsPair('size', 0));
      expect(_SlowWrapper.depths, [2], reason: 'a savepoint of it');
    });
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a write queued behind a running one does not start after the '
      "stop's deadline, and starts within it", () async {
    for (final afterStop in [false, true]) {
      late _HoldFirst holding;
      final app = await server(
        fresh: true,
        storage: (container) => holding = _HoldFirst(),
      );
      expect(await get(app, '/api/users/1'), 200);
      // The dashboard's write, held.
      await Pulse.reports(app.container);
      expect(holding.stores, 1);
      expect(await get(app, '/api/users/2'), 200);
      final stop = app.shutdown();
      apps.remove(app);
      if (afterStop) {
        await stop;
        holding.hold.complete();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(holding.stores, 1, reason: 'not after the deadline');
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        holding.hold.complete();
        await stop;
        expect(holding.stores, 2, reason: 'the last write, in time');
      }
    }
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a write asked for inside a transaction of the application is not '
      "that transaction's: it is stored", () async {
    late _Counting counting;
    final app = await server(
      fresh: true,
      // The publish timer does not write it meanwhile.
      env: {'PULSE_PUBLISH_SECONDS': '60'},
      storage: (container) => counting = _Counting(
        DatabasePulseStorage(container.make<DatabaseManager>()),
      ),
    );
    expect(await get(app, '/api/users/1'), 200);
    await app.run(() => DB.transaction(() => Pulse.reports(app.container)));
    // No query here: with a threshold of 0 each one is recorded.
    for (var i = 0; i < 50 && counting.written == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(counting.written, 1);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('changes given back are written by the publish timer, with nothing '
      'recorded since', () async {
    late _SkipOnce skipping;
    final app = await server(
      fresh: true,
      env: {...recordsNoQuery, 'PULSE_PUBLISH_SECONDS': '1'},
      storage: (container) => skipping = _SkipOnce(
        DatabasePulseStorage(container.make<DatabaseManager>()),
      ),
    );
    expect(await get(app, '/api/users/1'), 200);
    for (var i = 0; i < 40 && skipping.written == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(skipping.skipped, 1);
    expect(skipping.written, 1);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('the first writes of many recorders at once are all stored', () async {
    final app = await server(fresh: true, env: recordsNoQuery);
    await app.run(() async {
      final storage = App.make<PulseStorage>();
      final recorders = [
        for (var i = 0; i < 16; i++)
          PulseRecorder(worker: 'web-$i/isolate')..recordRequest(
            method: 'GET',
            route: '/x',
            status: 200,
            duration: Duration.zero,
            slow: true,
          ),
      ];
      final results = await Future.wait([
        for (final recorder in recorders) storage.store(recorder.takeChanges()),
      ]);
      expect(results, everyElement(isTrue));
      expect(await DB.table('daravel_pulse_workers').count(), 16);
      // And the next writes, of minutes and buckets not written yet: what
      // still deadlocks is tried again.
      for (var round = 1; round <= 3; round++) {
        Clock.fake(DateTime.now().add(PulseRecorder.bucket * round));
        for (final recorder in recorders) {
          recorder.recordRequest(
            method: 'GET',
            route: '/x',
            status: 200,
            duration: Duration.zero,
            slow: true,
          );
        }
        final next = await Future.wait([
          for (final recorder in recorders)
            storage.store(recorder.takeChanges()),
        ]);
        expect(next, everyElement(isTrue), reason: 'round $round');
      }
      expect(await DB.table('daravel_pulse_minutes').count(), 64);
    });
  }, timeout: const Timeout(Duration(seconds: 60)));

  test(
    'a prune leaves a server that wrote between its select and its delete',
    () async {
      final app = await server(fresh: true);
      await app.run(() async {
        final db = App.make<DatabaseManager>();
        Clock.fake(DateTime.now().toUtc());
        final storage = App.make<PulseStorage>();
        PulseRecorder recorder() => PulseRecorder(worker: 'web-3/isolate')
          ..recordRequest(
            method: 'GET',
            route: '/x',
            status: 200,
            duration: Duration.zero,
            slow: false,
          );
        // The first write prunes; the next one a minute later again.
        expect(await storage.store(recorder().takeChanges()), isTrue);
        final old = Clock.now()
            .subtract(const Duration(days: 4))
            .millisecondsSinceEpoch;
        await DB.table('daravel_pulse_workers').insert({
          'instance': 'back#3',
          'worker': 'back',
          'sequence': 1,
          'started_at': old,
          'reported_at': old,
          'requests_total': 1,
          'in_flight': 0,
        });
        Clock.travel(const Duration(minutes: 2));
        // The server writes again: its row is locked until the commit,
        // which comes once the prune has chosen the rows it deletes.
        final selected = Completer<void>();
        final writing = db.transaction(() async {
          await DB
              .table('daravel_pulse_workers')
              .where('instance', 'back#3')
              .update({'reported_at': Clock.now().millisecondsSinceEpoch});
          await selected.future;
        }, connection: null);
        db.listen((QueryExecuted query) {
          if (!selected.isCompleted &&
              query.sql.startsWith('SELECT') &&
              query.sql.contains('daravel_pulse_workers') &&
              query.sql.contains('LIMIT')) {
            selected.complete();
          }
        });
        // Its own connection: not the transaction's.
        await Zone.root.run(() => storage.store(recorder().takeChanges()));
        await writing;
        expect(selected.isCompleted, isTrue);
        expect(
          await DB
              .table('daravel_pulse_workers')
              .where('instance', 'back#3')
              .count(),
          1,
        );
      });
    },
    skip: databaseUrl == null ? 'needs row locks (PostgreSQL, MySQL)' : false,
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test('a chunk is deleted only while the lease is still held', () async {
    final app = await server(fresh: true, env: recordsNoQuery);
    await app.run(() async {
      final db = App.make<DatabaseManager>();
      Clock.fake(DateTime.now().toUtc());
      final recorder = PulseRecorder(worker: 'web-4/isolate')
        ..recordRequest(
          method: 'GET',
          route: '/x',
          status: 200,
          duration: Duration.zero,
          slow: false,
        );
      final old = Clock.now().subtract(const Duration(days: 3));
      await DB.table('daravel_pulse_minutes').insert([
        for (var i = 0; i < 600; i++)
          {
            'instance': 'gone#4',
            'minute': old.millisecondsSinceEpoch ~/ 60000 - i,
            'requests': 1,
            'errors': 0,
            'slow': 0,
            'micros': 1,
          },
      ]);
      var expired = false;
      db.listen((QueryExecuted query) {
        if (!expired &&
            query.sql.startsWith('SELECT') &&
            query.sql.contains('daravel_pulse_minutes') &&
            query.sql.contains('LIMIT')) {
          // The isolate stalls past its lease between the select and the
          // delete: another may have taken the lease and be pruning.
          expired = true;
          Clock.travel(const Duration(minutes: 2));
        }
      });
      expect(
        await App.make<PulseStorage>().store(recorder.takeChanges()),
        isTrue,
      );
      expect(expired, isTrue);
      expect(
        await DB
            .table('daravel_pulse_minutes')
            .where('instance', 'gone#4')
            .count(),
        600,
      );
    });
  });

  test('a group cut to fit keeps its key: the servers that saw it are one '
      'group on the dashboard', () async {
    final app = await server(fresh: true);
    await app.run(() async {
      final storage = App.make<PulseStorage>();
      final path = '/${'p' * 5000}';
      for (final drifts in [500, 2]) {
        final recorder = PulseRecorder(worker: 'web-$drifts/isolate')
          ..recordParityDrift(
            ShadowParityDrift(
              method: 'GET',
              path: path,
              drifts: [
                for (var i = 0; i < drifts; i++)
                  ShadowDrift('a.${'b' * 200}$i', 'missing_key'),
              ],
            ),
          );
        expect(await storage.store(recorder.takeChanges()), isTrue);
      }
      final snapshot = PulseSnapshot.build(
        await storage.reports(
          from: Clock.now().subtract(const Duration(hours: 1)),
        ),
        window: const Duration(hours: 1),
        now: Clock.now(),
      );
      final drifts = snapshot['parity_drifts']! as List;
      expect(drifts, hasLength(1));
      expect((drifts.single as Map)['count'], 2);
    });
  });

  test("the dashboard's cap keeps the newest buckets, whatever order they "
      'were written in', () async {
    final app = await server(fresh: true, env: recordsNoQuery);
    await app.run(() async {
      final now = Clock.now().millisecondsSinceEpoch;
      final bucket = PulseRecorder.bucket.inMilliseconds;
      final newest = now - now % bucket;
      Map<String, Object?> row(int at, int i) => {
        'instance': 'late#8',
        'bucket_at': at,
        'kind': 'queries',
        'data': jsonEncode({'key': 'k$i', 'count': 1, 'last_at': at}),
      };
      // The newest bucket first, then a catch-up of older ones.
      await DB.table('daravel_pulse_entries').insert([
        for (var i = 0; i < 10; i++) row(newest, i),
      ]);
      final older = [
        for (var i = 0; i < DatabasePulseStorage.maxEntriesPerKind; i++)
          row(newest - bucket * (1 + i % 20), i),
      ];
      for (var i = 0; i < older.length; i += 500) {
        await DB
            .table('daravel_pulse_entries')
            .insert(older.sublist(i, i + 500));
      }
      final reports = await App.make<PulseStorage>().reports(
        from: Clock.now().subtract(const Duration(hours: 24)),
      );
      final buckets = [
        for (final report in reports)
          for (final b in report['buckets']! as List) b as Map,
      ];
      final last = buckets.where((b) => b['at'] == newest).single;
      expect(last['queries'], hasLength(10));
    });
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('the instance columns fit a 768-byte index key, and the migration '
      'runs again over its tables', () async {
    final app = await server(fresh: true);
    await app.run(() async {
      final schema = await Schema.builder();
      for (final table in [
        'daravel_pulse_workers',
        'daravel_pulse_minutes',
        'daravel_pulse_entries',
      ]) {
        final instance = (await schema.getColumns(table))
            .firstWhere((column) => column.name == 'instance');
        if (instance.type.contains('(')) {
          expect(instance.type, contains('160'), reason: table);
        } else {
          // PostgreSQL names the type without its length.
          final rows = await DB.select(
            'SELECT character_maximum_length AS n FROM '
            'information_schema.columns WHERE table_name = ? AND '
            "column_name = 'instance'",
            [table],
          );
          expect('${rows.single['n']}', '160', reason: table);
        }
      }
      expect(
        PulseRecorder(worker: 'h' * 400).instance.length,
        lessThanOrEqualTo(160),
      );
      await const CreatePulseTables().up(schema);
    });
  });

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
      // migrate:fresh empties the default connection only: the tables of
      // the other one are still there.
      await App.make<Migrator>().fresh();
      for (final table in CreatePulseTables.tables) {
        expect(await pulse.hasTable(table), isTrue, reason: table);
      }
    });
  });

  test('PULSE_DB_CONNECTION= is the default connection', () async {
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'LOG_LEVEL': 'emergency',
          'PULSE_STORAGE_DRIVER': 'database',
          'PULSE_STORAGE_ALLOW_SQLITE': 'true',
          'PULSE_DB_CONNECTION': '',
        })
        .withPulse()
        .withMigrations(const [CreatePulseTables()])
        .create();
    await app.boot();
    apps.add(app);
    await app.run(() async {
      await App.make<Migrator>().run();
      final main = SchemaBuilder(await App.make<DatabaseManager>().executor());
      expect(await main.hasTable(CreatePulseTables.tables.first), isTrue);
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

/// A storage whose first write waits for [hold], counting the writes.
final class _HoldFirst implements PulseStorage {
  final Completer<void> hold = Completer<void>();
  int stores = 0;

  @override
  Future<bool> store(Map<String, Object?> changes) async {
    if (++stores == 1) {
      await hold.future;
    }
    return true;
  }

  @override
  Future<List<Map<String, Object?>>> reports({required DateTime from}) async =>
      const [];
}

/// A storage whose reads never end.
final class _HungRead implements PulseStorage {
  @override
  Future<bool> store(Map<String, Object?> changes) async => true;

  @override
  Future<List<Map<String, Object?>>> reports({required DateTime from}) =>
      Completer<List<Map<String, Object?>>>().future;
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

  /// The writes stored.
  int written = 0;

  @override
  Future<bool> store(Map<String, Object?> changes) async {
    if (skipped == 0 && (changes['minutes']! as List).isNotEmpty) {
      skipped++;
      return false;
    }
    final stored = await inner.store(changes);
    if (stored) {
      written++;
    }
    return stored;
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

  /// The writes stored.
  int written = 0;

  @override
  Future<bool> store(Map<String, Object?> changes) async {
    stores++;
    final stored = await inner.store(changes);
    if (stored) {
      written++;
    }
    return stored;
  }

  @override
  Future<List<Map<String, Object?>>> reports({required DateTime from}) =>
      inner.reports(from: from);
}

/// A wrapper that answers a read that failed with nothing.
final class _Swallowing implements PulseStorage {
  _Swallowing(this.inner);

  final PulseStorage inner;

  @override
  Future<bool> store(Map<String, Object?> changes) => inner.store(changes);

  @override
  Future<List<Map<String, Object?>>> reports({required DateTime from}) async {
    try {
      return await inner.reports(from: from);
    } on Object {
      return const [];
    }
  }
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

/// A storage whose read ends the application's transaction with a `ROLLBACK`
/// of its own, then fails or, with [swallow], answers nothing.
final class _EndsTransaction implements PulseStorage {
  _EndsTransaction({required this.swallow, Object? failure})
    : failure =
          failure ??
          StateError('deadlock: the server rolled the transaction back');

  final Object failure;

  final bool swallow;

  @override
  Future<bool> store(Map<String, Object?> changes) async => true;

  @override
  Future<List<Map<String, Object?>>> reports({required DateTime from}) async {
    await DB.statement('ROLLBACK');
    if (swallow) {
      return const [];
    }
    throw failure;
  }
}

/// A storage whose reads find SQLite busy, an error that
/// `DB.transaction(attempts:)` runs a transaction again for.
final class _Busy implements PulseStorage {
  int reads = 0;

  @override
  Future<bool> store(Map<String, Object?> changes) async => true;

  @override
  Future<List<Map<String, Object?>>> reports({required DateTime from}) async {
    reads++;
    throw SqliteException(extendedResultCode: 5, message: 'busy');
  }
}

/// A queue whose size never answers (an unreachable Redis): one that
/// keeps its jobs outside the database.
final class _HungQueue implements NonDatabaseQueueDriver {
  @override
  String get name => 'hung';

  @override
  StateScope get scope => StateScope.process;

  @override
  Future<int> size(String queue) => Completer<int>().future;

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('$invocation');
}

/// A queue of the application around the database queue, slower than
/// the dashboard's deadline.
final class _SlowWrapper implements QueueDriver {
  _SlowWrapper(this.queues, this.inner);

  final QueueManager queues;
  final String inner;

  /// The transaction depth each size read ran at.
  static final List<int> depths = [];

  @override
  String get name => 'wrapped';

  @override
  StateScope get scope => StateScope.process;

  @override
  Future<int> size(String queue) async {
    depths.add(DB.manager.transactionDepth);
    await Future<void>.delayed(const Duration(seconds: 6));
    return queues.connection(inner).size(queue);
  }

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('$invocation');
}
