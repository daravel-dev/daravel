// The regions between `// #region name` and `// #endregion name` are copied
// into docs/guide/teobiefy.md and this package's README by
// `dart run tool/docs/generate.dart`: they compile and run here, so the
// guide never shows code that does not work.
import 'dart:convert';
import 'dart:typed_data';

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

abstract final class PostController {
  static Object? index(Request request) => Teobiefy.api(200, 'ok', [
    {'id': 1},
  ]);

  static Object? show(Request request) =>
      Teobiefy.api(200, 'ok', {'id': request.param<int>('id')});
}

abstract final class CommentController {
  static Object? index(Request request) => Teobiefy.api(200, 'ok', [
    {'post': request.param<int>('id')},
  ]);
}

// #region teobiefy-encrypt-response
// bootstrap/app.dart: these answers are encrypted, the others in clear.
ApplicationBuilder withPostEncryption(ApplicationBuilder app) =>
    app.withTeobiefy(
      encryptResponse: (request) =>
          Teobiefy.routeIs(request, const ['posts.show', 'comments.*']),
    );

// routes/api.dart
void postRoutes(Router router) {
  router.group(middleware: const ['teobiefy'], (r) {
    r.get('/posts', PostController.index).name('posts.index'); // clear
    r.get('/posts/{id}', PostController.show).name('posts.show');
    r
        .get('/posts/{id}/comments', CommentController.index)
        .name('comments.index');
  });
}
// #endregion teobiefy-encrypt-response

/// Stands in for an application's own binding of libzstd (FFI), so this
/// file runs without the native library: it uses the built-in writer.
abstract final class Libzstd {
  static Uint8List compress(Uint8List data, {required int level}) =>
      TeobiefyCrypto.zstdFrame(data);
}

// #region teobiefy-zstd-encoder
// bootstrap/app.dart: Libzstd is the application's own FFI binding;
// level 3 is what the PHP side uses.
Uint8List compressPayload(Uint8List json) => Libzstd.compress(json, level: 3);

ApplicationBuilder withCompressedPayloads(ApplicationBuilder app) => app
    .withTeobiefy(zstdEncoder: compressPayload)
    .withTeobiefyProfiles(zstdEncoder: compressPayload);
// #endregion teobiefy-zstd-encoder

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

  group('encryptResponse (#692)', () {
    late Application posts;
    late TestClient postClient;

    setUp(() async {
      posts =
          withPostEncryption(
                Application.configure(basePath: '.')
                    .withEnv({
                      'APP_ENV': 'testing',
                      'DB_DATABASE': ':memory:',
                      'APP_KEY':
                          'base64:${base64.encode(List<int>.filled(32, 7))}',
                    })
                    .withLogLevel(LogLevel.critical),
              )
              .withRouting(
                api: (router) {
                  router.post('/v1/session-key', Teobiefy.handshake);
                  postRoutes(router);
                },
              )
              .create();
      await posts.boot();
      postClient = TestClient(posts);
    });

    tearDown(() => posts.shutdown());

    test('posts.index answers in clear, the listed routes encrypted', () async {
      // Without a session the clear route answers; the others ask for one.
      (await postClient.get('/api/posts'))
        ..assertOk()
        ..assertJsonPath('data.0.id', 1);
      for (final path in ['/api/posts/7', '/api/posts/7/comments']) {
        (await postClient.get(path))
          ..assertStatus(409)
          ..assertJsonPath('type', 'SESSION_KEY_REQUIRED');
      }
      final key = await (await X25519().newKeyPair()).extractPublicKey();
      final handshake = await postClient.post(
        '/api/v1/session-key',
        json: {'client_public_key': base64.encode(key.bytes)},
      );
      handshake.assertOk();
      final id =
          (handshake.jsonMap['data']! as Map<String, Object?>)['session_id']!
              as String;
      (await postClient.get('/api/posts', headers: {'X-Session-Id': id}))
        ..assertOk()
        ..assertJsonPath('data.0.id', 1)
        ..assertJsonMissingPath('data_enc');
      for (final path in ['/api/posts/7', '/api/posts/7/comments']) {
        final response = await postClient.get(
          path,
          headers: {'X-Session-Id': id},
        );
        response
          ..assertOk()
          ..assertJsonMissingPath('data')
          ..assertJsonPath('status', 200);
        expect(response.jsonMap['data_enc'], isA<String>(), reason: path);
      }
    });
  });

  test('zstdEncoder (#776): both paths frame with the encoder', () async {
    final compressed = withCompressedPayloads(
      Application.configure(basePath: '.')
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'APP_KEY': 'base64:${base64.encode(List<int>.filled(32, 7))}',
          })
          .withLogLevel(LogLevel.critical),
    ).create();
    await compressed.boot();
    addTearDown(compressed.shutdown);
    expect(
      compressed.container.make<TeobiefyService>().zstdEncoder,
      same(compressPayload),
    );
    expect(
      compressed.container.make<TeobiefyProfiles>().zstdEncoder,
      same(compressPayload),
    );
    // The application above, built without one, keeps the default.
    expect(
      app.container.make<TeobiefyService>().zstdEncoder,
      same(TeobiefyCrypto.zstdFrame),
    );
  });
}
