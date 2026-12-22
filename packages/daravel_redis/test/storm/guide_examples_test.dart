import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// The samples of the testing page of the guide.
void main() {
  late Directory base;
  setUp(() {
    base = Directory.systemTemp.createTempSync('daravel_storm_guide');
    addTearDown(() => base.deleteSync(recursive: true));
  });

  Application createApp({String? basePath, Map<String, String>? env}) =>
      Application.configure(basePath: base.path)
          .withRedis()
          .withRouting(
            web: (router) {
              router
                ..get(
                  '/products',
                  (_) => Cache.remember(
                    'products',
                    const Duration(minutes: 5),
                    () => DB.select("select 'Tea' as name"),
                  ),
                )
                ..get('/orders', (_) => DB.select('select 1 as id'))
                ..post('/checkout', (_) async {
                  try {
                    final paid = await Http.timeout(100.milliseconds)
                        .post('https://api.pay.test/charges');
                    return {'paid': paid.successful};
                  } on ConnectionException {
                    return Response.json({'retry': true}, status: 503);
                  }
                });
            },
          )
          .withEnv(env ?? const {})
          .withLogLevel(LogLevel.emergency)
          .create();

  // #region storm-redis
  test('the shop goes on without its cache', () async {
    final redis = await TestRedis.start();
    final app = await bootTestApp(
      createApp,
      env: {'CACHE_STORE': 'redis', 'REDIS_URL': redis.url},
    );
    addTearDown(app.shutdown);
    final client = TestClient(app);

    final storm = await Storm.redisDown(redis);
    (await client.get('/products')).assertOk();

    await storm.end(); // Redis is back, and nobody restarted
    (await client.get('/products')).assertOk();
  });
  // #endregion storm-redis

  test('the others', () async {
    final redis = await TestRedis.start();
    final app = await bootTestApp(createApp, env: {'REDIS_URL': redis.url});
    addTearDown(app.shutdown);
    final client = TestClient(app);
    // #region storm-others
    final upstream = await Storm.hungUpstream(app, 'api.pay.test/*');
    (await client.post('/checkout')).assertStatus(503);
    expect(upstream.hits, 1);

    Storm.slowDatabase(app, 200.milliseconds);
    (await client.get('/orders')).assertOk();

    Storm.exhaustedPool(app);
    (await client.get('/orders')).assertStatus(503);
    // #endregion storm-others
  });
}
