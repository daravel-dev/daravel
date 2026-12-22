import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// Callers that miss a key together on the stores of this package: each
/// gets a value of its own, with the types the callback gave it, while
/// Redis answers and while it is gone. A read from the memory of the
/// `tiered` store is the object it keeps there.
void main() {
  late FakeRedis redis;
  late RedisClient client;

  setUp(() async {
    redis = await FakeRedis.listen();
    client = RedisClient(
      RedisConnectionConfig(
        port: redis.port,
        commandTimeout: const Duration(milliseconds: 300),
      ),
    );
  });

  tearDown(() async {
    await client.close();
    await redis.stop();
  });

  CacheRepository tiered() => CacheRepository(
    TieredStore(
      RedisStore(client, prefix: 'tiered:'),
      shared: RedisStore(client),
    ),
    prefix: 'p_',
  );

  final caches = <String, CacheRepository Function()>{
    'redis': () => CacheRepository(RedisStore(client), prefix: 'p_'),
    'redis, php serializer': () => CacheRepository(
      RedisStore(client, serializer: RedisSerializer.php),
      prefix: 'p_',
    ),
    'redis tags': () =>
        CacheRepository(RedisStore(client), prefix: 'p_').tags(['a', 'b']),
    'tiered': tiered,
    'tiered tags': () => tiered().tags(['a']),
  };

  for (final MapEntry(key: name, value: open) in caches.entries) {
    for (final up in [true, false]) {
      test('$name, Redis ${up ? 'up' : 'gone'}: what one caller changes no '
          'other caller sees', () async {
        final cache = open();
        await cache.put('warm', 1);
        if (!up) {
          await redis.stop();
        }
        var computed = 0;
        Future<List<Map<String, Object?>>> compute() async {
          computed++;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return [
            {'id': 1},
          ];
        }

        final ways = <String, Future<List<Map<String, Object?>>> Function()>{
          'remember': () =>
              cache.remember('remember', const Duration(minutes: 1), compute),
          'rememberForever': () => cache.rememberForever('forever', compute),
          'flexible': () => cache.flexible('flexible', (
            const Duration(minutes: 1),
            const Duration(minutes: 2),
          ), compute),
        };
        for (final MapEntry(key: way, value: call) in ways.entries) {
          computed = 0;
          final got = await Future.wait([
            for (var caller = 0; caller < 3; caller++)
              call().then((rows) {
                rows.first['id'] = 'changed by $caller';
                return rows..add({'caller': caller});
              }),
          ]);
          expect(computed, 1, reason: way);
          expect(got, [
            for (var caller = 0; caller < 3; caller++)
              [
                {'id': 'changed by $caller'},
                {'caller': caller},
              ],
          ], reason: way);
        }
      });
    }
  }
}
