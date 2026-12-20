import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['email', 'password'],
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;
}

final class CreateUsers extends Migration {
  const CreateUsers();

  @override
  String get name => '2026_01_01_000000_create_users';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('users', (table) {
    table.id();
    table.string('email').unique();
    table.string('password');
    table.string('remember_token').nullable();
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('users');
}

/// A guest the `auth` middleware sends to the login page leaves the URL to
/// come back to in the session (Laravel's `redirect()->guest()` and
/// `url.intended`), which `request.redirectIntended()` reads after the
/// login (#476).
void main() {
  late Directory base;
  late Application app;

  Future<void> boot({bool loginRoute = true}) async {
    app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_NAME': 'My App',
          'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'array',
        })
        .withLogLevel(LogLevel.warning)
        .withSession()
        .withMigrations(const [CreateUsers()])
        .withAuth(
          (auth) => auth.session<User>(
            'web',
            ModelUserProvider<User>(User.definition),
          ),
        )
        .withRouting(
          web: (router) {
            router.get('/dashboard', (_) => 'dashboard').middleware([
              'auth:web',
            ]);
            router.post('/posts', (_) => 'saved').middleware(['auth:web']);
            router.get(
              '/intended',
              (request) => {'intended': request.session.intendedUrl},
            );
            router.get('/page', (_) => 'page');
            if (loginRoute) {
              router.get('/login', (_) => 'form').name('login');
            }
            router.post('/login', (request) async {
              final guard =
                  App.make<AuthManager>().guard('web') as SessionGuard<User>;
              await guard.attempt({'email': 'ana@x.io', 'password': 'secret'});
              return request.redirectIntended(fallback: '/home');
            });
          },
        )
        .create();
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().run();
      await User.definition.query().create({
        'email': 'ana@x.io',
        'password': await Hash.make('secret'),
      });
    });
  }

  setUp(() => base = Directory.systemTemp.createTempSync('daravel_intended'));
  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  Future<Object?> intended(TestClient browser) async =>
      (await browser.get('/intended')).jsonMap['intended'];

  test('a guest goes to the login page and comes back to the page it '
      'asked for, query string included', () async {
    await boot();
    final browser = TestClient(app).browser();
    final refused = await browser.get('/dashboard?tab=2');
    refused.assertStatus(302);
    expect(refused.headers.first('location'), '/login');
    expect(await intended(browser), 'http://localhost/dashboard?tab=2');

    final login = await browser.post('/login');
    login.assertStatus(302);
    expect(login.headers.first('location'), 'http://localhost/dashboard?tab=2');
    // Pulled: the next login goes to the fallback.
    expect(await intended(browser), isNull);
    expect((await browser.post('/login')).headers.first('location'), '/home');
  });

  test('a request that expects JSON gets the 401 and keeps no URL', () async {
    await boot();
    final browser = TestClient(app).browser();
    (await browser.get('/page')).assertOk();
    final refused = await browser.get(
      '/dashboard',
      headers: const {'accept': 'application/json'},
    );
    refused.assertStatus(401);
    expect(refused.jsonMap, {'message': 'Unauthenticated.'});
    expect(await intended(browser), isNull);
  });

  test('htmx comes back to the page it is on, not to the fragment it '
      'asked for', () async {
    await boot();
    final browser = TestClient(app).browser();
    final refused = await browser.get(
      '/dashboard',
      headers: const {
        'hx-request': 'true',
        'hx-current-url': 'http://localhost/reports?week=3',
      },
    );
    refused.assertStatus(401);
    expect(refused.headers.first('hx-redirect'), '/login');
    expect(await intended(browser), 'http://localhost/reports?week=3');

    // A boosted navigation goes where it was going.
    await browser.get(
      '/dashboard',
      headers: const {
        'hx-request': 'true',
        'hx-boosted': 'true',
        'hx-current-url': 'http://localhost/reports',
      },
    );
    expect(await intended(browser), 'http://localhost/dashboard');
  });

  test('a POST comes back to the page it came from, never to another '
      'site', () async {
    await boot();
    final browser = TestClient(app).browser();
    (await browser.get('/page')).assertOk();
    final refused = await browser.post(
      '/posts',
      headers: const {'referer': 'http://localhost/posts/new'},
    );
    refused.assertStatus(302);
    expect(await intended(browser), 'http://localhost/posts/new');

    await browser.post(
      '/posts',
      headers: const {'referer': 'https://evil.example/phish'},
    );
    expect(await intended(browser), 'http://localhost/intended');
    await browser.get(
      '/dashboard',
      headers: const {
        'hx-request': 'true',
        'hx-current-url': 'https://evil.example/',
      },
    );
    expect(
      await intended(browser),
      isNot(contains('evil')),
      reason: 'the previous URL instead',
    );
  });

  test('without a login route or redirectGuestsTo, a browser gets the 401 '
      'and no URL is kept', () async {
    await boot(loginRoute: false);
    final browser = TestClient(app).browser();
    (await browser.get('/dashboard')).assertStatus(401);
    expect(await intended(browser), isNull);
  });
}
