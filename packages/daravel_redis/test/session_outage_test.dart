import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// Whose session it is is not known while Redis is away: the visitor is not
/// taken for a guest, and the session is still there afterwards.
void main() {
  late FakeRedis redis;
  setUp(() async => redis = await FakeRedis.listen());
  tearDown(() => redis.stop());

  final outages = <String, Future<void> Function()>{
    'refuses the port': () => redis.stop(),
    'drops connections': () async => redis.mode = FakeRedisMode.dropping,
    'never answers': () async => redis.mode = FakeRedisMode.silent,
  };
  for (final (driver, env) in [
    ('redis', {'SESSION_DRIVER': 'redis'}),
    ('cache on redis', {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'redis'}),
    ('cache on tiered', {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'tiered'}),
  ]) {
    for (final MapEntry(key: how, value: goAway) in outages.entries) {
      test('$driver, Redis $how', () async {
        final base = Directory.systemTemp.createTempSync('daravel_outage');
        addTearDown(() => base.deleteSync(recursive: true));
        final app = Application.configure(basePath: base.path)
            .withRedis()
            .withSession()
            .withAuth((auth) => auth.session<_User>('web', _Users()))
            .withRouting(
              web: (router) => router
                ..get('/login', (_) async {
                  await (Auth.guard('web') as SessionGuard<_User>).login(
                    const _User(7),
                  );
                  return 'in';
                })
                ..get('/me', (_) async => {'id': await Auth.id()})
                ..get('/page', (_) => 'page'),
            )
            .withEnv({
              'APP_ENV': 'testing',
              'APP_NAME': 'My App',
              'AUTH_GUARD': 'web',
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

        Future<Response> get(String path, [String? cookie]) =>
            app.handle(Request.fake(path: path, headers: {'cookie': ?cookie}));
        final cookie = (await get('/login')).headers
            .all('set-cookie')
            .firstWhere((line) => line.startsWith('my_app_session='))
            .split(';')
            .first;
        final id = redis.keys.toSet();

        await goAway();
        expect((await get('/me', cookie)).status, 503);
        final page = await get('/page', cookie);
        expect(page.status, 200);
        expect(page.headers.all('set-cookie'), isEmpty);

        if (how == 'refuses the port') {
          await redis.start();
        }
        redis.mode = FakeRedisMode.up;
        final me = await get('/me', cookie);
        expect(me.status, 200);
        expect(
          String.fromCharCodes((me.body as BytesBody).bytes),
          contains('7'),
        );
        expect(redis.keys.toSet(), id);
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
