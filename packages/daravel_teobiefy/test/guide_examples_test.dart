// The regions between `// #region name` and `// #endregion name` are copied
// into docs/guide/teobiefy.md and this package's README by
// `dart run tool/docs/generate.dart`: they compile and run here, so the
// guide never shows code that does not work.
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_teobiefy/daravel_teobiefy.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

abstract final class ProfileController {
  static Object? show(Request request) => Teobiefy.api(200, 'ok', {'id': 1});
}

abstract final class EvaluationController {
  static Object? update(Request request) =>
      Teobiefy.api(200, 'ok', {'id': request.param<int>('id')});
}

// #region teobiefy-routes
// routes/api.dart
void apiRoutes(Router router) {
  router
      .post('/v1/session-key', Teobiefy.handshake)
      .middleware([Mw.throttleLimit(maxAttempts: 30)])
      .name('session-key.store');

  router.group(middleware: const ['jwt', 'teobiefy'], (r) {
    r.get('/profile', ProfileController.show);
    r.post('/evaluation-class-students/{id}', EvaluationController.update);
  });
}
// #endregion teobiefy-routes

void main() {
  late Application app;
  late TestClient client;
  // The routes the application's `jwt` middleware let through.
  final jwtSeen = <String>[];

  setUp(() async {
    jwtSeen.clear();
    app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'APP_KEY': 'base64:${base64.encode(List<int>.filled(32, 7))}',
        })
        .withLogLevel(LogLevel.critical)
        .withTeobiefy()
        .withMiddleware(
          (middleware) => middleware.alias(
            'jwt',
            FunctionalMiddleware((request, next) {
              jwtSeen.add(request.path);
              return next(request);
            }),
          ),
        )
        .withRouting(api: apiRoutes)
        .create();
    await app.boot();
    client = TestClient(app);
  });

  tearDown(() => app.shutdown());

  Future<TestResponse> handshake() async {
    final key = await (await X25519().newKeyPair()).extractPublicKey();
    return client.post(
      '/api/v1/session-key',
      json: {'client_public_key': base64.encode(key.bytes)},
    );
  }

  test('the handshake is named and limited to 30 a minute', () async {
    expect(
      await app.run(() => App.make<Router>().has('session-key.store')),
      isTrue,
    );
    for (var i = 0; i < 30; i++) {
      (await handshake())
        ..assertOk()
        ..assertJsonPath('message', 'Sesi enkripsi berhasil dibuat.');
    }
    (await handshake()).assertStatus(429);
  });

  test(
    'the group runs jwt, then refuses a request without a session',
    () async {
      for (final response in [
        await client.get('/api/profile'),
        await client.post('/api/evaluation-class-students/7'),
      ]) {
        response
          ..assertStatus(409)
          ..assertJsonPath('type', 'SESSION_KEY_REQUIRED');
      }
      expect(jwtSeen, ['/api/profile', '/api/evaluation-class-students/7']);
    },
  );
}
