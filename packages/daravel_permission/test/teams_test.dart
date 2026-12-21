import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_permission/commands.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:daravel_permission/src/gate_team.dart';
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

  /// The names of [table]'s indexes, unique ones included.
  Future<List<String>> indexNames(String table) async {
    final dialect = (await Schema.builder()).grammar.dialect;
    final rows = switch (dialect) {
      SqlDialect.sqlite => await DB.select('PRAGMA index_list("$table")'),
      SqlDialect.postgres => await DB.select(
        'SELECT indexname AS name FROM pg_indexes WHERE tablename = ?',
        [table],
      ),
      _ => await DB.select(
        'SELECT DISTINCT INDEX_NAME AS name FROM information_schema.STATISTICS '
        'WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ?',
        [table],
      ),
    };
    return [for (final row in rows) '${row['name']}'];
  }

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

  test('a global role is checked against the global roles only, and the '
      "team's own role of a name wins over a global one", () async {
    final app = await migrated();
    await app.run(() async {
      setPermissionsTeamId(1);
      final mine = await Role.create('editor');
      final global = await Role.create('editor', global: true);
      expect(global.teamId, isNull);
      await expectLater(
        Role.create('editor', global: true),
        throwsA(isA<RoleAlreadyExists>()),
      );
      expect((await Role.findByName('editor')).id, mine.id);
      expect((await Role.findOrCreate('editor')).id, mine.id);
      setPermissionsTeamId(2);
      expect((await Role.findByName('editor')).id, global.id);
      // Rows another application wrote, the global one first: the team's
      // own still wins, and the global one serves the other teams.
      for (final (name, first) in [('viewer', null), ('owner', 2)]) {
        final firstId = await DB.table('roles').insertGetId({
          'name': name,
          'guard_name': 'web',
          'team_id': first,
        });
        final secondId = await DB.table('roles').insertGetId({
          'name': name,
          'guard_name': 'web',
          'team_id': first == null ? 2 : null,
        });
        final (teams, globals) = first == null
            ? (secondId, firstId)
            : (firstId, secondId);
        setPermissionsTeamId(2);
        expect((await Role.findByName(name)).id, teams, reason: name);
        setPermissionsTeamId(3);
        expect((await Role.findByName(name)).id, globals, reason: name);
      }
      setPermissionsTeamId(2);
      final ana = await member('Ana');
      await ana.assignRole('viewer');
      expect(
        [for (final row in await rows('model_has_roles')) row['role_id']],
        [(await Role.findByName('viewer')).id],
      );
      expect((await Role.findByName('viewer')).teamId, 2);
    });
  });

  test('the super-admin role, wildcards and the cache hold per team', () async {
    final app = await migrated(
      env: const {
        'PERMISSION_TEAMS': 'true',
        'PERMISSION_WILDCARD': 'true',
        'PERMISSION_SUPER_ADMIN_ROLE': 'root',
      },
    );
    await app.run(() async {
      final gate = App.make<AuthorizationGate>();
      final ana = await member('Ana');
      setPermissionsTeamId(1);
      await Role.create('root', global: true);
      final editor = await Role.create('editor', global: true);
      await Permission.create('posts.*');
      await editor.givePermissionTo('posts.*');
      await ana.assignRole('root');
      expect(await gate.forUser(ana).allows('anything.at.all'), isTrue);
      setPermissionsTeamId(2);
      expect(
        await gate.forUser(ana).allows('anything.at.all'),
        isFalse,
        reason: 'the super-admin role is given in team 1 only',
      );
      await ana.assignRole('editor');
      expect(await ana.hasPermissionTo('posts.edit'), isTrue);
      expect(await gate.forUser(ana).allows('posts.edit'), isTrue);
      setPermissionsTeamId(1);
      expect(
        await ana.hasPermissionTo('posts.edit'),
        isFalse,
        reason: 'the wildcard comes with a role given in team 2 only',
      );
      // Each team's answer, read again after the other's, then changed in
      // one team only.
      setPermissionsTeamId(2);
      expect(await ana.hasPermissionTo('posts.edit'), isTrue);
      await ana.removeRole('editor');
      expect(await ana.hasPermissionTo('posts.edit'), isFalse);
      expect(await gate.forUser(ana).allows('posts.edit'), isFalse);
      setPermissionsTeamId(1);
      expect(await gate.forUser(ana).allows('anything.at.all'), isTrue);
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
    // Outside any scope: the isolate's, which a scope never sees: a
    // request or job without a team of its own has none, so no team's
    // roles leak into it from a command or a boot step.
    setPermissionsTeamId(9);
    expect(getPermissionsTeamId(), 9);
    expect(
      await container.runScoped('job', (_) => getPermissionsTeamId()),
      isNull,
    );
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

  test('the permission middleware decide in the team they were entered '
      'in: a team set while the user is resolved or the gate asked '
      'changes nothing', () async {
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
                    final user = await Member.definition.query().find(
                      int.parse(request.bearerToken()!),
                    );
                    // Something else in the request switches the team
                    // while the user is resolved.
                    if (request.header('x-switch') == 'auth') {
                      setPermissionsTeamId(8);
                    }
                    return user;
                  },
                ),
              );
            })
            .withPolicies(
              (gate) => gate.define('switch', (user, args) {
                setPermissionsTeamId(8);
                return false;
              }),
            )
            .withRouting(
              apiPrefix: '',
              api: (router) {
                FunctionalMiddleware team() =>
                    FunctionalMiddleware((request, next) {
                      setPermissionsTeamId(
                        int.parse(request.header('x-team') ?? '0'),
                      );
                      return next(request);
                    });
                router.get('/role', (_) => {'ok': true}).middleware([
                  team(),
                  'role:agent',
                ]);
                router.get('/permission', (_) => {'ok': true}).middleware([
                  team(),
                  'permission:inbox.read',
                ]);
                router.get('/either', (_) => {'ok': true}).middleware([
                  team(),
                  'role_or_permission:switch|agent',
                ]);
                // Decided by the gate alone: no role has that name.
                router.get('/either-gate', (_) => {'ok': true}).middleware([
                  team(),
                  'role_or_permission:inbox.read',
                ]);
              },
            )
            .create();
    await app.boot();
    apps.add(app);
    await migrate(app);
    final id = await app.run(() async {
      await Permission.create('inbox.read');
      setPermissionsTeamId(8);
      final agent = await Role.create('agent');
      await agent.givePermissionTo('inbox.read');
      final ana = await member('Ana');
      await ana.assignRole(agent);
      return ana.key;
    });
    Future<int> status(String path, String team, [String? switching]) async =>
        (await app.handle(
          Request.fake(
            path: path,
            headers: {
              'authorization': 'Bearer $id',
              'x-team': team,
              'x-switch': ?switching,
            },
          ),
        )).status;
    for (final path in ['/role', '/permission', '/either', '/either-gate']) {
      expect(await status(path, '8'), 200, reason: '$path in team 8');
      expect(await status(path, '7'), 403, reason: '$path in team 7');
      expect(
        await status(path, '7', 'auth'),
        403,
        reason: '$path: entered in team 7, switched to 8 during auth',
      );
    }
    expect(
      await status('/either', '7', 'gate'),
      403,
      reason: 'entered in team 7, switched to 8 by the gate',
    );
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
      // As a stop right after the rename left it: the rows in the renamed
      // table, and no new table yet.
      await schema.drop('model_has_roles');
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

  test('the add-teams migration refuses to run while teams are off, so '
      'it still runs once they are turned on', () async {
    const tables = [CreatePermissionTables(), AddPermissionTeamFields()];
    final off = await boot(env: const {}, tables: tables);
    await expectLater(
      migrate(off),
      throwsA(
        predicate(
          (Object e) => '$e'.contains('PERMISSION_TEAMS is off'),
          'an error naming PERMISSION_TEAMS',
        ),
      ),
    );
    await off.run(() async {
      final schema = await Schema.builder();
      expect(await schema.hasColumn('model_has_roles', 'team_id'), isFalse);
      expect(
        [
          for (final row in await DB.table('migrations').get())
            row['migration'],
        ],
        isNot(contains(const AddPermissionTeamFields().name)),
        reason: 'not recorded as run',
      );
      await Role.create('writer');
    });
    await off.shutdown();
    apps.remove(off);

    final on = await boot(tables: tables);
    await on.run(() async {
      await App.make<Migrator>().run();
      final schema = await Schema.builder();
      for (final table in [
        'roles',
        'model_has_roles',
        'model_has_permissions',
      ]) {
        expect(await schema.hasColumn(table, 'team_id'), isTrue, reason: table);
      }
      expect((await Role.findByName('writer')).teamId, isNull);
    });
  });

  // DDL is not transactional on MySQL: a run that stopped part way leaves
  // the roles table half done, and the next run finishes it. The old
  // unique index may have another name (a table made elsewhere).
  for (final (stop, steps) in [
    ('the column', 1),
    ('the column and its index', 2),
    ('the column, its index and the new unique index', 3),
  ]) {
    test('the add-teams migration finishes a roles table left with $stop '
        'added', () async {
      final before = await boot(env: const {});
      await migrate(before);
      await before.run(() async {
        await Role.create('writer');
        final schema = await Schema.builder();
        await schema.table('roles', (table) {
          table.dropUnique('roles_name_guard_name_unique');
        });
        if (schema.grammar.dialect == SqlDialect.postgres) {
          // Laravel makes a unique constraint on PostgreSQL.
          await DB.statement(
            'ALTER TABLE roles ADD CONSTRAINT roles_named_elsewhere '
            'UNIQUE (name, guard_name)',
          );
        } else {
          await schema.table('roles', (table) {
            table.unique(['name', 'guard_name'], name: 'roles_named_elsewhere');
          });
        }
        await schema.table('roles', (table) {
          table.unsignedBigInteger('team_id').nullable();
        });
        if (steps >= 2) {
          await schema.table('roles', (table) {
            table.index(['team_id'], name: 'roles_team_foreign_key_index');
          });
        }
        if (steps >= 3) {
          await schema.table('roles', (table) {
            table.unique(['team_id', 'name', 'guard_name']);
          });
        }
      });
      await before.shutdown();
      apps.remove(before);

      final after = await boot(
        tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
      );
      await after.run(() async {
        await App.make<Migrator>().run();
        final names = await indexNames('roles');
        expect(names, contains('roles_team_foreign_key_index'));
        expect(names, contains('roles_team_id_name_guard_name_unique'));
        expect(names, isNot(contains('roles_named_elsewhere')));
        expect(
          await (await Schema.builder()).hasColumn(
            'model_has_roles',
            'team_id',
          ),
          isTrue,
        );
        // Unique per team: the old index is gone, the new one holds.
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
        await const AddPermissionTeamFields().up(await Schema.builder());
        expect(await indexNames('roles'), unorderedEquals(names));
      });
    });
  }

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

  test('a team given to a check, a lookup or a new role is a team key, '
      'as setPermissionsTeamId takes it: 7-west never reaches the '
      'database, which may read it as 7', () async {
    final app = await migrated();
    await app.run(() async {
      await Permission.create('publish');
      final ana = await member('Ana');
      setPermissionsTeamId(7);
      final editor = await Role.create('editor');
      await ana.assignRole(editor);
      await editor.givePermissionTo('publish');
      setPermissionsTeamId(null);
      for (final bad in <Object>['7-west', '0x7', ' 7', 7.0]) {
        for (final (what, call) in <(String, Future<Object?> Function())>[
          (
            'checkPermissionTo',
            () => ana.checkPermissionTo('publish', team: bad),
          ),
          ('hasPermissionTo', () => ana.hasPermissionTo('publish', team: bad)),
          ('hasRole', () => ana.hasRole('editor', team: bad)),
          (
            'hasAnyPermission',
            () => ana.hasAnyPermission(['publish'], team: bad),
          ),
          ('Role.findByName', () => Role.findByName('editor', team: bad)),
          ('Role.findById', () => Role.findById(editor.key! as int, team: bad)),
          ('Role.create', () => Role.create('other', team: bad)),
        ]) {
          await expectLater(
            call(),
            throwsArgumentError,
            reason: '$what with team $bad',
          );
        }
      }
      // A key as decimal text, or the team itself, is that team.
      expect(await ana.checkPermissionTo('publish', team: '7'), isTrue);
      expect(await ana.hasRole('editor', team: 7), isTrue);
      expect((await Role.findByName('editor', team: '7')).teamId, 7);
    });
  });

  test('--team takes a decimal key only', () async {
    await migrated();
    Future<int?> run(List<String> args) => DartisanRunner(
      () => builder(
        {'PERMISSION_TEAMS': 'true', 'LOG_LEVEL': 'error'},
        const [CreatePermissionTables()],
      ).create(),
      commands: permissionCommands,
    ).run(args);
    for (final team in ['0x7', '7-west', '+7', '-7', '']) {
      await expectLater(
        run(['permission:create-role', 'agent', '--team=$team']),
        throwsA(isA<UsageException>()),
        reason: team,
      );
    }
    expect(await run(['permission:create-role', 'agent', '--team=7']), 0);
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

  /// Runs a `dartisan permission:*` command in an application of its own,
  /// with teams on; its output goes to [out] when given.
  Future<int?> dartisan(
    List<String> args, {
    StringBuffer? out,
    StringBuffer? err,
  }) => IOOverrides.runZoned(
    () => DartisanRunner(
      () => builder(
        {'PERMISSION_TEAMS': 'true', 'LOG_LEVEL': 'error'},
        const [CreatePermissionTables()],
      ).create(),
      commands: permissionCommands,
    ).run(args),
    stdout: out == null ? null : () => _Capture(out),
    stderr: err == null ? null : () => _Capture(err),
  );

  test('a Role is matched by its id: another team\'s role of that name, or '
      'a global one, is not the role held', () async {
    final app = await migrated();
    await app.run(() async {
      final editorA = await Role.create('editor', team: 1);
      final editorB = await Role.create('editor', team: 2);
      final ana = await member('Ana');
      setPermissionsTeamId(2);
      await ana.assignRole(editorB);
      expect(await ana.hasRole(editorB), isTrue);
      expect(await ana.hasRole('editor'), isTrue);
      expect(await ana.hasRole(editorB.id), isTrue);
      expect(await ana.hasRole(editorA), isFalse);
      expect(await ana.hasRole(editorA.id), isFalse);
      expect(await ana.hasAllRoles([editorB, editorA]), isFalse);
      expect(await ana.hasExactRoles([editorB]), isTrue);
      expect(await ana.hasExactRoles(['editor']), isTrue);
      expect(await ana.hasExactRoles([editorA]), isFalse);
      // The team's role shadows the global one of that name.
      final global = await Role.create('editor', global: true);
      expect(await ana.hasRole(global), isFalse);
      expect(await ana.hasAnyRole([global]), isFalse);
      final writer = await Role.create('writer');
      await ana.assignRole(writer);
      expect(await ana.hasExactRoles([editorB]), isFalse, reason: 'writer');
      expect(await ana.hasExactRoles([editorB, writer.id]), isTrue);
    });
  });

  test('a team key is an integer, as the team columns are: a text that '
      'is not one is refused, never cut to a number', () async {
    final app = await migrated();
    await app.run(() async {
      for (final key in ['7-west', 'null', '', ' 7', '1.5']) {
        expect(
          () => setPermissionsTeamId(key),
          throwsA(isA<ArgumentError>()),
          reason: key,
        );
      }
      expect(() => setPermissionsTeamId(1.5), throwsA(isA<ArgumentError>()));
      setPermissionsTeamId('12');
      expect(getPermissionsTeamId(), 12);
      setPermissionsTeamId(7);
      expect(getPermissionsTeamId(), 7);
    });
  });

  test('permission:create-role --team finds or creates the team\'s own '
      'role only, never a global one of that name', () async {
    final app = await migrated();
    expect(await dartisan(['permission:create-role', 'editor']), 0);
    expect(
      await dartisan([
        'permission:create-role',
        'editor',
        '--team=2',
        '--permissions=posts.delete',
      ]),
      isNot(0),
    );
    for (final permission in ['tickets.reply', 'tickets.close']) {
      expect(
        await dartisan([
          'permission:create-role',
          'agent',
          '--team=3',
          '--permissions=$permission',
        ]),
        0,
      );
    }
    await app.run(() async {
      final editor = await Role.findByName('editor');
      expect(editor.teamId, isNull);
      expect(await editor.permissionNames(), isEmpty, reason: 'untouched');
      setPermissionsTeamId(3);
      final agent = await Role.findByName('agent');
      expect(agent.teamId, 3);
      expect(await agent.permissionNames(), ['tickets.close', 'tickets.reply']);
      expect(await Role.query().where('name', 'agent').count(), 1);
    });
  });

  test('the add-teams migration renames a pivot whose index and foreign '
      'key a stopped run dropped already', () async {
    final before = await boot(env: const {});
    await migrate(before);
    await before.run(() async {
      final writer = await Role.create('writer');
      final ana = await member('Ana');
      await ana.assignRole(writer);
      final schema = await Schema.builder();
      final mysql = switch (schema.grammar.dialect) {
        SqlDialect.mysql || SqlDialect.mariadb => true,
        _ => false,
      };
      // As a run that stopped after dropping the index left it: before
      // the rename, and on MySQL before dropping the foreign key.
      await schema.table('model_has_roles', (table) {
        table.dropIndex('model_has_roles_model_id_model_type_index');
      });
      if (mysql) {
        expect(
          await DB.select(
            'SELECT 1 FROM information_schema.KEY_COLUMN_USAGE WHERE '
            'TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? AND '
            'REFERENCED_TABLE_NAME IS NOT NULL',
            ['model_has_roles'],
          ),
          isNotEmpty,
          reason: 'the foreign key is still there',
        );
      }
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
            row['team_id'],
        ],
        [1],
      );
    });
  });

  test('the add-teams migration refuses to guess when the renamed copy and '
      'a pivot without the team column both exist', () async {
    final before = await boot(env: const {});
    await migrate(before);
    await before.run(() async {
      final schema = await Schema.builder();
      await schema.create('model_has_roles_before_teams', (table) {
        table.unsignedBigInteger('role_id');
        table.string('model_type');
        table.unsignedBigInteger('model_id');
      });
    });
    await before.shutdown();
    apps.remove(before);
    final after = await boot(
      tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
    );
    await expectLater(
      after.run(() => App.make<Migrator>().run()),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('Both model_has_roles and model_has_roles_before_teams'),
        ),
      ),
    );
    await after.run(() async {
      final schema = await Schema.builder();
      expect(await schema.hasTable('model_has_roles'), isTrue, reason: 'kept');
      expect(await schema.hasTable('model_has_roles_before_teams'), isTrue);
      // Refused before any schema change: MySQL commits each one, so a
      // refusal after them would leave roles and the other pivot half
      // upgraded.
      expect(await schema.hasColumn('roles', 'team_id'), isFalse);
      expect(
        await schema.hasColumn('model_has_permissions', 'team_id'),
        isFalse,
      );
      expect(
        await schema.hasTable('model_has_permissions_before_teams'),
        isFalse,
      );
    });
  });

  test(
    'a sync keeps to the team that was current when it was called',
    () async {
      final app = await migrated();
      await app.run(() async {
        setPermissionsTeamId(1);
        await Role.create('a');
        final b = await Role.create('b');
        for (final name in ['p', 'q', 'r']) {
          await Permission.create(name);
        }
        final ana = await member('Ana');
        await ana.assignRole('a');
        await ana.givePermissionTo('r');
        final roles = ana.syncRoles(['a', b.id]);
        final permissions = ana.syncPermissions(['p', 'q']);
        setPermissionsTeamId(2);
        await roles;
        await permissions;
        expect(await ana.getRoleNames(), isEmpty);
        expect(await ana.getAllPermissions(), isEmpty);
        setPermissionsTeamId(1);
        expect(await ana.getRoleNames(), ['a', 'b']);
        expect(await ana.getAllPermissions(), ['p', 'q']);
      });
    },
  );

  test('removals and syncs without a team throw, as assignments do', () async {
    final app = await migrated();
    late Object id;
    await app.run(() async {
      await Role.create('admin', global: true);
      await Permission.create('tickets.reply');
      final ana = await member('Ana');
      id = ana.key!;
      setPermissionsTeamId(1);
      await ana.assignRole('admin');
      await ana.givePermissionTo('tickets.reply');
      setPermissionsTeamId(null);
      for (final change in <Future<void> Function()>[
        () => ana.removeRole('admin'),
        () => ana.revokePermissionTo('tickets.reply'),
        () => ana.syncRoles(['admin']),
        () => ana.syncPermissions(['tickets.reply']),
      ]) {
        await expectLater(change(), throwsA(isA<StateError>()));
      }
      setPermissionsTeamId(1);
      expect(await ana.hasRole('admin'), isTrue);
      expect(await ana.hasDirectPermission('tickets.reply'), isTrue);
    });
    expect(await dartisan(['permission:revoke', '$id', 'admin']), isNot(0));
    await app.run(() async {
      final ana = (await Member.definition.query().first())!;
      setPermissionsTeamId(1);
      expect(
        await DB.table('model_has_roles').where('model_id', ana.key).count(),
        1,
        reason: 'not revoked',
      );
    });
  });

  test('the add-teams migration drops an inline UNIQUE (name, guard_name) of a '
      'SQLite roles table, keeping the assignments', () async {
    final before = await boot(env: const {});
    await migrate(before);
    await before.run(() async {
      // A roles table made elsewhere, its unique constraint inline.
      await DB.statement('PRAGMA foreign_keys = OFF');
      await DB.statement('DROP TABLE roles');
      await DB.statement(
        'CREATE TABLE roles (id integer primary key autoincrement not '
        'null, name varchar not null, guard_name varchar not null, '
        'created_at datetime, updated_at datetime, '
        'UNIQUE (name, guard_name))',
      );
      await DB.statement('PRAGMA foreign_keys = ON');
      final writer = await Role.create('writer');
      await Permission.create('posts.edit');
      await writer.givePermissionTo('posts.edit');
      final ana = await member('Ana');
      await ana.assignRole(writer);
    });
    await before.shutdown();
    apps.remove(before);
    final after = await boot(
      tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
    );
    await after.run(() async {
      await App.make<Migrator>().run();
      final ana = (await Member.definition.query().first())!;
      setPermissionsTeamId(1);
      expect(await ana.hasRole('writer'), isTrue);
      expect(await ana.hasPermissionTo('posts.edit'), isTrue);
      // Unique per team now.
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
    });
  }, skip: databaseUrl == null ? null : 'an inline constraint: SQLite only');

  test('permission:show keys the roles by id and names their team', () async {
    final app = await migrated();
    await app.run(() async {
      final a = await Role.create('editor', team: 1);
      final b = await Role.create('editor', team: 2);
      await Permission.create('posts.edit');
      await Permission.create('posts.delete');
      await a.givePermissionTo('posts.edit');
      await b.givePermissionTo('posts.delete');
    });
    final out = StringBuffer();
    expect(await dartisan(['permission:show'], out: out), 0);
    final lines = [for (final line in '$out'.split('\n')) line.trimRight()];
    const a = 'editor (team 1)';
    const b = 'editor (team 2)';
    String row(String first, String x, String y) =>
        '${first.padRight(12)}  ${x.padRight(a.length)}  $y'.trimRight();
    expect(lines, contains(row('Permission', a, b)));
    expect(lines, contains(row('posts.delete', '·', '✔')));
    expect(lines, contains(row('posts.edit', '✔', '·')));
  });

  test('a check reads the team once: a team set while it runs changes '
      'none of it', () async {
    final app = await migrated(
      env: const {
        'PERMISSION_TEAMS': 'true',
        'PERMISSION_SUPER_ADMIN_ROLE': 'boss',
      },
    );
    await app.run(() async {
      await Permission.create('a');
      await Permission.create('b');
      final ana = await member('Ana');
      setPermissionsTeamId(1);
      await ana.givePermissionTo('a');
      setPermissionsTeamId(2);
      await ana.givePermissionTo('b');
      setPermissionsTeamId(1);
      final all = ana.hasAllPermissions(['a', 'b']);
      setPermissionsTeamId(2);
      expect(await all, isFalse, reason: 'b is team 2\'s');
      setPermissionsTeamId(1);
      final gate = permissionGateHook(ana, 'b', const []);
      setPermissionsTeamId(2);
      expect(await gate, isNull, reason: 'b is team 2\'s');
      setPermissionsTeamId(1);
      final any = ana.hasAnyPermission(['nothing', 'b']);
      setPermissionsTeamId(2);
      expect(await any, isFalse);
      // Through the Gate, which awaits the user before its hooks run.
      for (final asked in <Future<bool> Function()>[
        () => Gate.forUser(ana).allows('b'),
        () async => !await Gate.forUser(ana).denies('b'),
        () async => (await Gate.forUser(ana).inspect('b')).allowed,
        () => Gate.forUser(ana).any(['nothing', 'b']),
      ]) {
        setPermissionsTeamId(1);
        final allowed = asked();
        setPermissionsTeamId(2);
        expect(await allowed, isFalse, reason: 'b is team 2\'s');
      }
      setPermissionsTeamId(2);
      expect(await Gate.forUser(ana).allows('b'), isTrue);
    });
  });

  for (final teams in [true, false]) {
    test('a permission comes only from the roles the model itself holds '
        '(teams ${teams ? 'on' : 'off'})', () async {
      final app = await migrated(env: {'PERMISSION_TEAMS': '$teams'});
      await app.run(() async {
        await Permission.create('publish');
        await Permission.create('read');
        final ana = await member('Ana');
        final bob = await member('Bob');
        if (teams) {
          setPermissionsTeamId(1);
        }
        final reader = await Role.create('reader');
        final editor = await Role.create('editor');
        await reader.givePermissionTo('read');
        await editor.givePermissionTo('publish');
        await ana.assignRole(reader);
        await bob.assignRole(editor);
        expect(await ana.checkPermissionTo('read'), isTrue);
        expect(
          await ana.checkPermissionTo('publish'),
          isFalse,
          reason: 'editor is Bob\'s',
        );
        expect(await bob.checkPermissionTo('read'), isFalse);
        if (teams) {
          // A role of team 2 given in team 1, as only a row written
          // outside these methods (a Laravel app on the same tables) can
          // be: it gives nothing in team 1, as it is not held there.
          setPermissionsTeamId(2);
          final other = await Role.create('auditor');
          await Permission.create('audit');
          await other.givePermissionTo('audit');
          final row = (await DB
              .table('model_has_roles')
              .where('model_id', ana.key)
              .first())!;
          await DB.table('model_has_roles').insert({
            ...row,
            'role_id': other.key,
            'team_id': 1,
          });
          await PermissionRegistrar.current.forgetCachedPermissions();
          setPermissionsTeamId(1);
          expect(await ana.checkPermissionTo('read'), isTrue);
          expect(await ana.checkPermissionTo('audit'), isFalse);
        }
      });
    });
  }

  for (final teams in [true, false]) {
    test(
      'a role taken away and given a permission between the reads of a '
      'check gives the check nothing (teams ${teams ? 'on' : 'off'})',
      () async {
        final app = await migrated(env: {'PERMISSION_TEAMS': '$teams'});
        addTearDown(() => PermissionRegistrar.debugBetweenQueries = null);
        await app.run(() async {
          await Permission.create('publish');
          final ana = await member('Ana');
          if (teams) {
            setPermissionsTeamId(1);
          }
          final editor = await Role.create('editor');
          await ana.assignRole(editor);
          // Another transaction, committed after the roles were read and
          // before what they give was.
          PermissionRegistrar.debugBetweenQueries = () async {
            PermissionRegistrar.debugBetweenQueries = null;
            await DB.transaction(() async {
              await ana.removeRole(editor);
              await editor.givePermissionTo('publish');
            });
          };
          expect(
            await ana.checkPermissionTo('publish'),
            isFalse,
            reason: 'Ana never held editor while it gave publish',
          );
          expect(
            PermissionRegistrar.debugBetweenQueries,
            isNull,
            reason: 'the interleaving ran',
          );
          expect(await ana.checkPermissionTo('publish'), isFalse);
        });
      },
    );
  }

  test('a team model whose key changes during a check is read once: '
      'hasAllPermissions combines no two teams', () async {
    final app = await migrated();
    addTearDown(() => PermissionRegistrar.debugBetweenQueries = null);
    await app.run(() async {
      await Permission.create('a');
      await Permission.create('b');
      final ana = await member('Ana');
      final one = await Team.definition.query().create({'name': 'One'});
      final two = await Team.definition.query().create({'name': 'Two'});
      setPermissionsTeamId(one);
      await ana.givePermissionTo('a');
      setPermissionsTeamId(two);
      await ana.givePermissionTo('b');
      setPermissionsTeamId(null);
      final team = (await Team.definition.query().find(one.key!))!;
      // The model's key changes while the first permission is looked up.
      PermissionRegistrar.debugBetweenQueries = () async {
        PermissionRegistrar.debugBetweenQueries = null;
        team['id'] = two.key;
      };
      expect(
        await ana.hasAllPermissions(['a', 'b'], team: team),
        isFalse,
        reason: 'Ana holds a only in One and b only in Two',
      );
      expect(
        PermissionRegistrar.debugBetweenQueries,
        isNull,
        reason: 'the interleaving ran',
      );
    });
  });

  test('direct permissions and those of roles are read together: a '
      'change committed between them combines nothing', () async {
    final app = await migrated();
    addTearDown(() => PermissionRegistrar.debugBetweenQueries = null);
    await app.run(() async {
      await Permission.create('a');
      await Permission.create('b');
      final ana = await member('Ana');
      setPermissionsTeamId(1);
      final editor = await Role.create('editor');
      await ana.assignRole(editor);
      await ana.givePermissionTo('a');
      // Another transaction, committed after the direct permissions were
      // read and before what the roles give was: a taken, b given.
      PermissionRegistrar.debugBetweenQueries = () async {
        PermissionRegistrar.debugBetweenQueries = null;
        await DB.transaction(() async {
          await ana.revokePermissionTo('a');
          await editor.givePermissionTo('b');
        });
      };
      expect(
        await ana.hasAllPermissions(['a', 'b']),
        isFalse,
        reason: 'Ana never held a and b at once',
      );
      expect(
        PermissionRegistrar.debugBetweenQueries,
        isNull,
        reason: 'the interleaving ran',
      );
      expect(await ana.hasAllPermissions(['b']), isTrue);
      // A cold load reads the roles and both kinds of permission in one
      // statement: nothing can commit between two.
      await PermissionRegistrar.current.forgetCachedPermissions();
      final statements = <String>[];
      final stop = DB.listen((query) => statements.add(query.sql));
      try {
        await PermissionRegistrar.current.accessOf(
          r'App\Models\User',
          ana.key!,
          'web',
        );
      } finally {
        stop();
      }
      expect(statements, hasLength(1), reason: '$statements');
      expect(statements.single, contains('model_has_'));
    });
  });

  test('a negative team key is refused, from a model too: MySQL would '
      'write it into team 0', () async {
    final app = await migrated();
    await app.run(() async {
      expect(() => setPermissionsTeamId(-1), throwsArgumentError);
      expect(
        () => PermissionRegistrar.teamKey(-1),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('non-negative integer'),
          ),
        ),
      );
      final team = await Team.definition.query().create({'name': 'Acme'});
      team['id'] = -1;
      expect(() => setPermissionsTeamId(team), throwsArgumentError);
      final ana = await member('Ana');
      await expectLater(ana.hasRole('agent', team: team), throwsArgumentError);
      await expectLater(
        ana.hasAllPermissions(['a'], team: -1),
        throwsArgumentError,
      );
      await expectLater(Role.create('agent', team: -1), throwsArgumentError);
      expect(await DB.table('roles').get(), isEmpty);
      expect(await DB.table('model_has_roles').get(), isEmpty);
    });
  });

  test('the team pinned for the gate is not seen in a scope opened inside '
      "it: there the scope's own team decides", () async {
    final app = await migrated();
    final container = app.container;
    await app.run(() async {
      await Permission.create('read');
      final ana = await member('Ana');
      setPermissionsTeamId(7);
      await ana.givePermissionTo('read');
      final gate = App.make<AuthorizationGate>().forUser(ana);
      final nested = await withGateTeam(
        7,
        () => container.runScoped('job', (_) async {
          setPermissionsTeamId(8);
          return (
            gate: await gate.allows('read'),
            check: await ana.checkPermissionTo('read'),
          );
        }),
      );
      expect(nested, (gate: false, check: false), reason: 'team 8 decides');
      // Where it was pinned, the pinned team decides.
      final pinned = await withGateTeam(7, () async {
        setPermissionsTeamId(8);
        return gate.allows('read');
      });
      expect(pinned, isTrue);
    });
  });

  test('the team pinned for the gate ends with withGateTeam: a check '
      'resumed after it reads the team of then', () async {
    final app = await migrated();
    await app.run(() async {
      await Permission.create('read');
      final ana = await member('Ana');
      setPermissionsTeamId(7);
      await ana.givePermissionTo('read');
      final gate = App.make<AuthorizationGate>().forUser(ana);
      final later = Completer<void>();
      late final Future<({bool gate, bool check})> resumed;
      await withGateTeam(7, () async {
        // Left behind by the check: it runs in the check's zone, later.
        resumed = later.future.then(
          (_) async => (
            gate: await gate.allows('read'),
            check: await ana.checkPermissionTo('read'),
          ),
        );
        return true;
      });
      setPermissionsTeamId(8);
      later.complete();
      expect(await resumed, (
        gate: false,
        check: false,
      ), reason: 'team 8 decides once the check has ended');
    });
  });

  test('roles and permissions whose names have other collations are read '
      "together (a Laravel application's tables on MySQL)", () async {
    final app = await migrated();
    await app.run(() async {
      final dialect = (await Schema.builder()).grammar.dialect;
      if (dialect == SqlDialect.sqlite || dialect == SqlDialect.postgres) {
        markTestSkipped('MySQL and MariaDB collations');
        return;
      }
      await DB.statement(
        'ALTER TABLE `roles` MODIFY `name` VARCHAR(255) '
        'CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci NOT NULL',
      );
      await DB.statement(
        'ALTER TABLE `permissions` MODIFY `name` VARCHAR(255) '
        'CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci NOT NULL',
      );
      await Permission.create('read');
      final ana = await member('Ana');
      setPermissionsTeamId(1);
      final editor = await Role.create('editor');
      await editor.givePermissionTo('read');
      await ana.assignRole(editor);
      expect(await ana.hasRole('editor'), isTrue);
      expect(await ana.checkPermissionTo('read'), isTrue);
    });
  });

  test('findOrCreate makes the role in the team current when it was '
      'called', () async {
    final app = await migrated();
    await app.run(() async {
      setPermissionsTeamId(1);
      final made = Role.findOrCreate('editor');
      setPermissionsTeamId(null);
      expect((await made).teamId, 1);
    });
  });

  test('what the cache holds cannot be changed through what a lookup '
      'returns', () async {
    final app = await migrated();
    await app.run(() async {
      final ana = await member('Ana');
      setPermissionsTeamId(1);
      await ana.assignRole(await Role.create('editor'));
      final registrar = PermissionRegistrar.current;
      final held = await registrar.heldRoles(
        r'App\Models\User',
        ana.key!,
        'web',
      );
      expect(held.clear, throwsUnsupportedError);
      final access = await registrar.accessOf(
        r'App\Models\User',
        ana.key!,
        'web',
      );
      expect(() => access.roles.add('boss'), throwsUnsupportedError);
      expect(() => access.permissions.add('x'), throwsUnsupportedError);
      expect(await ana.hasRole('editor'), isTrue);
    });
  });

  test('a grant rolled back is not cached, and a change in a transaction is '
      'announced once it commits', () async {
    final app = await migrated();
    await app.run(() async {
      await Permission.create('x');
      final ana = await member('Ana');
      setPermissionsTeamId(1);
      await expectLater(
        DB.transaction(() async {
          await ana.givePermissionTo('x');
          expect(await ana.checkPermissionTo('x'), isTrue);
          throw StateError('rolled back');
        }),
        throwsStateError,
      );
      expect(await ana.checkPermissionTo('x'), isFalse);
      await expectLater(
        DB.transaction(() async {
          await Permission.create('temporary');
          expect(await ana.hasPermissionTo('temporary'), isFalse);
          throw StateError('rolled back');
        }),
        throwsStateError,
      );
      await expectLater(
        ana.hasPermissionTo('temporary'),
        throwsA(isA<PermissionDoesNotExist>()),
        reason: 'the permission was rolled back',
      );

      final cache = App.make<CacheManager>();
      final store = cache.store().scope == StateScope.cluster
          ? cache.store()
          : cache.store('file');
      Future<int> version() async =>
          await store.get<int>('daravel_permission:version') ?? 0;
      final start = await version();
      await DB.transaction(() async {
        await ana.givePermissionTo('x');
        expect(await version(), start, reason: 'not committed yet');
      });
      expect(await version(), greaterThan(start));
      expect(await ana.checkPermissionTo('x'), isTrue);
    });
  });

  test(
    'syncPermissions leaves the direct permissions of other guards',
    () async {
      final app = await migrated();
      await app.run(() async {
        final panel = await Permission.create('panel', guard: 'admin');
        await Permission.create('y');
        final ana = await member('Ana');
        setPermissionsTeamId(1);
        await DB.table('model_has_permissions').insert({
          'permission_id': panel.id,
          'model_type': r'App\Models\User',
          'model_id': ana.key,
          'team_id': 1,
        });
        await ana.syncPermissions(['y']);
        expect(
          await DB
              .table('model_has_permissions')
              .where('permission_id', panel.id)
              .count(),
          1,
        );
        expect(await ana.getAllPermissions(), ['y']);
      });
    },
  );

  test('permission:revoke says when nothing was removed, and takes a role '
      'by its id', () async {
    final app = await migrated();
    late Object id;
    late int global;
    await app.run(() async {
      await Role.create('agent', team: 1);
      final agent = await Role.create('agent', global: true);
      global = agent.id;
      final ana = await member('Ana');
      id = ana.key!;
      setPermissionsTeamId(1);
      await ana.assignRole(agent);
    });
    final err = StringBuffer();
    expect(
      await dartisan([
        'permission:revoke',
        '$id',
        'agent',
        '--team=1',
      ], err: err),
      isNot(0),
    );
    expect('$err', contains('is not assigned'));
    expect(
      await dartisan([
        'permission:revoke',
        '$id',
        '$global',
        '--id',
        '--team=1',
      ]),
      0,
    );
    await app.run(() async {
      expect(await DB.table('model_has_roles').count(), 0);
    });
  });

  test(
    'the add-teams migration refuses to resume when the new pivot was '
    'written to before the old rows were copied, and changes nothing',
    () async {
      final before = await boot(env: const {});
      await migrate(before);
      await before.run(() async {
        final writer = (await Role.create('writer')).id;
        final schema = await Schema.builder();
        // As a run that stopped before the copy left it, after the
        // application wrote to the new table: copying the old rows now
        // could give back what was taken since.
        await schema.drop('model_has_roles');
        await schema.create('model_has_roles_before_teams', (table) {
          table.unsignedBigInteger('role_id');
          table.string('model_type');
          table.unsignedBigInteger('model_id');
        });
        await DB.table('model_has_roles_before_teams').insert({
          'role_id': writer,
          'model_type': r'App\Models\User',
          'model_id': 7,
        });
        await schema.create(
          'model_has_roles',
          (table) => CreatePermissionTables.modelHasRoles(
            table,
            team: 'team_id',
            teamDefault: 1,
          ),
        );
        await DB.table('model_has_roles').insert({
          'role_id': writer,
          'model_type': r'App\Models\User',
          'model_id': 8,
          'team_id': 2,
        });
      });
      await before.shutdown();
      apps.remove(before);
      final after = await boot(
        tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
      );
      await expectLater(
        after.run(() => App.make<Migrator>().run()),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('model_has_roles_before_teams'),
              contains('written to'),
            ),
          ),
        ),
      );
      await after.run(() async {
        final schema = await Schema.builder();
        // Refused before any schema change: MySQL commits each one, so a
        // refusal after them would leave roles and the other pivot half
        // upgraded.
        expect(await schema.hasColumn('roles', 'team_id'), isFalse);
        expect(
          await schema.hasColumn('model_has_permissions', 'team_id'),
          isFalse,
        );
        expect(
          await schema.hasTable('model_has_permissions_before_teams'),
          isFalse,
        );
        expect(await DB.table('model_has_roles_before_teams').count(), 1);
        expect(
          [
            for (final row in await DB.table('model_has_roles').get())
              (row['model_id'], row['team_id']),
          ],
          [(8, 2)],
        );
      });
    },
  );

  test('the add-teams migration gives a new pivot left without its indexes '
      'and foreign key what it lacks, and skips the assignments of roles '
      'deleted since', () async {
    final before = await boot(env: const {});
    await migrate(before);
    late int writer;
    await before.run(() async {
      writer = (await Role.create('writer')).id;
      final schema = await Schema.builder();
      await schema.drop('model_has_roles');
      await schema.create('model_has_roles_before_teams', (table) {
        table.unsignedBigInteger('role_id');
        table.string('model_type');
        table.unsignedBigInteger('model_id');
      });
      for (final role in [writer, writer + 1000]) {
        await DB.table('model_has_roles_before_teams').insert({
          'role_id': role,
          'model_type': r'App\Models\User',
          'model_id': 7,
        });
      }
      // As a stop after the CREATE TABLE left it: no index, no foreign key.
      await schema.create('model_has_roles', (table) {
        table.unsignedBigInteger('role_id');
        table.string('model_type');
        table.unsignedBigInteger('model_id');
        table.unsignedBigInteger('team_id').defaultTo(1);
        table.primary([
          'team_id',
          'role_id',
          'model_id',
          'model_type',
        ], name: 'model_has_roles_role_model_type_primary');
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
            (row['role_id'], row['team_id']),
        ],
        [(writer, 1)],
      );
      expect(
        await _indexNames(schema, 'model_has_roles'),
        containsAll([
          'model_has_roles_model_id_model_type_index',
          'model_has_roles_team_foreign_key_index',
        ]),
      );
      if (schema.grammar.dialect != SqlDialect.sqlite) {
        expect([
          for (final key in await schema.getForeignKeys('model_has_roles'))
            key.columns,
        ], contains(equals(['role_id'])));
      }
    });
  });
}

/// The index names of [table].
Future<List<String>> _indexNames(SchemaBuilder schema, String table) async {
  final rows = switch (schema.grammar.dialect) {
    SqlDialect.sqlite => await DB.select('PRAGMA index_list($table)'),
    SqlDialect.postgres => await DB.select(
      'SELECT indexname AS name FROM pg_indexes WHERE tablename = ?',
      [table],
    ),
    _ => await DB.select(
      'SELECT DISTINCT INDEX_NAME AS name FROM information_schema.STATISTICS '
      'WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ?',
      [table],
    ),
  };
  return [for (final row in rows) '${row['name']}'];
}

final class _Capture implements Stdout {
  _Capture(this._buffer);
  final StringBuffer _buffer;
  @override
  void write(Object? object) => _buffer.write(object);
  @override
  void writeln([Object? object = '']) => _buffer.writeln(object);
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
