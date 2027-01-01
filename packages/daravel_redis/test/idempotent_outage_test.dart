import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// `RouteEntry.idempotent()` while Redis is away. Its cache takes a lost
/// connection for a miss, and to a repeated request a miss says "run it".
/// Values and locks are two connections (`REDIS_CACHE_LOCK_CONNECTION`), so
/// here they are two servers.
void main() {
  late FakeRedis values;
  late FakeRedis locks;

  setUp(() async {
    values = await FakeRedis.listen();
    locks = await FakeRedis.listen();
  });
  tearDown(() async {
    await values.stop();
    await locks.stop();
  });

  /// What takes a server away, by name.
  final outages = <String, Future<void> Function(FakeRedis)>{
    'refuses the port': (redis) => redis.stop(),
    'drops connections': (redis) async => redis.mode = FakeRedisMode.dropping,
    'never answers': (redis) async => redis.mode = FakeRedisMode.silent,
  };

  late int runs;

  Future<Application> boot(String store) async {
    runs = 0;
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withRedis()
        .withConfig<RedisConfig>((_) {
          RedisConnectionConfig to(FakeRedis redis) =>
              RedisConnectionConfig.fromUrl(redis.url).copyWith(
                commandTimeout: const Duration(milliseconds: 200),
                // Windows takes two seconds to refuse a connection.
                connectTimeout: const Duration(milliseconds: 500),
              );
          return RedisConfig(
            connections: {'default': to(locks), 'cache': to(values)},
          );
        })
        .withRouting(
          apiPrefix: '',
          api: (router) => router
              .post(
                '/orders',
                (_) => Response.json({'order': ++runs}, status: 201),
              )
              .idempotent(),
        )
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'CACHE_STORE': store,
        })
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  Future<Response> post(Application app, String key) => app.handle(
    Request.fake(
      method: 'POST',
      path: '/orders',
      json: const {'item': 'tea'},
      headers: {'idempotency-key': key},
    ),
  );

  for (final store in ['redis', 'tiered']) {
    for (final MapEntry(key: name, value: outage) in outages.entries) {
      test('CACHE_STORE=$store, the Redis of the values $name, the one of the '
          'locks works: a repeat and a new request are a 503', () async {
        final app = await boot(store);
        expect((await post(app, 'one')).status, 201);
        expect(values.keys, hasLength(1));
        await outage(values);
        for (final key in ['one', 'two']) {
          final watch = Stopwatch()..start();
          final response = await post(app, key);
          expect(response.status, 503);
          expect(response.headers['retry-after'], isIn(['1', '2', '3']));
          // One command of 200 ms, not one after another.
          expect(watch.elapsedMilliseconds, lessThan(1500));
        }
        expect(runs, 1);
      });
    }

    test('CACHE_STORE=$store, the Redis of the locks is gone: the stored '
        'answer, and a 503 for a new request', () async {
      final app = await boot(store);
      expect((await post(app, 'one')).status, 201);
      await locks.stop();
      final repeat = await post(app, 'one');
      expect(repeat.status, 201);
      expect(repeat.headers['idempotency-replayed'], 'true');
      expect((await post(app, 'two')).status, 503);
      expect(runs, 1);
    });
  }

  for (final MapEntry(key: name, value: to)
      in <String, String Function(String)>{
        'was cut off': (value) => value.substring(0, 60),
        'is of another program': (_) => 's:2:"hi";',
        'is a number': (_) => '5',
      }.entries) {
    test('a record that $name: a final 409, and the handler does not run '
        'again', () async {
      final app = await boot('redis');
      expect((await post(app, 'one')).status, 201);
      final client = RedisClient(RedisConnectionConfig.fromUrl(values.url));
      addTearDown(client.close);
      final key = values.keys.single;
      await client.set(key, to((await client.get(key))!));
      for (var i = 0; i < 2; i++) {
        final repeat = await post(app, 'one');
        expect((repeat.status, runs), (409, 1));
        expect(repeat.headers['idempotency-replayed'], 'true');
        expect(repeat.headers.has('retry-after'), isFalse);
      }
    });
  }
}
