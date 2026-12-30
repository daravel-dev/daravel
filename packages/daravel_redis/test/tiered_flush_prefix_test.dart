import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// `cache:clear` with `CACHE_STORE=tiered`, whose keys have `CACHE_PREFIX` as
/// it is on every version, without the `:` that the `redis` store puts behind
/// it up to Laravel 10.
void main() {
  for (final version in ['10', '12']) {
    group('COMPAT_LARAVEL_VERSION=$version', () {
      late TestRedis redis;
      late CacheRepository cache;

      setUp(() async {
        redis = await TestRedis.start();
        final base = Directory.systemTemp.createTempSync('daravel_tiered');
        final app = Application.configure(basePath: base.path)
            .withRedis()
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'REDIS_URL': redis.url,
              'CACHE_STORE': 'tiered',
              'CACHE_PREFIX': 'shop',
              'COMPAT_LARAVEL_VERSION': version,
            })
            .create();
        await app.boot();
        addTearDown(() async {
          await app.shutdown();
          base.deleteSync(recursive: true);
        });
        cache = app.container.make<CacheManager>().store();
      });

      test('a flush deletes the values', () async {
        await cache.put('price', 42);
        expect(await cache.get<int>('price'), 42);

        await cache.flush();

        expect(await cache.get<int>('price'), isNull);
      });

      test('a flush of the locks releases them', () async {
        final lock = cache.lock('import', ttl: const Duration(minutes: 5));
        expect(await lock.acquire(), isTrue);

        await (cache.store as LockFlushingCacheStore).flushLocks();

        final next = cache.lock('import', ttl: const Duration(minutes: 5));
        expect(await next.acquire(), isTrue);
      });
    });
  }
}
