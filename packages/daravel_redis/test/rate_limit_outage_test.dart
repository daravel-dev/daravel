import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../../daravel/test/support/side_by_side.dart';

/// `CACHE_LIMITER=redis` with no Redis: a login limit without `failsClosed()`
/// holds on this server, for each e-mail address and client by itself.
///
/// Windows takes two seconds to refuse a connection, and each case asks for a
/// dozen: more than the 30 s of a test when the machine is busy.
void main() => sideBySide(
  'a limiter while Redis is away',
  limit: const Duration(minutes: 1),
  outages,
);

void outages(Cases cases) {
  final Cases(:test) = cases;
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
    // Asked by hand, with the key the middleware counts.
    final limiter = app.container.make<RateLimiter>();
    const minute = Duration(minutes: 1);
    final ip = Request.fake(path: '/').ip;
    expect(await limiter.tooManyAttempts('login:ann|$ip', 5, minute), isTrue);
    expect(await limiter.attempts('login:bob|$ip', minute), 1);
  });

  for (final tiered in [false, true]) {
    test('${tiered ? 'tiered' : 'redis'}: a limiter asked by hand while Redis '
        'goes away and comes back', () async {
      final redis = await TestRedis.start();
      final client = RedisClient(RedisConnectionConfig.fromUrl(redis.url));
      addTearDown(client.close);
      final store = RedisStore(client);
      final errors = <Object>[];
      final limiter = RateLimiter(
        store: CacheRateLimitStore(
          () => tiered
              ? TieredStore(
                  RedisStore(client, prefix: 'tiered:'),
                  shared: store,
                )
              : store,
          onError: errors.add,
        ),
      );
      const minute = Duration(minutes: 1);
      await limiter.attempt('ann', 5, minute);
      await limiter.attempt('ann', 5, minute);
      expect(await limiter.attempts('ann', minute), 2);

      final storm = await Storm.redisDown(redis);
      // Windows takes two seconds to say that a port refuses.
      final asking = Stopwatch()..start();
      var checked = 0;
      for (var i = 0; i < 8; i++) {
        if (!await limiter.tooManyAttempts('ann', 5, minute)) {
          checked++;
          await limiter.attempt('ann', 5, minute);
        }
      }
      expect(checked, 5);
      final left = await limiter.availableIn('ann', 5, minute);
      expect(left, greaterThan(const Duration(seconds: 50) - asking.elapsed));
      expect(errors, everyElement(isA<CacheUnreachableException>()));

      await storm.end();
      expect(await limiter.attempts('ann', minute), 2);
    });
  }

  test('failing closed, a limiter asked by hand without Redis: one error, a '
      '503', () async {
    final client = RedisClient(
      RedisConnectionConfig.fromUrl('redis://127.0.0.1:1'),
    );
    addTearDown(client.close);
    final limiter = RateLimiter(
      store: CacheRateLimitStore(() => RedisStore(client), failClosed: true),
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
