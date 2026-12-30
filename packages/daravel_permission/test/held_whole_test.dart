import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:test/test.dart';

final class _User extends Model with AuthenticatableModel, HasRoles {
  static final ModelDefinition<_User> definition = ModelDefinition<_User>(
    table: 'users',
    factory: _User.new,
    fillable: ['name'],
  );

  @override
  ModelDefinition<_User> get modelDefinition => _User.definition;
}

final class _CreateUsers extends Migration {
  const _CreateUsers();

  @override
  String get name => '2026_01_01_000000_create_users';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('users', (table) {
    table
      ..id()
      ..string('name')
      ..timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('users');
}

/// Roles and permissions are given whole, and to a model that is there.
void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('held_whole_');
    addTearDown(() => dir.delete(recursive: true));
  });

  Future<Application> boot(List<Migration> migrations) async {
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
        })
        .withPermissions()
        .withMigrations(migrations)
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    return app;
  }

  group('with a user and a role', () {
    late Application app;
    late _User user;

    setUp(() async {
      app = await boot(const [_CreateUsers(), CreatePermissionTables()]);
      addTearDown(app.shutdown);
      await app.run(() async {
        await Role.create('writer');
        user = await _User.definition.query().create({'name': 'Ann'});
        await user.assignRole('writer');
      });
    });

    test('a sync gives nothing to a user who was deleted meanwhile', () async {
      await app.run(() async {
        await Permission.create('read');
        await (await _User.definition.query().find(user.key!))!.delete();

        for (final sync in [
          () => user.syncRoles(['writer']),
          () => user.syncPermissions(['read']),
        ]) {
          await expectLater(sync(), throwsA(isA<ModelNotFoundException>()));
        }

        expect(await DB.table('model_has_roles').count(), 0);
        expect(await DB.table('model_has_permissions').count(), 0);
      });
    });
  });
}
