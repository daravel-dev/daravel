@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// A JWT whose `exp` lies past 2038-01-19, where the 32 bits of the cache
/// table's `expiration` end, can be revoked with `CACHE_STORE=database`.
/// On MySQL or MariaDB with `DARAVEL_TEST_MYSQL`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test('late exp (DARAVEL_TEST_MYSQL not set)', () {}, skip: true);
    return;
  }
  final databases = {
    'MySQL': {'DB_CONNECTION': 'mysql', 'DB_URL': url},
  };

  for (final MapEntry(key: name, value: env) in databases.entries) {
    test('a token that expires after 2038 can be revoked ($name)', () async {
      final base = Directory.systemTemp.createTempSync('daravel_late_exp');
      addTearDown(() => base.deleteSync(recursive: true));
      final app = Application.configure(basePath: base.path)
          .withEnv({
            'APP_ENV': 'testing',
            'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
            'CACHE_STORE': 'database',
            'CACHE_TABLE': 'late_exp_cache',
            ...env,
          })
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .withLogLevel(LogLevel.emergency)
          .withAuth((auth) => auth.jwt<_User>('jwt', _Users()))
          .withRouting(
            api: (router) => router
                .get('/me', (_) async => {'id': await Auth.id()})
                .middleware(['auth:jwt']),
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);

      Future<int> status(String token) async => (await app.handle(
        Request.fake(
          path: '/api/me',
          headers: {'authorization': 'Bearer $token'},
        ),
      )).status;

      // A table of its own, with the columns of CreateCacheTable: other tests
      // use `cache` in the same database at the same time.
      Future<void> drop() => Schema.dropIfExists('late_exp_cache');

      await app.run(() async {
        await drop();
        await Schema.create('late_exp_cache', (table) {
          table.string('key').primary();
          table.mediumText('value');
          table.integer('expiration').index();
        });
      });
      addTearDown(() => app.run(drop));

      for (final exp in [
        DateTime.utc(2038, 1, 19, 4),
        DateTime.utc(2046),
        DateTime.utc(9999, 12, 31),
      ]) {
        final token = await app.run(
          () => Auth.jwtGuard().codec.sign({
            'sub': '1',
            'jti': 'late-${exp.year}',
            'exp': exp.millisecondsSinceEpoch ~/ 1000,
          }),
        );
        expect(await status(token), 200, reason: '$exp');
        await app.run(() => Auth.jwtGuard().invalidate(token));
        expect(await status(token), 401, reason: '$exp');
      }

      // Kept as long as the column can say, less a day.
      final ends = await app.run(
        () async => [
          for (final row in await DB.table('late_exp_cache').get())
            (row['expiration']! as num).toInt(),
        ],
      );
      final end = DateTime.utc(2038, 1, 18).millisecondsSinceEpoch ~/ 1000;
      // Two rows for each: under the id, and under its hash.
      expect(ends, hasLength(6));
      expect(ends, everyElement(inInclusiveRange(end - 5, end + 5)));
    });
  }
}

final class _User implements Authenticatable {
  const _User(this.authIdentifier);

  @override
  final Object authIdentifier;

  @override
  String get authIdentifierName => 'id';

  @override
  String? get authPassword => null;

  @override
  String get authPasswordName => 'password';

  @override
  String? get rememberToken => null;
}

final class _Users implements UserProvider<_User> {
  @override
  Future<_User?> retrieveById(Object id) async => _User(id);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
