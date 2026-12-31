import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:test/test.dart';

const _tables = [
  'permissions',
  'roles',
  'model_has_permissions',
  'model_has_roles',
  'role_has_permissions',
];

/// `CreatePermissionTables` passes over tables that a Laravel application
/// has made with Spatie's migration, and is recorded as run. Its rollback
/// must not take them.
void main() {
  late Directory dir;
  late Application app;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_adopted_');
    app = Application.configure(basePath: dir.path)
        .withPermissions()
        .withLogLevel(LogLevel.emergency)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
        })
        .withMigrations(const [CreatePermissionTables()])
        .create();
    await app.boot();
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  Migrator migrator() => Migrator(DB.manager, const [CreatePermissionTables()]);

  Future<List<String>> left() async {
    final schema = await Schema.builder();
    return [
      for (final table in _tables)
        if (await schema.hasTable(table)) table,
    ];
  }

  /// As `php artisan migrate` leaves it, with a role in use.
  Future<void> madeByLaravel(String migration) async {
    final schema = await Schema.builder();
    await const CreatePermissionTables().up(schema);
    await migrator().install();
    await DB.table('migrations').insert({'migration': migration, 'batch': 1});
    await DB.table('roles').insert({'name': 'admin', 'guard_name': 'web'});
  }

  test('a rollback leaves the tables that Laravel has made', () async {
    await app.run(() async {
      await madeByLaravel('2024_03_01_101500_create_permission_tables');
      expect(await migrator().run(), hasLength(1));

      expect(await migrator().rollback(), hasLength(1));

      expect(await left(), _tables);
      expect(await DB.table('roles').count(), 1);
      // Not recorded any more: the next run passes over them again.
      expect(await migrator().run(), hasLength(1));
      expect(await DB.table('roles').count(), 1);
    });
  });

  test('also when they are empty', () async {
    await app.run(() async {
      await madeByLaravel('2024_03_01_101500_create_permission_tables');
      await DB.table('roles').delete();
      await migrator().run();
      await migrator().rollback();
      expect(await left(), _tables);
    });
  });

  test('a rollback drops those it has made, with their rows', () async {
    await app.run(() async {
      await migrator().run();
      await DB.table('roles').insert({'name': 'admin', 'guard_name': 'web'});
      await migrator().rollback();
      expect(await left(), isEmpty);
    });
  });

  test('a migration that only sounds alike is not the one', () async {
    await app.run(() async {
      await migrator().install();
      for (final name in [
        '2024_03_01_101500_recreate_permission_tables_cache',
        '2024_03_02_101500_drop_and_create_permission_tablesXold',
      ]) {
        await DB.table('migrations').insert({'migration': name, 'batch': 1});
      }
      await migrator().run();
      await migrator().rollback();
      expect(await left(), isEmpty);
    });
  });
}
