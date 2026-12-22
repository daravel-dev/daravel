@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// A transaction of MySQL reads the rows as they were at its first read, but
/// changes them as they are now. A counter of the database cache must count
/// on from what another connection committed meanwhile. Runs only with
/// `DARAVEL_TEST_MYSQL`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];

  group('MySQL', () {
    late Application app;

    setUp(() async {
      final uri = Uri.parse(url!);
      final user = uri.userInfo.split(':');
      app = Application.configure(basePath: '.')
          .withEnv({
            'APP_ENV': 'testing',
            'DB_CONNECTION': 'mysql',
            'DB_HOST': uri.host,
            'DB_PORT': '${uri.port}',
            'DB_DATABASE': uri.path.replaceFirst('/', ''),
            'DB_USERNAME': user.first,
            'DB_PASSWORD': user.length > 1 ? user[1] : '',
            'CACHE_STORE': 'database',
          })
          .withLogLevel(LogLevel.critical)
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .create();
      await app.boot();
      await app.run(() async {
        await (await Schema.builder()).dropIfExists('cache');
        await (await Schema.builder()).dropIfExists('cache_locks');
        await const CreateCacheTable().up(await Schema.builder());
      });
    });
    tearDown(() async {
      await app.run(() async {
        await (await Schema.builder()).dropIfExists('cache');
        await (await Schema.builder()).dropIfExists('cache_locks');
      });
      await app.shutdown();
    });

    for (final exists in [true, false]) {
      test('increment inside a transaction counts on from what another '
          'connection committed since its first read '
          '(${exists ? 'raised' : 'created'})', () async {
        // MariaDB 11.6 and later refuse to write a row newer than what the
        // transaction reads (error 1020), so there is nothing to count on.
        final setting = await app.run(
          () => DB.select("SHOW VARIABLES LIKE 'innodb_snapshot_isolation'"),
        );
        if (setting.isNotEmpty && setting.single.values.last == 'ON') {
          markTestSkipped('this server refuses the write (error 1020)');
          return;
        }
        final outside = Zone.current;
        if (exists) {
          await app.run(() => Cache.put('hits', 5));
        }
        await app.run(
          () => DB.transaction(() async {
            expect(await Cache.get<int>('hits'), exists ? 5 : null);
            await outside.run(() => app.run(() => Cache.increment('hits')));
            expect(await Cache.increment('hits'), exists ? 7 : 2);
          }),
        );
        expect(await app.run(() => Cache.get<int>('hits')), exists ? 7 : 2);
      });
    }
  }, skip: url == null ? 'Set DARAVEL_TEST_MYSQL to run it.' : false);
}
