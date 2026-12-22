@Tags(['security'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import '../support/fake_redis.dart';

/// Whether a token is revoked cannot be told while Redis is down, so the
/// JWT guard answers 503: not the user (a revoked token admitted) and not
/// 401 (which makes clients throw a good token away).
void main() {
  late FakeRedis redis;

  setUp(() async => redis = await FakeRedis.listen());
  tearDown(() => redis.stop());

  /// What takes Redis away, by name.
  final outages = <String, Future<void> Function()>{
    'refuses the port': () => redis.stop(),
    'accepts and drops connections': () async =>
        redis.mode = FakeRedisMode.dropping,
    'accepts connections and never answers': () async =>
        redis.mode = FakeRedisMode.silent,
  };

  Future<Application> boot(String store) async {
    final base = Directory.systemTemp.createTempSync('daravel_jwt_outage');
    addTearDown(() => base.deleteSync(recursive: true));
    final app = Application.configure(basePath: base.path)
        .withRedis()
        .withAuth((auth) => auth.jwt<_User>('jwt', _Users()))
        .withRouting(
          api: (router) {
            router
                .get(
                  '/me',
                  (_) async => {'id': (await Auth.user())!.authIdentifier},
                )
                .middleware(['auth:jwt']);
            router.get('/open', (_) => 'ok');
            router.post('/logout', (request) async {
              await Auth.jwtGuard().invalidate(
                request.header('authorization')!.substring('Bearer '.length),
              );
              return Response.noContent();
            });
          },
        )
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': ':memory:',
          'CACHE_STORE': store,
          'REDIS_URL': redis.url,
          'REDIS_COMMAND_TIMEOUT': '200ms',
        })
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  Future<int> status(
    Application app,
    String path, [
    String? token,
    String method = 'GET',
  ]) async => (await app.handle(
    Request.fake(
      method: method,
      path: path,
      headers: {if (token != null) 'authorization': 'Bearer $token'},
    ),
  )).status;

  for (final store in ['redis', 'tiered']) {
    test('CACHE_STORE=$store: a logout Redis does not take is a 503, not a '
        '204 and not a 500, and works once it does', () async {
      final app = await boot(store);
      final token = await app.run(() => Auth.jwtGuard().issue(const _User(1)));
      await redis.stop();
      expect(await status(app, '/api/logout', token, 'POST'), 503);
      await redis.start();
      expect(await status(app, '/api/me', token), 200);
      // A replica takes no writes, and its reads work.
      redis.answer = (args, _) => args.first.toUpperCase() == 'SET'
          ? "-READONLY You can't write against a read only replica."
          : null;
      expect(await status(app, '/api/logout', token, 'POST'), 503);
      redis.answer = null;
      expect(await status(app, '/api/logout', token, 'POST'), 204);
      expect(await status(app, '/api/me', token), 401);
    });

    for (final name in outages.keys) {
      test('CACHE_STORE=$store, Redis $name: a revoked token gets 503, and '
          'so does a good one; a request without a token and a route '
          'without auth go on', () async {
        final app = await boot(store);
        final (revoked, good) = await app.run(() async {
          final guard = Auth.jwtGuard();
          final revoked = await guard.issue(const _User(1));
          await guard.invalidate(revoked);
          return (revoked, await guard.issue(const _User(2)));
        });
        expect(await status(app, '/api/me', revoked), 401);
        expect(await status(app, '/api/me', good), 200);

        await outages[name]!();
        expect(await status(app, '/api/me', revoked), 503);
        expect(await status(app, '/api/me', good), 503);
        expect(await status(app, '/api/me'), 401);
        expect(await status(app, '/api/open'), 200);

        if (name == 'refuses the port') {
          await redis.start();
          expect(await status(app, '/api/me', revoked), 401);
          expect(await status(app, '/api/me', good), 200);
        }
      });
    }
  }
}

final class _User implements Authenticatable {
  const _User(this.authIdentifier);

  @override
  final Object authIdentifier;

  @override
  String get authIdentifierName => 'id';

  @override
  String? get authPassword => null;

  @override
  String get authPasswordName => 'password';

  @override
  String? get rememberToken => null;
}

final class _Users implements UserProvider<_User> {
  @override
  Future<_User?> retrieveById(Object id) async => _User(id);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
