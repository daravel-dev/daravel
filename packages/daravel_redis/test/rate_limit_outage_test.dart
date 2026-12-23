import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

void main() {
  test('RateLimiter asked by hand without Redis: one error', () async {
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
      await expectLater(ask(), throwsA(isA<RedisConnectionException>()));
    }
  });
}
