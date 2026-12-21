import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class Member extends Model with AuthenticatableModel {
  static final ModelDefinition<Member> definition = ModelDefinition<Member>(
    table: 'members',
    factory: Member.new,
  );

  @override
  ModelDefinition<Member> get modelDefinition => Member.definition;
}

final class CreateMembers extends Migration {
  const CreateMembers();

  @override
  String get name => '2026_01_01_000000_create_members';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('members', (table) {
    table.id();
    table.string('password');
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('members');
}

/// A guest the `auth` middleware refuses goes to the login page when the
/// request does not expect JSON, as Laravel's `Handler::unauthenticated`
/// sends it (`redirectGuestsTo`, else the route named `login`); a request
/// that expects JSON keeps the 401 (#476).
void main() {
  late Application app;

  Future<void> boot({
    bool loginRoute = false,
    void Function(MiddlewareRegistry middleware)? middleware,
  }) async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'APP_KEY': Encrypter.generateKey(),
        })
        .withMigrations(const [
          CreateMembers(),
          CreatePersonalAccessTokensTable(),
        ])
        .withAuth(
          (auth) => auth.token<Member>(
            'token',
            ModelUserProvider<Member>(Member.definition),
          ),
        )
        .withMiddleware((registry) => middleware?.call(registry))
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/account', (_) => 'mine').middleware(['auth']);
            router.get('/thrown', (_) => throw const AuthenticationException());
            router.get(
              '/thrown/elsewhere',
              (_) => throw const AuthenticationException(redirectTo: '/sso'),
            );
            if (loginRoute) {
              router.get('/login', (_) => 'form').name('login');
            }
          },
        )
        .create();
    await app.boot();
  }

  tearDown(() => app.shutdown());

  Future<Response> get(String path, [Map<String, String>? headers]) =>
      app.handle(Request.fake(path: path, headers: headers));

  const html = {'accept': 'text/html,application/xhtml+xml,*/*;q=0.8'};
  const json = {'accept': 'application/json'};

  Future<void> expectUnauthenticated(Response response) async {
    expect(response.status, 401);
    expect(jsonDecode(await response.bodyText()), {
      'message': 'Unauthenticated.',
    });
  }

  void expectRedirect(Response response, String location) {
    expect(response.status, 302);
    expect(response.headers.first('location'), location);
  }

  test('without a login route or redirectGuestsTo, a browser still gets '
      'the 401', () async {
    await boot();
    await expectUnauthenticated(await get('/account', html));
    await expectUnauthenticated(await get('/account'));
  });

  test('a browser goes to the route named login; JSON and XHR keep the '
      '401', () async {
    await boot(loginRoute: true);
    expectRedirect(await get('/account', html), '/login');
    expectRedirect(await get('/account'), '/login');
    await expectUnauthenticated(await get('/account', json));
    await expectUnauthenticated(
      await get('/account', {'x-requested-with': 'XMLHttpRequest'}),
    );
    // An Inertia visit is an XHR that asks for HTML: it follows the 302.
    expectRedirect(
      await get('/account', {
        ...html,
        'x-requested-with': 'XMLHttpRequest',
        'x-inertia': 'true',
      }),
      '/login',
    );
  });

  test('htmx gets the 401 with HX-Redirect instead of a 302 it would swap '
      'into its target', () async {
    await boot(loginRoute: true);
    final response = await get('/account', {...html, 'hx-request': 'true'});
    await expectUnauthenticated(response);
    expect(response.headers.first('hx-redirect'), '/login');
    expect(response.headers.first('location'), isNull);
  });

  test('redirectGuestsTo takes a path or a function, before the login '
      'route', () async {
    await boot(
      loginRoute: true,
      middleware: (m) => m.redirectGuestsTo('/signin'),
    );
    expectRedirect(await get('/account', html), '/signin');
    await expectUnauthenticated(await get('/account', json));
    await app.shutdown();

    final seen = <String>[];
    await boot(
      loginRoute: true,
      middleware: (m) => m.redirectGuestsTo((Request request) {
        seen.add(request.path);
        return request.path.startsWith('/admin') ? '/admin/login' : null;
      }),
    );
    // null keeps the 401, even with a login route.
    await expectUnauthenticated(await get('/account', html));
    expect(seen, ['/account']);
  });

  test('redirectGuestsTo refuses a target that is neither', () {
    expect(
      () => MiddlewareRegistry().redirectGuestsTo(42),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('an AuthenticationException thrown elsewhere redirects a browser '
      'too, to its own redirectTo first', () async {
    await boot(loginRoute: true);
    expectRedirect(await get('/thrown', html), '/login');
    expectRedirect(await get('/thrown/elsewhere', html), '/sso');
    await expectUnauthenticated(await get('/thrown/elsewhere', json));
  });

  test('guestRedirectFor answers as the renderer does', () async {
    await boot(loginRoute: true);
    final targets = await app.run(
      () async => [
        guestRedirectFor(Request.fake(headers: html)),
        guestRedirectFor(Request.fake(headers: json)),
        guestRedirectFor(Request.fake(headers: html), redirectTo: '/sso'),
      ],
    );
    expect(targets, ['/login', null, '/sso']);
  });
}
