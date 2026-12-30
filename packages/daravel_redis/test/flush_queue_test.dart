import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// What `cache:clear` takes with it when the cache and the queue are in one
/// database, as they are in a cluster.
void main() {
  test('a flush keeps to the prefix the keys were written with, `:` of '
      'Laravel 10 included', () async {
    final redis = await TestRedis.start();
    final client = RedisClient(RedisConnectionConfig.fromUrl(redis.url));
    addTearDown(client.close);
    final store = RedisStore(
      client,
      prefix: 'app:',
      flushPrefix: 'dar',
      laravelCompat: 10,
    );
    final cache = CacheRepository(store, prefix: 'dar');
    await cache.put('x', 42);
    await client.set('app:daravel:queue:{default}', 7);
    await client.set('app:daring', 8);

    await store.flush();

    expect(await cache.get<Object?>('x'), isNull);
    expect(await client.get('app:daravel:queue:{default}'), '7');
    expect(await client.get('app:daring'), '8');
  });

  test('a flush of the tiered store meets no key of the queue, whatever the '
      'prefix', () async {
    final redis = await TestRedis.start();
    final base = Directory.systemTemp.createTempSync('daravel_tiered_queue');
    final app = Application.configure(basePath: base.path).withRedis().withEnv({
      'APP_ENV': 'testing',
      'DB_DATABASE': ':memory:',
      'REDIS_URL': redis.url,
      'REDIS_CACHE_DB': '0',
      'CACHE_STORE': 'tiered',
      'CACHE_PREFIX': '',
      'QUEUE_CONNECTION': 'redis',
    }).create();
    await app.boot();
    addTearDown(() async {
      await app.shutdown();
      base.deleteSync(recursive: true);
    });
    final prefix = app.config.section<RedisConfig>().prefix;
    final client = app.container.make<RedisManager>().connection();
    final cache = app.container.make<CacheManager>().store();
    await cache.put('x', 42);
    await client.set('${prefix}daravel:queue:{default}', 7);

    await cache.flush();

    expect(await cache.get<Object?>('x'), isNull);
    expect(await client.get('${prefix}daravel:queue:{default}'), '7');
  });

  group('boot warns when a flush of the cache deletes queued jobs:', () {
    List<String> warnings(Map<String, String> env) {
      final all = Env.fromMap({'APP_NAME': 'shop', ...env});
      final config = ConfigRepository()
        ..register<AppConfig>(AppConfig.fromEnv(all))
        ..register<CacheConfig>(CacheConfig.fromEnv(all))
        ..register<QueueConfig>(QueueConfig.fromEnv(all))
        ..register<RedisConfig>(RedisConfig.fromEnv(all));
      return [
        for (final issue in RedisConfig.check(all, config))
          if (issue.message.contains('CACHE_PREFIX')) issue.message,
      ];
    }

    const both = {'CACHE_STORE': 'redis', 'QUEUE_CONNECTION': 'redis'};
    const together = {...both, 'REDIS_CACHE_DB': '0'};
    for (final (name, env, warned) in [
      ('no prefix, one database', {...together, 'CACHE_PREFIX': ''}, true),
      (
        'a prefix the queue keys begin with',
        {...together, 'CACHE_PREFIX': 'dar'},
        true,
      ),
      (
        'the keys of one queue as the prefix',
        {...together, 'CACHE_PREFIX': 'daravel:queue:{orders}'},
        true,
      ),
      (
        'no prefix, in a cluster',
        {
          ...both,
          'CACHE_PREFIX': '',
          'REDIS_MODE': 'cluster',
          'REDIS_NODES': '127.0.0.1:7000',
        },
        true,
      ),
      (
        'the namespace of Laravel 10',
        {
          ...together,
          'CACHE_PREFIX': 'daravel',
          'COMPAT_LARAVEL_VERSION': '10',
        },
        true,
      ),
      (
        'another namespace of Laravel 10',
        {...together, 'CACHE_PREFIX': 'dar', 'COMPAT_LARAVEL_VERSION': '10'},
        false,
      ),
      ('the default prefix', together, false),
      ('two databases', {...both, 'CACHE_PREFIX': ''}, false),
      (
        'jobs elsewhere',
        {...together, 'CACHE_PREFIX': '', 'QUEUE_CONNECTION': 'database'},
        false,
      ),
      (
        'the tiered store, whose values are after a name of their own',
        {...together, 'CACHE_PREFIX': '', 'CACHE_STORE': 'tiered'},
        false,
      ),
      (
        'a cache elsewhere',
        {...together, 'CACHE_PREFIX': '', 'CACHE_STORE': 'memory'},
        false,
      ),
    ]) {
      test('$name: ${warned ? 'a warning' : 'none'}', () {
        expect(warnings(env), hasLength(warned ? 1 : 0));
      });
    }
  });
}
