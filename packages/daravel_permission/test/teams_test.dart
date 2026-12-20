import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_permission/commands.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

final class Member extends Model with AuthenticatableModel, HasRoles {
  static final ModelDefinition<Member> definition = ModelDefinition<Member>(
    table: 'users',
    factory: Member.new,
    fillable: ['name'],
    morphClass: r'App\Models\User',
  );

  @override
  ModelDefinition<Member> get modelDefinition => Member.definition;
}

/// A team, as an application's tenants table.
final class Team extends Model {
  static final ModelDefinition<Team> definition = ModelDefinition<Team>(
    table: 'teams',
    factory: Team.new,
    fillable: ['name'],
  );

  @override
  ModelDefinition<Team> get modelDefinition => Team.definition;
}

final class CreateUsersAndTeams extends Migration {
  const CreateUsersAndTeams();

  @override
  String get name => '2026_01_01_000000_create_users_and_teams';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('users', (table) {
      table.id();
      table.string('name');
      table.timestamps();
    });
    await schema.create('teams', (table) {
      table.id();
      table.string('name');
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('users');
    await schema.dropIfExists('teams');
  }
}

/// #473: roles and permissions scoped to teams (`permission.teams`), as
/// spatie/laravel-permission v6. SQLite always; PostgreSQL and MySQL with
/// `DARAVEL_TEST_PG` and `DARAVEL_TEST_MYSQL`.
void main() {
  group('sqlite', teamTests);
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  if (pg != null && pg.isNotEmpty) {
    group('pgsql', () => teamTests(databaseUrl: pg), tags: 'integration');
  }
  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (mysql != null && mysql.isNotEmpty) {
    group('mysql', () => teamTests(databaseUrl: mysql), tags: 'integration');
  }
}

void teamTests({String? databaseUrl}) {
  late Directory dir;
  final apps = <Application>[];

  const permissionTables = [
    'role_has_permissions',
    'model_has_roles',
    'model_has_permissions',
    'roles',
    'permissions',
  ];

  ApplicationBuilder builder(Map<String, String> env, List<Migration> tables) =>
      Application.configure(basePath: dir.path)
          .withPermissions()
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .withEnv({
            'APP_ENV': 'testing',
            if (databaseUrl == null)
              'DB_DATABASE': '${dir.path}/app.sqlite'
            else
              'DB_URL': databaseUrl,
            ...env,
          })
          .withMigrations([const CreateUsersAndTeams(), ...tables]);

  Future<Application> boot({
    Map<String, String> env = const {'PERMISSION_TEAMS': 'true'},
    List<Migration> tables = const [CreatePermissionTables()],
  }) async {
    final app = builder(env, tables).create();
    await app.boot();
    apps.add(app);
    return app;
  }

  /// Runs the migrations on fresh tables (a server database is shared
  /// between tests and runs).
  Future<void> migrate(Application app) => app.run(() async {
    if (databaseUrl != null) {
      final schema = await Schema.builder();
      // A copy left by a stopped upgrade first: its foreign keys hold the
      // tables it points at.
      for (final table in ['model_has_roles', 'model_has_permissions']) {
        await schema.dropIfExists('${table}_before_teams');
      }
      for (final table in [...permissionTables, 'users', 'teams']) {
        await schema.dropIfExists(table);
      }
      if (await schema.hasTable('migrations')) {
        await DB.table('migrations').delete();
      }
    }
    await App.make<Migrator>().run();
  });

  Future<Application> migrated({
    Map<String, String> env = const {'PERMISSION_TEAMS': 'true'},
  }) async {
    final app = await boot(env: env);
    await migrate(app);
    return app;
  }

  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_teams_'));

  tearDown(() async {
    for (final app in apps) {
      await app.shutdown();
    }
    apps.clear();
    dir.deleteSync(recursive: true);
  });

  Future<Member> member(String name) =>
      Member.definition.query().create({'name': name});

  Future<List<Map<String, Object?>>> rows(String table) =>
      DB.table(table).orderBy('role_id').get();

  test(
    'off by default: no team column, and a team id changes nothing',
    () async {
      final app = await migrated(env: const {});
      await app.run(() async {
        expect(PermissionRegistrar.current.config.teams, isFalse);
        final schema = await Schema.builder();
        for (final table in [
          'roles',
          'model_has_roles',
          'model_has_permissions',
        ]) {
          expect(
            await schema.hasColumn(table, 'team_id'),
            isFalse,
            reason: table,
          );
        }
        await Role.create('agent');
        await Permission.create('tickets.reply');
        final ana = await member('Ana');
        setPermissionsTeamId(1);
        await ana.assignRole('agent');
        await ana.givePermissionTo('tickets.reply');
        setPermissionsTeamId(2);
        expect(await ana.hasRole('agent'), isTrue);
        expect(await ana.hasPermissionTo('tickets.reply'), isTrue);
        setPermissionsTeamId(null);
        expect(await ana.hasRole('agent'), isTrue);
      });
    },
  );

  test("the tables take Laravel's teams shape", () async {
    final app = await migrated();
    await app.run(() async {
      final schema = await Schema.builder();
      final roles = {
        for (final c in await schema.getColumns('roles')) c.name: c,
      };
      expect(roles['team_id']!.nullable, isTrue, reason: 'global roles');
      for (final table in ['model_has_roles', 'model_has_permissions']) {
        final columns = {
          for (final c in await schema.getColumns(table)) c.name: c,
        };
        expect(columns['team_id']!.nullable, isFalse, reason: table);
      }
      expect(await schema.hasColumn('permissions', 'team_id'), isFalse);
      expect(
        await schema.hasColumn('role_has_permissions', 'team_id'),
        isFalse,
      );
      // The same role name in two teams; once per team.
      await DB.table('roles').insert([
        {'name': 'agent', 'guard_name': 'web', 'team_id': 1},
        {'name': 'agent', 'guard_name': 'web', 'team_id': 2},
      ]);
      await expectLater(
        DB.table('roles').insert({
          'name': 'agent',
          'guard_name': 'web',
          'team_id': 1,
        }),
        throwsA(isA<QueryException>()),
      );
      // The team is in the pivots' primary keys: one row per team.
      final role = (await DB.table('roles').first())!['id'];
      final permission = await DB.table('permissions').insertGetId({
        'name': 'tickets.reply',
        'guard_name': 'web',
      });
      for (final (table, column, id) in [
        ('model_has_roles', 'role_id', role),
        ('model_has_permissions', 'permission_id', permission),
      ]) {
        Map<String, Object?> row(int team) => {
          column: id,
          'model_type': r'App\Models\User',
          'model_id': 1,
          'team_id': team,
        };
        await DB.table(table).insert([row(1), row(2)]);
        await expectLater(
          DB.table(table).insert(row(1)),
          throwsA(isA<QueryException>()),
          reason: table,
        );
      }
    });
  });

  test('a role holds in the team it was given in; a global role in any '
      'team it is given in', () async {
    final app = await migrated();
    await app.run(() async {
      final ana = await member('Ana');
      setPermissionsTeamId(1);
      expect(getPermissionsTeamId(), 1);
      expect(Permission.teamId, 1);
      final agent = await Role.create('agent');
      expect(agent.teamId, 1);
      final admin = await Role.create('admin', global: true);
      expect(admin.teamId, isNull);
      await Permission.create('tickets.reply');
      await Permission.create('billing.view');
      await agent.givePermissionTo('tickets.reply');
      await admin.givePermissionTo('billing.view');

      await ana.assignRole('agent');
      expect(await ana.hasRole('agent'), isTrue);
      expect(await ana.hasPermissionTo('tickets.reply'), isTrue);
      expect(await ana.getRoleNames(), ['agent']);

      Permission.setTeamId(2);
      expect(await ana.hasRole('agent'), isFalse, reason: 'not in team 2');
      expect(await ana.checkPermissionTo('tickets.reply'), isFalse);
      expect(await ana.getRoleNames(), isEmpty);
      await expectLater(
        Role.findByName('agent'),
        throwsA(isA<RoleDoesNotExist>()),
        reason: "team 1's role is not seen from team 2",
      );
      await expectLater(
        ana.assignRole('agent'),
        throwsA(isA<RoleDoesNotExist>()),
      );
      await ana.assignRole('admin');
      expect(await ana.hasRole('admin'), isTrue);
      expect(await ana.hasPermissionTo('billing.view'), isTrue);
      expect((await Role.findByName('admin')).id, admin.id);
      expect((await Role.findById(admin.id)).id, admin.id);
      await expectLater(
        Role.findById(agent.id),
        throwsA(isA<RoleDoesNotExist>()),
      );

      setPermissionsTeamId(1);
      // A role of another team given as an object is not held here, as
      // Spatie's relation leaves it out.
      final auditor = await Role.create('auditor', team: 2);
      await ana.assignRole(auditor);
      expect(await ana.hasRole('auditor'), isFalse);
      await DB.table('model_has_roles').where('role_id', auditor.id).delete();
      expect(await ana.hasRole('admin'), isFalse, reason: 'given in team 2');
      expect(await ana.hasRole('agent'), isTrue);
      expect(await ana.hasExactRoles(['agent']), isTrue);

      expect(
        [
          for (final row in await rows('model_has_roles'))
            (row['role_id'], row['team_id']),
        ],
        [(agent.id, 1), (admin.id, 2)],
      );
    });
  });

  test('direct permissions are per team', () async {
    final app = await migrated();
    await app.run(() async {
      final ana = await member('Ana');
      setPermissionsTeamId(1);
      await Permission.create('tickets.reply');
      await ana.givePermissionTo('tickets.reply');
      expect(await ana.hasDirectPermission('tickets.reply'), isTrue);
      setPermissionsTeamId(2);
      expect(await ana.checkPermissionTo('tickets.reply'), isFalse);
      expect(await ana.hasDirectPermission('tickets.reply'), isFalse);
      expect(await ana.getAllPermissions(), isEmpty);
      await ana.givePermissionTo('tickets.reply');
      await ana.revokePermissionTo('tickets.reply');
      setPermissionsTeamId(1);
      expect(
        await ana.hasPermissionTo('tickets.reply'),
        isTrue,
        reason: "revoked in team 2 only",
      );
      setPermissionsTeamId(2);
      await ana.givePermissionTo('tickets.reply');
      await ana.syncPermissions(const <String>[]);
      setPermissionsTeamId(1);
      expect(
        await ana.hasPermissionTo('tickets.reply'),
        isTrue,
        reason: 'synced in team 2 only',
      );
    });
  });

  test('removing and syncing roles touch the current team only', () async {
    final app = await migrated();
    await app.run(() async {
      final ana = await member('Ana');
      setPermissionsTeamId(1);
      await Role.create('admin', global: true);
      await Role.create('agent', global: true);
      await ana.assignRole(['admin', 'agent']);
      setPermissionsTeamId(2);
      await ana.assignRole(['admin', 'agent']);
      await ana.removeRole('admin');
      await ana.syncRoles(const <String>[]);
      expect(await ana.getRoleNames(), isEmpty);
      setPermissionsTeamId(1);
      expect(await ana.getRoleNames(), ['admin', 'agent']);
      await ana.syncRoles(['agent']);
      expect(await ana.getRoleNames(), ['agent']);
    });
  });

  test('a name is taken by a global role or one of the team; another team '
      'may use it', () async {
    final app = await migrated();
    await app.run(() async {
      setPermissionsTeamId(1);
      await Role.create('agent');
      await expectLater(
        Role.create('agent'),
        throwsA(isA<RoleAlreadyExists>()),
      );
      setPermissionsTeamId(2);
      final other = await Role.create('agent');
      expect(other.teamId, 2);
      await Role.create('owner', global: true);
      await expectLater(
        Role.create('owner'),
        throwsA(isA<RoleAlreadyExists>()),
        reason: 'a global role of that name is seen in every team',
      );
      expect(
        () => Role.create('both', team: 3, global: true),
        throwsArgumentError,
      );
      final forThree = await Role.create('agent', team: 3);
      expect(forThree.teamId, 3);
      expect(
        (await Role.findOrCreate('agent')).id,
        other.id,
        reason: "team 2's own",
      );
      setPermissionsTeamId(4);
      final created = await Role.findOrCreate('agent');
      expect(created.teamId, 4);
    });
  });

  test('a model gives its key, and without a team nothing is held and '
      'nothing can be given', () async {
    final app = await migrated();
    await app.run(() async {
      final team = await Team.definition.query().create({'name': 'Acme'});
      setPermissionsTeamId(team);
      expect(getPermissionsTeamId(), team.key);
      await Role.create('agent');
      final ana = await member('Ana');
      await ana.assignRole('agent');
      expect(await ana.hasRole('agent'), isTrue);
      setPermissionsTeamId(null);
      expect(await ana.hasRole('agent'), isFalse);
      await Role.create('admin', global: true);
      await expectLater(
        ana.assignRole('admin'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('setPermissionsTeamId'),
          ),
        ),
      );
      await Permission.create('tickets.reply');
      await expectLater(
        ana.givePermissionTo('tickets.reply'),
        throwsA(isA<StateError>()),
      );
    });
  });

  test('the team id belongs to the request or job that set it', () async {
    final app = await migrated();
    final container = app.container;
    await app.run(() async {
      await Role.create('admin', global: true);
      final ana = await member('Ana');
      setPermissionsTeamId(1);
      await ana.assignRole('admin');
    });
    final first = Completer<void>();
    final second = Completer<void>();
    Future<(Object?, bool)> request(
      Object team,
      Completer<void> mine,
      Completer<void> theirs,
    ) => container.runScoped('request', (_) async {
      setPermissionsTeamId(team);
      mine.complete();
      await theirs.future;
      final ana = await Member.definition.query().first();
      return (getPermissionsTeamId(), await ana!.hasRole('admin'));
    });
    final results = await Future.wait([
      request(1, first, second),
      request(2, second, first),
    ]);
    expect(results, [(1, true), (2, false)]);
    // Outside any scope: the isolate's, which a scope without its own
    // team sees, and a scope's own wins.
    setPermissionsTeamId(9);
    expect(getPermissionsTeamId(), 9);
    expect(await container.runScoped('job', (_) => getPermissionsTeamId()), 9);
    expect(
      await container.runScoped('job', (_) {
        setPermissionsTeamId(null);
        return getPermissionsTeamId();
      }),
      isNull,
      reason: "a scope's own team, null included",
    );
    expect(getPermissionsTeamId(), 9, reason: 'the scope changed only its own');
    setPermissionsTeamId(null);
  });

  test('the role middleware sees the team the request set', () async {
    final app =
        builder(
              const {'PERMISSION_TEAMS': 'true'},
              const [CreatePermissionTables()],
            )
            .withAuth((auth) {
              auth.register(
                'token',
                ClosureGuard<Member>(
                  name: 'token',
                  resolver: (request) async {
                    final token = request.bearerToken();
                    return token == null
                        ? null
                        : Member.definition.query().find(int.parse(token));
                  },
                ),
              );
            })
            .withRouting(
              apiPrefix: '',
              api: (router) {
                router.get('/inbox', (_) => {'ok': true}).middleware([
                  FunctionalMiddleware((request, next) {
                    setPermissionsTeamId(
                      int.parse(request.header('x-team') ?? '0'),
                    );
                    return next(request);
                  }),
                  'role:agent',
                ]);
              },
            )
            .create();
    await app.boot();
    apps.add(app);
    await migrate(app);
    final id = await app.run(() async {
      setPermissionsTeamId(7);
      await Role.create('agent', global: true);
      final ana = await member('Ana');
      await ana.assignRole('agent');
      return ana.key;
    });
    Future<int> status(String team) async => (await app.handle(
      Request.fake(
        path: '/inbox',
        headers: {'authorization': 'Bearer $id', 'x-team': team},
      ),
    )).status;
    expect(await status('7'), 200);
    expect(await status('8'), 403);
  });

  test('the add-teams migration moves existing tables to teams: roles '
      'become global, assignments go to team 1', () async {
    final before = await boot(env: const {});
    await migrate(before);
    await before.run(() async {
      final writer = await Role.create('writer');
      await Permission.create('posts.edit');
      await Permission.create('posts.publish');
      await writer.givePermissionTo('posts.edit');
      final ana = await member('Ana');
      await ana.assignRole('writer');
      await ana.givePermissionTo('posts.publish');
    });
    await before.shutdown();
    apps.remove(before);

    final after = await boot(
      tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
    );
    await after.run(() async {
      await App.make<Migrator>().run();
      final schema = await Schema.builder();
      for (final table in [
        'roles',
        'model_has_roles',
        'model_has_permissions',
      ]) {
        expect(await schema.hasColumn(table, 'team_id'), isTrue, reason: table);
      }
      expect(await schema.hasTable('model_has_roles_before_teams'), isFalse);
      expect(
        await schema.hasTable('model_has_permissions_before_teams'),
        isFalse,
      );
      expect((await DB.table('roles').first())!['team_id'], isNull);
      final ana = (await Member.definition.query().first())!;
      setPermissionsTeamId(1);
      expect(await ana.hasRole('writer'), isTrue);
      expect(await ana.hasPermissionTo('posts.edit'), isTrue);
      expect(await ana.hasPermissionTo('posts.publish'), isTrue);
      setPermissionsTeamId(2);
      expect(await ana.hasRole('writer'), isFalse);
      // Now team-scoped: the global role is given in team 2 as well.
      await ana.assignRole('writer');
      expect(await ana.hasRole('writer'), isTrue);
      // The keys of the teams shape: one row per team.
      await expectLater(
        DB.table('model_has_roles').insert({
          'role_id': (await Role.findByName('writer')).id,
          'model_type': r'App\Models\User',
          'model_id': ana.key,
          'team_id': 2,
        }),
        throwsA(isA<QueryException>()),
      );
      // The name is now unique per team: the old unique index is gone.
      await DB.table('roles').insert({
        'name': 'writer',
        'guard_name': 'web',
        'team_id': 2,
      });
      await expectLater(
        DB.table('roles').insert({
          'name': 'writer',
          'guard_name': 'web',
          'team_id': 2,
        }),
        throwsA(isA<QueryException>()),
      );
      // Run again: nothing to do.
      await const AddPermissionTeamFields().up(schema);
      expect(await DB.table('model_has_roles').count(), 2);
    });
  });

  test('the add-teams migration copies a pivot again after a run that '
      'stopped once it was renamed', () async {
    final before = await boot(env: const {});
    await migrate(before);
    await before.run(() async {
      await Role.create('writer');
      final schema = await Schema.builder();
      // As a stop left it: the rows in the renamed table, and a new table
      // made, still empty.
      await schema.create('model_has_roles_before_teams', (table) {
        table.unsignedBigInteger('role_id');
        table.string('model_type');
        table.unsignedBigInteger('model_id');
      });
      await DB.table('model_has_roles_before_teams').insert({
        'role_id': (await Role.findByName('writer')).id,
        'model_type': r'App\Models\User',
        'model_id': 7,
      });
    });
    await before.shutdown();
    apps.remove(before);
    final after = await boot(
      tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
    );
    await after.run(() async {
      await App.make<Migrator>().run();
      final schema = await Schema.builder();
      expect(await schema.hasTable('model_has_roles_before_teams'), isFalse);
      expect(
        [
          for (final row in await DB.table('model_has_roles').get())
            (row['model_id'], row['team_id']),
        ],
        [(7, 1)],
      );
    });
  });

  test('the add-teams migration does nothing while teams are off', () async {
    final app = await boot(
      env: const {},
      tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
    );
    await migrate(app);
    await app.run(() async {
      final schema = await Schema.builder();
      expect(await schema.hasColumn('model_has_roles', 'team_id'), isFalse);
    });
  });

  test('another team column name (PERMISSION_TEAM_FOREIGN_KEY)', () async {
    final app = await migrated(
      env: const {
        'PERMISSION_TEAMS': 'true',
        'PERMISSION_TEAM_FOREIGN_KEY': 'tenant_id',
      },
    );
    await app.run(() async {
      final schema = await Schema.builder();
      expect(await schema.hasColumn('model_has_roles', 'tenant_id'), isTrue);
      expect(await schema.hasColumn('model_has_roles', 'team_id'), isFalse);
      setPermissionsTeamId(5);
      final agent = await Role.create('agent');
      expect(agent.teamId, 5);
      final ana = await member('Ana');
      await ana.assignRole(agent);
      expect(await ana.hasRole('agent'), isTrue);
      setPermissionsTeamId(6);
      expect(await ana.hasRole('agent'), isFalse);
    });
  });

  test('the commands take --team', () async {
    final app = await migrated();
    await app.run(() async {
      await member('Ana');
    });
    Future<int?> run(List<String> args) => DartisanRunner(
      () => builder(
        {'PERMISSION_TEAMS': 'true', 'LOG_LEVEL': 'error'},
        const [CreatePermissionTables()],
      ).create(),
      commands: permissionCommands,
    ).run(args);

    expect(await run(['permission:create-role', 'auditor']), 0);
    for (final team in ['3', '4']) {
      expect(await run(['permission:create-role', 'agent', '--team=$team']), 0);
      expect(await run(['permission:assign', '1', 'agent', '--team=$team']), 0);
      expect(
        await run(['permission:assign', '1', 'auditor', '--team=$team']),
        0,
      );
    }
    await app.run(() async {
      final ana = (await Member.definition.query().first())!;
      setPermissionsTeamId(3);
      expect(await ana.hasRole('agent'), isTrue);
      expect((await Role.findByName('agent')).teamId, 3);
      setPermissionsTeamId(5);
      expect(await ana.hasRole('agent'), isFalse);
      expect(
        (await Role.findByName('auditor')).teamId,
        isNull,
        reason: 'made without --team: global',
      );
    });
    expect(await run(['permission:revoke', '1', 'agent', '--team=3']), 0);
    // The global role is given in both teams: taken in team 3 only.
    expect(await run(['permission:revoke', '1', 'auditor', '--team=3']), 0);
    // The command ran in another application: seen within a second.
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    await app.run(() async {
      final ana = (await Member.definition.query().first())!;
      setPermissionsTeamId(3);
      expect(await ana.hasRole('agent'), isFalse);
      expect(await ana.hasRole('auditor'), isFalse);
      setPermissionsTeamId(4);
      expect(await ana.hasRole('agent'), isTrue, reason: 'revoked in 3 only');
      expect(await ana.hasRole('auditor'), isTrue, reason: 'revoked in 3 only');
    });
  });
}
