import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

/// A handler that says its store is gone, and what a request sees then.
void main() {
  final unavailable = throwsA(
    isA<ServiceUnavailableHttpException>().having((e) => e.status, 'st', 503),
  );

  test('reading, changing and saving an unavailable session throw the '
      "handler's 503", () async {
    final handler = _Gone();
    final session = Session(name: 's', handler: handler);
    await expectLater(session.start(), unavailable);
    expect(session.isUnavailable, isTrue);
    for (final touch in <Object? Function()>[
      () => session.get<Object>('a'),
      () => session.has('a'),
      () => session.exists('a'),
      () => session.token,
      () => session.all,
      () => session.errors,
      () => session.old<Object>('a'),
      () => session.previousUrl,
      () => session.put('a', 1),
      () => session.flash('a'),
      () => session.forget('a'),
      session.flush,
      session.regenerateToken,
    ]) {
      expect(touch, unavailable);
    }
    await expectLater(session.save(), unavailable);
    await expectLater(session.migrate(destroy: true), unavailable);
    await expectLater(session.invalidate(), unavailable);
    expect(handler.writes, 0);
  });

  test('a session that was read is available', () async {
    final session = Session(
      name: 's',
      handler: ArraySessionHandler(lifetime: const Duration(minutes: 1)),
    );
    await session.start();
    expect(session.isUnavailable, isFalse);
  });

  test('a previous URL the route set itself is a change, the one of the '
      'visit is not', () async {
    final session = Session(name: 's', handler: _ReadOnce(), id: 'a' * 40);
    await session.start();
    await expectLater(session.save(), unavailable);
    expect(session.lostChanges(), isFalse);
    session.previousUrl = '/wizard/2';
    expect(session.lostChanges(), isTrue);
    expect(session.lostChanges(visited: true), isFalse);
  });

  test('the password hash a session lacked is no change, any other one '
      'is', () async {
    const web = 'login_web_59ba36addc2b2f9401580f014c7f58ea4e30989d';
    Future<bool> lost(
      Map<String, Object?> held,
      Map<String, Object?> put,
    ) async {
      final session = Session(name: 's', handler: _ReadOnce(held));
      await session.start();
      put.forEach(session.put);
      await expectLater(session.save(), unavailable);
      return session.lostChanges();
    }

    const hash = 'password_hash_web';
    expect(await lost({web: 1}, {hash: 'a'}), isFalse);
    expect(await lost({web: 1, hash: 'a'}, {hash: 'a'}), isFalse);
    // Of a new password.
    expect(await lost({web: 1, hash: 'a'}, {hash: 'b'}), isTrue);
    expect(await lost({web: 1}, {hash: 'a', 'cart': 1}), isTrue);
    // Of a login, of a guard nobody was logged in with, or no hash at all.
    expect(await lost({}, {web: 1, hash: 'a'}), isTrue);
    expect(await lost({}, {hash: 'a'}), isTrue);
    expect(await lost({web: 1}, {'password_hash_admin': 'a'}), isTrue);
    expect(await lost({web: 1}, {'password_hash': 'a'}), isTrue);
  });

  group('the cache driver', () {
    test('a store that throws is a 503 with its error as the cause', () async {
      final handler = CacheSessionHandler(
        CacheRepository(_ThrowingStore()),
        lifetime: const Duration(minutes: 1),
      );
      await expectLater(
        handler.read('id'),
        throwsA(
          isA<ServiceUnavailableHttpException>().having(
            (e) => e.cause,
            'cause',
            isA<SocketException>(),
          ),
        ),
      );
    });

    test('a logout tells when the session could not be removed', () async {
      final handler = CacheSessionHandler(
        CacheRepository(_ThrowingStore()),
        lifetime: const Duration(minutes: 1),
      );
      await expectLater(
        handler.destroy('id'),
        throwsA(isA<ServiceUnavailableHttpException>()),
      );
    });

    test('a session whose file is damaged has ended, and the id works '
        'again', () async {
      final dir = Directory.systemTemp.createTempSync('daravel_damaged');
      addTearDown(() => dir.deleteSync(recursive: true));
      final handler = CacheSessionHandler(
        CacheRepository(FileStore(dir.path, pruneInterval: null)),
        lifetime: const Duration(minutes: 1),
      );
      await handler.write('id', 'payload');
      dir
          .listSync(recursive: true)
          .whereType<File>()
          .singleWhere((file) => file.path.endsWith('.json'))
          .writeAsStringSync('');
      expect(await handler.read('id'), isNull);
      await handler.write('id', 'new');
      expect(await handler.read('id'), 'new');
    });
  });

  group('a request', () {
    Future<Application> boot(SessionHandler handler) async {
      final base = Directory.systemTemp.createTempSync('daravel_unavailable');
      addTearDown(() => base.deleteSync(recursive: true));
      final app = Application.configure(basePath: base.path)
          .withSession()
          .withAuth(
            (auth) => auth
              ..session<_User>('web', _Users())
              ..jwt<_User>('jwt', _Users()),
          )
          .withRouting(
            web: (router) {
              router
                ..get('/plain', (_) => 'plain')
                ..get(
                  '/who',
                  (_) async => {'guest': !await Auth.guard('web').check()},
                );
              router.get('/mine', (_) => 'mine').middleware(['auth:web']);
              router.get('/login', (_) => 'login').name('login');
              router.get('/token', (_) => 'mine').middleware(['auth:jwt']);
            },
          )
          .withEnv({
            'APP_ENV': 'testing',
            'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
            'DB_DATABASE': ':memory:',
            'SESSION_DRIVER': 'gone',
          })
          .withLogLevel(LogLevel.emergency)
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(
        () async => App.make<SessionManager>().extend('gone', (_) => handler),
      );
      return app;
    }

    Future<int> status(Application app, String path) async => (await app.handle(
      Request.fake(path: path, headers: {'accept': 'text/html'}),
    )).status;

    test('does not run as a guest: the auth middleware and Auth.check() '
        'answer 503, a page that asks neither is served', () async {
      final app = await boot(_Gone());
      expect(await status(app, '/mine'), 503);
      expect(await status(app, '/who'), 503);
      expect(await status(app, '/plain'), 200);
    });

    test('a guest that another guard sends to the login page goes there, '
        'without the page to come back to', () async {
      final handler = _Gone();
      final app = await boot(handler);
      final response = await app.handle(
        Request.fake(path: '/token', headers: {'accept': 'text/html'}),
      );
      expect(response.status, 302);
      expect(response.headers.first('location'), endsWith('/login'));
      expect(response.headers.all('set-cookie'), isEmpty);
      expect(handler.writes, 0);
    });

    test('any other error of a handler still fails the request', () async {
      final app = await boot(_Broken());
      expect(await status(app, '/plain'), 500);
    });
  });

  group('while the store cannot be read', () {
    late _Switch store;
    late Application app;
    late Map<String, String> cookies;
    late bool usersDown;

    SessionGuard<_Member> guard(String name) =>
        Auth.guard(name) as SessionGuard<_Member>;

    setUp(() async {
      store = _Switch();
      cookies = {};
      usersDown = false;
      final base = Directory.systemTemp.createTempSync('daravel_unavailable');
      addTearDown(() => base.deleteSync(recursive: true));
      final users = _Members(() => usersDown);
      app = Application.configure(basePath: base.path)
          .withSession()
          .withAuth(
            (auth) => auth
              ..session<_Member>('web', users)
              ..session<_Member>('admin', users),
          )
          .withRouting(
            // Without cookie encryption, for the ids to be seen.
            webMiddleware: const ['session'],
            web: (router) {
              router
                ..get('/login', (request) async {
                  await guard(request.query['guard'] ?? 'web').login(
                    _Member(request.queryInt('id')),
                    remember: request.query['remember'] != null,
                  );
                  return 'in';
                })
                ..get('/login-and-out', (request) async {
                  await guard('web').login(const _Member(2));
                  await guard('web').logout();
                  return 'out';
                })
                ..get('/login-and-invalidate', (request) async {
                  await guard('web').login(const _Member(2));
                  await request.session.invalidate();
                  return 'out';
                })
                ..get('/login-and-look', (request) async {
                  await guard('web').login(const _Member(2));
                  final cart = request.session.get<int>('cart');
                  return '${request.session.isUnavailable} $cart';
                })
                ..get('/put', (request) {
                  request.session.put('cart', 1);
                  return 'put';
                })
                ..get('/all', (request) => request.session.all.keys.join(' '))
                ..get(
                  '/who',
                  (request) async =>
                      '${await guard(request.query['guard'] ?? 'web').id()}',
                );
              router
                  .get('/poll-login', (_) async {
                    await guard('web').login(const _Member(2));
                    return 'in';
                  })
                  .middleware(const ['session.read']);
            },
          )
          .withEnv({
            'APP_ENV': 'testing',
            'APP_NAME': 'My App',
            'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
            'DB_DATABASE': ':memory:',
            'SESSION_DRIVER': 'switch',
          })
          .withLogLevel(LogLevel.emergency)
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(
        () async => App.make<SessionManager>().extend('switch', (_) => store),
      );
    });

    /// The status and the body.
    Future<String> get(String path) async {
      final uri = Uri.parse(path);
      final response = await app.handle(
        Request.fake(
          path: uri.path,
          query: uri.queryParameters,
          headers: {
            'accept': 'application/json',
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
      return '${response.status} ${await response.bodyText()}';
    }

    const session = 'my_app_session';

    test('a login has a session of its own, and the old one stays as it '
        'was', () async {
      await get('/login?id=1');
      await get('/put');
      final old = cookies[session]!;
      final held = store.held[old];

      store.failingReads = 1;
      expect(await get('/login?id=2'), '200 in');
      expect(cookies[session], isNot(old));
      expect(store.held[old], held);
      expect(await get('/who'), '200 2');
      expect(await get('/all'), isNot(contains('cart')));
    });

    test('the rest of that request has the new session; who was logged in '
        'with another guard is not known, and no logout is '
        'claimed', () async {
      await get('/login?id=1');
      await get('/put');
      final old = cookies[session];
      for (final path in ['/login-and-out', '/login-and-invalidate']) {
        cookies[session] = old!;
        store.failingReads = 1;
        expect(await get(path), startsWith('503'));
        expect(await get('/who'), '200 2', reason: path);
      }
      cookies[session] = old!;
      store.failingReads = 1;
      expect(await get('/login-and-look'), '200 false null');
    });

    test('a login on a read-only route is refused, and nothing is '
        'written', () async {
      await get('/login?id=1');
      final held = {...store.held};
      store.failingReads = 1;
      expect(await get('/poll-login'), startsWith('503'));
      expect(store.held, held);
      expect(await get('/who'), '200 1');
    });

    test('a remember cookie says who the user is of its own guard only, and '
        'the session decides again afterwards', () async {
      // The cookie of user 1, and later a login of user 2 that left it there:
      // one by Laravel, or by a version that did not forget it.
      await get('/login?id=1&remember=1');
      final name = cookies.keys.singleWhere((k) => k.startsWith('remember_'));
      final left = cookies[name]!;
      await get('/login?id=2');
      cookies[name] = left;
      expect(await get('/who'), '200 2');
      final before = {...cookies};
      final held = {...store.held};

      store.down = true;
      expect(await get('/who'), '200 1');
      expect(await get('/who?guard=admin'), startsWith('503'));
      expect(await get('/put'), startsWith('503'));
      usersDown = true;
      expect(
        await get('/who'),
        startsWith('503'),
        reason: 'the users are gone too',
      );
      expect(cookies, before);
      expect(store.held, held);

      store.down = usersDown = false;
      expect(await get('/who'), '200 2');
    });

    test('a remember cookie with a token that is no longer the '
        "user's is a 503, not a guest", () async {
      await get('/login?id=1&remember=1');
      final name = cookies.keys.singleWhere((k) => k.startsWith('remember_'));
      cookies[name] = cookies[name]!.replaceFirst('token-1', 'token-2');
      store.down = true;
      expect(await get('/who'), startsWith('503'));
    });
  });
}

/// Sessions in memory, with reads and writes that can fail.
final class _Switch implements SessionHandler {
  final Map<String, String> held = {};
  bool down = false;
  int failingReads = 0;

  void _check() {
    if (down) {
      throw const ServiceUnavailableHttpException();
    }
  }

  @override
  Future<String?> read(String id) async {
    _check();
    if (failingReads > 0) {
      failingReads--;
      throw const ServiceUnavailableHttpException();
    }
    return held[id];
  }

  @override
  Future<void> write(String id, String payload, {Request? request}) async {
    _check();
    held[id] = payload;
  }

  @override
  Future<void> destroy(String id) async {
    _check();
    held.remove(id);
  }

  @override
  Future<void> gc(Duration lifetime) async {}
}

final class _Member implements Authenticatable {
  const _Member(this.authIdentifier);

  @override
  final int authIdentifier;

  @override
  String get authIdentifierName => 'id';

  @override
  String get authPassword => 'hash';

  @override
  String get authPasswordName => 'password';

  @override
  String get rememberToken => 'token-$authIdentifier';
}

final class _Members implements UserProvider<_Member> {
  _Members(this._down);

  final bool Function() _down;

  @override
  Future<_Member?> retrieveById(Object id) async => _Member(id as int);

  @override
  Future<_Member?> retrieveByToken(Object id, String token) async {
    if (_down()) {
      throw const SocketException('refused');
    }
    final user = _Member(id as int);
    return token == user.rememberToken ? user : null;
  }

  @override
  Future<void> updateRememberToken(_Member user, String token) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Gone implements SessionHandler {
  int writes = 0;

  @override
  Future<String?> read(String id) async =>
      throw const ServiceUnavailableHttpException('Service Unavailable', 'x');

  @override
  Future<void> write(String id, String payload, {Request? request}) async =>
      writes++;

  @override
  Future<void> destroy(String id) async => writes++;

  @override
  Future<void> gc(Duration lifetime) async {}
}

/// Gives a session and does not take it back.
final class _ReadOnce implements SessionHandler {
  _ReadOnce([this.held = const {'n': 1}]);

  final Map<String, Object?> held;

  @override
  Future<String?> read(String id) async =>
      jsonEncode({'_token': 't' * 40, ...held});

  @override
  Future<void> write(String id, String payload, {Request? request}) async =>
      throw const ServiceUnavailableHttpException();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Broken implements SessionHandler {
  @override
  Future<String?> read(String id) async => throw const FormatException('bug');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _ThrowingStore implements CacheStore {
  @override
  Future<Object?> get(String key) async => throw const SocketException('gone');

  @override
  Future<bool> forget(String key) async => throw const SocketException('gone');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _User implements Authenticatable {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Users implements UserProvider<_User> {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
