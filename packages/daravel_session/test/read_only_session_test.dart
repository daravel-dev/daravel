import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

const String appKey = 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';

/// Wins every session lottery.
final class _AlwaysWin implements Random {
  @override
  int nextInt(int max) => 0;

  @override
  bool nextBool() => true;

  @override
  double nextDouble() => 0;
}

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

/// A read-only session (`session.read`, `StartSessionMiddleware(readOnly:
/// true)`) for polling routes: it loads the session and its guard, and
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
  Future<void> boot({bool debug = false, bool bare = false}) async {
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
            // Bare: each runs its own lottery.
            router.get('/lottery', (request) => {'ok': true}).middleware([
              StartSessionMiddleware(lottery: _AlwaysWin()),
            ]);
            router.get('/lottery/read', (request) => {'ok': true}).middleware([
              StartSessionMiddleware(readOnly: true, lottery: _AlwaysWin()),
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
}
