import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

/// A route that changes who is logged in and has `.idempotent()`: a repeat
/// gets the stored answer, which cannot hold the session of the first.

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
  const _Users();

  @override
  Future<_User?> retrieveById(Object id) async => _User(id);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Set<String> _cookieNames(Response response) => {
  for (final line in response.headers.all('set-cookie')) line.split('=').first,
};

/// The id in the encrypted session cookie [value].
Future<String> _sessionId(String value) async => CookieValuePrefix.remove(
  await Crypt.decryptString(Uri.decodeComponent(value)),
);

void main() {
  late Application app;
  late MemoryHandler logs;
  late Map<String, String> jar;

  SessionGuard<_User> guard() =>
      App.make<AuthManager>().guard('web') as SessionGuard<_User>;

  Future<Response> post(
    String path, {
    String? key = 'key-1',
    String? token,
  }) async {
    final response = await app.handle(
      Request.fake(
        method: 'POST',
        path: path,
        json: const {'a': 1},
        headers: {
          'accept': 'application/json',
          'idempotency-key': ?key,
          'x-csrf-token': ?token,
          if (jar.isNotEmpty)
            'cookie': [
              for (final MapEntry(:key, :value) in jar.entries) '$key=$value',
            ].join('; '),
        },
      ),
    );
    for (final line in response.headers.all('set-cookie')) {
      final pair = line.split(';').first;
      jar[pair.substring(0, pair.indexOf('='))] = pair.substring(
        pair.indexOf('=') + 1,
      );
    }
    return response;
  }

  /// The CSRF token of the session in the jar.
  Future<String?> csrfToken() => app.run(() async {
    final manager = App.make<SessionManager>();
    final id = await _sessionId(jar[manager.config.cookie]!);
    final session = manager.session(id);
    await session.start();
    return session.token;
  });

  Future<Object?> json(Response response) async =>
      jsonDecode(await response.bodyText());

  Iterable<String> warnings() => logs.records
      .where((r) => r.level == LogLevel.warning)
      .map((r) => r.message)
      .where((message) => message.contains('idempotent()'));

  setUp(() async {
    jar = {};
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'array',
          'AUTH_GUARD': 'web',
        })
        .withLogLevel(LogLevel.warning)
        .withSession(
          csrfExcept: const [
            'login',
            'plain-login',
            'logout',
            'two-factor',
            'orders',
            'me',
          ],
        )
        .withAuth((auth) => auth.session<_User>('web', const _Users()))
        .withRouting(
          web: (router) {
            Future<Object?> login(Request request) async {
              await guard().login(const _User(7));
              return {'logged_in': true};
            }

            router.post('/login', login).idempotent();
            router.post('/plain-login', login);
            router.post('/logout', (request) async {
              await guard().logout();
              return {'ok': true};
            }).idempotent();
            router.post('/two-factor', (request) async {
              request.session.put('two_factor', true);
              await request.session.regenerate();
              return {'ok': true};
            }).idempotent();
            router.post('/orders', (request) {
              request.session.put('last_order', 1);
              return {'order': 1};
            }).idempotent();
            router.post('/log-out-another', (request) async {
              final other = App.make<SessionManager>().session(null);
              await other.start();
              await other.invalidate();
              return {'ok': true};
            }).idempotent();
            router.post('/form', (request) {
              return Response.json({'token': request.session.token})
                  .withCookie('of_first', '1');
            }).idempotent();
            router.post('/me', (request) async => {'id': await guard().id()});
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    logs = await app.run(() async => Log.spy());
  });

  test('a login: the repeat of a lost answer is not logged in, as the guide '
      'says, and the server says so once', () async {
    expect((await post('/login')).status, 200);
    expect(await json(await post('/me', key: null)), {'id': 7});
    jar = {}; // The answer, and its cookie, never arrived.
    final repeat = await post('/login');
    expect(repeat.headers['idempotency-replayed'], 'true');
    expect(await json(await post('/me', key: null)), {'id': null});

    jar = {};
    await post('/login', key: 'key-2');
    expect(warnings(), [
      allOf(contains('POST /login'), contains('Take .idempotent() off')),
    ]);
  });

  test('a logout and a new session id say so too', () async {
    await post('/plain-login');
    await post('/two-factor');
    expect(warnings(), [contains('POST /two-factor')]);
    await post('/logout');
    expect(warnings().last, contains('POST /logout'));
  });

  test('a repeat passes the CSRF check first, and has the cookies of its own '
      'session, not those of the stored answer', () async {
    await post('/login', key: null);
    final token = await csrfToken();
    final first = await post('/form', token: token);
    expect(await json(first), {'token': token});
    expect(_cookieNames(first), contains('of_first'));
    expect((await post('/form')).status, 419);
    final repeat = await post('/form', token: token);
    expect(repeat.headers['idempotency-replayed'], 'true');
    expect(_cookieNames(repeat), isNot(contains('of_first')));
    expect(_cookieNames(repeat), contains('XSRF-TOKEN'));
  });

  test('nothing is said without a key, without idempotent(), or when the '
      'handler only writes to the session or ends another one', () async {
    await post('/login', key: null);
    await post('/plain-login');
    await post('/orders');
    final other = await post('/log-out-another', token: await csrfToken());
    expect(other.status, 200);
    expect(warnings(), isEmpty);
  });
}
