@Tags(['security'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../auth/auth_test.dart' show CreateUsers, TestUser;

/// `CACHE_STORE=file`, over the guard: what a request with a token gets
/// when the file of its revocation is damaged.
void main() {
  test('a token whose revocation is damaged is refused with 503, others '
      'work', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_jwt_damaged');
    addTearDown(() => dir.deleteSync(recursive: true));
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'CACHE_STORE': 'file',
        })
        .withLogLevel(LogLevel.emergency)
        .withMigrations(const [CreateUsers()])
        .withAuth(
          (auth) => auth.jwt<TestUser>(
            'jwt',
            ModelUserProvider<TestUser>(TestUser.definition),
          ),
        )
        .withRouting(
          web: (router) =>
              router.get('/me', (_) => 'me').middleware(['auth:jwt']),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() => App.make<Migrator>().run());
    final [revoked, good] = await app.run(() async {
      final user = await TestUser.definition.query().create({
        'name': 'Ana',
        'email': 'ana@x.io',
        'password': 'x',
      });
      final guard = Auth.jwtGuard();
      return [await guard.issue(user), await guard.issue(user)];
    });
    Future<int> status(String token) async => (await app.handle(
      Request.fake(
        path: '/me',
        headers: {'authorization': 'Bearer $token', 'accept': 'text/html'},
      ),
    )).status;

    expect(await status(revoked), 200);
    await app.run(() => Auth.jwtGuard().invalidate(revoked));
    expect(await status(revoked), isNot(200));

    final entry = dir
        .listSync(recursive: true)
        .whereType<File>()
        .singleWhere((file) => file.path.endsWith('.json'));
    final whole = entry.readAsBytesSync();
    for (final damaged in [
      const <int>[],
      List.filled(whole.length, 0),
      whole.sublist(0, whole.length ~/ 2),
    ]) {
      entry.writeAsBytesSync(damaged);
      expect(await status(revoked), 503, reason: '${damaged.length} bytes');
      expect(await status(good), 200);
    }
  });
}
