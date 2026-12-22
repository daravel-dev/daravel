import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// `sessions.user_id` says whose session a row is ("log out my other
/// devices" goes by it): while the user cannot be read, a request must not
/// hand the row to nobody.
void main() {
  late Application app;
  late TestClient client;
  Object? outage;

  setUp(() async {
    outage = null;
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
          (auth) => auth.register(
            'token',
            ClosureGuard<_User>(
              name: 'token',
              resolver: (request) {
                if (request.bearerToken() == null) {
                  return null;
                }
                if (outage case final error?) {
                  throw error;
                }
                return _User()..setAttr('id', 7);
              },
            ),
          ),
        )
        .withRouting(web: (router) => router.get('/', (_) => 'home'))
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    client = TestClient(app);
  });
  tearDown(() => app.shutdown());

  Future<List<Object?>> owners() => app.run(
    () async => [
      for (final row in await DB.table('sessions').get()) row['user_id'],
    ],
  );

  test('a session keeps its user while the user cannot be read', () async {
    final first = await client.withToken('7').get('/');
    first.assertOk();
    expect(await owners(), [7]);
    final cookie = first.headers
        .all('set-cookie')
        .singleWhere((c) => c.startsWith('my_app_session='))
        .split(';')
        .first;

    for (final error in [
      const ServiceUnavailableHttpException(),
      StateError('the pool is closed'),
    ]) {
      outage = error;
      final during = await client
          .withToken('7')
          .get('/', headers: {'cookie': cookie});
      during.assertOk();
      expect(await owners(), [7]);
    }

    // A guest's request does take it: the guard has answered.
    (await client.get('/', headers: {'cookie': cookie})).assertOk();
    expect(await owners(), [null]);
  });

  test('a new session has no user then', () async {
    outage = const ServiceUnavailableHttpException();
    (await client.withToken('7').get('/')).assertOk();
    expect(await owners(), [null]);
  });
}

final class _User extends Model with AuthenticatableModel {
  static final ModelDefinition<_User> definition = ModelDefinition<_User>(
    table: 'users',
    factory: _User.new,
  );

  @override
  ModelDefinition<_User> get modelDefinition => definition;
}
