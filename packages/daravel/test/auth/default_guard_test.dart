import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// A default guard (`AUTH_GUARD`, `token` when unset) that nobody registered:
/// every gate says no to a signed-in user, so the log says why, once.
void main() {
  Future<(Application, MemoryHandler)> boot({
    Map<String, String> env = const {},
    void Function(AuthManager auth)? auth,
    bool worker = false,
  }) async {
    final log = MemoryHandler();
    var builder = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'local', 'DB_DATABASE': ':memory:', ...env})
        .withBindings((container) => container.make<Logger>().addHandler(log))
        .withRouting(
          web: (router) {
            router
                .get('/', (_) async => {'may': await Gate.allows('see')})
                .middleware(['throttle:60,1']);
          },
        );
    if (auth != null) {
      builder = builder.withAuth(auth);
    }
    final app = builder.create();
    if (worker) {
      app.markSupervised();
    }
    await app.boot();
    addTearDown(app.shutdown);
    return (app, log);
  }

  List<String> warnings(MemoryHandler log) => [
    for (final record in log.records)
      if (record.message.contains('default auth guard')) record.message,
  ];

  void web(AuthManager auth) => auth.viaRequest<_User>('web', (_) => null);

  test('is named in the log once, not per request', () async {
    final (app, log) = await boot(auth: web);
    final client = TestClient(app);
    for (var i = 0; i < 3; i++) {
      final response = await client.get('/');
      expect(response.status, 200);
      expect(response.body, contains('false'));
    }
    expect(warnings(log), hasLength(1));
    expect(warnings(log).single, contains('[token]'));
    expect(warnings(log).single, contains('AUTH_GUARD'));
    expect(warnings(log).single, contains('web'));
  });

  test('a wrong name too', () async {
    final (_, log) = await boot(auth: web, env: {'AUTH_GUARD': 'wbe'});
    expect(warnings(log).single, contains('[wbe]'));
  });

  test('not by each HTTP worker: the main isolate has said it', () async {
    final (_, log) = await boot(auth: web, worker: true);
    expect(warnings(log), isEmpty);
  });

  test('nothing is said of a guard that is there, of an application without '
      'guards, or in tests', () async {
    for (final (env, auth) in [
      ({'AUTH_GUARD': 'web'}, web),
      (<String, String>{}, (AuthManager auth) => web(auth..shouldUse('web'))),
      (<String, String>{}, null),
      ({'APP_ENV': 'testing'}, web),
    ]) {
      final (_, log) = await boot(env: env, auth: auth);
      expect(warnings(log), isEmpty, reason: '$env');
    }
  });

  test('asking for the user of a missing guard is still a guest, and of a '
      'guard named by mistake in code an error', () async {
    final (app, _) = await boot(auth: web);
    final auth = app.container.make<AuthManager>();
    await app.run(() async {
      expect(await auth.optionalUser(), isNull);
      expect(await auth.optionalUser(guard: 'none'), isNull);
      expect(() => auth.guard('none'), throwsStateError);
    });
  });
}

final class _User implements Authenticatable {
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
