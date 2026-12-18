import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

const String appKey = 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';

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

/// The CSRF token in the encrypted XSRF-TOKEN cookie [value].
Future<String> decryptToken(Application app, String value) =>
    decryptCookie(app, 'XSRF-TOKEN', value);

/// The clear value of the encrypted cookie [name], once decrypted.
Future<String> decryptCookie(Application app, String name, String value) =>
    app.run(() async {
      final encrypter = Crypt.encrypter;
      final clear = await encrypter.decryptString(value);
      final prefix =
          '${Hmac(sha1, encrypter.key).convert(utf8.encode('${name}v2'))}|';
      expect(clear, startsWith(prefix), reason: 'encrypted once');
      return clear.substring(prefix.length);
    });

/// Counts the visits in the session.
Map<String, Object?> _visit(Request request) {
  final n = (request.session.get<int>('n') ?? 0) + 1;
  request.session.put('n', n);
  return {'n': n};
}

/// Counts the runs of [inner] under [name] in [runs].
final class Counting implements RunsBeforeBindings {
  const Counting(this.name, this.inner, this.runs);
  final String name;
  final Middleware inner;
  final Map<String, int> runs;
  @override
  Future<Response> handle(Request request, Next next) {
    runs[name] = (runs[name] ?? 0) + 1;
    return inner.handle(request, next);
  }
}

void main() {
  late Directory base;
  late Application app;
  late TestClient client;
  final runs = <String, int>{};

  /// Routes that name nothing of the web group: left to decide, they are
  /// mounted in it.
  void unnamed(Router router) {
    router.get('/bare', (request) => {'id': request.session.id});
    router.post('/bare', (_) => {'ok': true});
    router.post('/hooks/pay', (_) => {'ok': true}).withoutMiddleware(const [
      'csrf',
    ]);
    router.ws('/live-web', (socket, request) {});
    router.ws('/live', (socket, request) {}).withoutMiddleware(const ['web']);
  }

  /// Routes that name the group or its middleware themselves.
  void named(Router router) {
    // A session middleware of the route's own, inside the group's.
    router.get('/own/direct', _visit).middleware([
      StartSessionMiddleware(lottery: Random(1)),
    ]);
    router.get('/own/alias', _visit).middleware(const ['session_own']);
    router.get('/own/read', (request) => {'n': request.session.get<int>('n')});
    router
        .get(
          '/own/cookies',
          (request) =>
              Response.json({'flavor': request.cookie('flavor')})
                  .withCookie('flavor', 'mint'),
        )
        .middleware(const [
          EncryptCookiesMiddleware(except: ['theme']),
        ]);
    router.post('/own/hook', (_) => {'ok': true}).middleware([
      VerifyCsrfTokenMiddleware(except: const ['own/hook']),
    ]);
    router.group((r) {
      r.get('/wrapped', (request) => {'id': request.session.id});
      r.post('/wrapped', (_) => {'ok': true});
    }, middleware: const ['web']);
    router.post('/members', (_) => {'ok': true}).middleware(const [
      'encrypt_cookies',
      'session',
      'csrf',
    ]);
  }

  /// Boots the application with the [unnamed] routes, and the [named] ones
  /// unless [onlyUnnamed]. [webMiddleware] is the group by default, as the
  /// named routes name it themselves; `null` lets withRouting decide.
  Future<void> boot({
    List<Object>? webMiddleware = const ['web'],
    bool count = false,
    bool onlyUnnamed = false,
  }) async {
    var builder = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_NAME': 'My App',
          'APP_KEY': appKey,
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'array',
        })
        .withLogLevel(LogLevel.warning)
        .withSession()
        .withMiddleware(
          (m) => m.alias(
            'session_own',
            StartSessionMiddleware(lottery: Random(2)),
          ),
        );
    if (count) {
      // The web group names its members: these stand in for them.
      builder = builder.withMiddleware(
        (m) => m
          ..alias(
            'encrypt_cookies',
            Counting('encrypt_cookies', const EncryptCookiesMiddleware(), runs),
          )
          ..alias(
            'session',
            Counting('session', const StartSessionMiddleware(), runs),
          )
          ..alias(
            'csrf',
            Counting('csrf', const VerifyCsrfTokenMiddleware(), runs),
          ),
      );
    }
    app = builder
        .withRouting(
          web: (router) {
            unnamed(router);
            if (!onlyUnnamed) {
              named(router);
            }
          },
          webMiddleware: webMiddleware,
        )
        .create();
    await app.boot();
    client = TestClient(app);
  }

  setUp(() {
    base = Directory.systemTemp.createTempSync('daravel_session_web');
    runs.clear();
  });

  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  List<String> setCookies(TestResponse response, String name) => [
    for (final line in response.headers.all('set-cookie'))
      if (line.startsWith('$name=')) line,
  ];

  /// A session cookie and its CSRF token, from a GET of [path].
  Future<(String, String)> page(String path) async {
    final response = await client.get(path);
    response.assertOk();
    final cookie = cookieValue(response, 'my_app_session')!;
    final token = await decryptToken(app, cookieValue(response, 'XSRF-TOKEN')!);
    return (cookie, token);
  }

  Map<String, String> headers(String cookie, [String? token]) => {
    'cookie': 'my_app_session=${Uri.encodeComponent(cookie)}',
    'x-csrf-token': ?token,
  };

  group('withRouting(web:) with withSession()', () {
    test('a web route has the session without naming the group', () async {
      await boot(webMiddleware: null, onlyUnnamed: true);
      final response = await client.get('/bare');
      response.assertOk();
      expect(Session.isValidId(response.jsonMap['id'] as String), isTrue);
      expect(setCookies(response, 'my_app_session'), hasLength(1));
      expect(setCookies(response, 'XSRF-TOKEN'), hasLength(1));
    });

    test('a POST without the token is refused, with it passes', () async {
      await boot(webMiddleware: null, onlyUnnamed: true);
      final (cookie, token) = await page('/bare');
      final refused = await client.post(
        '/bare',
        json: {},
        headers: headers(cookie),
      );
      expect(refused.status, 419);
      final passed = await client.post(
        '/bare',
        json: {},
        headers: headers(cookie, token),
      );
      passed.assertOk();
    });

    test(
      'withoutMiddleware([csrf]) takes a webhook out of the check',
      () async {
        await boot(webMiddleware: null, onlyUnnamed: true);
        (await client.post('/hooks/pay', json: {})).assertOk();
      },
    );

    test('routes wrapped in web, or naming its members, run each once: one '
        'session cookie, one XSRF-TOKEN', () async {
      await boot();
      final (cookie, token) = await page('/wrapped');
      for (final path in ['/wrapped', '/members']) {
        final refused = await client.post(
          path,
          json: {},
          headers: headers(cookie),
        );
        expect(refused.status, 419, reason: path);
        final passed = await client.post(
          path,
          json: {},
          headers: headers(cookie, token),
        );
        passed.assertOk();
        expect(setCookies(passed, 'my_app_session'), hasLength(1));
        expect(setCookies(passed, 'XSRF-TOKEN'), hasLength(1));
      }
      final route = app.router.routes.singleWhere(
        (route) => route.path == '/wrapped' && route.methods.contains('POST'),
      );
      expect(route.runningMiddlewareEntries, [
        'encrypt_cookies',
        'session',
        'csrf',
      ]);
    });

    test('each of the group runs once, counted', () async {
      await boot(count: true);
      final (cookie, token) = await page('/wrapped');
      for (final path in ['/bare', '/wrapped', '/members']) {
        runs.clear();
        final response = await client.post(
          path,
          json: {},
          headers: headers(cookie, token),
        );
        response.assertOk();
        expect(runs, {
          'encrypt_cookies': 1,
          'session': 1,
          'csrf': 1,
        }, reason: path);
      }
    });

    test('a browser() client posts once a GET gave it the XSRF-TOKEN '
        'cookie', () async {
      await boot(webMiddleware: null, onlyUnnamed: true);
      final browser = client.browser();
      expect((await browser.post('/bare', json: {})).status, 419);
      (await browser.get('/bare')).assertOk();
      (await browser.post('/bare', json: {})).assertOk();
    });

    test('a WebSocket route runs the group unless it leaves it out', () async {
      await boot(webMiddleware: null, onlyUnnamed: true);
      // A request that is no upgrade answers 426 after the middleware.
      final inGroup = await client.get('/live-web');
      expect(inGroup.status, 426);
      expect(setCookies(inGroup, 'my_app_session'), hasLength(1));
      final outside = await client.get('/live');
      expect(outside.status, 426);
      expect(outside.headers.all('set-cookie'), isEmpty);
      final route = app.router.routes.singleWhere((r) => r.path == '/live');
      expect(route.runningMiddlewareEntries, isEmpty);
    });

    for (final path in ['/own/direct', '/own/alias']) {
      test('a session middleware of the route inside the group\'s keeps the '
          'writes, with one cookie ($path)', () async {
        await boot();
        final browser = client.browser();
        for (final n in [1, 2]) {
          final response = await browser.get(path);
          response.assertOk();
          expect(response.jsonMap['n'], n, reason: path);
          expect(setCookies(response, 'my_app_session'), hasLength(1));
        }
        expect((await browser.get('/own/read')).jsonMap['n'], 2);
      });
    }

    test('cookie encryption of the route inside the group\'s: cookies '
        'decrypt and encrypt once', () async {
      await boot();
      final browser = client.browser();
      final first = await browser.get('/own/cookies');
      first.assertOk();
      expect(setCookies(first, 'flavor'), hasLength(1));
      expect(
        await decryptCookie(app, 'flavor', cookieValue(first, 'flavor')!),
        'mint',
      );
      expect((await browser.get('/own/cookies')).jsonMap['flavor'], 'mint');
    });

    test('a CSRF middleware of the route\'s own does not exempt it: the '
        'group\'s checks first', () async {
      await boot();
      expect((await client.post('/own/hook', json: {})).status, 419);
    });

    test('left to decide, routes that name the group or its middleware '
        'themselves keep it to those routes, as on 1.28', () async {
      await boot(webMiddleware: null);
      final post = await client.post('/bare', json: {});
      post.assertOk();
      expect(post.headers.all('set-cookie'), isEmpty);
      expect((await client.post('/wrapped', json: {})).status, 419);
      expect((await client.post('/members', json: {})).status, 419);
    });

    test('webMiddleware: const [] keeps web routes out of it', () async {
      await boot(webMiddleware: const []);
      final post = await client.post('/bare', json: {});
      post.assertOk();
      expect(post.headers.all('set-cookie'), isEmpty);
      // Where the route names the group, it still runs.
      expect((await client.post('/wrapped', json: {})).status, 419);
    });
  });
}
