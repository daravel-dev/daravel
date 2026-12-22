import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' hide Hash;
import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

const String appKey = 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
const String cookie = 'my_app_session';

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'password'],
    hidden: ['password'],
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  int get id => getAttr('id');
}

final class CreateUsers extends Migration {
  const CreateUsers();

  @override
  String get name => '2026_01_01_000000_create_users';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('users', (table) {
    table.id();
    table.string('name');
    table.string('email').unique();
    table.string('password');
    table.string('remember_token').nullable();
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('users');
}

void main() {
  late Directory base;
  late Application app;
  late TestClient client;
  late String loginKey;
  late Map<String, String> jar;

  Application build(
    Map<String, String> env,
  ) => Application.configure(basePath: base.path)
      .withEnv({
        'APP_ENV': 'testing',
        'APP_NAME': 'My App',
        'APP_KEY': appKey,
        'DB_DATABASE': ':memory:',
        'SESSION_DRIVER': 'array',
        ...env,
      })
      .withLogLevel(LogLevel.warning)
      .withSession(csrfExcept: const ['*'])
      .withMigrations(const [CreateUsers()])
      .withAuth(
        (auth) =>
            auth.session<User>('web', ModelUserProvider<User>(User.definition)),
      )
      .withRouting(
        web: (router) => router.group((r) {
          SessionGuard<User> guard() =>
              App.make<AuthManager>().guard('web') as SessionGuard<User>;
          r.post('/login', (request) async {
            final ok = await guard().attempt({
              'email': await request.input<String>('email'),
              'password': await request.input<String>('password'),
            });
            return {'ok': ok, 'id': request.session.id};
          });
          r.post('/logout-then-fail', (request) async {
            await guard().logout();
            throw const HttpException(500, 'after logout');
          });
          r.post('/logout', (request) async {
            await guard().logout();
            await request.session.invalidate();
            return {'still': await guard().check()};
          });
          r
              .get(
                '/me',
                (request) async => {
                  'id': await guard().id(),
                  'session': request.session.id,
                  'all': request.session.all,
                },
              )
              .middleware(['auth:web']);
          r.get(
            '/via',
            (request) async => {
              'id': await guard().id(),
              'via': guard().viaRemember,
            },
          );
          r
              .get(
                '/via/read',
                (request) async => {
                  'id': await guard().id(),
                  'via': guard().viaRemember,
                },
              )
              .middleware(const ['session.read']);
          r
              .post('/logout/read', (request) async {
                await guard().logout();
                return {'still': await guard().check()};
              })
              .middleware(const ['session.read']);
          r
              .post('/remember/read', (request) async {
                final ok = await guard().attempt({
                  'email': 'ana@x.io',
                  'password': 'secret',
                }, remember: true);
                return {'ok': ok, 'id': await guard().id()};
              })
              .middleware(const ['session.read']);
          Future<User> user(Request request) async =>
              (await User.definition.query().find(request.routeParams['id']!))!;
          r.post('/login-as/{id}', (request) async {
            await guard().login(await user(request));
            return {'id': await guard().id()};
          });
          r
              .post('/login-as/{id}/read', (request) async {
                await guard().login(await user(request));
                return {'id': await guard().id()};
              })
              .middleware(const ['session.read']);
          r.post('/remember-then/{id}', (request) async {
            await guard().attempt({
              'email': 'ana@x.io',
              'password': 'secret',
            }, remember: true);
            await guard().login(await user(request));
            return {'id': await guard().id()};
          });
          r.post('/remember', (request) async {
            final ok = await guard().attempt({
              'email': 'ana@x.io',
              'password': 'secret',
            }, remember: true);
            return {'ok': ok};
          });
        }, middleware: const ['web']),
      )
      .create();

  Future<void> start([Map<String, String> env = const {}]) async {
    app = build(env);
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().run();
      await User.definition.query().create({
        'name': 'Ana',
        'email': 'ana@x.io',
        'password': await Hash.make('secret'),
      });
      await User.definition.query().create({
        'name': 'Ben',
        'email': 'ben@x.io',
        'password': 'x',
      });
    });
    client = TestClient(app);
    jar = {};
  }

  /// Keeps the session cookie between requests, as a browser.
  Map<String, String> headers() => {
    'accept': 'application/json',
    if (jar.isNotEmpty)
      'cookie': [
        for (final MapEntry(:key, :value) in jar.entries)
          '$key=${Uri.encodeComponent(value)}',
      ].join('; '),
  };

  T keep<T extends TestResponse>(T response) {
    for (final line in response.headers.all('set-cookie')) {
      final equals = line.indexOf('=');
      final name = line.substring(0, equals);
      final value = line.substring(equals + 1, line.indexOf(';'));
      if (name == 'XSRF-TOKEN') {
        continue;
      }
      if (value.isEmpty || value == 'deleted') {
        jar.remove(name);
      } else {
        jar[name] = Uri.decodeComponent(value);
      }
    }
    return response;
  }

  Future<TestResponse> login([String password = 'secret']) async => keep(
    await client.post(
      '/login',
      json: {'email': 'ana@x.io', 'password': password},
      headers: headers(),
    ),
  );

  setUp(() async {
    base = Directory.systemTemp.createTempSync('daravel_guard');
    loginKey =
        'login_web_${sha1.convert(utf8.encode(r'Illuminate\Auth\SessionGuard'))}';
    await start();
  });

  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  test('a session guard whose name holds a dot stops the boot', () async {
    for (final (name, fits) in [
      ('my.app', false),
      ('.', false),
      ('my-app_2', true),
    ]) {
      final other = Application.configure(basePath: base.path)
          .withEnv(const {'APP_ENV': 'testing', 'APP_KEY': appKey})
          .withLogLevel(LogLevel.emergency)
          .withSession()
          .withAuth(
            (auth) => auth.session<User>(
              name,
              ModelUserProvider<User>(User.definition),
            ),
          )
          .create();
      addTearDown(other.shutdown);
      await expectLater(
        other.boot(),
        fits
            ? completes
            : throwsA(
                isA<ConfigException>().having(
                  (e) => e.message,
                  'message',
                  allOf(contains('[$name]'), contains('dot')),
                ),
              ),
        reason: name,
      );
    }
  });

  test('the session key is Laravel\'s', () {
    final guard = SessionGuard<User>(
      name: 'web',
      provider: ModelUserProvider<User>(User.definition),
    );
    expect(guard.sessionKey, loginKey);
    expect(guard.passwordHashKey, 'password_hash_web');
  });

  test('a guest gets 401', () async {
    expect((await client.get('/me', headers: headers())).status, 401);
  });

  test('wrong credentials log nobody in', () async {
    expect((await login('nope')).jsonMap['ok'], isFalse);
    expect((await client.get('/me', headers: headers())).status, 401);
  });

  test('login stores the id under Laravel\'s key, with a new id', () async {
    final before = keep(await client.get('/me', headers: headers()));
    expect(before.status, 401);
    final first = await login();
    expect(first.jsonMap['ok'], isTrue);

    final me = keep(await client.get('/me', headers: headers()));
    me.assertOk();
    expect(me.jsonMap['id'], 1);
    final all = me.jsonMap['all']! as Map;
    expect(all[loginKey], 1);
  });

  test('password_hash_web as Laravel 12 and 13 write it', () async {
    await login();
    final me = keep(await client.get('/me', headers: headers()));
    final all = me.jsonMap['all']! as Map;
    final hash = await app.run(() async {
      final user = await User.definition.query().find(1);
      return user!.authPassword!;
    });
    expect(
      all['password_hash_web'],
      '${Hmac(sha256, utf8.encode(appKey)).convert(utf8.encode(hash))}',
    );
  });

  test('for Laravel 8 to 11 a login keeps the password hash itself', () async {
    for (final compat in const ['8', '9', '10', '11']) {
      await app.shutdown();
      await start({'COMPAT_LARAVEL_VERSION': compat});
      await login();
      final me = keep(await client.get('/me', headers: headers()));
      final hash = await app.run(
        () async =>
            (await DB.table('users').where('id', 1).first())!['password'],
      );
      // What AuthenticateSession there compares it with.
      expect(
        (me.jsonMap['all']! as Map)['password_hash_web'],
        hash,
        reason: compat,
      );
    }
  });

  test('a session Laravel wrote is a login here', () async {
    const id = 'LaravelWroteThisSessionIdOfFortyChars123';
    final handler =
        app.container.make<SessionManager>().handler as ArraySessionHandler;
    await handler.write(id, jsonEncode({'_token': 't' * 40, loginKey: 1}));
    final encrypted = await app.run(() async {
      final encrypter = Crypt.encrypter;
      final prefix = CookieValuePrefix.create(cookie, encrypter.key);
      return encrypter.encryptString('$prefix$id');
    });
    final me = await client.get(
      '/me',
      headers: {'cookie': '$cookie=${Uri.encodeComponent(encrypted)}'},
    );
    expect(me.jsonMap['id'], 1);
  });

  test('a logout holds when the handler fails afterwards', () async {
    await login();
    final failed = keep(
      await client.post('/logout-then-fail', headers: headers()),
    );
    expect(failed.status, 500);
    expect((await client.get('/me', headers: headers())).status, 401);
  });

  test('logout ends it', () async {
    await login();
    final out = keep(await client.post('/logout', headers: headers()));
    expect(out.jsonMap['still'], isFalse);
    expect((await client.get('/me', headers: headers())).status, 401);
  });

  group('remember me', () {
    String recaller() =>
        'remember_web_${sha1.convert(utf8.encode(r'Illuminate\Auth\SessionGuard'))}';

    /// The cookie's clear text, as Laravel's guard would read it.
    Future<String> clearCookie() => app.run(() async {
      final encrypter = Crypt.encrypter;
      final clear = await encrypter.decryptString(jar[recaller()]!);
      return CookieValuePrefix.remove(clear);
    });

    Future<Map<String, Object?>> row() =>
        app.run(() async => (await DB.table('users').first())!);

    /// The session records the store holds, by id.
    Future<Map<String, String>> records() => app.run(
      () async =>
          (App.make<SessionManager>().handler as ArraySessionHandler).payloads,
    );

    List<String> setCookies(TestResponse response) => [
      for (final line in response.headers.all('set-cookie'))
        line.substring(0, line.indexOf('=')),
    ];

    Future<void> rememberThenLoseTheSession() async {
      keep(await client.post('/remember', headers: headers()));
      jar.remove(cookie);
    }

    test('the cookie is Secure with an https APP_URL, as the session cookie '
        '(#844)', () async {
      for (final (secure, expected) in [(null, true), ('false', false)]) {
        await app.shutdown();
        await start({
          'APP_URL': 'https://shop.test',
          'SESSION_SECURE_COOKIE': ?secure,
        });
        final response = await client.post('/remember');
        final line = response.headers
            .all('set-cookie')
            .singleWhere((line) => line.startsWith('${recaller()}='));
        expect(line.split('; ').contains('secure'), expected);
      }
    });

    test('viaRemember is true for the request the cookie logged in', () async {
      await rememberThenLoseTheSession();
      final first = keep(await client.get('/via', headers: headers()));
      expect(first.jsonMap, {'id': 1, 'via': true});
      final second = keep(await client.get('/via', headers: headers()));
      expect(second.jsonMap, {'id': 1, 'via': false});
    });

    test(
      'viaRemember does not leak into a request without the cookie',
      () async {
        await rememberThenLoseTheSession();
        keep(await client.get('/via', headers: headers()));
        final other = await client.get('/via');
        expect(other.jsonMap, {'id': null, 'via': false});
      },
    );

    test('on a read-only session (#566) the cookie identifies the user '
        'for the request and the session is left as it was', () async {
      // In debug mode, where a write to a read-only session throws.
      await app.shutdown();
      await start({'APP_DEBUG': 'true'});
      await rememberThenLoseTheSession();
      final token = (await row())['remember_token'];
      expect(token, isNotNull);
      final stored = await records();
      final polled = await client.get('/via/read', headers: headers());
      expect(polled.jsonMap, {'id': 1, 'via': true});
      expect(setCookies(polled), isEmpty);
      expect((await row())['remember_token'], token);
      expect(await records(), stored);
      // The next page logs in from the cookie, as it would have.
      final next = keep(await client.get('/via', headers: headers()));
      expect(next.jsonMap, {'id': 1, 'via': true});
    });

    test('logout on a read-only route (#566) is refused in debug mode, and '
        'otherwise holds for the request only: the remember token, the '
        'cookies and the session stay', () async {
      for (final debug in [true, false]) {
        await app.shutdown();
        await start({'APP_DEBUG': '$debug'});
        keep(await client.post('/remember', headers: headers()));
        final token = (await row())['remember_token'];
        final stored = await records();
        final response = await client.post('/logout/read', headers: headers());
        if (debug) {
          response.assertStatus(500);
        } else {
          response.assertOk();
          expect(response.jsonMap['still'], isFalse);
        }
        expect(setCookies(response), isEmpty, reason: 'debug: $debug');
        expect((await row())['remember_token'], token);
        expect(await records(), stored);
        expect((await client.get('/me', headers: headers())).status, 200);
      }
    });

    test('login with remember on a read-only route (#566) is refused in '
        'debug mode, and otherwise sets no cookie and no remember '
        'token', () async {
      for (final debug in [true, false]) {
        await app.shutdown();
        await start({'APP_DEBUG': '$debug'});
        final response = await client.post(
          '/remember/read',
          headers: headers(),
        );
        if (debug) {
          response.assertStatus(500);
        } else {
          response.assertOk();
          expect(response.jsonMap, {'ok': true, 'id': 1});
        }
        expect(setCookies(response), isEmpty, reason: 'debug: $debug');
        expect((await row())['remember_token'], isNull);
        expect(await records(), isEmpty);
      }
    });

    test('the cookie logs in after the session is gone', () async {
      await rememberThenLoseTheSession();
      final me = keep(await client.get('/me', headers: headers()));
      me.assertOk();
      expect(me.jsonMap['id'], 1);
      expect((me.jsonMap['all']! as Map)[loginKey], 1);
    });

    test('the cookie is id|token|HMAC of the password', () async {
      keep(await client.post('/remember', headers: headers()));
      final user = await row();
      final token = user['remember_token']! as String;
      expect(token, hasLength(60));
      final mac = Hmac(sha256, utf8.encode(appKey));
      final hash = mac.convert(utf8.encode('${user['password']}'));
      expect(await clearCookie(), '1|$token|$hash');
    });

    test('Laravel 11 wrote the password hash itself', () async {
      await app.shutdown();
      await start(const {'COMPAT_LARAVEL_VERSION': '11'});
      await rememberThenLoseTheSession();
      final user = await row();
      expect(
        await clearCookie(),
        '1|${user['remember_token']}|${user['password']}',
      );
      expect((await client.get('/me', headers: headers())).status, 200);
    });

    test('a wrong token or password hash is refused', () async {
      await rememberThenLoseTheSession();
      final good = jar[recaller()]!;
      Future<void> forge(String clear) async {
        jar[recaller()] = await app.run(() async {
          final encrypter = Crypt.encrypter;
          final prefix = CookieValuePrefix.create(recaller(), encrypter.key);
          return encrypter.encryptString('$prefix$clear');
        });
      }

      final user = await row();
      await forge('1|${'x' * 60}|abc');
      expect((await client.get('/me', headers: headers())).status, 401);
      await forge('1|${user['remember_token']}|abc');
      expect((await client.get('/me', headers: headers())).status, 401);
      await forge('1|${user['remember_token']}');
      expect((await client.get('/me', headers: headers())).status, 401);
      jar[recaller()] = good;
      expect((await client.get('/me', headers: headers())).status, 200);
    });

    test('logout forgets the cookie and cycles the token', () async {
      keep(await client.post('/remember', headers: headers()));
      final before = (await row())['remember_token'];
      final stolen = jar[recaller()]!;
      keep(await client.post('/logout', headers: headers()));
      expect(jar.containsKey(recaller()), isFalse);
      expect((await row())['remember_token'], isNot(before));

      jar[recaller()] = stolen;
      expect((await client.get('/me', headers: headers())).status, 401);
    });

    test('a login without remember forgets the cookie of another user, whose '
        'token stays for their other devices', () async {
      keep(await client.post('/remember', headers: headers()));
      final token = (await row())['remember_token'];
      final login = keep(await client.post('/login-as/2', headers: headers()));
      expect(login.jsonMap['id'], 2);
      expect(jar.containsKey(recaller()), isFalse);
      expect((await row())['remember_token'], token);

      jar.remove(cookie);
      expect((await client.get('/me', headers: headers())).status, 401);
    });

    test('one of the same user keeps it, as in Laravel', () async {
      keep(await client.post('/remember', headers: headers()));
      final before = jar[recaller()];
      final login = keep(await client.post('/login-as/1', headers: headers()));
      expect(setCookies(login), isNot(contains(recaller())));
      expect(jar[recaller()], before);

      jar.remove(cookie);
      final me = await client.get('/me', headers: headers());
      expect(me.jsonMap['id'], 1);
    });

    test('nor is a cookie set for another user who logged in earlier in the '
        'same request', () async {
      for (final (id, remembered) in [(2, false), (1, true)]) {
        jar = {};
        final path = '/remember-then/$id';
        final login = keep(await client.post(path, headers: headers()));
        expect(login.jsonMap['id'], id);
        expect(jar.containsKey(recaller()), remembered, reason: path);
      }
    });

    test('a login on a read-only route leaves the cookie of another user '
        'as it is', () async {
      await app.shutdown();
      await start(const {'APP_DEBUG': 'false'});
      keep(await client.post('/remember', headers: headers()));
      final before = {...jar};
      final login = keep(
        await client.post('/login-as/2/read', headers: headers()),
      );
      expect(login.jsonMap['id'], 2);
      expect(setCookies(login), isEmpty);
      expect(jar, before);
    });
  });

  test('the guard needs a session', () async {
    await app.run(() async {
      final guard = SessionGuard<User>(
        name: 'web',
        provider: ModelUserProvider<User>(User.definition),
      );
      expect(() => guard.logout(), throwsStateError);
      expect(await guard.check(), isFalse);
    });
  });
}
