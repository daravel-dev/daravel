import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// `getStrict` and `manyStrict` through every store of this package: a
/// Redis that is gone throws instead of looking like a missing key.
void main() {
  late FakeRedis redis;
  late RedisClient client;
  final lost = throwsA(isA<RedisConnectionException>());

  setUp(() async {
    redis = await FakeRedis.listen();
    client = RedisClient(RedisConnectionConfig.fromUrl(redis.url));
  });

  tearDown(() async {
    await client.close();
    await redis.stop();
  });

  test('get and many are misses with Redis down, getStrict and manyStrict '
      'throw: plain, prefixed, tagged and tiered', () async {
    final plain = RedisStore(client);
    final tiered = TieredStore(
      RedisStore(client, prefix: 'tiered:'),
      shared: plain,
    );
    final caches = {
      'redis': CacheRepository(plain, prefix: 'p_'),
      'redis tags': CacheRepository(plain, prefix: 'p_').tags(['a', 'b']),
      'tiered': CacheRepository(tiered, prefix: 'p_'),
      'tiered tags': CacheRepository(tiered, prefix: 'p_').tags(['a']),
    };
    for (final MapEntry(key: name, value: cache) in caches.entries) {
      await cache.put('k', 'v');
      expect(await cache.getStrict<String>('k'), 'v', reason: name);
      expect(await cache.getStrict<String>('none'), isNull, reason: name);
      expect(await cache.getStrict<String>('none', 'x'), 'x', reason: name);
      expect(await cache.manyStrict(['k', 'none']), {'k': 'v', 'none': null});
    }
    await redis.stop();
    for (final MapEntry(key: name, value: cache) in caches.entries) {
      await expectLater(cache.getStrict<String>('k'), lost, reason: name);
      await expectLater(cache.manyStrict(['k', 'l']), lost, reason: name);
    }
    for (final name in ['redis', 'redis tags', 'tiered']) {
      expect(await caches[name]!.get<String>('k'), isNull, reason: name);
      expect(await caches[name]!.many(['k']), {'k': null}, reason: name);
    }
  });
}
