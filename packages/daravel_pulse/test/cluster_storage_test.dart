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

  group('sqlite', storageTests);
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  if (pg != null && pg.isNotEmpty) {
    group('pgsql', () => storageTests(databaseUrl: pg), tags: 'integration');
  }
  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (mysql != null && mysql.isNotEmpty) {
    group('mysql', () => storageTests(databaseUrl: mysql), tags: 'integration');
  }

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
  Future<Application> server({bool fresh = false}) async {
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          if (databaseUrl == null)
            'DB_DATABASE': '${dir.path}/app.sqlite'
          else
            'DB_URL': databaseUrl,
          'LOG_LEVEL': 'emergency',
          'PULSE_STORAGE_DRIVER': 'database',
          'PULSE_SLOW_REQUESTS_THRESHOLD': '0',
          'PULSE_SLOW_QUERIES_THRESHOLD': '0',
        })
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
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
      // older write, arriving last, changes nothing.
      await storage.store(newer);
      await storage.store(older);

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
}
