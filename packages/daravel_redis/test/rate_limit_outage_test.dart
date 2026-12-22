import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// `CACHE_LIMITER=redis` with no Redis: a login limit without `failsClosed()`
/// holds on this server, for each e-mail address and client by itself.
void main() {
  test('five guesses a minute, not more and not none', () async {
    final app = Application.configure(basePath: '.')
        .withRedis()
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'CACHE_LIMITER': 'redis',
          'REDIS_URL': 'redis://127.0.0.1:1',
        })
        .withLogLevel(LogLevel.emergency)
        .withRateLimits(
          (limiter) => limiter.define(
            'login',
            (request) =>
                Limit.perMinute(5)
                    .by('${request.query['email']}|${request.ip}'),
          ),
        )
        .withRouting(
          api: (router) => router
              .get('/login', (_) => Response.json(const {}, status: 401))
              .middleware(['throttle:login']),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    Future<int> guess(String email) async => (await app.handle(
      Request.fake(path: '/api/login', query: {'email': email}),
    )).status;

    expect(
      [for (var i = 0; i < 7; i++) await guess('ann')],
      [401, 401, 401, 401, 401, 429, 429],
    );
    expect(await guess('bob'), 401);
  });

  test('RateLimiter asked by hand without Redis: one error, a 503', () async {
    final client = RedisClient(
      RedisConnectionConfig.fromUrl('redis://127.0.0.1:1'),
    );
    addTearDown(client.close);
    final limiter = RateLimiter(
      store: CacheRateLimitStore(() => RedisStore(client)),
    );
    const minute = Duration(minutes: 1);
    for (final ask in [
      () => limiter.tooManyAttempts('ann', 5, minute),
      () => limiter.attempts('ann', minute),
      () => limiter.remaining('ann', 5, minute),
      () => limiter.availableIn('ann', 5, minute),
    ]) {
      await expectLater(ask(), throwsA(isA<CacheUnreachableException>()));
    }
  });
}
