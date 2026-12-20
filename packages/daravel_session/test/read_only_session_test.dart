import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

const String appKey = 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';

/// The `array` driver's behaviour, counting what reaches the store.
final class _CountingHandler implements SessionHandler {
  final Map<String, String> stored = {};
  final List<String> writes = [];
  final List<String> destroys = [];
  int sweeps = 0;

  @override
  Future<String?> read(String id) async => stored[id];

  @override
  Future<void> write(String id, String payload, {Request? request}) async {
    writes.add(id);
    stored[id] = payload;
  }

  @override
  Future<void> destroy(String id) async {
    destroys.add(id);
    stored.remove(id);
  }

  @override
  Future<void> gc(Duration lifetime) async => sweeps++;
}

/// A read-only session (`session.read`, [ReadOnlySessionMiddleware]) for polling routes: it loads the session and its guard, and
/// writes nothing back, so a slow poll cannot undo what a form did
/// meanwhile (#566).
void main() {
  late Directory base;
  late Application app;
  late _CountingHandler handler;
  late MemoryHandler logs;
  late Completer<void> gate;

  /// Boots the application. Its routes are mounted in the web group, or
  /// with [bare] run only what they name.
  Future<void> boot({
    bool debug = false,
    bool bare = false,
    bool global = false,
  }) async {
    gate = Completer<void>()..complete();
    app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_NAME': 'My App',
          'APP_KEY': appKey,
          'APP_DEBUG': '$debug',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'array',
        })
        .withLogLevel(LogLevel.warning)
        .withSession()
        // Every lottery wins: only a read-only session skips its sweep.
        .withConfig<SessionConfig>(
          (env) => const SessionConfig(
            driver: 'array',
            cookie: 'my_app_session',
            lottery: (1, 1),
          ),
        )
        .withMiddleware((middleware) {
          // A session for every request, before routing: no route yet.
          if (global) {
            middleware.use([
              EncryptCookiesMiddleware(),
              const StartSessionMiddleware(),
            ]);
          }
        })
        .withRouting(
          webMiddleware: bare ? const [] : const ['web'],
          web: (router) {
            router.get('/page', (request) {
              final n = (request.session.get<int>('n') ?? 0) + 1;
              request.session.put('n', n);
              return {'n': n};
            });
            router.post('/login', (request) {
              request.session.put('user', 'ana');
              return {'ok': true};
            });
            router.post('/logout', (request) async {
              await request.session.invalidate();
              return {'ok': true};
            });
            router.post('/flash', (request) {
              request.session.flash('status', 'Saved.');
              return {'ok': true};
            });
            router
                .get('/status', (request) async {
                  await gate.future;
                  return {
                    'user': request.session.get<String>('user'),
                    'n': request.session.get<int>('n'),
                    'status': request.session.get<String>('status'),
                    'readOnly': request.session.isReadOnly,
                  };
                })
                .middleware(const ['session.read']);
            router
                .post('/status/logout', (request) async {
                  await request.session.invalidate();
                  return {'ok': true};
                })
                .middleware(const ['session.read']);
            router
                .get('/status/write', (request) {
                  request.session.put('n', 99);
                  request.session.put('m', 1);
                  return {'n': request.session.get<int>('n')};
                })
                .middleware(const ['session.read']);
            router
                .get('/status/validate', (request) async {
                  await request.validate({'q': 'required'});
                  return {'ok': true};
                })
                .middleware(const ['session.read']);
            router
                .post(
                  '/status/ping',
                  (request) => {'readOnly': request.session.isReadOnly},
                )
                .middleware(const ['session.read']);
            router
                .get('/both', (request) {
                  request.session.put('both', 1);
                  return {'readOnly': request.session.isReadOnly};
                })
                .middleware(const ['session', 'session.read']);
            router.group((polls) {
              polls.get(
                '/polls/read',
                (request) => {'readOnly': request.session.isReadOnly},
              );
              polls
                  .get('/polls/write', (request) {
                    request.session.put('polled', 1);
                    return {'readOnly': request.session.isReadOnly};
                  })
                  .withoutMiddleware(const [ReadOnlySessionMiddleware()]);
              polls
                  .get('/polls/alias', (request) {
                    request.session.put('polled', 1);
                    return {'readOnly': request.session.isReadOnly};
                  })
                  .withoutMiddleware(const ['session.read']);
            }, middleware: const ['session.read']);
            for (final (path, names) in const [
              ('/both/bare', ['encrypt_cookies', 'session', 'session.read']),
              (
                '/both/bare/reversed',
                ['encrypt_cookies', 'session.read', 'session'],
              ),
            ]) {
              router
                  .get(path, (request) {
                    request.session.put('both', 1);
                    return {'readOnly': request.session.isReadOnly};
                  })
                  .middleware(names);
            }
            // Under a session started before routing (boot(global:)): a
            // response that comes before session.read runs, or after it.
            router.get('/g/throttled', (request) => {'ok': true}).middleware(
              const ['throttle:1,1', 'session.read'],
            );
            router.get('/g/refused', (request) => {'ok': true}).middleware([
              FunctionalMiddleware(
                (request, next) async =>
                    throw const HttpException(403, 'refused'),
              ),
              'session.read',
            ]);
            router
                .post('/g/limited', (request) => {'ok': true})
                .bodyLimit(4)
                .middleware([
                  // Reads the body, over the route's limit, before
                  // session.read runs.
                  FunctionalMiddleware((request, next) async {
                    await request.all();
                    return next(request);
                  }),
                  'session.read',
                ]);
            router
                .get('/g/throws', (request) {
                  request.session.get<int>('n');
                  throw StateError('handler failed');
                })
                .middleware(const ['session.read']);
            router
                .get('/g/redirect', (request) => Response.redirect('/page'))
                .middleware(const ['session.read']);
            router
                .get(
                  '/g/stream',
                  (request) => Response(
                    body: StreamBody(Stream.fromIterable([utf8.encode('n=1')])),
                  ),
                )
                .middleware(const ['session.read']);
            router
                .get('/status/throttled', (request) => {'ok': true})
                .middleware(const ['throttle:1,1', 'session.read']);
            router
                .get(
                  '/web-out',
                  (request) => {'readOnly': request.session.isReadOnly},
                )
                .middleware(const ['session.read'])
                .withoutMiddleware(const ['web']);
            // Bare: each runs its own lottery.
            router.get('/lottery', (request) => {'ok': true}).middleware([
              const StartSessionMiddleware(),
            ]);
            // The configured lottery always wins (see boot).
            router.get('/lottery/read', (request) => {'ok': true}).middleware([
              const ReadOnlySessionMiddleware(),
            ]);
            router
                .get(
                  '/alone',
                  (request) => {'n': request.session.get<int>('n')},
                )
                .middleware(const ['encrypt_cookies', 'session.read']);
            router
                .get('/counted', (request) {
                  final n = (request.session.get<int>('n') ?? 0) + 1;
                  request.session.put('n', n);
                  return {'n': n};
                })
                .middleware(const ['web']);
          },
        )
        .create();
    await app.boot();
    handler = _CountingHandler();
    logs = await app.run(() async {
      App.make<SessionManager>().extend('array', (_) => handler);
      return Log.spy();
    });
  }

  setUp(() {
    base = Directory.systemTemp.createTempSync('daravel_session_read_only');
  });

  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  List<String> setCookieNames(TestResponse response) => [
    for (final line in response.headers.all('set-cookie'))
      line.substring(0, line.indexOf('=')),
  ];

  test('a poll reads the session and writes nothing: no save, no cookie, '
      'no previous URL', () async {
    await boot();
    final browser = TestClient(app).browser();
    (await browser.get('/page')).assertOk();
    final writes = handler.writes.length;
    final stored = Map.of(handler.stored);

    final poll = await browser.get('/status');
    poll.assertOk();
    expect(poll.jsonMap['n'], 1);
    expect(poll.jsonMap['readOnly'], isTrue);
    expect(setCookieNames(poll), isEmpty);
    expect(handler.writes, hasLength(writes));
    expect(handler.stored, stored);
  });

  test('a poll that ends after a logout does not sign the browser in '
      'again', () async {
    await boot();
    final browser = TestClient(app).browser();
    (await browser.get('/page')).assertOk();
    (await browser.post('/login')).assertOk();
    final old = handler.stored.keys.single;

    gate = Completer<void>();
    final poll = browser.get('/status');
    // The poll has loaded the session; the logout runs meanwhile.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    (await browser.post('/logout')).assertOk();
    gate.complete();
    final polled = await poll;
    expect(polled.jsonMap['user'], 'ana', reason: 'it read the session');
    expect(setCookieNames(polled), isEmpty);
    expect(handler.stored.containsKey(old), isFalse);

    final after = await browser.get('/status');
    expect(after.jsonMap['user'], isNull);
  });

  test('a poll does not age flash data: the next page still has it', () async {
    await boot();
    final browser = TestClient(app).browser();
    (await browser.get('/page')).assertOk();
    (await browser.post('/flash')).assertOk();
    expect((await browser.get("/status")).jsonMap["status"], "Saved.");
    expect((await browser.get("/status")).jsonMap["status"], "Saved.");
    // A page ages it as before: shown once more, then gone.
    (await browser.get('/page')).assertOk();
    expect((await browser.get('/status')).jsonMap['status'], isNull);
  });

  test('no garbage collection on a read-only route', () async {
    await boot(bare: true);
    final client = TestClient(app);
    (await client.get('/lottery/read')).assertOk();
    expect(handler.sweeps, 0);
    (await client.get('/lottery')).assertOk();
    expect(handler.sweeps, 1, reason: 'the control wins its lottery');
  });

  test('a route outside the web group that names session.read alone', () async {
    await boot(bare: true);
    final browser = TestClient(app).browser();
    (await browser.get('/counted')).assertOk();
    final writes = handler.writes.length;
    final read = await browser.get('/alone');
    read.assertOk();
    expect(read.jsonMap['n'], 1);
    expect(setCookieNames(read), isEmpty);
    expect(handler.writes, hasLength(writes));
  });

  test('a write in debug mode fails, so that a route is not marked '
      'read-only by mistake', () async {
    await boot(debug: true);
    final browser = TestClient(app).browser();
    (await browser.get('/page')).assertOk();
    final response = await browser.get('/status/write');
    response.assertStatus(500);
    expect(response.body, contains('read-only'));
  });

  test('a write outside debug mode is not saved and is logged', () async {
    await boot();
    final browser = TestClient(app).browser();
    (await browser.get('/page')).assertOk();
    final response = await browser.get('/status/write');
    response.assertOk();
    expect(response.jsonMap['n'], 99, reason: 'the request sees it');
    expect((await browser.get('/status')).jsonMap['n'], 1);
    expect(
      logs.records.where(
        (r) => r.level == LogLevel.warning && r.message.contains('read-only'),
      ),
      hasLength(1),
    );
    // invalidate() destroys nothing either.
    final stored = Map.of(handler.stored);
    (await browser.post('/status/logout')).assertOk();
    expect(handler.stored, stored);
    expect(handler.destroys, isEmpty);
  });

  test('save() of a read-only session writes nothing', () async {
    await boot();
    final session = Session(name: 's', handler: handler);
    await session.start();
    session.makeReadOnly();
    session.flash('a', 1);
    await session.save();
    expect(handler.writes, isEmpty);
    expect(session.get<int>('a'), 1, reason: 'flash data is not aged');
  });

  test('a failed validation on a read-only route answers 422 and flashes '
      'nothing, in debug mode too', () async {
    for (final debug in [false, true]) {
      await boot(debug: debug);
      final browser = TestClient(app).browser();
      (await browser.get('/page')).assertOk();
      final stored = Map.of(handler.stored);
      final response = await browser.get('/status/validate');
      response.assertStatus(422);
      expect(setCookieNames(response), isEmpty);
      expect(handler.stored, stored);
      expect(
        logs.records.where((r) => r.message.contains('read-only')),
        isEmpty,
      );
      await app.shutdown();
    }
    await boot();
  });

  test('a POST with session.read still needs the CSRF token', () async {
    await boot();
    final browser = TestClient(app).browser();
    (await browser.get('/page')).assertOk();
    final writes = handler.writes.length;
    (await browser.post('/status/ping')).assertOk();
    final missing = TestClient(app).browser(xsrf: false);
    (await missing.get('/page')).assertOk();
    (await missing.post('/status/ping')).assertStatus(419);
    final wrong = await browser.post(
      '/status/ping',
      headers: const {'x-csrf-token': 'wrong'},
    );
    wrong.assertStatus(419);
    final ok = await browser.post('/status/ping');
    ok.assertOk();
    expect(ok.jsonMap['readOnly'], isTrue);
    expect(setCookieNames(ok), isEmpty);
    expect(handler.writes, hasLength(writes + 1), reason: "missing's /page");
  });

  test('a route that names both session and session.read reads only, in '
      'either order', () async {
    await boot();
    final browser = TestClient(app).browser();
    (await browser.get('/page')).assertOk();
    final stored = Map.of(handler.stored);
    final both = await browser.get('/both');
    expect(both.jsonMap['readOnly'], isTrue);
    expect(setCookieNames(both), isEmpty);
    expect(handler.stored, stored);
    await app.shutdown();

    await boot(bare: true);
    final bare = TestClient(app).browser();
    (await bare.get('/counted')).assertOk();
    final before = Map.of(handler.stored);
    for (final path in ['/both/bare', '/both/bare/reversed']) {
      final response = await bare.get(path);
      expect(response.jsonMap['readOnly'], isTrue, reason: path);
      expect(setCookieNames(response), isEmpty, reason: path);
    }
    expect(handler.stored, before);
  });

  test('withoutMiddleware takes session.read out of a polling group and '
      'leaves the web group session', () async {
    await boot();
    final browser = TestClient(app).browser();
    (await browser.get('/page')).assertOk();
    final read = await browser.get('/polls/read');
    expect(read.jsonMap['readOnly'], isTrue);
    for (final path in ['/polls/alias', '/polls/write']) {
      final response = await browser.get(path);
      response.assertOk();
      expect(response.jsonMap['readOnly'], isFalse, reason: path);
      expect(setCookieNames(response), contains('my_app_session'));
    }
    expect(handler.stored.values.single, contains('polled'));
  });

  test('a session started before routing is writable without a route, '
      'and read-only on a route that names session.read', () async {
    await boot(global: true);
    final browser = TestClient(app).browser();
    final missing = await browser.get('/no-such-page');
    missing.assertStatus(404);
    expect(setCookieNames(missing), contains('my_app_session'));
    expect(handler.writes, hasLength(1), reason: 'no route: saved');
    (await browser.get('/page')).assertOk();
    final writes = handler.writes.length;
    final stored = Map.of(handler.stored);
    final poll = await browser.get('/status');
    expect(poll.jsonMap['readOnly'], isTrue);
    expect(poll.jsonMap['n'], 1);
    expect(setCookieNames(poll), isEmpty);
    expect(handler.writes, hasLength(writes));
    expect(handler.stored, stored);
  });

  group('a session started before routing', () {
    /// A page that writes, then [request]: it writes nothing and sets no
    /// cookie.
    Future<void> expectNoWrite(
      TestClient browser,
      Future<TestResponse> Function() request,
      int status,
    ) async {
      (await browser.get('/page')).assertOk();
      final writes = handler.writes.length;
      final stored = Map.of(handler.stored);
      final response = await request();
      response.assertStatus(status);
      expect(setCookieNames(response), isEmpty);
      expect(handler.writes, hasLength(writes));
      expect(handler.stored, stored);
    }

    test('a response before session.read runs writes nothing: a throttle '
        'named first, a middleware that refuses, a body over the '
        'limit', () async {
      await boot(global: true, bare: true);
      final browser = TestClient(app).browser();
      await expectNoWrite(browser, () => browser.get('/g/throttled'), 200);
      await expectNoWrite(browser, () => browser.get('/g/throttled'), 429);
      await expectNoWrite(browser, () => browser.get('/g/refused'), 403);
      await expectNoWrite(
        browser,
        () => browser.post('/g/limited', form: const {'body': 'far too long'}),
        413,
      );
    });

    test('an exception in the handler, a redirect and a streamed response '
        'write nothing', () async {
      await boot(global: true, bare: true);
      final browser = TestClient(app).browser();
      await expectNoWrite(browser, () => browser.get('/g/throws'), 500);
      await expectNoWrite(browser, () => browser.get('/g/redirect'), 302);
      await expectNoWrite(browser, () async {
        final response = await browser.get('/g/stream');
        expect(response.body, 'n=1');
        return response;
      }, 200);
      // No sweep for a read-only route, though every lottery wins.
      expect(handler.sweeps, handler.writes.length);
    });

    test('inside the web group, the XSRF-TOKEN cookie is not set '
        'either', () async {
      await boot(global: true);
      final browser = TestClient(app).browser();
      await expectNoWrite(browser, () => browser.get('/status'), 200);
      await expectNoWrite(browser, () => browser.post('/status/ping'), 200);
      // A throttle between the CSRF middleware and session.read answers
      // before session.read runs.
      await expectNoWrite(browser, () => browser.get('/status/throttled'), 200);
      await expectNoWrite(browser, () => browser.get('/status/throttled'), 429);
    });

    test('withoutMiddleware(session.read) leaves it writable', () async {
      await boot(global: true);
      final browser = TestClient(app).browser();
      (await browser.get('/page')).assertOk();
      final response = await browser.get('/polls/alias');
      expect(response.jsonMap['readOnly'], isFalse);
      expect(setCookieNames(response), contains('my_app_session'));
      expect(handler.stored.values.single, contains('polled'));
    });
  });

  test('withoutMiddleware(web) leaves session.read in place', () async {
    await boot();
    final browser = TestClient(app).browser();
    (await browser.get('/page')).assertOk();
    final writes = handler.writes.length;
    final response = await browser.get('/web-out');
    response.assertOk();
    expect(response.jsonMap['readOnly'], isTrue);
    expect(setCookieNames(response), isEmpty);
    expect(handler.writes, hasLength(writes));
  });
}
