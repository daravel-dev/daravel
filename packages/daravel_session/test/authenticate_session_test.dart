import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' hide Hash;
import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// `auth.session` and `logoutOtherDevices`: a session ends once the password
/// of its user is another one, on every device but the one that changed it.
/// In every driver; what is kept in the database on PostgreSQL too, with
/// `DARAVEL_TEST_PG`.
void main() {
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  final drivers = <String, Map<String, String>>{
    'file': {'SESSION_DRIVER': 'file'},
    'database': {'SESSION_DRIVER': 'database'},
    'array': {'SESSION_DRIVER': 'array'},
    'cache, database store': {
      'SESSION_DRIVER': 'cache',
      'SESSION_STORE': 'database',
    },
    'cache, file store': {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'file'},
    'cache, memory store': {
      'SESSION_DRIVER': 'cache',
      'SESSION_STORE': 'memory',
    },
    'cache, process store': {
      'SESSION_DRIVER': 'cache',
      'SESSION_STORE': 'process',
    },
    if (pg != null && pg.isNotEmpty) ...{
      'database on PostgreSQL': {'SESSION_DRIVER': 'database', ..._onPg(pg)},
    },
  };

  late Application app;
  late Map<String, Completer<void>> gates;
  late Map<String, Completer<void>> entered;
  // Where the user store waits (`users`) or fails.
  late _Users users;
  late _Users admins;

  Future<void> start(Map<String, String> env) async {
    gates = {};
    entered = {};
    Future<void> wait(String? gate) async {
      final waits = gates[gate];
      if (waits != null && !entered[gate]!.isCompleted) {
        entered[gate]!.complete();
        await waits.future;
      }
    }

    users = _Users(wait);
    admins = _Users((_) async {});
    final base = Directory.systemTemp.createTempSync('daravel_auth_session');
    addTearDown(() => deleteTempDirectory(base));
    final started = app = _app(base.path, env, users, admins, wait);
    await app.boot();
    addTearDown(started.shutdown);
    await started.run(() async {
      if (env['DB_CONNECTION'] == 'pgsql') {
        addTearDown(
          () => started.run(
            () => DB.statement('DROP SCHEMA IF EXISTS $_schema CASCADE'),
          ),
        );
        await DB.statement('DROP SCHEMA IF EXISTS $_schema CASCADE');
        await DB.statement('CREATE SCHEMA $_schema');
      }
      await App.make<Migrator>().run();
      for (final name in ['Ann', 'Bob']) {
        await DB.table('users').insert({
          'name': name,
          'password': await Hash.make('secret-of-$name'),
          'remember_token': 'token-of-$name',
        });
      }
    });
  }

  Future<Response> get(String path, _Jar jar) => jar.send(app, path);
  Future<String> body(String path, _Jar jar) async =>
      _text(await get(path, jar));

  /// Sends [path] as [jar] is now and returns once it waits at [gate];
  /// calling the result lets it end.
  Future<Future<Response> Function()> slow(
    String path,
    _Jar jar, {
    String gate = 'a',
  }) async {
    gates[gate] = Completer<void>();
    entered[gate] = Completer<void>();
    final response = jar.send(app, path);
    await entered[gate]!.future;
    return () {
      gates[gate]!.complete();
      return response;
    };
  }

  Future<_Jar> login([String query = 'id=1']) async {
    final jar = _Jar();
    expect((await get('/login?$query', jar)).status, 200);
    return jar;
  }

  /// The stored password hash of user [id].
  Future<String> password([int id = 1]) => app.run(
    () async =>
        (await DB.table('users').where('id', id).first())!['password']!
            as String,
  );

  /// The two ways a password changes: with `logoutOtherDevices`, and by a
  /// route that only saves the user.
  const changes = ['/others?password=secret-of-Ann', '/password?to=new'];

  for (final MapEntry(key: driver, value: env) in drivers.entries) {
    final onPg = env['DB_CONNECTION'] == 'pgsql';
    group(driver, tags: onPg ? 'integration' : null, () {
      setUp(() => start(env));

      test('the other devices are logged out, this one is not', () async {
        for (final (i, change) in changes.indexed) {
          final query = i == 0 ? 'id=1' : 'id=1&remember=1';
          final (here, there) = (await login(query), await login(query));
          expect(await body('/put?key=cart&value=full', there), 'put');
          expect((await get(change, here)).status, 200);
          expect(await body('/who', here), 'web 1', reason: change);

          final refused = await get('/who', there);
          expect(refused.status, 401, reason: change);
          // Once: with nothing left of the session, and no remember cookie.
          expect(await body('/who', there), 'guest', reason: change);
          expect(await body('/value?key=cart', there), 'none');
          expect(there.cookies[_remember], anyOf(isNull, 'deleted'));
          expect(await body('/who', here), 'web 1', reason: change);
        }
      });

      test('a request of this device beside the change keeps it', () async {
        for (final change in changes) {
          for (final changeLast in [true, false]) {
            final here = await login();
            final (page, form) = (here.copy(), here.copy());
            final read = await slow('/slow?gate=a', page);
            final save = await slow('$change&gate=b', form, gate: 'b');
            for (final finish in changeLast ? [read, save] : [save, read]) {
              expect((await finish()).status, 200);
            }
            final reason = '$change, last: $changeLast';
            expect(await body('/who', form), 'web 1', reason: reason);
            // Nothing in the slower answer puts the browser back.
            if (!changeLast) {
              expect(page.cookies, here.cookies, reason: reason);
            }
          }
          await get('/reset', _Jar());
        }
      });

      test(
        'also one that meets the new password with the old session',
        () async {
          final here = await login();
          final (page, form) = (here.copy(), here.copy());
          final read = await slow('/who', page, gate: 'users');
          expect((await get(changes.first, form)).status, 200);
          final late = await read();
          // It does not know this user any more, and says so without a cookie:
          // the session has moved to the other answer.
          expect(late.status, 401);
          expect(late.headers.all('set-cookie'), isEmpty);
          expect(await body('/who', form), 'web 1');
        },
      );

      test('another device that reads the user again is out too', () async {
        final (here, there) = (await login(), await login());
        final running = await slow('/refresh?gate=a', there);
        expect((await get(changes.first, here)).status, 200);
        expect((await running()).status, 200);
        expect((await get('/who', there)).status, 401);
        expect(await body('/who', there), 'guest');
      });

      test('a logout beside it stands', () async {
        for (final (query, logoutLast) in [
          for (final query in ['id=1', 'id=1&remember=1'])
            for (final last in [true, false]) (query, last),
        ]) {
          final here = await login(query);
          final (out, form) = (here.copy(), here.copy());
          final logout = await slow('/logout?gate=a', out);
          final save = await slow(
            '/others?password=secret-of-Ann&gate=b',
            form,
            gate: 'b',
          );
          for (final finish in logoutLast ? [save, logout] : [logout, save]) {
            expect((await finish()).status, 200);
          }
          expect(await body('/who', out), 'guest', reason: '$logoutLast');
          expect(await body('/who', form), 'guest', reason: '$logoutLast');
        }
      });

      test('two guards: one user in both, and one in each', () async {
        for (final change in changes) {
          final both = await login();
          await get('/login?guard=admin&id=1', both);
          expect(await body('/who', both), 'web 1 admin 1');
          expect((await get(change, both)).status, 200);
          expect(await body('/who', both), 'web 1 admin 1', reason: change);
          await get('/reset', _Jar());
        }
        // Another user's password ends the session they are in, whole.
        final each = await login();
        await get('/login?guard=admin&id=2', each);
        final bob = await login('id=2');
        await get('/others?password=secret-of-Bob', bob);
        expect((await get('/who', each)).status, 401);
        expect(await body('/who', each), 'guest');
        expect(await body('/who', bob), 'web 2');
      });
    });
  }

  group('any driver', () {
    Future<void> boot([Map<String, String> env = const {}]) =>
        start({'SESSION_DRIVER': 'array', ...env});

    /// Puts a session with [attributes] in the store, as another application
    /// would, and a browser that has it.
    Future<_Jar> stored(
      Map<String, Object?> attributes, {
      bool json = false,
    }) async {
      final id = Session.generateId();
      final data = {'_token': 'a' * 40, _login: 1, ...attributes};
      await app.run(
        () => App.make<SessionManager>().handler.write(
          id,
          json ? jsonEncode(data) : phpSerialize(data),
        ),
      );
      return _Jar()..cookies[_cookie] = id;
    }

    Future<Object?> entry(_Jar jar, [String guard = 'web']) async {
      final value = await body('/value?key=password_hash_$guard', jar);
      return value == 'none' ? null : value;
    }

    String hmac(String hash, [String key = _key]) =>
        '${Hmac(sha256, utf8.encode(key)).convert(utf8.encode(hash))}';

    for (final compat in ['11', '12', '13']) {
      test('a session shared with Laravel $compat', () async {
        await boot({'COMPAT_LARAVEL_VERSION': compat});
        final hash = await password();
        final own = compat == '11' ? hash : hmac(hash);
        for (final json in [false, compat == '13']) {
          // The bare hash: Laravel 11, and 12 before 12.45. Both read it.
          for (final value in [hash, hmac(hash)]) {
            final jar = await stored({'password_hash_web': value}, json: json);
            expect(await body('/who', jar), 'web 1');
            expect(await entry(jar), own);
          }
          for (final value in [hmac('other'), 'x', '', 7, true]) {
            final jar = await stored({'password_hash_web': value}, json: json);
            expect((await get('/who', jar)).status, 401, reason: '$value');
            expect(await body('/who', jar), 'guest');
          }
        }
        // A login here leaves what that version compares.
        expect(await entry(await login()), own);
      });

      test('a remember cookie of another device, Laravel $compat', () async {
        await boot({'COMPAT_LARAVEL_VERSION': compat});
        for (final change in changes) {
          final here = await login('id=1&remember=1');
          final there = await login('id=1&remember=1');
          final before = here.cookies[_remember];
          // The browser was closed: only the remember cookie is left.
          there.cookies.remove(_cookie);
          expect((await get(change, here)).status, 200);
          expect(await body('/who', there), 'guest', reason: change);
          if (change == changes.first) {
            // The one of this device goes on.
            expect(here.cookies[_remember], isNot(before));
            here.cookies.remove(_cookie);
            expect(await body('/who', here), 'web 1');
            expect(await entry(here), isNotNull);
          }
          await get('/reset', _Jar());
        }
      });
    }

    test(
      'a session without the entry gets it, and is not logged out',
      () async {
        await boot();
        final jar = await stored({'cart': 'full'});
        expect(await body('/who', jar), 'web 1');
        expect(await body('/value?key=cart', jar), 'full');
        expect(await entry(jar), hmac(await password()));
        await get(changes.first, await login());
        expect((await get('/who', jar)).status, 401);
      },
    );

    test('also when the guard was asked before auth.session', () async {
      for (final compat in ['11', '13']) {
        await boot({'COMPAT_LARAVEL_VERSION': compat});
        final there = await login('id=1&remember=1');
        there.cookies.remove(_cookie);
        expect((await get('/auth-first', there.copy())).status, 200);
        await get(changes.last, await login());
        for (final path in ['/auth-first', '/auth-first-read']) {
          final late = there.copy();
          expect((await get(path, late)).status, 401, reason: '$compat $path');
          late.cookies.remove(_remember);
          expect(await body('/who', late), 'guest', reason: '$compat $path');
        }
      }
    });

    test('also when a route without auth.session was asked before', () async {
      for (final compat in ['11', '13']) {
        await boot({'COMPAT_LARAVEL_VERSION': compat});
        final there = await login('id=1&remember=1');
        there.cookies.remove(_cookie);
        final fits = there.copy();
        expect(await body('/who-plain', fits), 'web 1');
        expect(await body('/who', fits.copy()), 'web 1', reason: compat);
        await get(changes.last, await login());
        // Logged in by it there, with the password of before.
        expect((await get('/who', fits)).status, 401, reason: compat);
        final late = there.copy();
        expect(await body('/who-plain', late), 'guest', reason: compat);
        expect(await body('/who', late), 'guest', reason: compat);
      }
    });

    test('a remember cookie that no longer counts is not renewed', () async {
      for (final compat in ['11', '13']) {
        for (final change in ['/others-plain?password=new', '/password?to=b']) {
          // Its token is an old one, or only its password.
          for (final ended in ['/logout', '/put?key=a&value=b']) {
            await boot({'COMPAT_LARAVEL_VERSION': compat});
            final here = await login('id=1&remember=1');
            here.cookies.remove(_cookie);
            final other = await login();
            await get('/password?to=new', other);
            await get(ended, other);
            // Without "remember me"; the cookie of the same user stays.
            expect((await get('/login?id=1', here)).status, 200);
            expect((await get(change, here)).status, 200);
            expect(await body('/who', here), 'web 1');
            here.cookies.remove(_cookie);
            await get('/who', here);
            expect(
              await body('/who', here),
              'guest',
              reason: '$compat $change $ended',
            );
          }
        }
      }
    });

    test('this device keeps its remember cookie with a new password', () async {
      for (final compat in ['11', '13']) {
        for (final change in [
          '/others-then-password',
          '/password-then-others',
          ...changes,
        ]) {
          await boot({'COMPAT_LARAVEL_VERSION': compat});
          final here = await login('id=1&remember=1');
          await get('/login?guard=admin&id=1&remember=1', here);
          final query = change.contains('?') ? '' : '?password=secret-of-Ann';
          expect((await get('$change$query', here)).status, 200);
          expect(await body('/who', here), 'web 1 admin 1');
          here.cookies.remove(_cookie);
          expect(
            await body('/who', here),
            'web 1 admin 1',
            reason: '$compat $change',
          );
        }
      }
    });

    test('a login and a new password in one request', () async {
      for (final compat in ['11', '13']) {
        await boot({'COMPAT_LARAVEL_VERSION': compat});
        final here = _Jar();
        expect(await body('/login-then-password', here), 'saved');
        expect(await body('/who', here), 'web 1', reason: compat);
        here.cookies.remove(_cookie);
        expect(await body('/who', here), 'web 1', reason: compat);
      }
    });

    test('a new password that is rolled back changes nothing', () async {
      await boot();
      final here = await login();
      expect(await body('/password-rolled-back', here), 'rolled back');
      expect(await body('/who', here), 'web 1');
      // Also when the users went out of reach, which rolled it back.
      await get('/password-rolled-back?down=1', here);
      users.outage = null;
      expect(await body('/who', here), 'web 1');
    });

    test(
      'a message for the next page outlives an outage of the users',
      () async {
        await boot();
        final jar = await login();
        await get('/flash', jar);
        users.outage = const SocketException('refused');
        expect((await get('/who', jar)).status, 503);
        users.outage = null;
        expect(await body('/value?key=note', jar), 'kept');
        expect(await body('/value?key=note', jar), 'none');
      },
    );

    test('a new APP_KEY does not log everybody out', () async {
      const old = 'base64:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA=';
      await boot({'APP_PREVIOUS_KEYS': old});
      final hash = await password();
      final jar = await stored({'password_hash_web': hmac(hash, old)});
      expect(await body('/who', jar), 'web 1');
      expect(await entry(jar), hmac(hash));
      final remembered = _Jar()
        ..cookies[_remember] = '1|token-of-Ann|${hmac(hash, old)}';
      expect(await body('/who', remembered), 'web 1');
    });

    test(
      'while the users cannot be read: 503, and the session stays',
      () async {
        await boot();
        final jar = await login();
        final before = jar.copy();
        for (final error in [
          const ServiceUnavailableHttpException(),
          const SocketException('refused'),
        ]) {
          users.outage = error;
          // A page that does not ask who the user is, too.
          for (final path in ['/who', '/value?key=x']) {
            final during = await get(path, jar);
            expect(during.status, 503);
            expect(jar.cookies[_cookie], before.cookies[_cookie]);
          }
          expect(await body('/value?key=x', _Jar()), 'none');
          users.outage = null;
          expect(await body('/who', before.copy()), 'web 1');
        }
      },
    );

    test(
      'a polling route refuses, and leaves the session to the next page',
      () async {
        await boot({'APP_DEBUG': 'true'});
        final jar = await login();
        await get(changes.first, await login());
        for (var i = 0; i < 2; i++) {
          final poll = await get('/poll', jar);
          expect(poll.status, 401);
          expect(poll.headers.all('set-cookie'), isEmpty);
        }
        expect((await get('/who', jar)).status, 401);
        expect(await body('/who', jar), 'guest');
        expect((await get('/poll', await login())).status, 200);
        // Nor does it add an entry.
        final without = await stored({});
        expect((await get('/poll', without)).status, 200);
      },
    );

    test(
      'a browser goes to the login page, and comes back from there',
      () async {
        await boot({'APP_DEBUG': 'true'});
        final jar = await login();
        await get(changes.first, await login());
        Future<Response> page(String path) =>
            jar.send(app, path, accept: 'text/html');
        // Also from a page that only reads its session.
        final poll = await page('/poll');
        expect(
          (poll.status, poll.headers.first('location')),
          (302, '/sign-in'),
        );
        final refused = await page('/who');
        expect(
          (refused.status, refused.headers.first('location')),
          (302, '/sign-in'),
        );
        expect(await body('/value?key=url.intended', jar), endsWith('/who'));
      },
    );

    test('a guest and a guard nobody uses cost no query', () async {
      await boot();
      users.asked = 0;
      await get('/value?key=x', _Jar());
      expect(users.asked, 0);
      final jar = await login();
      users.asked = 0;
      expect(await body('/who', jar), 'web 1');
      expect(users.asked, 1);
    });

    test('a wrong password changes nothing', () async {
      await boot();
      final (here, there) = (await login(), await login());
      final before = (await password(), here.cookies[_cookie]);
      final answer = await body('/others?password=guess', here);
      expect(answer, contains('does not match the current password'));
      expect(answer, isNot(contains('guess')));
      expect((await password(), here.cookies[_cookie]), before);
      expect(await body('/who', there), 'web 1');
      // Nobody logged in: nothing to do, as in Laravel.
      expect(await body('/others?password=guess', _Jar()), 'done');
    });

    test('not on a route that only reads its session', () async {
      await boot();
      final before = await password();
      final answer = await get(
        '/others-read?password=secret-of-Ann',
        await login(),
      );
      expect(_text(answer), contains('session.read'));
      expect(await password(), before);
    });

    test(
      'a provider that keeps the old hash is an error, not a success',
      () async {
        await boot();
        users.keepsHash = true;
        final jar = await login();
        final answer = await body('/others?password=secret-of-Ann', jar);
        expect(answer, contains('new hash'));
      },
    );

    test('a user without a password is not compared', () async {
      for (final compat in ['11', '13']) {
        await boot({'COMPAT_LARAVEL_VERSION': compat});
        await app.run(
          () => DB.table('users').where('id', 1).update({'password': null}),
        );
        final jar = await login('id=1&remember=1');
        expect(await body('/who', jar), 'web 1');
        expect(await entry(jar), isNull);
        // Laravel's guard refuses their remember cookie from 12 on.
        jar.cookies.remove(_cookie);
        expect(await body('/who', jar), compat == '11' ? 'web 1' : 'guest');
      }
    });

    test('a password that is taken away ends no session, a random one '
        'does', () async {
      await boot();
      final other = await login();
      await get(changes.first, await login());
      final before = other.copy();
      Future<void> store(String? hash) => app.run(
        () => DB.table('users').where('id', 1).update({'password': hash}),
      );
      await store(null);
      expect(await body('/who', other), 'web 1');
      final without = await login();
      await store(await Hash.make(Str.random(40)));
      expect((await get('/who', before)).status, 401);
      // It had nothing to compare, as the guide says.
      expect(await body('/who', without), 'web 1');
    });

    test('a user that is not saved yet, set for the request, is not '
        'compared', () async {
      await boot();
      for (final jar in [_Jar(), await login()]) {
        final response = await get('/unsaved', jar);
        expect((response.status, _text(response)), (200, 'unsaved'));
      }
    });

    test('the remember cookies end also when another guard cannot say who '
        'its user is', () async {
      await boot();
      final here = await login();
      await get('/login?guard=admin&id=1', here);
      final before = await app.run(
        () => DB.table('users').where('id', 1).value<String>('remember_token'),
      );
      admins.outage = const SocketException('refused');
      final answer = await get('/others-plain?password=secret-of-Ann', here);
      expect(answer.status, 500);
      admins.outage = null;
      final after = await app.run(
        () => DB.table('users').where('id', 1).value<String>('remember_token'),
      );
      expect(after, isNot(before));
    });

    test('the entry of another user does not outlive a login', () async {
      for (final compat in ['11', '13']) {
        await boot({'COMPAT_LARAVEL_VERSION': compat});
        final jar = await login();
        expect(await entry(jar), isNotNull);
        await get('/login-plain?id=2', jar);
        expect(await body('/who', jar), 'web 2', reason: compat);
        // `guard.logout()` alone keeps the rest of the session.
        await get('/logout-guard-only', jar);
        expect(await entry(jar), isNull);
      }
    });

    test(
      'in the web group with authenticateSessions, by name without',
      () async {
        for (final inGroup in [true, false]) {
          final app = Application.configure(basePath: '.')
              .withEnv({'APP_ENV': 'testing', 'APP_KEY': _key})
              .withSession(authenticateSessions: inGroup)
              .create();
          await app.boot();
          addTearDown(app.shutdown);
          final web = app.middleware.groupEntries('web');
          expect(web.take(3), ['encrypt_cookies', 'session', 'csrf']);
          expect(web.skip(3), inGroup ? ['auth.session'] : isEmpty);
        }
      },
    );
  });
}

const String _cookie = 'my_app_session';
const String _hash = '59ba36addc2b2f9401580f014c7f58ea4e30989d';
const String _login = 'login_web_$_hash';
const String _remember = 'remember_web_$_hash';
const String _key = 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=';

/// A schema of its own: other test files use the same database.
const String _schema = 'daravel_auth_session';

Map<String, String> _onPg(String url) => {
  'DB_CONNECTION': 'pgsql',
  'DB_URL': url,
  'DB_SEARCH_PATH': _schema,
};

String _text(Response response) =>
    utf8.decode((response.body as BytesBody).bytes);

/// A browser.
final class _Jar {
  final Map<String, String> cookies = {};

  _Jar copy() => _Jar()..cookies.addAll(cookies);

  Future<Response> send(
    Application app,
    String path, {
    String accept = 'application/json',
  }) async {
    final uri = Uri.parse(path);
    final response = await app.handle(
      Request.fake(
        path: uri.path,
        query: uri.queryParameters,
        headers: {
          'accept': accept,
          'cookie': [
            for (final MapEntry(:key, :value) in cookies.entries) '$key=$value',
          ].join('; '),
        },
      ),
    );
    for (final line in response.headers.all('set-cookie')) {
      final pair = line.split(';').first;
      final cut = pair.indexOf('=');
      cookies[pair.substring(0, cut)] = pair.substring(cut + 1);
    }
    return response;
  }
}

Application _app(
  String base,
  Map<String, String> env,
  _Users users,
  _Users admins,
  Future<void> Function(String? gate) wait,
) => Application.configure(basePath: base)
    .withEnv({
      'APP_ENV': 'testing',
      'APP_NAME': 'My App',
      'APP_DEBUG': 'true',
      'APP_KEY': _key,
      'DB_DATABASE': ':memory:',
      ...env,
    })
    .withLogLevel(LogLevel.emergency)
    .withMiddleware((middleware) => middleware.redirectGuestsTo('/sign-in'))
    .withSession()
    .withMigrations(const [
      CreateSessionsTable(),
      CreateCacheTable(),
      _CreateUsers(),
    ])
    .withAuth(
      (auth) => auth
        ..session<_User>('web', users)
        ..session<_User>('admin', admins),
    )
    .withRouting(
      // `auth` before `auth.session`, as Laravel's documentation has them.
      then: [
        (router) {
          for (final (path, session) in [
            ('/auth-first', 'session'),
            ('/auth-first-read', 'session.read'),
          ]) {
            router.get(path, (_) => 'in').middleware([
              session,
              'auth:web',
              'auth.session',
            ]);
          }
        },
      ],
      // Without cookie encryption, for the ids to be seen.
      webMiddleware: const ['session', 'csrf', 'auth.session'],
      web: (router) {
        SessionGuard<_User> guard([String? name]) =>
            Auth.guard(name ?? 'web') as SessionGuard<_User>;
        Future<Object?> login(Request request) async {
          await guard(request.query['guard']).login(
            (await _User.definition.query().find(request.queryInt('id')))!,
            remember: request.query['remember'] != null,
          );
          return 'in';
        }

        Future<Object?> others(Request request) async {
          await wait(request.query['gate']);
          await guard().logoutOtherDevices(request.query['password']!);
          return 'done';
        }

        Future<Object?> who(Request request) async {
          final ids = [
            for (final name in ['web', 'admin'])
              if (await Auth.guard(name).id() case final id?) '$name $id',
          ];
          return ids.isEmpty ? 'guest' : ids.join(' ');
        }

        router
          ..get('/login', login)
          ..get('/login-plain', login).withoutMiddleware(['auth.session'])
          ..get('/logout', (Request request) async {
            await wait(request.query['gate']);
            await guard().logout();
            await request.session.invalidate();
            return 'out';
          })
          ..get('/logout-guard-only', (_) async {
            await guard().logout();
            return 'out';
          })
          ..get('/unsaved', (_) async {
            // As `actingAs` of a factory's `make()` does.
            guard().setUser(_User()..setAttr('password', 'hash'));
            return 'unsaved';
          })
          ..get('/others', others)
          ..get('/others-plain', others).withoutMiddleware(['auth.session'])
          ..get('/others-read', others).middleware(['session.read'])
          ..get('/password', (Request request) async {
            final user = (await guard().user())!;
            await wait(request.query['gate']);
            user.setAttr('password', await Hash.make(request.query['to']!));
            await user.save();
            return 'saved';
          })
          ..get('/others-then-password', (Request request) async {
            await guard().logoutOtherDevices(request.query['password']!);
            final user = (await guard().user())!
              ..setAttr('password', await Hash.make('new'));
            await user.save();
            return 'saved';
          })
          ..get('/login-then-password', (_) async {
            final user = (await _User.definition.query().find(1))!;
            await guard().login(user, remember: true);
            user.setAttr('password', await Hash.make('new'));
            await user.save();
            return 'saved';
          })
          ..get('/password-then-others', (_) async {
            final user = (await guard().user())!
              ..setAttr('password', await Hash.make('new'));
            await user.save();
            await guard().logoutOtherDevices('new');
            return 'saved';
          })
          ..get('/password-rolled-back', (Request request) async {
            final user = (await guard().user())!;
            try {
              await DB.transaction(() async {
                user.setAttr('password', await Hash.make('new'));
                await user.save();
                throw StateError('later');
              });
            } on StateError {
              if (request.query['down'] != null) {
                users.outage = const SocketException('refused');
              }
              return 'rolled back';
            }
          })
          ..get('/flash', (Request request) {
            request.session.flash('note', 'kept');
            return 'flashed';
          })
          // Ann's password as it was, for the next round of a test.
          ..get('/reset', (_) async {
            await DB.table('users').where('id', 1).update({
              'password': await Hash.make('secret-of-Ann'),
            });
            return 'reset';
          })
          ..get('/refresh', (Request request) async {
            final user = (await guard().user())!;
            await wait(request.query['gate']);
            await user.refresh();
            return 'read again';
          })
          ..get('/slow', (Request request) async {
            final id = await guard().id();
            await wait(request.query['gate']);
            request.session.put('slow', true);
            return 'slow $id';
          })
          ..get(
            '/poll',
            (_) async => 'poll ${await guard().id()}',
          ).middleware(['session.read'])
          ..get('/put', (Request request) {
            request.session.put(request.query['key']!, request.query['value']);
            return 'put';
          })
          ..get(
            '/value',
            (Request request) =>
                '${request.session.get<Object>(request.query['key']!) ?? 'none'}',
          )
          ..get('/who', who)
          ..get('/who-plain', who).withoutMiddleware(['auth.session']);
      },
    )
    .create();

/// Users that can wait, or be out of reach.
final class _Users implements UserProvider<_User> {
  _Users(this._wait);

  final Future<void> Function(String? gate) _wait;
  final _users = ModelUserProvider<_User>(_User.definition);

  /// What every read fails with.
  Object? outage;

  /// How often a user was read.
  int asked = 0;

  /// Whether a new hash is asked for in vain.
  bool keepsHash = false;

  @override
  Future<_User?> retrieveById(Object id) async {
    asked++;
    if (outage case final error?) {
      throw error;
    }
    await _wait('users');
    return _users.retrieveById(id);
  }

  @override
  Future<_User?> retrieveByToken(Object id, String token) =>
      _users.retrieveByToken(id, token);

  @override
  Future<bool> validateCredentials(_User user, Map<String, Object?> given) =>
      _users.validateCredentials(user, given);

  @override
  Future<void> updateRememberToken(_User user, String token) =>
      _users.updateRememberToken(user, token);

  @override
  Future<void> rehashPasswordIfRequired(
    _User user,
    Map<String, Object?> credentials, {
    bool force = false,
  }) async {
    if (!keepsHash) {
      await _users.rehashPasswordIfRequired(user, credentials, force: force);
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _User extends Model with AuthenticatableModel {
  static final ModelDefinition<_User> definition = ModelDefinition<_User>(
    table: 'users',
    factory: _User.new,
  );

  @override
  ModelDefinition<_User> get modelDefinition => definition;
}

final class _CreateUsers extends Migration {
  const _CreateUsers();

  @override
  String get name => '2026_01_01_000000_create_users';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('users', (table) {
    table.id();
    table.string('name');
    table.string('password').nullable();
    table.string('remember_token').nullable();
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('users');
}
