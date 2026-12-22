import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// `APP_MAINTENANCE_DRIVER=cache` in Redis: Redis going away does not bring
/// a site that is down back up, and does not take one that is up down.
void main() {
  late FakeRedis redis;

  setUp(() async => redis = await FakeRedis.listen());
  tearDown(() => redis.stop());

  final outages = <String, Future<void> Function()>{
    'refuses the port': () => redis.stop(),
    'accepts and drops connections': () async =>
        redis.mode = FakeRedisMode.dropping,
    'accepts connections and never answers': () async =>
        redis.mode = FakeRedisMode.silent,
  };

  Future<Application> boot(String store) async {
    final base = Directory.systemTemp.createTempSync('daravel_down_outage');
    addTearDown(() => base.deleteSync(recursive: true));
    final app = Application.configure(basePath: base.path)
        .withRedis()
        .withRouting(
          health: '/up',
          api: (router) => router.get('/ping', (_) => 'pong'),
        )
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'APP_MAINTENANCE_DRIVER': 'cache',
          'APP_MAINTENANCE_STORE': store,
          'REDIS_URL': redis.url,
          'REDIS_COMMAND_TIMEOUT': '200ms',
          // Windows takes two seconds to refuse a connection.
          'REDIS_CONNECT_TIMEOUT': '200ms',
        })
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  Future<int> status(Application app) async =>
      (await app.handle(Request.fake(path: '/api/ping'))).status;

  /// What [app] answers once it has read the store again: the request that
  /// finds the second over starts the read, and is answered from the last.
  Future<int> afterNextRead(Application app) async {
    await Future<void>.delayed(const Duration(milliseconds: 1050));
    await status(app);
    await Future<void>.delayed(const Duration(milliseconds: 350));
    return status(app);
  }

  for (final store in ['redis', 'tiered']) {
    for (final MapEntry(key: name, value: takeAway) in outages.entries) {
      test('$store, Redis $name: a site that is down stays down, one that is '
          'up stays up, and a server that starts meanwhile answers as '
          'down', () async {
        final up = await boot(store);
        expect(await status(up), 200);
        final down = await boot(store);
        await down.run(
          () => down.maintenanceMode.activate(MaintenanceModeDriver.payload()),
        );
        expect(await status(down), 503);

        await takeAway();
        expect(await afterNextRead(down), 503);
        expect(await afterNextRead(up), 200);
        expect(await status(await boot(store)), 503);
        // `dartisan up` prints what failed, not "already up".
        final lost = throwsA(isA<RedisConnectionException>());
        await expectLater(down.maintenanceMode.deactivate(), lost);
        await expectLater(down.maintenanceMode.active(), lost);
      });
    }
  }

  test('once Redis is back, `up` is seen again', () async {
    final app = await boot('redis');
    final mode = app.maintenanceMode;
    await mode.activate(MaintenanceModeDriver.payload());
    expect(await status(app), 503);
    await redis.stop();
    expect(await afterNextRead(app), 503);
    await redis.start();
    expect(await mode.deactivate(), isTrue);
    expect(await afterNextRead(app), 200);
  });

  test('a down that Laravel wrote under the key is honoured with its options, '
      'and one that cannot be read means down', () async {
    final app = await boot('redis');
    await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
    final key = redis.keys.single;
    final client = RedisClient(RedisConnectionConfig.fromUrl(redis.url));
    addTearDown(client.close);
    const laravel =
        'a:3:{s:5:"retry";i:60;s:6:"secret";s:11:"preview-123";'
        's:6:"status";i:503;}';
    await client.set(key, laravel);
    expect(await app.maintenanceMode.read(), {
      'retry': 60,
      'secret': 'preview-123',
      'status': 503,
    });
    await client.set(key, laravel.substring(0, 40));
    expect(await app.maintenanceMode.read(), isEmpty);
    expect(await afterNextRead(app), 503);
    expect(await app.maintenanceMode.deactivate(), isTrue);
    expect(redis.keys, isEmpty);
  });
}
