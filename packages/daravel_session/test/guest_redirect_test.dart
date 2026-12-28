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

  Future<void> boot({
    bool loginRoute = true,
    bool proxied = false,
    bool debug = false,
  }) async {
    app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_NAME': 'My App',
          'APP_DEBUG': '$debug',
          'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'array',
        })
        .withLogLevel(LogLevel.warning)
        .withMiddleware((middleware) {
          if (proxied) {
            // What TrustProxiesMiddleware does for a trusted proxy.
            middleware.prepend(
              FunctionalMiddleware((request, next) {
                request.applyForwarded(host: 'example.com', scheme: 'https');
                return next(request);
              }),
            );
          }
        })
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
            router.get('/poll', (_) => 'poll').middleware([
              'session.read',
              'auth:web',
            ]);
            router.post('/posts', (_) => 'saved').middleware(['auth:web']);
            router.get(
              '/intended',
              (request) => {'intended': request.session.intendedUrl},
            );
            router.post('/intended', (request) async {
              request.session.intendedUrl = await request.input<String>('url');
              return 'set';
            });
            router.post('/back', Response.back);
            router.get('/page', (_) => 'page');
            router.fallback((_) => 'app').middleware(['auth:web']);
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

  Future<String?> loginTo(TestClient browser, String stored) async {
    (await browser.post(
      '/intended',
      json: {'url': stored},
      headers: const {'accept': 'application/json'},
    )).assertOk();
    return (await browser.post('/login')).headers.first('location');
  }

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

  test('a page that only reads its session keeps no URL', () async {
    // In debug mode, where a write to a read-only session throws.
    await boot(debug: true);
    final browser = TestClient(app).browser();
    final refused = await browser.get('/poll');
    refused.assertStatus(302);
    expect(refused.headers.first('location'), '/login');
    expect(await intended(browser), isNull);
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

  test('behind a trusted proxy, the page a POST came from is kept by the '
      'origin the client used, and back() goes to it', () async {
    await boot(proxied: true);
    final browser = TestClient(app).browser();
    (await browser.get('/page')).assertOk();
    await browser.post(
      '/posts',
      headers: const {'referer': 'https://example.com/posts/new?draft=1'},
    );
    expect(await intended(browser), 'https://example.com/posts/new?draft=1');
    final back = await browser.post(
      '/back',
      headers: const {'referer': 'https://example.com/posts/new'},
    );
    expect(back.headers.first('location'), 'https://example.com/posts/new');

    // The http page of an https site, and the address the proxy reached,
    // are other origins.
    for (final referer in [
      'http://example.com/posts/new',
      'http://localhost/posts/new',
    ]) {
      await browser.post('/posts', headers: {'referer': referer});
      expect(
        await intended(browser),
        'https://example.com/intended',
        reason: referer,
      );
      final back = await browser.post('/back', headers: {'referer': referer});
      expect(back.headers.first('location'), isNot(referer));
    }
  });

  group('a Referer or HX-Current-URL of another origin is never kept', () {
    for (final (name, url) in [
      ('a scheme-relative URL', '//evil.com/x'),
      ('a slash and a backslash', r'/\evil.com/x'),
      ('a backslash before user info', r'http://evil.com\@localhost/'),
      ('user info of this host', 'http://localhost@evil.com/'),
      ('this host as the host after user info', 'http://evil.com@localhost/'),
      ('another host', 'http://evil.com/x'),
      ('another port', 'http://localhost:8081/x'),
      ('a tab that a browser drops', 'http://localhost/\t/x'),
    ]) {
      test(name, () async {
        await boot();
        final browser = TestClient(app).browser();
        (await browser.get('/page')).assertOk();
        // The previous URL instead: the page, then the route that read it.
        await browser.post('/posts', headers: {'referer': url});
        expect(await intended(browser), 'http://localhost/page');
        await browser.get(
          '/dashboard',
          headers: {'hx-request': 'true', 'hx-current-url': url},
        );
        expect(await intended(browser), 'http://localhost/intended');
      });
    }
  });

  test('a GET is kept as the URL it asked for, with the Host it named; '
      'the login on this site does not follow it to another one', () async {
    await boot();
    final browser = TestClient(app).browser();
    await browser.get('/dashboard', headers: const {'host': 'evil.com'});
    expect(await intended(browser), 'http://evil.com/dashboard');
    expect((await browser.post('/login')).headers.first('location'), '/home');

    // A path that starts with `//` stays a path of this host.
    final guest = TestClient(app).browser();
    (await guest.get('//app.test/a?x=1')).assertStatus(302);
    expect(await intended(guest), 'http://localhost//app.test/a?x=1');
    expect(
      (await guest.post('/login')).headers.first('location'),
      'http://localhost//app.test/a?x=1',
    );
  });

  test('a HEAD guest comes back to the page it came from, as Laravel '
      'keeps only a GET; an OPTIONS request is answered before auth and '
      'keeps nothing', () async {
    await boot();
    final browser = TestClient(app).browser();
    (await browser.get('/page')).assertOk();
    final head = await browser.head('/dashboard');
    head.assertStatus(302);
    expect(head.headers.first('location'), '/login');
    expect(await intended(browser), 'http://localhost/page');

    final other = TestClient(app).browser();
    (await other.get('/page')).assertOk();
    (await other.options('/dashboard')).assertOk();
    expect(await intended(other), isNull);
  });

  test('redirectIntended follows only a path of this site or a URL of its '
      'origin', () async {
    await boot();
    final browser = TestClient(app).browser();
    (await browser.get('/page')).assertOk();
    for (final (stored, location) in [
      ('/reports?week=3', '/reports?week=3'),
      ('http://localhost/reports', 'http://localhost/reports'),
      ('//evil.com/x', '/home'),
      (r'/\evil.com/x', '/home'),
      ('/\t/evil.com', '/home'),
      ('http://evil.com/x', '/home'),
      ('https://localhost/x', '/home'),
      ('http://evil.com@localhost/', '/home'),
      ('javascript:alert(1)', '/home'),
      ('reports', '/home'),
    ]) {
      expect(await loginTo(browser, stored), location, reason: stored);
    }
  });
}
