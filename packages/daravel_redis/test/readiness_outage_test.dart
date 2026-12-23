import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// What `/up/ready` says while Redis is gone: a load balancer that takes
/// every instance out at once does not help an application that can answer
/// without Redis, and one that cannot is taken out.
void main() {
  late FakeRedis redis;

  setUp(() async => redis = await FakeRedis.listen());
  tearDown(() => redis.stop());

  Future<Application> boot(
    Map<String, String> env, {
    bool session = false,
    bool jwt = false,
    FakeRedis? cache,
  }) async {
    final base = Directory.systemTemp.createTempSync('daravel_ready_outage');
    addTearDown(() => base.deleteSync(recursive: true));
    var builder = Application.configure(basePath: base.path).withRedis();
    if (session) {
      builder = builder.withSession();
    }
    if (jwt) {
      builder = builder.withAuth((auth) => auth.jwt<_User>('jwt', _Users()));
    }
    if (cache != null) {
      // The `cache` connection on a server of its own.
      builder = builder.withConfig<RedisConfig>((env) {
        RedisConfig read(FakeRedis redis) =>
            RedisConfig.fromEnv(env.overriddenBy({'REDIS_URL': redis.url}));
        return RedisConfig(
          connections: {
            'default': read(redis).connection(),
            'cache': read(cache).connection('cache'),
          },
          healthCritical: read(redis).healthCritical,
        );
      });
    }
    final app = builder
        .withRouting(api: (router) => router.get('/open', (_) => 'ok'))
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': ':memory:',
          'REDIS_URL': redis.url,
          'REDIS_COMMAND_TIMEOUT': '200ms',
          'METRICS_ENABLED': 'true',
          ...env,
        })
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  /// A probe, past the second for which the last one answers.
  Future<(int, Map<String, Object?>)> probe(Application app) async {
    await Future<void>.delayed(
      Application.readinessCacheTtl + const Duration(milliseconds: 50),
    );
    final response = await app.handle(Request.fake(path: '/up/ready'));
    return (
      response.status,
      jsonDecode(await response.bodyText()) as Map<String, Object?>,
    );
  }

  /// The same checks without the wait: what the next probe would answer.
  Future<({bool healthy, Map<String, Object?> body})> run(Application app) =>
      app.run(() => app.healthChecker.run());

  Map<String, Object?> check(Map<String, Object?> body, String name) =>
      (body['checks']! as Map)[name]! as Map<String, Object?>;

  for (final store in ['redis', 'tiered']) {
    test('CACHE_STORE=$store alone: 200, status degraded, both checks '
        'reported and on /metrics', () async {
      final app = await boot({'CACHE_STORE': store});
      expect((await probe(app)).$1, 200);
      await redis.stop();
      final (status, body) = await probe(app);
      expect(status, 200);
      expect(body['status'], 'degraded');
      for (final name in ['redis', 'cache']) {
        expect(check(body, name)['ok'], isFalse, reason: name);
        expect(check(body, name)['critical'], isFalse, reason: name);
      }
      expect(check(body, 'database').containsKey('critical'), isFalse);
      final metrics = await (await app.handle(Request.fake(path: '/metrics')))
          .bodyText();
      expect(
        metrics,
        matches(
          RegExp(r'health_check_up\{check="redis".*critical="false".*\} 0'),
        ),
      );
      expect(
        metrics,
        matches(
          RegExp(r'health_check_up\{check="database".*critical="true".*\} 1'),
        ),
      );
      await redis.start();
      expect((await probe(app)).$2['status'], 'ok');
    });
  }

  test('a server that has not reached Redis yet is not ready: a wrong '
      'REDIS_URL must not pass a deployment', () async {
    await redis.stop();
    final app = await boot({'CACHE_STORE': 'redis'});
    final (status, body) = await probe(app);
    expect(status, 503);
    expect(body['status'], 'failing');
    await redis.start();
    expect((await probe(app)).$1, 200);
  });

  group('critical, not ready:', () {
    final cases = <String, (Map<String, String>, bool session, bool jwt)>{
      'SESSION_DRIVER=redis': ({'SESSION_DRIVER': 'redis'}, true, false),
      'SESSION_DRIVER=cache on redis': (
        {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'redis'},
        true,
        false,
      ),
      'SESSION_DRIVER=cache on CACHE_STORE=tiered': (
        {'SESSION_DRIVER': 'cache', 'CACHE_STORE': 'tiered'},
        true,
        false,
      ),
      'a JWT guard with CACHE_STORE=redis': (
        {'CACHE_STORE': 'redis'},
        false,
        true,
      ),
      'REDIS_HEALTH_CRITICAL=true': (
        {'REDIS_HEALTH_CRITICAL': 'true'},
        false,
        false,
      ),
    };
    for (final MapEntry(key: name, value: (env, session, jwt))
        in cases.entries) {
      test(name, () async {
        final app = await boot(env, session: session, jwt: jwt);
        expect((await run(app)).healthy, isTrue);
        await redis.stop();
        final (:healthy, :body) = await run(app);
        expect(healthy, isFalse);
        expect(body['status'], 'failing');
        expect(check(body, 'redis').containsKey('critical'), isFalse);
      });
    }
  });

  group('the cache connection on a server of its own, which is down:', () {
    final cases =
        <String, (Map<String, String>, {bool session, bool jwt, bool ready})>{
          'SESSION_DRIVER=cache on redis': (
            {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'redis'},
            session: true,
            jwt: false,
            ready: false,
          ),
          'SESSION_DRIVER=cache on CACHE_STORE=tiered': (
            {'SESSION_DRIVER': 'cache', 'CACHE_STORE': 'tiered'},
            session: true,
            jwt: false,
            ready: false,
          ),
          'SESSION_DRIVER=redis with SESSION_CONNECTION=cache': (
            {'SESSION_DRIVER': 'redis', 'SESSION_CONNECTION': 'cache'},
            session: true,
            jwt: false,
            ready: false,
          ),
          'a JWT guard with CACHE_STORE=redis': (
            {'CACHE_STORE': 'redis'},
            session: false,
            jwt: true,
            ready: false,
          ),
          'a cache alone stays ready': (
            {'CACHE_STORE': 'redis'},
            session: false,
            jwt: false,
            ready: true,
          ),
          'a cache beside sessions on the default connection stays ready': (
            {'CACHE_STORE': 'redis', 'SESSION_DRIVER': 'redis'},
            session: true,
            jwt: false,
            ready: true,
          ),
          'REDIS_HEALTH_CRITICAL=false stays ready': (
            {
              'SESSION_DRIVER': 'cache',
              'SESSION_STORE': 'redis',
              'REDIS_HEALTH_CRITICAL': 'false',
            },
            session: true,
            jwt: false,
            ready: true,
          ),
        };
    for (final MapEntry(key: name, value: (env, :session, :jwt, :ready))
        in cases.entries) {
      test(name, () async {
        final cache = await FakeRedis.listen();
        addTearDown(cache.stop);
        final app = await boot(env, session: session, jwt: jwt, cache: cache);
        expect((await run(app)).healthy, isTrue);
        await cache.stop();
        final (:healthy, :body) = await run(app);
        expect(healthy, ready, reason: '$body');
        await cache.start();
        expect((await run(app)).body['status'], 'ok');
      });
    }
  });

  group('not critical, ready:', () {
    final cases = <String, (Map<String, String>, bool session, bool jwt)>{
      'sessions in files': ({'SESSION_DRIVER': 'file'}, true, false),
      'a JWT guard whose denylist is not in Redis': (const {}, false, true),
      'QUEUE_CONNECTION=redis': ({'QUEUE_CONNECTION': 'redis'}, false, false),
      'REDIS_HEALTH_CRITICAL=false over SESSION_DRIVER=redis': (
        {'SESSION_DRIVER': 'redis', 'REDIS_HEALTH_CRITICAL': 'false'},
        true,
        false,
      ),
    };
    for (final MapEntry(key: name, value: (env, session, jwt))
        in cases.entries) {
      test(name, () async {
        final app = await boot(env, session: session, jwt: jwt);
        expect((await run(app)).healthy, isTrue);
        await redis.stop();
        final (:healthy, :body) = await run(app);
        expect(check(body, 'redis')['ok'], isFalse);
        expect(healthy, isTrue);
      });
    }
  });
}

final class _User implements Authenticatable {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Users implements UserProvider<_User> {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
