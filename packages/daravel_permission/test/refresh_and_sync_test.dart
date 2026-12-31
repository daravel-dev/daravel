import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:test/test.dart';

final class Person extends Model with HasRoles {
  static final ModelDefinition<Person> definition = ModelDefinition<Person>(
    table: 'users',
    factory: Person.new,
    fillable: ['name'],
    morphClass: r'App\Models\User',
  );

  @override
  ModelDefinition<Person> get modelDefinition => Person.definition;
}

final class Guest extends Model with HasRoles {
  static final ModelDefinition<Guest> definition = ModelDefinition<Guest>(
    table: 'guests',
    connection: 'people',
    factory: Guest.new,
    fillable: ['name'],
    morphClass: r'App\Models\Guest',
  );

  @override
  ModelDefinition<Guest> get modelDefinition => Guest.definition;
}

final class CreateUsers extends Migration {
  const CreateUsers();

  @override
  String get name => '2026_01_01_000000_create_users';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('users', (table) {
    table.id();
    table.string('name');
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('users');
}

void main() {
  late Directory dir;
  late Application app;
  late Person ana;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_refresh_');
    app = Application.configure(basePath: dir.path)
        .withPermissions()
        .withLogLevel(LogLevel.emergency)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
        })
        .withDatabaseConnection(
          'people',
          (env) => ConnectionConfig(
            driver: 'sqlite',
            database: '${dir.path}/people.sqlite',
          ),
        )
        .withMigrations(const [CreateUsers(), CreatePermissionTables()])
        .create();
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().run();
      ana = await Person.definition.query().create({'name': 'Ana'});
      await (await Role.create('admin'))
          .givePermissionTo(await Permission.create('posts.delete'));
      await Role.create('editor');
      await Permission.create('posts.edit');
      await ana.assignRole('admin');
      await ana.givePermissionTo('posts.edit');
    });
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  // Traits/RefreshesPermissionCache.php: every `saved` of a role or a
  // permission forgets the cache, not only the making of one.
  test('a role renamed with save() is known by its new name at once', () async {
    await app.run(() async {
      expect(await ana.hasRole('admin'), isTrue);
      final role = await Role.findByName('admin');
      role.setAttr('name', 'owner');
      await role.save();
      expect(await ana.hasRole('admin'), isFalse);
      expect(await ana.hasRole('owner'), isTrue);
    });
  });

  test(
    'a permission renamed with save() is no longer held by its old name',
    () async {
      await app.run(() async {
        expect(await ana.hasPermissionTo('posts.delete'), isTrue);
        final permission = await Permission.findByName('posts.delete');
        permission.setAttr('name', 'posts.archive');
        await permission.save();
        expect(await ana.checkPermissionTo('posts.delete'), isFalse);
        expect(await ana.hasPermissionTo('posts.archive'), isTrue);
      });
    },
  );

  // Two syncs at the same moment: teams_test.dart, on a server.
  test('a model whose table is on another connection syncs too', () async {
    await app.run(() async {
      await (await Schema.builder('people')).create('guests', (table) {
        table.id();
        table.string('name');
        table.timestamps();
      });
      final guest = await Guest.definition.query().create({'name': 'Guest'});
      await guest.assignRole('admin');
      await guest.syncRoles('editor');
      expect(await guest.getRoleNames(), ['editor']);
      await guest.syncPermissions('posts.edit');
      expect(await guest.hasDirectPermission('posts.edit'), isTrue);
    });
  });

  // Traits/HasRoles.php and HasPermissions.php: syncRoles() and
  // syncPermissions() run in a transaction.
  test('a sync that fails takes nothing away', () async {
    await app.run(() async {
      final admin = await Role.findByName('admin');
      final editor = await Role.findByName('editor');
      final gone = await Permission.create('posts.pin');
      // Deleted by another request once they were looked up.
      await DB.table('roles').where('id', editor.id).delete();
      await DB.table('permissions').where('id', gone.id).delete();
      await expectLater(ana.syncRoles([editor]), throwsA(anything));
      expect(await ana.getRoleNames(), ['admin']);
      await expectLater(ana.syncPermissions([gone]), throwsA(anything));
      expect(await ana.hasDirectPermission('posts.edit'), isTrue);
      await expectLater(admin.syncPermissions([gone]), throwsA(anything));
      expect(await admin.permissionNames(), ['posts.delete']);
    });
  });
}
