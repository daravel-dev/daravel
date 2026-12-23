import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

/// `sessions.user_id` says whose session a row is ("log out my other
/// devices" deletes by it): also where the default guard is not the one that
/// logs in to the session, and while the user cannot be read.
void main() {
  late Application app;
  late Object? outage;
  late bool token;
  var defaultGuard = 'token';

  setUp(() async {
    outage = null;
    token = false;
    app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'APP_NAME': 'My App',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'database',
        })
        .withLogLevel(LogLevel.emergency)
        .withSession()
        .withMigrations(const [CreateSessionsTable()])
        .withAuth(
          (auth) => auth
            ..register(
              'token',
              ClosureGuard<_User>(
                name: 'token',
                resolver: (request) {
                  if (outage case final error?) {
                    throw error;
                  }
                  return token ? (_User()..setAttr('id', 9)) : null;
                },
              ),
            )
            ..session<_User>('web', _Users())
            ..session<_User>('admin', _Users())
            ..shouldUse(defaultGuard),
        )
        .withRouting(
          webMiddleware: const ['session'],
          web: (router) => router
            ..get('/', (_) => 'home')
            ..get('/login', (_) async {
              await (Auth.guard('web') as StatefulGuard<_User>).login(
                _User()..setAttr('id', 7),
              );
              return 'in';
            })
            ..get('/login-admin', (_) async {
              await (Auth.guard('admin') as StatefulGuard<_User>).login(
                _User()..setAttr('id', 7),
              );
              return 'in';
            })
            ..get('/logout', (_) async {
              await (Auth.guard('web') as StatefulGuard<_User>).logout();
              return 'out';
            }),
        )
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });
  tearDown(() => app.shutdown());

  Future<String> send(String path, [String cookie = '']) async {
    final response = await app.handle(
      Request.fake(path: path, headers: {'cookie': cookie}),
    );
    expect(response.status, 200);
    return response.headers.all('set-cookie').single.split(';').first;
  }

  Future<Object?> owner() async =>
      (await app.run(() => DB.table('sessions').get())).single['user_id'];

  test('the user of a session guard that is not the default one', () async {
    var cookie = await send('/login');
    expect(await owner(), 7);
    cookie = await send('/', cookie);
    expect(await owner(), 7);
    cookie = await send('/logout', cookie);
    expect(await owner(), isNull);
  });

  test('the default guard comes first', () async {
    token = true;
    await send('/login');
    expect(await owner(), 9);
  });

  group('the default guard is a session guard', () {
    setUpAll(() => defaultGuard = 'web');
    tearDownAll(() => defaultGuard = 'token');

    test('the id of an admin is not taken for a user\'s', () async {
      final cookie = await send('/login-admin');
      expect(await owner(), isNull);
      await send('/login', cookie);
      final rows = await app.run(() => DB.table('sessions').get());
      expect(rows.map((row) => row['user_id']), unorderedEquals([7, null]));
    });
  });

  for (final error in [
    const ServiceUnavailableHttpException(),
    StateError('the pool is closed'),
  ]) {
    test('a row keeps its user while the guard throws $error', () async {
      token = true;
      final cookie = await send('/');
      expect(await owner(), 9);
      outage = error;
      await send('/', cookie);
      expect(await owner(), 9);
      outage = null;
      token = false;
      await send('/', cookie);
      expect(await owner(), isNull);
    });
  }
}

final class _User extends Model with AuthenticatableModel {
  static final ModelDefinition<_User> definition = ModelDefinition<_User>(
    table: 'users',
    factory: _User.new,
  );

  @override
  ModelDefinition<_User> get modelDefinition => definition;
}

final class _Users implements UserProvider<_User> {
  @override
  Future<_User?> retrieveById(Object id) async => _User()..setAttr('id', id);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
