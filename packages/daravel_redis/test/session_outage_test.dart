import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// A session that Redis could not give is not an empty session: what needs
/// it answers 503, nothing is written over the stored one, and the browser
/// keeps its cookie, so everyone is still logged in once Redis is back.
void main() {
  late FakeRedis redis;
  late List<String> ran;

  setUp(() async {
    ran = [];
    redis = await FakeRedis.listen();
  });
  tearDown(() => redis.stop());

  final outages = <String, Future<void> Function()>{
    'refuses the port': () => redis.stop(),
    'accepts and drops connections': () async =>
        redis.mode = FakeRedisMode.dropping,
    'accepts connections and never answers': () async =>
        redis.mode = FakeRedisMode.silent,
  };

  Future<void> comeBack(String outage) async {
    if (outage == 'refuses the port') {
      await redis.start();
    }
    redis.mode = FakeRedisMode.up;
  }

  Future<Application> boot(
    Map<String, String> env, {
    Future<void> Function()? during,
  }) async {
    final base = Directory.systemTemp.createTempSync('daravel_session_outage');
    addTearDown(() => base.deleteSync(recursive: true));
    final app = Application.configure(basePath: base.path)
        .withRedis()
        .withSession()
        .withRouting(
          web: (router) {
            router
              ..get('/count', (request) {
                ran.add('count');
                return {'n': request.session.increment('n')};
              })
              ..post('/count', (request) {
                ran.add('post');
                return {'n': request.session.increment('n')};
              })
              ..get('/plain', (_) async {
                ran.add('plain');
                await during?.call();
                return 'plain';
              })
              ..get('/invalid', (request) async {
                await request.validate({'name': 'required'});
                return 'valid';
              });
            router
                .get('/poll', (r) => {'n': r.session.get<int>('n') ?? 0})
                .middleware(['session.read']);
          },
        )
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': ':memory:',
          'REDIS_URL': redis.url,
          'REDIS_COMMAND_TIMEOUT': '200ms',
          'SESSION_LOTTERY': '0,100',
          ...env,
        })
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  /// A browser: its cookies by name, updated by every answer.
  final cookies = <String, String>{};
  setUp(cookies.clear);

  Future<Response> send(
    Application app,
    String path, {
    String method = 'GET',
  }) async {
    final response = await app.handle(
      Request.fake(
        method: method,
        path: path,
        headers: {
          'accept': 'text/html',
          if (cookies.isNotEmpty)
            'cookie': [
              for (final MapEntry(:key, :value) in cookies.entries)
                '$key=$value',
            ].join('; '),
        },
      ),
    );
    for (final line in response.headers.all('set-cookie')) {
      final pair = line.split(';').first;
      final at = pair.indexOf('=');
      cookies[pair.substring(0, at)] = pair.substring(at + 1);
    }
    return response;
  }

  final drivers = {
    'redis': {'SESSION_DRIVER': 'redis'},
    'cache on redis': {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'redis'},
    'cache on tiered': {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'tiered'},
  };

  for (final MapEntry(key: driver, value: env) in drivers.entries) {
    for (final MapEntry(key: outage, value: takeAway) in outages.entries) {
      test('$driver, Redis $outage: 503 where the session is touched, no '
          'cookie, and the session is there afterwards', () async {
        final app = await boot(env);
        expect(await (await send(app, '/count')).bodyText(), '{"n":1}');
        expect(await (await send(app, '/count')).bodyText(), '{"n":2}');
        ran.clear();

        await takeAway();
        for (final (method, path) in [
          ('GET', '/count'),
          ('GET', '/poll'),
          ('POST', '/count'),
        ]) {
          final response = await send(app, path, method: method);
          expect(response.status, 503, reason: '$method $path');
          expect(response.headers.all('set-cookie'), isEmpty);
        }
        expect(ran, ['count'], reason: 'CSRF refuses the POST before it runs');

        await comeBack(outage);
        expect(await (await send(app, '/count')).bodyText(), '{"n":3}');
      });
    }

    test('$driver: a page that does not touch the session is served without '
        'one, and Redis coming back meanwhile does not get an empty '
        'session', () async {
      final app = await boot(env, during: () => redis.start());
      await send(app, '/count');
      final key = redis.keys.single;
      final stored = redis[key];

      await redis.stop();
      final response = await send(app, '/plain');
      expect(redis[key], stored);
      expect(redis.keys, [key]);
      expect(response.status, 200);
      expect(await response.bodyText(), 'plain');
      expect(response.headers.all('set-cookie'), isEmpty);
      expect(await (await send(app, '/count')).bodyText(), '{"n":2}');
    });
  }

  test(
    'a failed validation that cannot flash its errors answers 422',
    () async {
      final app = await boot(drivers['redis']!);
      await redis.stop();
      expect((await send(app, '/invalid')).status, 422);
    },
  );
}
