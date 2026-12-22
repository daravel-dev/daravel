import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:test/test.dart';

/// A role another request makes first, on a driver registered under a name
/// of the application's own (`withDatabaseDriver`).
void main() {
  test('findOrCreate takes the role made meanwhile', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_driver');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = '${dir.path}/app.sqlite';
    Future<Application> boot(String connection) async {
      final app = Application.configure(basePath: dir.path)
          .withPermissions()
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': file,
            'DB_CONNECTION': connection,
          })
          .withConfig<DatabaseConfig>(
            (env) => DatabaseConfig.fromEnv(env, basePath: dir.path)
                .withConnections({
                  'own': ConnectionConfig(
                    driver: 'custom_sqlite',
                    database: file,
                  ),
                }),
          )
          .withDatabaseDriver('custom_sqlite', SqliteDriver.fromConfig)
          .withMigrations(const [CreatePermissionTables()])
          .withLogLevel(LogLevel.emergency)
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      return app;
    }

    final first = await boot('sqlite');
    await first.run(() => App.make<Migrator>().run());
    final app = await boot('own');
    addTearDown(() => Role.debugBeforeInsert = null);
    for (final inTransaction in [false, true]) {
      final name = 'editor-$inTransaction';
      await app.run(() async {
        Role.debugBeforeInsert = () async {
          Role.debugBeforeInsert = null;
          await DB.table('roles').insert({'name': name, 'guard_name': 'web'});
        };
        Future<Role> make() => Role.findOrCreate(name, guard: 'web');
        final role = await (inTransaction ? DB.transaction(make) : make());
        expect(role['name'], name);
      });
    }
  });
}
