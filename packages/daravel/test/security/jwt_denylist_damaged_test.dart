@Tags(['security'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../auth/auth_test.dart' show CreateUsers, TestUser;

/// `CACHE_STORE=file` and `database`, over the guard: what a request with a
/// token gets when the entry of its revocation is damaged.
void main() {
  /// The answers to a revoked token and to a good one while the store holds
  /// each of [damages].
  Future<void> check(
    String store,
    Future<List<Future<void> Function()>> Function(Application, Directory)
    damages,
  ) async {
    final dir = Directory.systemTemp.createTempSync('daravel_jwt_damaged');
    addTearDown(() => dir.deleteSync(recursive: true));
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'CACHE_STORE': store,
        })
        .withLogLevel(LogLevel.emergency)
        .withMigrations(const [CreateUsers(), CreateCacheTable()])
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
    expect(await status(revoked), 401);

    for (final (i, damage) in (await damages(app, dir)).indexed) {
      await damage();
      expect(await status(revoked), 401, reason: 'damage $i');
      expect(await status(good), 200);
    }
  }

  test('a token whose revocation is a damaged file is refused with 401, '
      'others work', () {
    return check('file', (app, dir) async {
      final entry = dir
          .listSync(recursive: true)
          .whereType<File>()
          .singleWhere((file) => file.path.endsWith('.json'));
      final whole = entry.readAsBytesSync();
      return [
        for (final damaged in [
          const <int>[],
          List.filled(whole.length, 0),
          whole.sublist(0, whole.length ~/ 2),
        ])
          () async => entry.writeAsBytesSync(damaged),
      ];
    });
  });

  test('and so is one whose revocation is a damaged row', () {
    return check('database', (app, _) async {
      final whole = await app.run(
        () async => (await DB.table('cache').first())!['value']! as String,
      );
      return [
        for (final damaged in ['', whole.substring(0, whole.length ~/ 2), '5'])
          () => app.run(() => DB.table('cache').update({'value': damaged})),
      ];
    });
  });
}
