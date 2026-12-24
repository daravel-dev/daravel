import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A visitor whose session cannot be read is not known to be a guest: the
/// page runs without a user, and whatever asks for the user is told of the
/// outage. The stored session and the browser's cookie stay as they are.
void main() {
  late _Shared shared;
  late Application app;
  late Map<String, String> cookies;
  FutureOr<void> Function()? during;
  var orders = 0;

  Future<Application> boot(
    Map<String, String> env, {
    List<Middleware> global = const [],
  }) async {
    final base = Directory.systemTemp.createTempSync('daravel_session_outage');
    addTearDown(() => base.deleteSync(recursive: true));
    final guard = _User.definition;
    final app = Application.configure(basePath: base.path)
        .withCacheStore('shared', (_) => shared)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_NAME': 'My App',
          'AUTH_GUARD': 'web',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'cache',
          'SESSION_STORE': 'shared',
          'PENNANT_STORE': 'database',
          ...env,
        })
        .withLogLevel(LogLevel.emergency)
        .withRateLimits(
          (limiter) => limiter.define(
            'by-ip',
            (request) => Limit.perMinute(60).by(request.ip),
          ),
        )
        .withSession(csrfExcept: const ['*'])
        .withMiddleware((middleware) => middleware.use(global))
        .withMigrations(const [CreateFeaturesTable()])
        .withAuth(
          (auth) => auth
            ..session<_User>('web', ModelUserProvider<_User>(guard))
            ..session<_User>('admin', ModelUserProvider<_User>(guard)),
        )
        .withRouting(
          web: (router) {
            SessionGuard<_User> web([String name = 'web']) =>
                Auth.guard(name) as SessionGuard<_User>;
            Future<_User> ann() async => (await guard.query().find(1))!;
            router
              ..get('/login', (_) async {
                await web().login(await ann());
                return 'in';
              })
              ..post('/login', (_) async {
                await web().login(await ann());
                return 'in';
              })
              ..get('/login/ben', (_) async {
                await web().login((await guard.query().find(2))!);
                return 'in';
              })
              ..get('/remember', (_) async {
                await web().login(await ann(), remember: true);
                return 'in';
              })
              ..post('/logout', (request) async {
                await web().logout();
                return 'out';
              })
              ..post('/invalidate', (request) async {
                await request.session.invalidate();
                return 'out';
              })
              ..get('/page', (_) async {
                await during?.call();
                return 'page';
              })
              ..get('/change/{how}', (request) async {
                final session = request.session;
                switch (request.routeParams['how']) {
                  case 'forget':
                    session.forget('cart');
                  case 'pull':
                    session.pull<Object>('cart');
                  case 'flush':
                    session.flush();
                  case 'token':
                    session.regenerateToken();
                  case 'regenerate':
                    await session.regenerate();
                  case 'destroy':
                    await session.regenerate(destroy: true);
                }
                return 'changed';
              })
              ..get('/put', (request) async {
                request.session.put('cart', 1);
                await during?.call();
                return 'put';
              })
              ..post('/touch', (_) async {
                await during?.call();
                return 'touched';
              })
              ..post('/order', (request) async {
                orders++;
                request.session.put('cart', 1);
                await during?.call();
                return 'ordered';
              })
              ..get('/me', (_) async => {'id': await Auth.id()})
              ..get('/late', (_) async {
                await web().login(await ann());
                await during?.call();
                return {'admin': await Auth.id(guard: 'admin')};
              })
              ..post('/beta', (_) async {
                await Feature.activate('beta');
                return 'on';
              });
            router.get('/private', (_) => 'private').middleware(['auth:web']);
            router.get('/by-user', (_) => 'ok').middleware(['throttle:60,1']);
            router.get('/by-ip', (_) => 'ok').middleware(['throttle:by-ip']);
            router.get('/poll', (_) => 'poll').middleware(const [
              'session.read',
            ]);
            router
                .get('/poll/me', (_) async => {'id': await Auth.id()})
                .middleware(const ['session.read']);
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      await App.make<Migrator>().run();
      await DB.statement(
        'CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, '
        'password TEXT, remember_token TEXT)',
      );
      await DB.table('users').insert({'name': 'Ann', 'password': 'x'});
      await DB.table('users').insert({'name': 'Ben', 'password': 'x'});
    });
    return app;
  }

  /// A browser: what it is told to keep, by name.
  Future<Response> send(String path, {String method = 'GET'}) async {
    final response = await app.handle(
      Request.fake(
        method: method,
        path: path,
        headers: {
          'accept': 'application/json',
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
      final value = pair.substring(at + 1);
      value == 'deleted'
          ? cookies.remove(pair.substring(0, at))
          : cookies[pair.substring(0, at)] = value;
    }
    return response;
  }

  Future<String> me() async =>
      utf8.decode(((await send('/me')).body as BytesBody).bytes);

  Future<int> status(String path, {String method = 'GET'}) async =>
      (await send(path, method: method)).status;

  Future<List<Object?>> flags() => app.run(
    () async => [
      for (final row in await DB.table('features').get()) row['scope'],
    ],
  );

  setUp(() {
    shared = _Shared();
    cookies = {};
    during = null;
    orders = 0;
  });

  /// Boots, logs in and takes the store away.
  Future<void> outage({String login = '/login'}) async {
    app = await boot(const {});
    expect(await status(login), 200);
    expect(await me(), contains('1'));
    shared.down = true;
  }

  test("a flag of a session's user is not stored for every guest", () async {
    await outage();
    expect(await status('/beta', method: 'POST'), 503);
    expect(await flags(), isEmpty);

    shared.down = false;
    expect(await status('/beta', method: 'POST'), 200);
    expect(await flags(), hasLength(1));
    expect((await flags()).single, contains('1'));
  });

  test('a page that needs no user is served; the session and the cookies '
      'stay', () async {
    await outage();
    final held = shared.held;
    final before = {...cookies};
    final page = await send('/page');
    expect(page.status, 200);
    expect(page.headers.all('set-cookie'), isEmpty);
    expect(cookies, before);
    expect(shared.held, held);

    shared.down = false;
    expect(await me(), contains('1'));
  });

  test(
    'nor is anything written when the store is back before the end',
    () async {
      await outage();
      final held = shared.held;
      during = () => shared.down = false;
      expect(await status('/page'), 200);
      expect(shared.held, held);
      expect(await me(), contains('1'));
    },
  );

  test('a page that changes its session is told that it is lost', () async {
    await outage();
    final held = shared.held;
    final response = await send('/put');
    expect(response.status, 503);
    expect(response.headers.all('set-cookie'), isEmpty);
    expect(shared.held, held);
    shared.down = false;
    expect(await me(), contains('1'));
  });

  // What the route wrote is saved: a client told to try again would have it
  // written twice.
  for (final (whose, error) in const [
    ('of the framework', _Unreachable()),
    ("of the application's own", SocketException('refused')),
  ]) {
    group('a store $whose that goes away while the route runs', () {
      setUp(() async {
        app = await boot(const {});
        expect(await status('/login'), 200);
        shared.error = error;
        during = () => shared.down = true;
      });

      test('a POST that changed the session is a 500 without '
          'Retry-After', () async {
        final response = await send('/order', method: 'POST');
        expect(orders, 1);
        expect(response.status, 500);
        expect(response.headers['retry-after'], isNull);
        expect(response.headers.all('set-cookie'), isEmpty);
      });

      test('a GET is a 503: to send it again does no harm', () async {
        expect(await status('/put'), 503);
      });

      test('a POST that left the session as it was has its answer', () async {
        final response = await send('/touch', method: 'POST');
        expect((shared.down, response.status), (true, 200));
      });
    });
  }

  test('asking for the user is a 503, also behind auth', () async {
    await outage();
    expect(await status('/me'), 503);
    expect(await status('/private'), 503);
  });

  test('a throttle without a key of its own asks for the user: a 503, for a '
      'visitor without a cookie too; one with its own key does not', () async {
    await outage();
    expect(await status('/by-user'), 503);
    expect(await status('/by-ip'), 200);

    cookies = {};
    expect(await status('/by-user'), 503);
    expect(await status('/by-ip'), 200);
  });

  test('a remember cookie of who used the browser before is not the user of '
      'who logged in later', () async {
    app = await boot(const {});
    expect(await status('/remember'), 200);
    expect(await status('/login/ben'), 200);
    expect(await me(), contains('2'));

    shared.down = true;
    expect(await status('/me'), 503);
    shared.down = false;
    expect(await me(), contains('2'));
  });

  test('a login that the store does not take leaves the remember cookie of '
      'another user', () async {
    await outage(login: '/remember');
    final before = {...cookies};
    expect(await status('/login/ben'), 503);
    expect(cookies, before);

    // The store is back for the new session of the login.
    shared
      ..down = false
      ..failRead = 1;
    expect(await status('/login/ben'), 200);
    expect(cookies.keys, isNot(contains(startsWith('remember_'))));
    expect(await me(), contains('2'));
  });

  test('a read-only session, also with a remember cookie', () async {
    await outage(login: '/remember');
    final before = {...cookies};
    expect(await status('/poll'), 200);
    expect(await status('/poll/me'), 200);
    cookies.removeWhere((name, _) => name.startsWith('remember_'));
    expect(await status('/poll/me'), 503);
    expect(cookies['my_app_session'], before['my_app_session']);

    shared.down = false;
    expect(await me(), contains('1'));
  });

  for (final how in [
    'forget',
    'pull',
    'flush',
    'token',
    'regenerate',
    'destroy',
  ]) {
    test('a change that leaves nothing behind is lost too: $how', () async {
      await outage();
      expect(await status('/put'), 503);
      shared.down = false;
      expect(await status('/put'), 200);
      final before = {...shared.held};

      shared.failRead = 1;
      expect(await status('/change/$how'), 503);
      expect(shared.held, before);
      expect(await status('/change/$how'), 200);
    });
  }

  group('a global middleware asked for the user before the session', () {
    Future<void> login() async {
      app = await boot(const {}, global: [const _AsksEarly()]);
      expect(await status('/login'), 200);
    }

    test('the user of the session is known to the route', () async {
      await login();
      expect(await me(), contains('1'));
      expect(await status('/private'), 200);
      expect(await status('/beta', method: 'POST'), 200);
      expect((await flags()).single, contains('1'));
    });

    test('an outage is still told', () async {
      await login();
      shared.down = true;
      expect(await status('/beta', method: 'POST'), 503);
      expect(await flags(), isEmpty);
      expect(await status('/me'), 503);
      expect(await status('/page'), 200);
    });
  });

  test(
    'a visitor without a session is a guest once the store is back',
    () async {
      app = await boot(const {});
      shared.down = true;
      // Nor is the session of a visitor without one read, so it is a 503.
      expect(await status('/beta', method: 'POST'), 503);
      expect(await flags(), isEmpty);
      expect(await status('/page'), 200);
      expect(cookies, isEmpty);

      shared.down = false;
      expect(await status('/beta', method: 'POST'), 200);
      expect(await flags(), hasLength(1));
      expect(cookies, contains('my_app_session'));
    },
  );

  test('a logout that cannot end the session says so', () async {
    await outage();
    expect(await status('/logout', method: 'POST'), 503);
    expect(await status('/invalidate', method: 'POST'), 503);
    shared.down = false;
    expect(await me(), contains('1'));
    expect(await status('/logout', method: 'POST'), 200);
    expect(await me(), isNot(contains('1')));
  });

  group('with a remember cookie', () {
    test('the user is known, and nothing is written', () async {
      await outage(login: '/remember');
      final held = shared.held;
      final before = {...cookies};
      expect(await me(), contains('1'));
      expect(await status('/beta', method: 'POST'), 200);
      expect((await flags()).single, contains('1'));
      expect(shared.held, held);
      expect(cookies, before);
    });

    test('a logout still says that it cannot end the session', () async {
      await outage(login: '/remember');
      expect(await status('/logout', method: 'POST'), 503);
      shared.down = false;
      expect(await me(), contains('1'));
    });
  });

  test('a login makes a new session; another guard is still unknown', () async {
    await outage();
    final before = cookies['my_app_session']!;
    expect(await status('/login'), 503, reason: 'nowhere to store it');
    final posted = await send('/login', method: 'POST');
    expect(posted.status, 500, reason: 'the route has run');
    expect(posted.headers['retry-after'], isNull);
    expect(cookies['my_app_session'], before);

    // The login did succeed: its session is stored and sent, also with the
    // 503 of the other guard. The one that could not be read stays.
    during = () => shared.down = false;
    expect(await status('/late'), 503);
    expect(cookies['my_app_session'], isNot(before));
    expect(await me(), contains('1'));
    cookies['my_app_session'] = before;
    expect(await me(), contains('1'));

    shared.failRead = 1;
    expect(await status('/login'), 200);
    expect(cookies['my_app_session'], isNot(before));
    expect(await me(), contains('1'));
  });

  test('a file of the file cache store that cannot be read', () async {
    app = await boot(const {'SESSION_STORE': 'file'});
    expect(await status('/login'), 200);
    final files = Directory(app.basePath)
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.json'))
        .toList();
    // A directory in its place: it is there and cannot be read.
    for (final file in files) {
      file.renameSync('${file.path}.away');
      Directory(file.path).createSync();
    }
    expect(await status('/beta', method: 'POST'), 503);
    expect(await flags(), isEmpty);
    for (final file in files) {
      Directory(file.path).deleteSync();
      File('${file.path}.away').renameSync(file.path);
    }
    expect(await me(), contains('1'));
  });

  test(
    'a directory of the file driver that cannot be entered',
    () async {
      app = await boot(const {'SESSION_DRIVER': 'file'});
      expect(await status('/login'), 200);
      final dir = p.join(app.basePath, 'storage', 'framework', 'sessions');
      Process.runSync('chmod', ['000', dir]);
      try {
        expect(await status('/beta', method: 'POST'), 500);
        expect(await flags(), isEmpty);
      } finally {
        Process.runSync('chmod', ['755', dir]);
      }
      expect(await me(), contains('1'));
    },
    skip: Platform.isWindows || _isRoot
        ? 'needs file permissions that hold'
        : false,
  );

  test('the database driver fails the request', () async {
    app = await boot(const {'SESSION_DRIVER': 'database'});
    // No table of sessions.
    cookies['my_app_session'] = 'x';
    expect(await status('/beta', method: 'POST'), 500);
    expect(await flags(), isEmpty);
  });
}

final bool _isRoot = () {
  final id = Process.runSync('id', ['-u']);
  return '${id.stdout}'.trim() == '0' && !_bounded;
}();

/// Root without the right to pass over permissions.
final bool _bounded = () {
  final dir = Directory.systemTemp.createTempSync('daravel_root');
  try {
    Process.runSync('chmod', ['000', dir.path]);
    dir.listSync();
    return false;
  } on FileSystemException {
    return true;
  } finally {
    Process.runSync('chmod', ['755', dir.path]);
    dir.deleteSync();
  }
}();

/// As the Redis store: a read is a miss while it is down, a strict one
/// throws, and so does a write.
final class _Shared implements StrictReadCacheStore, ReplacingCacheStore {
  final MemoryStore _store = MemoryStore();
  bool down = false;

  /// What it throws while it is [down].
  Exception error = const SocketException('refused');

  /// How many of the next reads fail although the store is up.
  int failRead = 0;
  final Map<String, Object?> _held = {};

  /// What it holds, by key.
  Map<String, Object?> get held => {..._held};

  Future<T> _up<T>(Future<T> Function() ask) => down ? throw error : ask();

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> get(String key) async {
    try {
      return await getStrict(key);
    } on Exception {
      return null;
    }
  }

  @override
  Future<Object?> getStrict(String key) async {
    if (failRead > 0) {
      failRead--;
      throw const SocketException('timed out');
    }
    return _up(() => _store.get(key));
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) => _up(() {
    _held[key] = value;
    return _store.put(key, value, ttl: ttl);
  });

  @override
  Future<bool> replace(String key, Object? value, {Duration? ttl}) =>
      _up(() async {
        final done = await _store.replace(key, value, ttl: ttl);
        if (done) {
          _held[key] = value;
        }
        return done;
      });

  @override
  Future<bool> forget(String key) => _up(() {
    _held.remove(key);
    return _store.forget(key);
  });

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// What the Redis store throws, by its type.
final class _Unreachable implements CacheUnreachableException {
  const _Unreachable();
}

/// Asks for the user before the route's session has started, as one that
/// logs who called does.
final class _AsksEarly implements Middleware {
  const _AsksEarly();

  @override
  Future<Response> handle(Request request, Next next) async {
    await Auth.id();
    return next(request);
  }
}

final class _User extends Model with AuthenticatableModel {
  static final ModelDefinition<_User> definition = ModelDefinition<_User>(
    table: 'users',
    factory: _User.new,
    timestamps: false,
  );

  @override
  ModelDefinition<_User> get modelDefinition => definition;
}
