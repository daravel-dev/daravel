import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

const String appKey = 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=';

/// The cookie value (URL-decoded) of `set-cookie: name=value; ...`.
String? cookieValue(TestResponse response, String name) {
  for (final line in response.headers.all('set-cookie')) {
    if (line.startsWith('$name=')) {
      final end = line.indexOf(';');
      return Uri.decodeComponent(
        line.substring(name.length + 1, end == -1 ? line.length : end),
      );
    }
  }
  return null;
}

/// Decrypts an encrypted cookie as Laravel's EncryptCookies would read it.
Future<String> decryptCookie(Application app, String name, String value) =>
    app.run(() async {
      final encrypter = Crypt.encrypter;
      final clear = await encrypter.decryptString(value);
      final prefix =
          '${Hmac(sha1, encrypter.key).convert(utf8.encode('${name}v2'))}|';
      expect(clear, startsWith(prefix), reason: 'CookieValuePrefix of $name');
      return clear.substring(prefix.length);
    });

/// Re-encrypts a cookie value the way the browser would send it back.
Future<String> encryptCookie(Application app, String name, String value) =>
    app.run(() async {
      final encrypter = Crypt.encrypter;
      final prefix =
          '${Hmac(sha1, encrypter.key).convert(utf8.encode('${name}v2'))}|';
      return encrypter.encryptString('$prefix$value');
    });

/// What `SessionConfig.check` says of an application with [values].
Iterable<ConfigIssue> _check(Map<String, String> values) {
  final env = Env.fromMap(values);
  return SessionConfig.check(
    env,
    ConfigRepository()
      ..register(AppConfig.fromEnv(env))
      ..register(SessionConfig.fromEnv(env)),
  );
}

void main() {
  late Directory base;
  late Application app;
  late TestClient client;

  Application build(Map<String, String> env) =>
      Application.configure(basePath: base.path)
          .withEnv({
            'APP_ENV': 'testing',
            'APP_NAME': 'My App',
            'APP_KEY': appKey,
            'DB_DATABASE': ':memory:',
            'SESSION_DRIVER': 'array',
            ...env,
          })
          .withLogLevel(LogLevel.warning)
          .withSession(csrfExcept: const ['webhooks/*'])
          .withMigrations(const [CreateSessionsTable()])
          .withRouting(
            web: (router) => router.group((r) {
              r.get('/put', (request) {
                request.session.put('name', 'Jane');
                request.session.flash('status', 'saved');
                return {'id': request.session.id};
              });
              r.get('/get', (request) {
                final session = request.session;
                return {
                  'name': session.get<String>('name'),
                  'status': session.get<String>('status'),
                  'previous': session.previousUrl,
                  'current': identical(Session.current, session),
                };
              });
              r.post('/submit', (request) => {'ok': true});
              r.get('/put-then-fail', (request) {
                request.session.put('name', 'Jane');
                throw const HttpException(403, 'no');
              });
              r.get('/cookies', (request) {
                final response = Response.text('ok');
                response.headers
                  ..add('set-cookie', 'no-value')
                  ..add('set-cookie', 'theme=dark; Path=/');
                return response;
              });
              r.post('/webhooks/pay', (_) => {'ok': true});
              r.post('/logout', (request) async {
                await request.session.invalidate();
                return {'id': request.session.id};
              });
            }, middleware: const ['web']),
          )
          .create();

  setUp(() async {
    base = Directory.systemTemp.createTempSync('daravel_session');
    app = build(const {});
    await app.boot();
    client = TestClient(app);
  });

  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  group('StartSession + EncryptCookies', () {
    test('the cookie is named after the app, encrypted, with Laravel\'s '
        'prefix, and carries the session across requests', () async {
      final first = await client.get('/put');
      first.assertOk();
      final sessionId = first.jsonMap['id'] as String;
      expect(Session.isValidId(sessionId), isTrue);

      final cookie = cookieValue(first, 'my_app_session')!;
      // Encrypted: not the id itself, but Laravel's Crypt payload...
      expect(cookie, isNot(sessionId));
      expect(
        jsonDecode(utf8.decode(base64.decode(cookie))),
        containsPair('mac', isA<String>()),
      );
      // ...of the prefixed id.
      expect(await decryptCookie(app, 'my_app_session', cookie), sessionId);
      final line = first.headers
          .all('set-cookie')
          .firstWhere((l) => l.startsWith('my_app_session='));
      expect(line, contains('; Max-Age=7200; path=/; httponly; samesite=lax'));

      final second = await client.get(
        '/get',
        headers: {'cookie': 'my_app_session=${Uri.encodeComponent(cookie)}'},
      );
      expect(second.jsonMap, {
        'name': 'Jane',
        'status': 'saved',
        'previous': 'http://localhost/put',
        'current': true,
      });

      // Flash data lives for one request.
      final third = await client.get(
        '/get',
        headers: {'cookie': 'my_app_session=${Uri.encodeComponent(cookie)}'},
      );
      expect(third.jsonMap['status'], isNull);
      expect(third.jsonMap['name'], 'Jane');
    });

    test(
      'a cookie line without a value leaves those behind it encrypted',
      () async {
        final response = await client.get('/cookies');
        expect(response.headers.all('set-cookie'), contains('no-value'));
        final theme = cookieValue(response, 'theme')!;
        expect(await decryptCookie(app, 'theme', theme), 'dark');
        expect(cookieValue(response, 'my_app_session'), isNotNull);
      },
    );

    test('a forged or foreign cookie starts a new session', () async {
      final forged = await encryptCookie(app, 'other_name', 'x' * 40);
      final response = await client.get(
        '/get',
        headers: {
          'cookie':
              'my_app_session=${Uri.encodeComponent(forged)}; '
              'plain=${'y' * 40}',
        },
      );
      response.assertOk();
      expect(response.jsonMap['name'], isNull);
      final issued = await decryptCookie(
        app,
        'my_app_session',
        cookieValue(response, 'my_app_session')!,
      );
      expect(issued, isNot('x' * 40));
    });

    test('the payload in the store is what Laravel serializes', () async {
      final response = await client.get('/put');
      final id = response.jsonMap['id'] as String;
      final handler =
          app.container.make<SessionManager>().handler as ArraySessionHandler;
      final payload = handler.payloads[id]!;
      final data = phpUnserialize(payload) as Map<String, Object?>;
      expect(data['name'], 'Jane');
      expect(data['status'], 'saved');
      expect((data['_token'] as String).length, 40);
      expect(data['_flash'], {
        'old': ['status'],
        'new': <Object?>[],
      });
      expect(data['_previous'], {'url': 'http://localhost/put'});
      expect(payload, startsWith('a:'));
    });

    test('invalidate empties the session and changes the id', () async {
      final first = await client.get('/put');
      final cookie = cookieValue(first, 'my_app_session')!;
      final oldId = first.jsonMap['id'] as String;
      final token = await decryptCookie(
        app,
        'XSRF-TOKEN',
        cookieValue(first, 'XSRF-TOKEN')!,
      );
      final logout = await client.post(
        '/logout',
        headers: {
          'cookie': 'my_app_session=${Uri.encodeComponent(cookie)}',
          'x-csrf-token': token,
        },
      );
      logout.assertOk();
      final newId = logout.jsonMap['id'] as String;
      expect(newId, isNot(oldId));
      final handler =
          app.container.make<SessionManager>().handler as ArraySessionHandler;
      expect(handler.payloads.containsKey(oldId), isFalse);
      final data = phpUnserialize(handler.payloads[newId]!) as Map;
      expect(data.containsKey('name'), isFalse);
    });
  });

  test(
    'a failing handler still saves the session and sets its cookie',
    () async {
      final failed = await client.get('/put-then-fail');
      expect(failed.status, 403);
      final cookie = cookieValue(failed, 'my_app_session');
      expect(cookie, isNotNull, reason: 'no Set-Cookie on an error response');
      expect(
        await decryptCookie(app, 'my_app_session', cookie!),
        hasLength(Session.idLength),
        reason: 'the cookie is encrypted like any other',
      );
      final next = await client.get(
        '/get',
        headers: {'cookie': 'my_app_session=${Uri.encodeComponent(cookie)}'},
      );
      expect(next.jsonMap['name'], 'Jane');
    },
  );

  group('VerifyCsrfToken', () {
    late String cookie;
    late String xsrfCookie;
    late String token;

    setUp(() async {
      final page = await client.get('/get');
      cookie = cookieValue(page, 'my_app_session')!;
      xsrfCookie = cookieValue(page, 'XSRF-TOKEN')!;
      token = await decryptCookie(app, 'XSRF-TOKEN', xsrfCookie);
      expect(token.length, 40);
      final xsrfLine = page.headers
          .all('set-cookie')
          .firstWhere((l) => l.startsWith('XSRF-TOKEN='));
      // Readable by scripts, as Laravel sets it.
      expect(xsrfLine, isNot(contains('httponly')));
    });

    Map<String, String> withSession([Map<String, String> extra = const {}]) => {
      'cookie': 'my_app_session=${Uri.encodeComponent(cookie)}',
      ...extra,
    };

    test('a POST without a token is 419 CSRF token mismatch.', () async {
      final response = await client.post(
        '/submit',
        json: {'a': 1},
        headers: withSession(),
      );
      expect(response.status, 419);
      expect(response.jsonMap, {'message': 'CSRF token mismatch.'});
    });

    test('_token input, X-CSRF-TOKEN and X-XSRF-TOKEN pass', () async {
      final viaInput = await client.post(
        '/submit',
        json: {'_token': token},
        headers: withSession(),
      );
      viaInput.assertOk();
      final viaHeader = await client.post(
        '/submit',
        json: {},
        headers: withSession({'x-csrf-token': token}),
      );
      viaHeader.assertOk();
      // Axios echoes the XSRF-TOKEN cookie, still encrypted.
      final viaXsrf = await client.post(
        '/submit',
        json: {},
        headers: withSession({'x-xsrf-token': xsrfCookie}),
      );
      viaXsrf.assertOk();
      final wrong = await client.post(
        '/submit',
        json: {},
        headers: withSession({'x-csrf-token': 'x' * 40}),
      );
      expect(wrong.status, 419);
    });

    test('reads and excepted paths skip the check', () async {
      (await client.get('/get', headers: withSession())).assertOk();
      final webhook = await client.post(
        '/webhooks/pay',
        json: {},
        headers: withSession(),
      );
      webhook.assertOk();
    });
  });

  group('database driver', () {
    test('rows are Laravel\'s sessions table', () async {
      await app.shutdown();
      app = build(const {'SESSION_DRIVER': 'database'});
      await app.boot();
      await app.run(() => App.make<Migrator>().run());
      client = TestClient(app);

      final first = await client.get('/put', headers: {'user-agent': 'UA/1'});
      final id = first.jsonMap['id'] as String;
      final row = await app.run(
        () => DB.table('sessions').where('id', id).first(),
      );
      expect(row, isNotNull);
      expect(row!['user_id'], isNull);
      expect(row['ip_address'], '127.0.0.1');
      expect(row['user_agent'], 'UA/1');
      final payload = utf8.decode(base64.decode('${row['payload']}'));
      expect((phpUnserialize(payload) as Map)['name'], 'Jane');
      final lastActivity = row['last_activity'] as int;
      expect(
        lastActivity,
        closeTo(Clock.now().millisecondsSinceEpoch ~/ 1000, 5),
      );

      // A session Laravel wrote: base64(serialize([...])).
      const laravelId = 'LaravelWroteThisSessionIdOfFortyChars123';
      await app.run(
        () => DB.table('sessions').insert({
          'id': laravelId,
          'payload': base64.encode(
            utf8.encode(
              'a:2:{s:6:"_token";s:40:"${'t' * 40}";s:4:"name";s:3:"Joe";}',
            ),
          ),
          'last_activity': Clock.now().millisecondsSinceEpoch ~/ 1000,
        }),
      );
      final laravelCookie = await encryptCookie(
        app,
        'my_app_session',
        laravelId,
      );
      final shared = await client.get(
        '/get',
        headers: {
          'cookie': 'my_app_session=${Uri.encodeComponent(laravelCookie)}',
        },
      );
      expect(shared.jsonMap['name'], 'Joe');

      Future<Object?> nameWith(Object lastActivity) async {
        final updated = await app.run(
          () => DB.table('sessions').where('id', laravelId).update({
            'last_activity': lastActivity,
          }),
        );
        expect(updated, 1, reason: 'the row is there');
        final read = await client.get(
          '/get',
          headers: {
            'cookie': 'my_app_session=${Uri.encodeComponent(laravelCookie)}',
          },
        );
        return read.jsonMap['name'];
      }

      final now = Clock.now().millisecondsSinceEpoch ~/ 1000;
      expect(await nameWith('$now'), 'Joe');
      // A row whose last_activity is no number reads as empty.
      expect(await nameWith('soon'), isNull);
      // So does an expired one. Last: the request that reads it may be one of
      // the 2 in 100 that sweep, and then the row is gone.
      expect(await nameWith(now - 121 * 60), isNull);
    });

    test('an unchanged session in the same second is updated, not inserted '
        'again (MySQL and MariaDB count changed rows, #132)', () async {
      freezeTime();
      await app.shutdown();
      app = build(const {'SESSION_DRIVER': 'database'});
      await app.boot();
      await app.run(() => App.make<Migrator>().run());
      // MySQL's affected rows on SQLite: an UPDATE that changes no column
      // is skipped, so it reports 0 for a row that exists.
      await app.run(
        () => DB.statement('''
          CREATE TRIGGER sessions_changed_rows BEFORE UPDATE ON sessions
          WHEN NEW.payload IS OLD.payload
            AND NEW.last_activity IS OLD.last_activity
            AND NEW.user_id IS OLD.user_id
            AND NEW.ip_address IS OLD.ip_address
            AND NEW.user_agent IS OLD.user_agent
          BEGIN SELECT RAISE(IGNORE); END
        '''),
      );
      client = TestClient(app);

      final first = await client.get('/get');
      first.assertOk();
      final cookie = cookieValue(first, 'my_app_session')!;
      final headers = {
        'cookie': 'my_app_session=${Uri.encodeComponent(cookie)}',
      };
      for (var i = 0; i < 3; i++) {
        (await client.get('/get', headers: headers)).assertOk();
      }
      final rows = await app.run(() => DB.table('sessions').count());
      expect(rows, 1);
    });

    test('a row created after the read is updated instead of failing on '
        'the primary key', () async {
      await app.shutdown();
      app = build(const {'SESSION_DRIVER': 'database'});
      await app.boot();
      await app.run(() async {
        await App.make<Migrator>().run();
        final handler = DatabaseSessionHandler(
          lifetime: const Duration(minutes: 120),
        );
        const id = 'RaceRaceRaceRaceRaceRaceRaceRaceRaceRace';
        expect(await handler.read(id), isNull);
        // Another request writes the session meanwhile.
        await DB.table('sessions').insert({
          'id': id,
          'payload': base64.encode(utf8.encode('a:0:{}')),
          'last_activity': 0,
        });
        await handler.write(id, 'a:1:{s:4:"name";s:4:"Jane";}');
        final rows = await DB.table('sessions').get();
        expect(rows, hasLength(1));
        expect(
          utf8.decode(base64.decode('${rows.single['payload']}')),
          'a:1:{s:4:"name";s:4:"Jane";}',
        );
        // A write without a read in this isolate looks the row up.
        await handler.write(id, 'a:0:{}');
        expect(await handler.read(id), 'a:0:{}');
      });
    });
  });

  group('file driver', () {
    test('one file per session under storage/framework/sessions', () async {
      await app.shutdown();
      app = build(const {'SESSION_DRIVER': 'file'});
      await app.boot();
      client = TestClient(app);
      final first = await client.get('/put');
      final id = first.jsonMap['id'] as String;
      final file = File('${base.path}/storage/framework/sessions/$id');
      expect(file.existsSync(), isTrue);
      expect(file.readAsStringSync(), startsWith('a:'));
      final cookie = cookieValue(first, 'my_app_session')!;
      final second = await client.get(
        '/get',
        headers: {'cookie': 'my_app_session=${Uri.encodeComponent(cookie)}'},
      );
      expect(second.jsonMap['name'], 'Jane');
    });
  });

  group('cache driver', () {
    test('the payload is the value under the session id in SESSION_STORE, '
        'for SESSION_LIFETIME', () async {
      freezeTime();
      await app.shutdown();
      app = build(const {
        'SESSION_DRIVER': 'cache',
        'SESSION_STORE': 'array',
        'SESSION_LIFETIME': '30',
        'CACHE_PREFIX': 'my_app_cache_',
      });
      await app.boot();
      client = TestClient(app);

      final handler = await app.run(
        () async => App.make<SessionManager>().handler,
      );
      expect(handler, isA<CacheSessionHandler>());
      final first = await client.get('/put');
      final id = first.jsonMap['id'] as String;
      final stored = await app.run(() => Cache.store('array').get<String>(id));
      expect((phpUnserialize(stored!) as Map)['name'], 'Jane');
      expect(
        await app.run(
          () => App.make<CacheManager>()
              .store('memory')
              .store
              .get('my_app_cache_$id'),
        ),
        stored,
        reason: 'CACHE_PREFIX goes before the id, as the store prefixes',
      );

      final cookie = cookieValue(first, 'my_app_session')!;
      final headers = {
        'cookie': 'my_app_session=${Uri.encodeComponent(cookie)}',
      };
      expect(
        (await client.get('/get', headers: headers)).jsonMap['name'],
        'Jane',
      );

      travel(const Duration(minutes: 31));
      expect(
        (await client.get('/get', headers: headers)).jsonMap['name'],
        isNull,
        reason: 'the entry expired with the session lifetime',
      );

      await app.run(() async {
        final cache = (handler as CacheSessionHandler).cache;
        await handler.write('x' * 40, 'a:0:{}');
        expect(await handler.read('x' * 40), 'a:0:{}');
        await handler.destroy('x' * 40);
        expect(await cache.get<Object>('x' * 40), isNull);
      });
    });

    test('SESSION_DRIVER=redis without daravel_redis says what is '
        'missing', () async {
      await app.shutdown();
      app = build(const {'SESSION_DRIVER': 'redis'});
      await app.boot();
      await expectLater(
        app.run(() async => App.make<SessionManager>().handler),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('withRedis()'),
          ),
        ),
      );
    });
  });

  group('Session (unit)', () {
    test('flash, reflash, keep and now follow Laravel', () async {
      final handler = ArraySessionHandler(lifetime: const Duration(hours: 1));
      final session = Session(name: 's', handler: handler);
      await session.start();
      session.flash('a', 1);
      session.now('b', 2);
      expect(session.get<int>('a'), 1);
      expect(session.get<int>('b'), 2);
      await session.save();

      final next = Session(name: 's', handler: handler, id: session.id);
      await next.start();
      expect(next.get<int>('a'), 1, reason: 'flashed to the next request');
      expect(next.has('b'), isFalse, reason: 'now() lasted one request');
      next.reflash();
      await next.save();

      final third = Session(name: 's', handler: handler, id: session.id);
      await third.start();
      expect(third.get<int>('a'), 1, reason: 'reflashed');
      await third.save();

      final fourth = Session(name: 's', handler: handler, id: session.id);
      await fourth.start();
      expect(fourth.has('a'), isFalse);
      expect(fourth.token, isNotNull);
    });

    test('dot keys, pull, push, increment, regenerate', () async {
      final handler = ArraySessionHandler(lifetime: const Duration(hours: 1));
      final session = Session(name: 's', handler: handler);
      await session.start();
      session.put('cart.items', ['a']);
      session.push('cart.items', 'b');
      expect(session.get<List<Object?>>('cart.items'), ['a', 'b']);
      expect(session.all['cart'], {
        'items': ['a', 'b'],
      });
      expect(session.increment('hits'), 1);
      expect(session.increment('hits', 2), 3);
      expect(session.pull<int>('hits'), 3);
      expect(session.has('hits'), isFalse);
      final token = session.token;
      final id = session.id;
      await session.regenerate();
      expect(session.id, isNot(id));
      expect(session.token, isNot(token));
      expect(session.get<List<Object?>>('cart.items'), ['a', 'b']);
    });

    test('increment counts on from a number that is text', () {
      // As a form gives it. PHP adds to it: '5' + 1 is 6.
      final handler = ArraySessionHandler(lifetime: const Duration(hours: 1));
      final session = Session(name: 's', handler: handler)..put('qty', '5');
      expect(session.increment('qty'), 6);
      expect(session.get<int>('qty'), 6);
      session.put('qty', '5');
      expect(session.decrement('qty', 2), 3);
      // The other ways in which PHP takes a text for a whole number.
      for (final (text, next) in const [
        ('5e1', 51),
        ('5.0', 6),
        (' 5 ', 6),
        ('+5', 6),
        ('-5', -4),
        ('1e999', 1),
        ('five', 1),
        ('9007199254740993', 9007199254740994),
        // An int does not hold it.
        ('1e20', 1),
        ('-1e20', 1),
      ]) {
        session.put('qty', text);
        expect(session.increment('qty'), next, reason: "'$text'");
      }
      session.put('qty', 1e20);
      expect(session.increment('qty'), isNonNegative);
    });

    test('an invalid cookie id is replaced', () {
      final handler = ArraySessionHandler(lifetime: const Duration(hours: 1));
      expect(Session(name: 's', handler: handler, id: 'short').id.length, 40);
      expect(
        Session(name: 's', handler: handler, id: '${'a' * 39}!').id,
        isNot('${'a' * 39}!'),
      );
    });
  });

  group('Laravel 13 JSON sessions', () {
    // SessionGuard::getName() for the `web` guard.
    const loginKey = 'login_web_59ba36addc2b2f9401580f014c7f58ea4e30989d';
    const laravelId = 'JsonWrittenByLaravelSessionIdOfFortyChar';

    /// A row as Laravel 13 writes it: `base64(json_encode($attributes))`.
    Future<void> insertRow(String payload) => app.run(
      () => DB.table('sessions').insert({
        'id': laravelId,
        'payload': base64.encode(utf8.encode(payload)),
        'last_activity': Clock.now().millisecondsSinceEpoch ~/ 1000,
      }),
    );

    Future<String> storedPayload() async {
      final row = await app.run(
        () => DB.table('sessions').where('id', laravelId).first(),
      );
      return utf8.decode(base64.decode('${row!['payload']}'));
    }

    Future<TestResponse> visit(String path) async {
      final cookie = await encryptCookie(app, 'my_app_session', laravelId);
      return client.get(
        path,
        headers: {'cookie': 'my_app_session=${Uri.encodeComponent(cookie)}'},
      );
    }

    setUp(() async {
      await app.shutdown();
      app = build(const {'SESSION_DRIVER': 'database'});
      await app.boot();
      await app.run(() => App.make<Migrator>().run());
      client = TestClient(app);
    });

    test('are read, and stay JSON with the login key intact', () async {
      await insertRow(
        jsonEncode({
          '_token': 't' * 40,
          '_flash': {'old': <Object?>[], 'new': <Object?>[]},
          loginKey: 7,
          'name': 'Joe',
        }),
      );

      expect((await visit('/get')).jsonMap['name'], 'Joe');

      final attributes = jsonDecode(await storedPayload()) as Map;
      expect(attributes[loginKey], 7, reason: 'Laravel keeps the user logged');
      expect(attributes['_token'], 't' * 40);
      expect(attributes['name'], 'Joe');
    });

    test('keep Laravel\'s flash data and untouched attributes', () async {
      await insertRow(
        '{"_token":"${'t' * 40}","_flash":{"old":[],"new":["status"]},'
        '"status":"Saved \\u00e9","errors":{"default":{"format":":message",'
        '"messages":{"email":["Required."]}}},"empty":[]}',
      );

      expect((await visit('/get')).jsonMap['status'], 'Saved é');

      final attributes = jsonDecode(await storedPayload()) as Map;
      expect(attributes['_flash'], {
        'old': ['status'],
        'new': <Object?>[],
      });
      expect(attributes['errors'], {
        'default': {
          'format': ':message',
          'messages': {
            'email': ['Required.'],
          },
        },
      });
      expect(attributes['empty'], isEmpty);
    });

    test('a PHP session stays PHP when the configured format is JSON, '
        'with the objects Laravel stored in it', () async {
      await app.shutdown();
      app = build(const {
        'SESSION_DRIVER': 'database',
        'SESSION_SERIALIZATION': 'json',
      });
      await app.boot();
      await app.run(() => App.make<Migrator>().run());
      client = TestClient(app);
      const object = PhpObject('App\\Cart', {'total': 3});
      await insertRow(
        phpSerialize({'_token': 't' * 40, 'name': 'Joe', 'cart': object}),
      );

      expect((await visit('/get')).jsonMap['name'], 'Joe');

      final attributes = phpUnserialize(await storedPayload())! as Map;
      expect(attributes['cart'], object);
    });

    test('new sessions use SESSION_SERIALIZATION; a logout starts over in '
        'it', () async {
      final handler = ArraySessionHandler(lifetime: const Duration(hours: 1));
      final session = Session(
        name: 's',
        handler: handler,
        serialization: 'json',
      );
      await session.start();
      session.put('name', 'Jane');
      await session.save();
      expect(
        jsonDecode(handler.payloads[session.id]!),
        containsPair('name', 'Jane'),
      );

      await handler.write(session.id, phpSerialize({'_token': 't' * 40}));
      final read = Session(
        name: 's',
        handler: handler,
        id: session.id,
        serialization: 'json',
      );
      await read.start();
      await read.invalidate();
      await read.save();
      expect(
        jsonDecode(handler.payloads[read.id]!),
        isA<Map<String, Object?>>(),
      );
    });

    test('with SESSION_ENCRYPT, Crypt::encrypt(json_encode()) is read and '
        'stays JSON', () async {
      await app.shutdown();
      app = build(const {'SESSION_ENCRYPT': 'true'});
      await app.boot();
      client = TestClient(app);
      final handler =
          app.container.make<SessionManager>().handler as ArraySessionHandler;
      final payload = await app.run(
        () => Crypt.encrypter.encrypt(
          jsonEncode({'_token': 't' * 40, 'name': 'Joe'}),
        ),
      );
      await handler.write(laravelId, payload);

      expect((await visit('/get')).jsonMap['name'], 'Joe');

      final clear = await app.run(
        () => Crypt.encrypter.decrypt<String>(handler.payloads[laravelId]!),
      );
      expect((jsonDecode(clear) as Map)['name'], 'Joe');
    });

    test('unreadable JSON starts an empty session', () async {
      await insertRow('{"_token":');

      expect((await visit('/get')).jsonMap['name'], isNull);
    });

    test('an unknown SESSION_SERIALIZATION stops the boot', () async {
      final broken = build(const {'SESSION_SERIALIZATION': 'yaml'});
      await expectLater(broken.boot, throwsA(isA<ConfigException>()));
    });
  });

  test('defaults follow laravel/laravel 11 to 13 (config/session.php)', () {
    final config = SessionConfig.fromEnv(Env.fromMap(const {}));
    expect(config.driver, 'database');
    expect(config.encrypt, isFalse);
    expect(config.partitioned, isFalse);
    expect(config.lifetime, const Duration(minutes: 120));
    expect(config.sameSite, 'lax');
    expect(config.serialization, 'php', reason: 'Laravel 12 has no such key');
    for (final (env, expected) in [
      (const {'COMPAT_LARAVEL_VERSION': '12'}, 'php'),
      (const {'COMPAT_LARAVEL_VERSION': '13'}, 'json'),
      (const {'COMPAT_LARAVEL_VERSION': '8.x'}, 'php'),
      (
        const {'COMPAT_LARAVEL_VERSION': '13', 'SESSION_SERIALIZATION': 'php'},
        'php',
      ),
      (const {'SESSION_SERIALIZATION': 'json'}, 'json'),
    ]) {
      expect(
        SessionConfig.fromEnv(Env.fromMap(env)).serialization,
        expected,
        reason: '$env',
      );
    }
    final set = SessionConfig.fromEnv(
      Env.fromMap(const {
        'SESSION_ENCRYPT': 'true',
        'SESSION_PARTITIONED_COOKIE': 'true',
      }),
    );
    expect(set.encrypt, isTrue);
    expect(set.partitioned, isTrue);
  });

  group('SESSION_ENCRYPT and SESSION_PARTITIONED_COOKIE', () {
    setUp(() async {
      await app.shutdown();
      app = build(const {
        'SESSION_ENCRYPT': 'true',
        'SESSION_PARTITIONED_COOKIE': 'true',
      });
      await app.boot();
      client = TestClient(app);
    });

    test('the payload is Crypt::encrypt(serialize(\$attributes)), as '
        'EncryptedStore stores it', () async {
      final first = await client.get('/put');
      final id = first.jsonMap['id'] as String;
      final handler =
          app.container.make<SessionManager>().handler as ArraySessionHandler;
      final stored = handler.payloads[id]!;
      expect(stored, isNot(startsWith('a:')));
      final clear = await app.run(() => Crypt.encrypter.decryptString(stored));
      // Crypt::encrypt serializes the serialized attributes once more.
      expect(clear, startsWith('s:'));
      final attributes = phpUnserialize(phpUnserialize(clear)! as String);
      expect((attributes! as Map)['name'], 'Jane');

      final cookie = cookieValue(first, 'my_app_session')!;
      final second = await client.get(
        '/get',
        headers: {'cookie': 'my_app_session=${Uri.encodeComponent(cookie)}'},
      );
      expect(second.jsonMap['name'], 'Jane');
    });

    test(
      'a session Laravel encrypted is read, a broken one starts empty',
      () async {
        const laravelId = 'EncryptedByLaravelSessionIdOfFortyChars1';
        final payload = await app.run(
          () => Crypt.encrypter.encryptString(
            phpSerialize(phpSerialize({'_token': 't' * 40, 'name': 'Joe'})),
          ),
        );
        final handler =
            app.container.make<SessionManager>().handler as ArraySessionHandler;
        await handler.write(laravelId, payload);
        await handler.write('BrokenPayloadSessionIdOfFortyCharacters1', 'junk');
        for (final (id, name) in [
          (laravelId, 'Joe'),
          ('BrokenPayloadSessionIdOfFortyCharacters1', null),
        ]) {
          final cookie = await encryptCookie(app, 'my_app_session', id);
          final response = await client.get(
            '/get',
            headers: {
              'cookie': 'my_app_session=${Uri.encodeComponent(cookie)}',
            },
          );
          expect(response.jsonMap['name'], name);
        }
      },
    );

    test('both cookies are Partitioned, as Laravel writes it', () async {
      final response = await client.get('/get');
      for (final name in ['my_app_session', 'XSRF-TOKEN']) {
        final line = response.headers
            .all('set-cookie')
            .firstWhere((l) => l.startsWith('$name='));
        expect(line, endsWith('; samesite=lax; partitioned'));
      }
    });
  });
  test('null in .env means not set, as in Laravel: SESSION_DOMAIN and '
      'SESSION_HTTP_ONLY', () {
    SessionConfig read(String line) =>
        SessionConfig.fromEnv(Env.fromMap(Env.parse(line)));
    for (final value in [
      'null',
      'NULL',
      '(null)',
      '"null"',
      "' null '",
      "' '",
      '',
    ]) {
      expect(read('SESSION_DOMAIN=$value').domain, isNull, reason: value);
      expect(read('SESSION_HTTP_ONLY=$value').httpOnly, isTrue, reason: value);
      expect(
        read('APP_URL=https://a.test\nSESSION_SECURE_COOKIE=$value').secure,
        isTrue,
        reason: value,
      );
    }
    expect(read('SESSION_DOMAIN=.shop.test').domain, '.shop.test');
    expect(read('SESSION_HTTP_ONLY=false').httpOnly, isFalse);
    expect(read('SESSION_HTTP_ONLY=true').httpOnly, isTrue);
  });

  group('SESSION_SECURE_COOKIE (#844)', () {
    const http = {'APP_URL': 'http://shop.test'};
    const https = {'APP_URL': 'https://shop.test'};

    test('unset, the cookie is Secure exactly when APP_URL is https, in every '
        'APP_ENV; an explicit value wins', () {
      const urls = <String?, bool>{
        null: false,
        '': false,
        'http://shop.test': false,
        'http://shop.test/?next=https://pay.test': false,
        'httpsx://shop.test': false,
        'shop.test': false,
        'https://shop.test': true,
        'https://shop.test:8443/app': true,
        'HTTPS://SHOP.TEST': true,
      };
      for (final MapEntry(key: url, value: isHttps) in urls.entries) {
        for (final env in [null, 'local', 'testing', 'staging', 'production']) {
          for (final (explicit, expected) in [
            (null, isHttps),
            ('', isHttps),
            // What env() of Laravel reads as null.
            ('null', isHttps),
            ('NULL', isHttps),
            ('(null)', isHttps),
            ('true', true),
            ('1', true),
            ('false', false),
            ('0', false),
          ]) {
            final values = {
              'APP_URL': ?url,
              'APP_ENV': ?env,
              'SESSION_SECURE_COOKIE': ?explicit,
            };
            expect(
              SessionConfig.fromEnv(Env.fromMap(values)).secure,
              expected,
              reason: '$values',
            );
          }
        }
      }
    });

    test('SESSION_SAME_SITE is read as Laravel reads it', () {
      for (final (value, expected) in const [
        (null, 'lax'),
        ('', null),
        ('null', null),
        ('NULL', null),
        ('(null)', null),
        ('Lax', 'lax'),
        ('Strict', 'strict'),
        ('elsewhere', 'elsewhere'),
      ]) {
        final config = SessionConfig.fromEnv(
          Env.fromMap({'SESSION_SAME_SITE': ?value}),
        );
        expect(config.sameSite, expected, reason: '$value');
      }
    });

    test('an https APP_URL makes SESSION_SAME_SITE=none enough by itself', () {
      List<String> issues(Map<String, String> values) => [
        for (final issue in _check(values)) issue.message,
      ];
      const none = {'SESSION_SAME_SITE': 'none'};
      expect(issues({...https, ...none}), isEmpty);
      expect(issues({...http, ...none}), [contains('SameSite=None')]);
      expect(issues({...https, ...none, 'SESSION_SECURE_COOKIE': 'false'}), [
        contains('SameSite=None'),
        // APP_ENV is production when it is not set.
        contains('is https'),
      ]);
    });

    test(
      'production: an https APP_URL with an explicit false warns (#350)',
      () {
        List<String> warnings(Map<String, String> values) => [
          for (final issue in _check({'APP_ENV': 'production', ...values}))
            if (issue.level == ConfigIssueLevel.warning) issue.message,
        ];

        for (final url in ['https://shop.test', 'HTTPS://SHOP.TEST']) {
          expect(
            warnings({'APP_URL': url, 'SESSION_SECURE_COOKIE': 'false'}).single,
            allOf(
              contains('APP_URL=$url'),
              contains('SESSION_SECURE_COOKIE=true'),
            ),
          );
          expect(warnings({'APP_URL': url}), isEmpty);
        }
        expect(warnings({...https, 'SESSION_SECURE_COOKIE': 'true'}), isEmpty);
        expect(warnings({...http, 'SESSION_SECURE_COOKIE': 'false'}), isEmpty);
        expect(
          warnings({
            ...https,
            'APP_ENV': 'local',
            'SESSION_SECURE_COOKIE': 'false',
          }),
          isEmpty,
        );
      },
    );

    /// The attributes of the cookie [name] that [response] sets.
    List<String> attributes(TestResponse response, String name) => response
        .headers
        .all('set-cookie')
        .singleWhere((line) => line.startsWith('$name='))
        .split('; ')
        .skip(1)
        .toList();

    Future<void> serve(Map<String, String> env) async {
      await app.shutdown();
      app = build(env);
      await app.boot();
      client = TestClient(app);
    }

    test('the session and the XSRF-TOKEN cookie carry Secure once', () async {
      for (final (env, times) in [
        (https, 1),
        ({...https, 'SESSION_SECURE_COOKIE': 'true'}, 1),
        ({...https, 'SESSION_SECURE_COOKIE': 'false'}, 0),
        (http, 0),
        ({...http, 'SESSION_SECURE_COOKIE': 'true'}, 1),
      ]) {
        await serve(env);
        final response = await client.get('/get');
        for (final name in ['my_app_session', 'XSRF-TOKEN']) {
          expect(
            attributes(response, name).where((a) => a == 'secure'),
            hasLength(times),
            reason: '$name with $env',
          );
        }
      }
    });

    test('a site reached over plain http while APP_URL is https loses its '
        'session, until SESSION_SECURE_COOKIE=false', () async {
      // As a browser on http://: it drops a Secure cookie, which the jar
      // of TestClient.browser() keeps.
      Future<Object?> nameAfterTwoVisits() async {
        final first = await client.get('/put');
        final kept = [
          for (final line in first.headers.all('set-cookie'))
            if (!line.split('; ').contains('secure')) line.split(';').first,
        ];
        final second = await client.get(
          '/get',
          headers: {if (kept.isNotEmpty) 'cookie': kept.join('; ')},
        );
        return second.jsonMap['name'];
      }

      await serve(https);
      expect(await nameAfterTwoVisits(), isNull);
      await serve({...https, 'SESSION_SECURE_COOKIE': 'false'});
      expect(await nameAfterTwoVisits(), 'Jane');
      await serve(http);
      expect(await nameAfterTwoVisits(), 'Jane');
    });
  });

  test('SessionConfig reads Laravel\'s variables', () {
    final config = SessionConfig.fromEnv(
      Env.fromMap(const {
        'APP_NAME': 'Toko Online 2',
        'SESSION_LIFETIME': '30',
        'SESSION_SAME_SITE': 'strict',
        'SESSION_DOMAIN': '.example.test',
      }),
    );
    expect(config.cookie, 'toko_online_2_session');
    expect(config.lifetime, const Duration(minutes: 30));
    expect(config.sameSite, 'strict');
    expect(config.domain, '.example.test');
    expect(config.store, isNull);
    expect(
      SessionConfig.fromEnv(Env.fromMap(const {})).cookie,
      'daravel_session',
    );
    final redis = SessionConfig.fromEnv(
      Env.fromMap(const {
        'SESSION_DRIVER': 'redis',
        'SESSION_CONNECTION': 'session',
        'SESSION_STORE': 'redis',
      }),
    );
    expect(redis.connection, 'session');
    expect(redis.store, 'redis');
    expect(redis.toMap()['store'], 'redis');
  });

  test('a session id is forty ASCII letters and digits, nothing else', () {
    final pattern = RegExp(r'^[A-Za-z0-9]{40}$');
    expect(Session.isValidId('a' * 39), isFalse);
    expect(Session.isValidId('a' * 41), isFalse);
    expect(Session.isValidId(''), isFalse);
    for (var unit = 0; unit < 0x180; unit++) {
      final char = String.fromCharCode(unit);
      for (final id in ['$char${'a' * 39}', '${'Z' * 39}$char']) {
        expect(Session.isValidId(id), pattern.hasMatch(id), reason: '$unit');
      }
    }
  });
}
