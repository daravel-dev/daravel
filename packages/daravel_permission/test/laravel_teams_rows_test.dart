import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:test/test.dart';

/// `bench/interop/permission.sh` with teams, without its containers: the
/// tables as spatie/laravel-permission 8.6.7 makes them with
/// `'teams' => true` (create_permission_tables.php.stub, as Laravel's
/// SQLiteGrammar writes it), and the rows its `Role::create()`,
/// `assignRole()` and `givePermissionTo()` put there (Models/Role.php,
/// Traits/HasRoles.php, Traits/HasPermissions.php): the team current then on
/// a role and on both pivots, none on `role_has_permissions`. They are
/// written out from that source, not recorded from a running Laravel.
const _tables = [
  'create table "users" ("id" integer primary key autoincrement not null, '
      '"name" varchar not null, "created_at" datetime, "updated_at" datetime)',
  'create table "permissions" ("id" integer primary key autoincrement not '
      'null, "name" varchar not null, "guard_name" varchar not null, '
      '"created_at" datetime, "updated_at" datetime)',
  'create unique index "permissions_name_guard_name_unique" on "permissions" '
      '("name", "guard_name")',
  'create table "roles" ("id" integer primary key autoincrement not null, '
      '"team_id" integer, "name" varchar not null, "guard_name" varchar not '
      'null, "created_at" datetime, "updated_at" datetime)',
  'create index "roles_team_foreign_key_index" on "roles" ("team_id")',
  'create unique index "roles_team_id_name_guard_name_unique" on "roles" '
      '("team_id", "name", "guard_name")',
  'create table "model_has_permissions" ("permission_id" integer not null, '
      '"model_type" varchar not null, "model_id" integer not null, '
      '"team_id" integer not null, foreign key("permission_id") references '
      '"permissions"("id") on delete cascade, primary key ("team_id", '
      '"permission_id", "model_id", "model_type"))',
  'create index "model_has_permissions_model_id_model_type_index" on '
      '"model_has_permissions" ("model_id", "model_type")',
  'create index "model_has_permissions_team_foreign_key_index" on '
      '"model_has_permissions" ("team_id")',
  'create table "model_has_roles" ("role_id" integer not null, "model_type" '
      'varchar not null, "model_id" integer not null, "team_id" integer not '
      'null, foreign key("role_id") references "roles"("id") on delete '
      'cascade, primary key ("team_id", "role_id", "model_id", "model_type"))',
  'create index "model_has_roles_model_id_model_type_index" on '
      '"model_has_roles" ("model_id", "model_type")',
  'create index "model_has_roles_team_foreign_key_index" on '
      '"model_has_roles" ("team_id")',
  'create table "role_has_permissions" ("permission_id" integer not null, '
      '"role_id" integer not null, foreign key("permission_id") references '
      '"permissions"("id") on delete cascade, foreign key("role_id") '
      'references "roles"("id") on delete cascade, primary key '
      '("permission_id", "role_id"))',
];

const _at = '2026-12-29 08:00:00';
const _user = r'App\Models\User';

Map<String, Object?> _role(int id, int? team, String name) => {
  'id': id,
  'team_id': team,
  'name': name,
  'guard_name': 'web',
  'created_at': _at,
  'updated_at': _at,
};

Map<String, Object?> _permission(int id, String name) => {
  'id': id,
  'name': name,
  'guard_name': 'web',
  'created_at': _at,
  'updated_at': _at,
};

Map<String, Object?> _given(String key, int id, int model, int team) => {
  key: id,
  'model_type': _user,
  'model_id': model,
  'team_id': team,
};

/// What this leaves:
///
///     setPermissionsTeamId(null); Role::create(['name' => 'admin']);
///     setPermissionsTeamId(1);    Role::create(['name' => 'agent']);
///     setPermissionsTeamId(2);    Role::create(['name' => 'agent']);
///     (posts.edit to admin, tickets.reply to agent of 1, tickets.close to
///     agent of 2)
///     setPermissionsTeamId(1);    $ana->assignRole('admin', 'agent');
///     setPermissionsTeamId(2);    $ana->assignRole('agent');
///                                 $ben->assignRole('admin');
///                                 $ben->givePermissionTo('tickets.reply');
final Map<String, List<Map<String, Object?>>> _rows = {
  'roles': [
    _role(1, null, 'admin'),
    _role(2, 1, 'agent'),
    _role(3, 2, 'agent'),
  ],
  'permissions': [
    _permission(1, 'posts.edit'),
    _permission(2, 'tickets.reply'),
    _permission(3, 'tickets.close'),
  ],
  'role_has_permissions': [
    {'permission_id': 1, 'role_id': 1},
    {'permission_id': 2, 'role_id': 2},
    {'permission_id': 3, 'role_id': 3},
  ],
  'model_has_roles': [
    _given('role_id', 1, 1, 1),
    _given('role_id', 2, 1, 1),
    _given('role_id', 3, 1, 2),
    _given('role_id', 1, 2, 2),
  ],
  'model_has_permissions': [_given('permission_id', 2, 2, 2)],
};

final class Person extends Model with HasRoles {
  static final ModelDefinition<Person> definition = ModelDefinition<Person>(
    table: 'users',
    factory: Person.new,
    fillable: ['name'],
    morphClass: _user,
  );

  @override
  ModelDefinition<Person> get modelDefinition => Person.definition;
}

void main() {
  late Directory dir;
  late Application app;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_laravel_teams_');
    app = Application.configure(basePath: dir.path)
        .withPermissions()
        .withLogLevel(LogLevel.emergency)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'PERMISSION_TEAMS': 'true',
        })
        .withMigrations(const [
          CreatePermissionTables(),
          AddPermissionTeamFields(),
        ])
        .create();
    await app.boot();
    await app.run(() async {
      for (final sql in _tables) {
        await DB.statement(sql);
      }
      for (final name in ['Ana', 'Ben']) {
        await DB.table('users').insert({'name': name});
      }
    });
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  Future<Person> person(int id) async =>
      (await Person.definition.query().find(id))!;

  Future<Set<String>> table(String name) async => {
    for (final row in await DB.table(name).get())
      ({...row}
            ..remove('created_at')
            ..remove('updated_at'))
          .toString(),
  };

  Set<String> wanted(String name) => {
    for (final row in _rows[name]!)
      ({...row}
            ..remove('created_at')
            ..remove('updated_at'))
          .toString(),
  };

  Future<void> laravelWrites() async {
    for (final MapEntry(:key, :value) in _rows.entries) {
      await DB.table(key).insert(value);
    }
  }

  for (final migrated in [false, true]) {
    test('what Laravel wrote with teams on is read in the team it was given '
        'in${migrated ? ', and our migrations leave it' : ''}', () async {
      await app.run(() async {
        await laravelWrites();
        if (migrated) {
          await App.make<Migrator>().run();
          for (final name in _rows.keys) {
            expect(await table(name), wanted(name), reason: name);
          }
        }
        final ana = await person(1);
        final ben = await person(2);
        Future<void> holds(
          Person who,
          List<String> roles,
          List<String> permissions,
        ) async {
          expect(await who.getRoleNames(), roles);
          expect(await who.getAllPermissions(), permissions);
        }

        setPermissionsTeamId(1);
        await holds(ana, ['admin', 'agent'], ['posts.edit', 'tickets.reply']);
        await holds(ben, [], []);
        expect(await ana.hasPermissionTo('tickets.close'), isFalse);
        expect((await Role.findByName('agent')).id, 2);

        setPermissionsTeamId(2);
        await holds(ana, ['agent'], ['tickets.close']);
        await holds(ben, ['admin'], ['posts.edit', 'tickets.reply']);
        expect(await ben.hasDirectPermission('tickets.reply'), isTrue);
        expect(await ben.hasDirectPermission('posts.edit'), isFalse);
        expect((await Role.findByName('agent')).id, 3);

        // wherePivot(team, null): no row has a null team.
        setPermissionsTeamId(null);
        await holds(ana, [], []);
        expect((await Role.findByName('admin')).id, 1);
        await expectLater(
          Role.findByName('agent'),
          throwsA(isA<RoleDoesNotExist>()),
        );
      });
    });
  }

  test('the same steps here write the rows Laravel writes', () async {
    await app.run(() async {
      final admin = await Role.create('admin');
      setPermissionsTeamId(1);
      final first = await Role.create('agent');
      setPermissionsTeamId(2);
      final second = await Role.create('agent');
      for (final (role, permission) in [
        (admin, 'posts.edit'),
        (first, 'tickets.reply'),
        (second, 'tickets.close'),
      ]) {
        await Permission.create(permission);
        await role.givePermissionTo(permission);
      }
      final ana = await person(1);
      final ben = await person(2);
      setPermissionsTeamId(1);
      await ana.assignRole(['admin', 'agent']);
      setPermissionsTeamId(2);
      await ana.assignRole('agent');
      await ben.assignRole('admin');
      await ben.givePermissionTo('tickets.reply');

      for (final name in _rows.keys) {
        expect(await table(name), wanted(name), reason: name);
      }
      // As Eloquent's getDateFormat() stores them, which Carbon reads back.
      for (final name in ['roles', 'permissions']) {
        for (final row in await DB.table(name).get()) {
          for (final column in ['created_at', 'updated_at']) {
            expect(
              row[column].toString(),
              matches(RegExp(r'^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d$')),
              reason: '$name.$column',
            );
          }
        }
      }
    });
  });

  test("taking away and syncing over Laravel's rows leaves what Laravel "
      'would leave', () async {
    await app.run(() async {
      await laravelWrites();
      final ana = await person(1);
      final ben = await person(2);
      // removeRole(): the pivot rows of the current team only.
      setPermissionsTeamId(1);
      await ana.removeRole('admin');
      expect(await table('model_has_roles'), {
        for (final (role, model, team) in [(2, 1, 1), (3, 1, 2), (1, 2, 2)])
          _given('role_id', role, model, team).toString(),
      });
      // syncRoles(): detaches in this team, then assigns.
      setPermissionsTeamId(2);
      await ana.syncRoles(['admin']);
      expect(await table('model_has_roles'), {
        for (final (role, model, team) in [(2, 1, 1), (1, 1, 2), (1, 2, 2)])
          _given('role_id', role, model, team).toString(),
      });
      setPermissionsTeamId(1);
      await ben.revokePermissionTo('tickets.reply');
      expect(await table('model_has_permissions'), hasLength(1));
      setPermissionsTeamId(2);
      await ben.revokePermissionTo('tickets.reply');
      expect(await table('model_has_permissions'), isEmpty);
      // The deleting event of HasRoles and HasPermissions turns teams off
      // while it detaches: every team's rows go, and no other model's.
      await DB.table('model_has_permissions').insert([
        _given('permission_id', 1, 1, 1),
        _given('permission_id', 2, 1, 2),
        _given('permission_id', 2, 2, 2),
      ]);
      await ana.delete();
      expect(await table('model_has_roles'), {
        _given('role_id', 1, 2, 2).toString(),
      });
      expect(await table('model_has_permissions'), {
        _given('permission_id', 2, 2, 2).toString(),
      });
    });
  });
}
