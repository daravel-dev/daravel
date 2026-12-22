@Tags(['security'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'auth_test.dart' show CreateUsers, TestUser;

/// A logout in work that was cancelled meanwhile (a request past its timeout
/// with `HTTP_CANCEL_ON_TIMEOUT=enforce`) still ends the login.
void main() {
  late Application app;
  late TestUser user;

  setUp(() async {
    final dir = Directory.systemTemp.createTempSync('daravel_logout_');
    addTearDown(() => dir.deleteSync(recursive: true));
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'CACHE_STORE': 'database',
        })
        .withMigrations(const [
          CreateUsers(),
          CreateCacheTable(),
          CreatePersonalAccessTokensTable(),
        ])
        .withAuth(
          (auth) => auth
            ..jwt<TestUser>(
              'jwt',
              ModelUserProvider<TestUser>(TestUser.definition),
            )
            ..token<TestUser>(
              'api',
              ModelUserProvider<TestUser>(TestUser.definition),
            ),
        )
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    user = await app.run(() async {
      await App.make<Migrator>().run();
      return TestUser.definition.query().create({
        'name': 'Ana',
        'email': 'ana@x.io',
        'password': 'x',
      });
    });
  });

  /// Runs [body] in a request that carries [token].
  Future<T> request<T>(String token, Future<T> Function() body) => app.run(
    () => Container.current.runScoped('request', (scope) {
      scope.put<Request>(
        Request.fake(headers: {'authorization': 'Bearer $token'}),
      );
      return body();
    }),
  );

  Future<bool> accepted(String guard, String token) =>
      request(token, () => Auth.guard(guard).check());

  Future<T> cancelled<T>(Future<T> Function() body) =>
      (CancellationToken()..cancel('the request ran past its timeout')).run(
        body,
      );

  test('a JWT is revoked', () async {
    for (final named in [true, false]) {
      final token = await app.run(() => Auth.jwtGuard('jwt').issue(user));
      await request(token, () async {
        expect(await Auth.guard('jwt').check(), isTrue);
        await cancelled(
          () => Auth.jwtGuard('jwt').invalidate(named ? token : null),
        );
      });
      expect(await accepted('jwt', token), isFalse, reason: 'named: $named');
    }
  });

  test('access tokens are deleted', () async {
    for (final how in ['revokeCurrent', 'revoke', 'revokeAll']) {
      final created = await app.run(
        () => Auth.tokenGuard('api').issue(user, 'phone'),
      );
      final token = created.plainTextToken;
      await request(token, () async {
        expect(await Auth.guard('api').check(), isTrue);
        final guard = Auth.tokenGuard('api');
        final deleted = await cancelled(
          () => switch (how) {
            'revokeCurrent' => guard.revokeCurrent(),
            'revoke' => guard.revoke(user, created.accessToken.id),
            _ => guard.revokeAll(user),
          },
        );
        expect(deleted, 1, reason: how);
      });
      expect(await accepted('api', token), isFalse, reason: how);
    }
  });
}
