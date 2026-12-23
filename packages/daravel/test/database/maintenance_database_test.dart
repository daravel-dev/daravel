@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/store_server.dart';

/// `APP_MAINTENANCE_DRIVER=cache` on the `database` store of a real server.
/// The rules themselves are tested on SQLite in
/// `test/http/maintenance_cache_driver_test.dart`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('maintenance (DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  group(
    'PostgreSQL',
    () => maintenanceDatabaseTests(StoreServer.postgres(url, 'maintenance')),
  );
}

/// The suite, for each server. `daravel_mysql/test/database_stores_test.dart`
/// runs it on MySQL and MariaDB.
void maintenanceDatabaseTests(StoreServer server) {
  server.prepare();

  Future<Application> boot({
    Map<String, String> env = const {},
    ServerProxy? proxy,
  }) => server.boot(
    env: {'APP_MAINTENANCE_DRIVER': 'cache', ...env},
    proxy: proxy,
    build: (builder) => builder.withRouting(
      apiPrefix: '',
      health: '/up',
      api: (r) => r.get('/ping', (_) => {'ok': true}),
    ),
  );

  Future<Response> get(Application app, String path, {String? cookie}) =>
      app.handle(
        Request.fake(
          path: path,
          headers: {'accept': 'application/json', 'cookie': ?cookie},
        ),
      );
  Future<int> status(Application app, [String path = '/ping']) async =>
      (await get(app, path)).status;

  /// Asks until [app] answers [expected]: it reads the state once a second,
  /// beside the requests.
  Future<void> until(Application app, int expected) async {
    final watch = Stopwatch()..start();
    while (await status(app) != expected) {
      if (watch.elapsed > const Duration(seconds: 5)) {
        fail('/ping does not answer $expected');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// Long enough for [app] to have read the state again.
  Future<void> readAgain(Application app) async {
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    await status(app);
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }

  Future<void> down(Application app, {String? secret, int? retry}) => app.run(
    () => app.maintenanceMode.activate(
      MaintenanceModeDriver.payload(secret: secret, retry: retry),
    ),
  );
  Future<bool> up(Application app) => app.run(app.maintenanceMode.deactivate);

  test(
    'down and up on one server reach the others, with the options',
    () async {
      final a = await boot();
      final b = await boot();
      expect((await status(a), await status(b)), (200, 200));
      await down(a, secret: 'preview-123', retry: 60);
      await until(b, 503);
      await until(a, 503);
      expect((await get(b, '/ping')).headers['retry-after'], '60');
      expect(await status(b, '/up'), 200, reason: 'health');
      final bypass = await get(b, '/preview-123');
      expect(bypass.status, 302);
      final cookie = bypass.headers.first('set-cookie')!.split(';').first;
      expect((await get(b, '/ping', cookie: cookie)).status, 200);

      expect(await up(b), isTrue);
      await until(a, 200);
      await until(b, 200);
      expect(await up(b), isFalse);
    },
  );

  test(
    'down on several servers at once is one of them, whole; so is up',
    () async {
      final apps = [for (var i = 0; i < 3; i++) await boot()];
      for (var round = 0; round < 10; round++) {
        await Future.wait([
          for (var i = 0; i < 12; i++)
            down(apps[i % 3], secret: 's$i', retry: i),
        ]);
        final state = (await apps.first.run(apps.first.maintenanceMode.read))!;
        expect(state['secret'], 's${state['retry']}');
        expect(await apps.last.run(() => DB.table('cache').count()), 1);
        await Future.wait([for (var i = 0; i < 12; i++) up(apps[i % 3])]);
        expect(await apps.last.run(apps.last.maintenanceMode.active), isFalse);
      }
    },
  );

  for (final (zone, env) in [
    ('the usual time zone', const <String, String>{}),
    if (server.otherZone.isNotEmpty) ('another time zone', server.otherZone),
  ]) {
    test('down does not end by itself, in $zone', () async {
      final app = await boot(env: env);
      await down(app);
      expect(
        await app.run(
          () => (Cache.store().store as PrunableCacheStore).pruneExpired(),
        ),
        0,
      );
      await until(app, 503);
      final end = await app.run(
        () async => (await DB.table('cache').first())!['expiration']! as num,
      );
      final left = DateTime.fromMillisecondsSinceEpoch(end.toInt() * 1000)
          .difference(DateTime.now());
      expect(left.inDays, greaterThan(365));
    });
  }

  for (final silent in [false, true]) {
    final how = silent ? 'does not answer' : 'is away';
    test('while the store $how a server that is down stays down, and one that '
        'is up stays up', () async {
      final proxy = await server.proxy();
      final app = await boot(
        proxy: proxy,
        env: const {'DB_QUERY_TIMEOUT': '1', 'DB_CONNECT_TIMEOUT': '1'},
      );
      void cut() => silent ? proxy.silent = true : proxy.away();
      void back() {
        // What stood still is lost, as after a network failure.
        proxy
          ..silent = false
          ..away()
          ..back();
      }

      final other = await boot();
      expect(await status(app), 200);
      cut();
      await down(other);
      await readAgain(app);
      expect(await status(app), 200);
      back();
      await until(app, 503);
      cut();
      await up(other);
      await readAgain(app);
      expect(await status(app), 503);
      back();
      await until(app, 200);
    });
  }

  test('a server that starts while the store is away is down until it can '
      'tell', () async {
    final proxy = await server.proxy();
    proxy.away();
    final app = await boot(proxy: proxy);
    expect(await status(app), 503);
    expect(await status(app, '/up'), 200, reason: 'health');
    await expectLater(down(app), throwsA(anything));
    await expectLater(up(app), throwsA(anything));
    await readAgain(app);
    expect(await status(app), 503);
    proxy.back();
    await until(app, 200);
  });

  test('options that are long or not ASCII come back whole', () async {
    final app = await boot();
    final payload = MaintenanceModeDriver.payload(
      secret: '\u015ei\u015fli-\u6771\u4eac-\u{1F375}-\u0000-\'"\\%',
      except: [
        for (var i = 0; i < 5000; i++) '/api/\u6771\u4eac/$i/*',
        '/\u{1F375}',
      ],
    );
    await app.run(() => app.maintenanceMode.activate(payload));
    expect(await app.run(app.maintenanceMode.read), payload);
    await until(app, 503);
    expect(await status(app, '/%F0%9F%8D%B5'), 404, reason: 'excepted');
    expect(await status(app, '/api/%E6%9D%B1%E4%BA%AC/4999/x'), 404);
    expect(await status(app, '/api/other'), 503);
  });

  test(
    'what Laravel wrote is read, and what nobody can read means down',
    () async {
      final app = await boot();
      const text =
          'a:3:{s:5:"retry";i:60;s:6:"secret";s:8:"\u6771\u4eac-1";'
          's:8:"template";s:3:"a\u0000b";}';
      Future<Map<String, Object?>?> read(String value) => app.run(() async {
        await DB.table('cache').delete();
        await DB.table('cache').insert({
          'key': 'daravel_cache_${CacheBasedMaintenanceMode.laravelKey}',
          'value': value,
          'expiration': 2147483647,
        });
        return app.maintenanceMode.read();
      });
      const options = {'retry': 60, 'secret': '\u6771\u4eac-1'};
      // With a NUL Laravel stores base64 in PostgreSQL.
      expect(await read(base64.encode(utf8.encode(text))), {
        ...options,
        'template': 'a\u0000b',
      });
      expect(
        await read('a:2:{s:5:"retry";i:60;s:6:"secret";s:8:"\u6771\u4eac-1";}'),
        options,
      );
      await until(app, 503);
      for (final value in ['', 'b:0;', '{"v":{"secret":"x"', '\u{1F375}']) {
        expect(await read(value), isEmpty, reason: value);
      }
      expect(await up(app), isTrue);
      expect(await app.run(() => DB.table('cache').count()), 0);
    },
  );

  test('down in a transaction counts once it committed, and not after a '
      'rollback', () async {
    final a = await boot();
    final b = await boot();
    final written = Completer<void>();
    final end = Completer<void>();
    final undone = a.run(
      () => DB.transaction(() async {
        await a.maintenanceMode.activate(MaintenanceModeDriver.payload());
        written.complete();
        await end.future;
        throw StateError('undone');
      }),
    );
    final expected = expectLater(undone, throwsStateError);
    await written.future;
    expect(await status(b), 200);
    end.complete();
    await expected;
    expect(await b.run(b.maintenanceMode.active), isFalse);
    await a.run(
      () => DB.transaction(
        () => a.maintenanceMode.activate(MaintenanceModeDriver.payload()),
      ),
    );
    await until(b, 503);
  });
}
