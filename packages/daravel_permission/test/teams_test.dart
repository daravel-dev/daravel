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
  test('PostgreSQL folds only unquoted role index identifiers', () {
    bool matches(String sql) => matchesGlobalRoleSql(sql, 'TeamID', .postgres);
    expect(matches('teamid IS NULL'), isFalse);
    expect(matches('TeamID IS NULL'), isFalse);
    expect(matches('"TeamID" IS NULL'), isTrue);
    expect(matches('"teamid" IS NULL'), isFalse);
    expect(matchesGlobalRoleSql('TeamID IS NULL', 'teamid', .postgres), isTrue);
  });

  test('role index predicates ignore only outer parentheses', () {
    bool matches(String sql) => matchesGlobalRoleSql(sql, 'team_id', .sqlite);
    expect(matches('(( ("TEAM_ID" IS NULL) ))'), isTrue);
    expect(matches('(team_id) IS (NULL)'), isFalse);
    expect(matches('(team_id IS NULL) OR (1)'), isFalse);
    expect(matches('team_id ISNULL'), isFalse);
  });

  test('role index expressions match MySQL and MariaDB spellings', () {
    bool matches(String sql) => matchesGlobalRoleSql(sql, 'team_id', .mysql);
    expect(matches('(case when (`TEAM_ID` is null) then 1 end)'), isTrue);
    expect(
      matchesGlobalRoleSql(
        'case when `team_id` is null then 1 end',
        'Team_ID',
        .mariadb,
      ),
      isTrue,
    );
    expect(matches('((case when isnull(`team_id`) then 1 end))'), isTrue);
    expect(matches('case when `team_ id` is null then 1 end'), isFalse);
    expect(matches('case when team_idisnull then 1 end'), isFalse);
  });

  group('sqlite', teamTests);
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  if (pg != null && pg.isNotEmpty) {
    group(
      'pgsql',
      () => teamTests(databaseUrl: pg, postgres: true),
      tags: 'integration',
    );
  }
  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (mysql != null && mysql.isNotEmpty) {
    group('mysql', () => teamTests(databaseUrl: mysql), tags: 'integration');
  }
}

void teamTests({String? databaseUrl, bool postgres = false}) {
  late Directory dir;
  final apps = <Application>[];

  const globalIndex = 'roles_global_role_names_unique';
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

  /// Takes the unique index of the global roles' names away (and the
  /// column some servers keep it on), as tables made by Laravel's own
  /// migration are without it.
  Future<void> dropGlobalUnique() async {
    final schema = await Schema.builder();
    final g = schema.grammar;
    if ((await indexNames('roles')).contains(globalIndex)) {
      await DB.statement(
        g.dialect == SqlDialect.sqlite || g.dialect == SqlDialect.postgres
            ? 'DROP INDEX ${g.wrap(globalIndex)}'
            : 'DROP INDEX ${g.wrap(globalIndex)} ON ${g.wrap('roles')}',
      );
    }
    if (await schema.hasColumn('roles', 'global_role')) {
      await DB.statement(
        'ALTER TABLE ${g.wrap('roles')} DROP COLUMN ${g.wrap('global_role')}',
      );
    }
  }

  /// Writes a role straight to the table, as a Laravel application on the
  /// same tables, or a request racing another, can.
  Future<void> insertGlobal(String name) =>
      DB.table('roles').insert({'name': name, 'guard_name': 'web'});

  /// Whether a transaction may not read past its snapshot (MariaDB 11.6+,
  /// `innodb_snapshot_isolation`).
  Future<bool> snapshotOnly() async =>
      (await Schema.builder()).grammar.dialect == SqlDialect.mysql &&
      (await DB.select("SHOW VARIABLES LIKE 'innodb_snapshot_isolation'"))
          .any((row) => row.values.contains('ON'));

  Future<void> insertRole(String name, {int? team, String guard = 'web'}) => DB
      .table('roles')
      .insert({'name': name, 'guard_name': guard, 'team_id': team});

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

  test('what the factory of a singleton goes on with sets no team', () async {
    final app = await migrated();
    app.container.singleton<Future<StringBuffer>>((_) async {
      await Future<void>.delayed(Duration.zero);
      setPermissionsTeamId(1);
      return StringBuffer();
    });
    await app.run(() async {
      await expectLater(
        app.container.make<Future<StringBuffer>>(),
        throwsStateError,
      );
    });
    expect(getPermissionsTeamId(), isNull);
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
      // Nor is a role of another team given as an object. Spatie writes the
      // row, which its relation then leaves out.
      final auditor = await Role.create('auditor', team: 2);
      for (final given in <Object>[
        auditor,
        [admin, auditor],
      ]) {
        final refused = throwsA(isA<RoleDoesNotExist>());
        await expectLater(ana.assignRole(given), refused);
        await expectLater(ana.syncRoles(given), refused);
      }
      // A row that is there all the same can be taken away.
      await DB.table('model_has_roles').insert({
        'role_id': auditor.id,
        'model_type': r'App\Models\User',
        'model_id': ana.key,
        'team_id': 1,
      });
      expect(await ana.hasRole('auditor'), isFalse);
      await ana.removeRole(auditor);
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

  test('permission:create-role --team goes on with the role that another '
      'command made meanwhile', () async {
    final app = await migrated();
    addTearDown(() => Role.debugBeforeInsert = null);
    Role.debugBeforeInsert = () async {
      Role.debugBeforeInsert = null;
      await insertRole('agent', team: 7);
    };
    final runner = DartisanRunner(
      () => builder(
        {'PERMISSION_TEAMS': 'true', 'LOG_LEVEL': 'error'},
        const [CreatePermissionTables()],
      ).create(),
      commands: permissionCommands,
    );
    expect(
      await runner.run([
        'permission:create-role',
        'agent',
        '--team=7',
        '--permissions=calls.take',
      ]),
      0,
    );
    await app.run(() async {
      setPermissionsTeamId(7);
      final agent = await Role.findByName('agent');
      expect(await agent.permissionNames(), ['calls.take']);
      expect(await Role.query().count(), 1);
    });
  });

  test('a model or a role is named by a decimal key only', () async {
    final app = await migrated(env: const {});
    await app.run(() async {
      await member('Ana');
      await Role.create('agent');
    });
    Future<int?> run(List<String> args) => DartisanRunner(
      () => builder(
        {'LOG_LEVEL': 'error'},
        const [CreatePermissionTables()],
      ).create(),
      commands: permissionCommands,
    ).run(args);
    for (final command in ['permission:assign', 'permission:revoke']) {
      for (final id in ['0x1', '+1', '-1', ' 1']) {
        await expectLater(
          run([command, '--', id, 'agent']),
          throwsA(isA<UsageException>()),
          reason: '$command "$id"',
        );
        await expectLater(
          run([command, '--id', '--', '1', id]),
          throwsA(isA<UsageException>()),
          reason: '$command --id "$id"',
        );
      }
    }
    await app.run(() async {
      expect(await DB.table('model_has_roles').count(), 0);
    });
    expect(await run(['permission:assign', '--id', '1', '1']), 0);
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
      await DB.statement(
        'CREATE UNIQUE INDEX app_api_roles ON roles (name, guard_name) '
        "WHERE guard_name = 'api'",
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
      // The rebuild keeps the application's partial index and its predicate.
      await insertRole('writer', team: 1, guard: 'api');
      await expectLater(
        insertRole('writer', team: 2, guard: 'api'),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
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

  test(
    'the add-teams migration drops an inline UNIQUE beside an expression '
    "index, with another table's foreign key that matches no unique key",
    () async {
      final before = await boot(env: const {});
      await migrate(before);
      await before.run(() async {
        await DB.statement('PRAGMA foreign_keys = OFF');
        await DB.statement('DROP TABLE roles');
        await DB.statement(
          'CREATE TABLE roles (id integer primary key autoincrement not '
          'null, name varchar not null, guard_name varchar not null, '
          'created_at datetime, updated_at datetime, '
          'UNIQUE (name, guard_name))',
        );
        await DB.statement(
          'CREATE INDEX roles_lower_name ON roles (lower(name))',
        );
        // Not unique: a check of the whole database fails on it.
        await DB.statement('CREATE TABLE codes (code TEXT)');
        await DB.statement(
          'CREATE TABLE coded (code TEXT REFERENCES codes (code))',
        );
        await DB.statement('PRAGMA foreign_keys = ON');
        await Role.create('writer');
      });
      await before.shutdown();
      apps.remove(before);
      final after = await boot(
        tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
      );
      await after.run(() async {
        await App.make<Migrator>().run();
        final sql = await DB.select(
          "SELECT sql FROM sqlite_master WHERE name = 'roles_lower_name'",
        );
        expect('${sql.single['sql']}', contains('lower(name)'));
        await insertGlobal('admin');
        await expectLater(
          insertGlobal('admin'),
          throwsA(isA<UniqueConstraintViolationException>()),
        );
      });
    },
    skip: databaseUrl == null ? null : 'an inline constraint: SQLite only',
  );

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

  test('a team model without a key (not saved) is refused, not read as no '
      'team; an explicit null is no team', () async {
    final app = await migrated();
    await app.run(() async {
      final unsaved = throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('Save the Team'),
        ),
      );
      Team team() => Team()..setAttr('name', 'Acme');
      final ana = await member('Ana');

      // It made a global role without a current team, and one of the
      // current team with one.
      await expectLater(Role.create('auditor', team: team()), unsaved);
      setPermissionsTeamId(1);
      await expectLater(Role.create('auditor', team: team()), unsaved);
      expect(await DB.table('roles').get(), isEmpty);

      expect(() => setPermissionsTeamId(team()), unsaved);
      expect(getPermissionsTeamId(), 1, reason: 'left as it was');
      final role = await Role.create('auditor');
      await expectLater(Role.findByName('auditor', team: team()), unsaved);
      await expectLater(
        Role.findById((role.key! as num).toInt(), team: team()),
        unsaved,
      );
      await ana.assignRole(role);
      await expectLater(ana.hasRole('auditor', team: team()), unsaved);
      await expectLater(ana.hasAllPermissions(['a'], team: team()), unsaved);

      // Null: the current team for a role, no team for a check.
      expect((await Role.create('null', team: null))['team_id'], 1);
      expect(await ana.hasRole('auditor'), isTrue);
      expect(await ana.hasRole('auditor', team: null), isFalse);
      setPermissionsTeamId(null);
      expect(getPermissionsTeamId(), isNull);
      expect((await Role.create('null', team: null))['team_id'], isNull);

      final saved = await Team.definition.query().create({'name': 'Acme'});
      expect((await Role.create('own', team: saved))['team_id'], saved.key);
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

  test('a global role created by another request between the check and '
      'the insert is not made twice: create says it exists, findOrCreate '
      'returns that one', () async {
    final app = await migrated();
    addTearDown(() => Role.debugBeforeInsert = null);
    await app.run(() async {
      Future<int> globals(String name) =>
          DB.table('roles').whereNull('team_id').where('name', name).count();
      late Role other;
      Role.debugBeforeInsert = () async {
        Role.debugBeforeInsert = null;
        other = await Role.create('admin', global: true);
      };
      await expectLater(
        Role.create('admin', global: true),
        throwsA(isA<RoleAlreadyExists>()),
      );
      expect(await globals('admin'), 1);
      setPermissionsTeamId(null);
      Role.debugBeforeInsert = () async {
        Role.debugBeforeInsert = null;
        other = await Role.create('auditor', global: true);
      };
      final found = await Role.findOrCreate('auditor');
      expect(found.key, other.key, reason: 'the role the other request made');
      expect(await globals('auditor'), 1);
      // Inside a transaction too: the refused insert does not end it
      // (PostgreSQL ends a transaction at an error, not a savepoint).
      await DB.transaction(() async {
        Role.debugBeforeInsert = () async {
          Role.debugBeforeInsert = null;
          other = await Role.create('viewer', global: true);
        };
        final found = await Role.findOrCreate('viewer');
        expect(found.key, other.key);
      });
      expect(await globals('viewer'), 1);
    });
  });

  for (final (kind, env, team) in [
    ('without teams', const <String, String>{}, null),
    ('of a team', const {'PERMISSION_TEAMS': 'true'}, 7),
    ('that is global', const {'PERMISSION_TEAMS': 'true'}, null),
  ]) {
    test('a role $kind made on another connection during a transaction is the '
        'one findOrCreate returns there, and create says it exists', () async {
      final app = await migrated(env: env);
      final other = await boot(env: env);
      addTearDown(() => Role.debugBeforeInsert = null);
      late Role theirs;
      // Another request, on a connection of its own, that commits between
      // the check and the insert.
      void race(String name) => Role.debugBeforeInsert = () async {
        Role.debugBeforeInsert = null;
        theirs = await Zone.root.run(
          () => other.run(() async {
            setPermissionsTeamId(team);
            return Role.create(name);
          }),
        );
      };
      await app.run(() async {
        setPermissionsTeamId(team);
        if (await snapshotOnly()) {
          // No read of the transaction can see the role: it says so, and
          // what the transaction wrote before is still there.
          await DB.transaction(() async {
            await Permission.create('read');
            race('auditor');
            await expectLater(
              Role.findOrCreate('auditor'),
              throwsA(isA<RoleAlreadyExists>()),
            );
          });
          expect(await DB.table('permissions').count(), 1);
          expect((await Role.findOrCreate('auditor')).id, theirs.id);
          return;
        }
        await DB.transaction(() async {
          race('auditor');
          final found = await Role.findOrCreate('auditor');
          expect(found.id, theirs.id);
          // The transaction is still usable.
          await Permission.create('read');
          await found.givePermissionTo('read');
        });
        // A transaction of its own: MySQL keeps other inserts into the
        // table waiting after a refused one.
        await DB.transaction(() async {
          race('viewer');
          await expectLater(
            Role.create('viewer'),
            throwsA(isA<RoleAlreadyExists>()),
          );
        });
        expect(await DB.table('roles').count(), 2);
        final auditor = await Role.findByName('auditor');
        expect(await auditor.permissionNames(), ['read']);
      });
    }, skip: databaseUrl == null ? 'SQLite has one writer at a time' : null);
  }

  test('two requests that need one permission at once get the same', () async {
    final app = await migrated();
    await app.run(() async {
      final [one, two] = await Future.wait([
        Permission.findOrCreate('posts.edit'),
        Permission.findOrCreate('posts.edit'),
      ]);
      expect(two.id, one.id);
      await expectLater(
        Permission.create('posts.edit'),
        throwsA(isA<PermissionAlreadyExists>()),
      );
      expect(await DB.table('permissions').count(), 1);
    });
  });

  /// Whether [their] ended before a request waited for a lock, as the
  /// server says. MySQL and MariaDB show that to a user with the PROCESS
  /// privilege only (`DARAVEL_TEST_MYSQL_ROOT`): without one, a second is
  /// taken for a wait.
  Future<bool> endedBeforeWaiting(Future<void> their) async {
    var ended = false;
    their.whenComplete(() => ended = true).ignore();
    final root = Platform.environment['DARAVEL_TEST_MYSQL_ROOT'] ?? '';
    final watch = await Zone.root.run(
      () => boot(env: {if (!postgres && root.isNotEmpty) 'DB_URL': root}),
    );
    final time = Stopwatch()..start();
    while (!ended) {
      final waits = await Zone.root.run(
        () => watch.run(() async {
          try {
            return (await DB.select(
              postgres
                  ? 'SELECT 1 FROM pg_stat_activity WHERE '
                        "wait_event_type = 'Lock' "
                        'AND datname = current_database()'
                  : 'SELECT 1 FROM information_schema.INNODB_TRX '
                        "WHERE trx_state = 'LOCK WAIT'",
            )).isNotEmpty;
          } on QueryException {
            return time.elapsed > const Duration(seconds: 1);
          }
        }),
      );
      if (waits) {
        return false;
      }
      if (time.elapsed > const Duration(seconds: 20)) {
        fail('The other request neither ended nor waited for a lock.');
      }
      // InnoDB makes the table anew only when nobody read it for 0.1 s.
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return true;
  }

  Future<void> on(Application other, Future<void> Function() body) async {
    // As a value: no error leaves the zone it was thrown in.
    final thrown = await Zone.root.run(
      () => other.run<(Object, StackTrace)?>(() async {
        try {
          await body();
          return null;
        } on Object catch (error, stack) {
          return (error, stack);
        }
      }),
    );
    if (thrown case (final error, final stack)) {
      Error.throwWithStackTrace(error, stack);
    }
  }

  test('a permission that another request is making is the one findOrCreate '
      'returns, and create says it exists', () async {
    final app = await migrated();
    final other = await boot();
    await app.run(() async {
      /// [ours] waits at its insert for another request, which then commits
      /// [name]; its id.
      Future<int> race(String name, Future<void> Function() ours) async {
        late int id;
        final made = Completer<void>();
        final commit = Completer<void>();
        final theirs = on(
          other,
          () => DB.transaction(() async {
            id = (await Permission.create(name)).id;
            made.complete();
            await commit.future;
          }),
        );
        await made.future;
        final waiting = ours();
        final endedFirst = await endedBeforeWaiting(waiting);
        commit.complete();
        await theirs;
        await waiting;
        expect(endedFirst, isFalse);
        return id;
      }

      final exists = throwsA(isA<PermissionAlreadyExists>());
      late Permission found;
      Future<void> find(String name) async =>
          found = await Permission.findOrCreate(name);

      final blind = await snapshotOnly();
      await DB.transaction(() async {
        await member('Ana');
        if (blind) {
          // No read of the transaction can see it.
          await race('read', () => expectLater(find('read'), exists));
        } else {
          final id = await race('read', () => find('read'));
          expect(found.id, id);
        }
        // The transaction is still usable.
        expect(await DB.table('users').count(), 1);
      });
      await DB.transaction(
        () => race(
          'write',
          () => expectLater(Permission.create('write'), exists),
        ),
      );
      final id = await race('delete', () => find('delete'));
      expect(found.id, id);
      expect(await DB.table('users').count(), 1);
      expect(await DB.table('permissions').count(), 3);
    });
  }, skip: databaseUrl == null ? 'SQLite has one writer at a time' : null);

  group('two requests that sync, each on a connection of its own:', () {
    /// The rows of [pivot], by [key].
    Future<List<Object?>> given(String pivot, String key) async => [
      for (final row in await DB.table(pivot).orderBy(key).get()) row[key],
    ];

    Future<Member> ana() async =>
        (await Member.definition.query().where('name', 'Ana').first())!;

    /// Ana, and three roles and permissions; the ids by name of the kind
    /// that [key] holds.
    Future<Map<String, Object?>> make(String key) async {
      await member('Ana');
      return {
        for (final name in ['first', 'second', 'third'])
          name: switch ((
            await Role.create(name),
            await Permission.create(name),
          )) {
            (final role, final permission) =>
              key == 'role_id' ? role.id : permission.id,
          },
      };
    }

    for (final (what, pivot, key, sync) in [
      (
        'syncRoles',
        'model_has_roles',
        'role_id',
        (String name) async => (await ana()).syncRoles(name),
      ),
      (
        'syncPermissions',
        'model_has_permissions',
        'permission_id',
        (String name) async => (await ana()).syncPermissions(name),
      ),
      (
        'syncPermissions of a role',
        'role_has_permissions',
        'permission_id',
        (String name) async =>
            (await Role.findByName('first')).syncPermissions(name),
      ),
    ]) {
      for (final holds in [false, true]) {
        test('$what of ${holds ? 'one that holds some' : 'one without any'} '
            'waits for the other, and holds', () async {
          final app = await migrated(env: const {});
          final other = await boot(env: const {});
          await app.run(() async {
            final ids = await make(key);
            if (holds) {
              await sync('first');
            }
            late Future<void> their;
            late bool endedFirst;
            await DB.transaction(() async {
              await sync('second');
              their = on(other, () => sync('third'));
              endedFirst = await endedBeforeWaiting(their);
            });
            await their;
            expect(await given(pivot, key), [ids['third']]);
            expect(endedFirst, isFalse);
          });
        });
      }

      test('$what in a transaction that has read before the other one '
          'committed takes away what that one gave', () async {
        final app = await migrated(env: const {});
        final other = await boot(env: const {});
        await app.run(() async {
          final ids = await make(key);
          final blind = await snapshotOnly();
          Future<void> change() => DB.transaction(() async {
            // The snapshot of the transaction on MySQL and MariaDB.
            expect(await given(pivot, key), isEmpty);
            await on(other, () => sync('second'));
            await sync('third');
          });
          if (blind) {
            // The server refuses to touch a row it may not show.
            await expectLater(
              change(),
              throwsA(
                isA<QueryException>().having(
                  (e) => '${e.previous}',
                  'previous',
                  contains('1020'),
                ),
              ),
            );
            expect(await given(pivot, key), [ids['second']]);
            return;
          }
          await change();
          expect(await given(pivot, key), [ids['third']]);
        });
      });

      test('$what waiting for the other is given up when its time is up, and '
          'changes nothing', () async {
        final app = await migrated(env: const {});
        final other = await boot(env: const {});
        await app.run(() async {
          final ids = await make(key);
          await DB.transaction(() async {
            await sync('second');
            // As a request has: its time stops a statement that runs.
            final token = CancellationToken()
              // ignore: invalid_use_of_internal_member (as the kernel does)
              ..expireIn(const Duration(seconds: 3), 'timeout');
            await expectLater(
              on(
                other,
                () => token.run(() => sync('third')),
              ).timeout(const Duration(seconds: 20)),
              throwsA(isA<OperationCancelledException>()),
            );
          });
          expect(await given(pivot, key), [ids['second']]);
          await on(other, () => sync('third'));
          expect(await given(pivot, key), [ids['third']]);
        });
      });
    }

    test('a role that has none keeps no other role waiting', () async {
      final app = await migrated(env: const {});
      final one = await boot(env: const {});
      final other = await boot(env: const {});
      Future<void> give(Application app, String role, String permission) => on(
        app,
        () async => (await Role.findByName(role)).syncPermissions(permission),
      );
      await app.run(() async {
        await Role.create('first');
        await Role.create('second');
        await Permission.create('posts.edit');
        final locked = await Permission.create('posts.view');
        late Future<void> ours;
        await DB.transaction(() async {
          // Keeps the sync of the first role open at its insert, whose
          // foreign key waits for this row.
          await Permission.query()
              .where('id', locked.id)
              .lockForUpdate()
              .first();
          ours = give(one, 'first', 'posts.view');
          expect(await endedBeforeWaiting(ours), isFalse);
          // A bound for a slow machine, far below what a lock waits.
          await give(
            other,
            'second',
            'posts.edit',
          ).timeout(const Duration(seconds: 20));
        });
        await ours;
        expect(await DB.table('role_has_permissions').count(), 2);
      });
    });
  }, skip: databaseUrl == null ? 'SQLite has one writer at a time' : null);

  test('a row refused by another unique index is not reported as a role that '
      'exists', () async {
    final app = await migrated();
    await app.run(() async {
      await insertRole('admin');
      // An index of the application's own.
      await DB.statement(
        'CREATE UNIQUE INDEX roles_one_per_guard ON roles (guard_name)',
      );
      final refused = throwsA(isA<UniqueConstraintViolationException>());
      final inTransaction = await snapshotOnly()
          ? throwsA(isA<RoleAlreadyExists>())
          : refused;
      await expectLater(Role.create('editor'), refused);
      await expectLater(Role.findOrCreate('editor'), refused);
      await expectLater(
        DB.transaction(() => Role.findOrCreate('editor')),
        inTransaction,
      );
      await expectLater(
        Role.create('admin'),
        throwsA(isA<RoleAlreadyExists>()),
      );
    });
  });

  test('a sequence left behind by an import with ids is not reported as a '
      'role that exists', () async {
    final app = await migrated();
    await app.run(() async {
      await DB.table('roles').insert({
        'id': 1,
        'name': 'admin',
        'guard_name': 'web',
      });
      await expectLater(
        Role.findOrCreate('editor'),
        throwsA(
          isA<UniqueConstraintViolationException>().having(
            (e) => e.message,
            'message',
            contains('roles_pkey'),
          ),
        ),
      );
      // The refused insert moved the sequence past the imported row.
      expect((await Role.findOrCreate('editor')).id, 2);
    });
  }, skip: postgres ? null : 'PostgreSQL only: the others count from the rows');

  test('the tables keep global role names unique, as they keep a team\'s, '
      'whoever writes to them', () async {
    final app = await migrated();
    await app.run(() async {
      await insertRole('admin');
      await expectLater(
        insertRole('admin'),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
      // A team's role by a global role's name, and the same name in
      // another team, are as before.
      await insertRole('admin', team: 1);
      await insertRole('admin', team: 2);
      await expectLater(
        insertRole('admin', team: 1),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
      expect(await DB.table('roles').count(), 3);
      final role = (await Role.findByName('admin', team: 1));
      expect(role.teamId, 1, reason: 'the attributes of a role read as before');
      // Only MySQL before 8.0.13 keeps the index on a column a row shows.
      final version = await switch ((await Schema.builder()).grammar.dialect) {
        SqlDialect.sqlite || SqlDialect.postgres => Future.value(''),
        _ => DB.select('SELECT VERSION() AS v').then((r) => '${r.first['v']}'),
      };
      final old =
          !version.toLowerCase().contains('mariadb') &&
          RegExp(r'^(5\.|8\.0\.([0-9]|1[0-2])\b)').hasMatch(version);
      expect(
        (await DB.table('roles').first())!.containsKey('global_role'),
        old,
        reason: version,
      );
    });
  });

  test('the add-teams migration refuses tables holding a global role twice, '
      'names them, and changes nothing; once they are merged it adds the '
      'index', () async {
    final before = await migrated();
    await before.run(() async {
      await dropGlobalUnique();
      await insertRole('admin');
      await insertRole('admin');
      await insertRole('editor');
      await insertRole('editor', team: 1);
      await insertRole('editor', guard: 'api');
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
          allOf(contains('admin (web): ids 1, 2'), isNot(contains('editor'))),
        ),
      ),
    );
    await after.run(() async {
      expect(await DB.table('roles').count(), 5, reason: 'none deleted');
      expect(await indexNames('roles'), isNot(contains(globalIndex)));
      // Merged by hand, as the message asks.
      await DB.table('roles').where('id', 2).delete();
      await App.make<Migrator>().run();
      expect(await indexNames('roles'), contains(globalIndex));
      await expectLater(
        insertRole('editor'),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
    });
  });

  /// Boots the application of the add-teams migration over tables
  /// [prepare] left, with [beforeEnv] when the settings have changed.
  Future<Application> upgradeAfter(
    Future<void> Function() prepare, {
    Map<String, String> env = const {'PERMISSION_TEAMS': 'true'},
    Map<String, String>? beforeEnv,
  }) async {
    final before = await migrated(env: beforeEnv ?? env);
    await before.run(prepare);
    await before.shutdown();
    apps.remove(before);
    return boot(
      env: env,
      tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
    );
  }

  /// Whether the server [version] takes an expression as a key part: MySQL
  /// from 8.0.13 (MariaDB and older MySQL index a generated column).
  bool expressionKeys(String version) {
    if (version.contains('mariadb')) {
      return false;
    }
    final parts = [
      for (final part
          in RegExp(r'^(\d+)\.(\d+)\.(\d+)')
                  .firstMatch(version)
                  ?.groups([1, 2, 3]) ??
              ['0', '0', '0'])
        int.parse(part!),
    ];
    return parts[0] > 8 || parts[0] == 8 && (parts[1] > 0 || parts[2] >= 13);
  }

  Future<String> serverVersion() async =>
      '${(await DB.select('SELECT VERSION() AS v')).first['v']}'.toLowerCase();

  test('the add-teams migration finds a global role held twice as the '
      'database compares names: Admin and admin are one name under '
      "MySQL's default collation", () async {
    final after = await upgradeAfter(() async {
      await dropGlobalUnique();
      await insertRole('Admin');
      await insertRole('admin');
    });
    final dialect = await after.run(
      () async => (await Schema.builder()).grammar.dialect,
    );
    final caseBlind =
        dialect != SqlDialect.sqlite && dialect != SqlDialect.postgres;
    if (caseBlind) {
      await expectLater(
        after.run(() => App.make<Migrator>().run()),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('dmin (web): ids 1, 2'),
          ),
        ),
      );
      await after.run(() async {
        expect(await DB.table('roles').count(), 2, reason: 'none deleted');
      });
    } else {
      // Two names here, as the index takes them.
      await after.run(() => App.make<Migrator>().run());
      await after.run(() async {
        await expectLater(
          insertRole('admin'),
          throwsA(isA<UniqueConstraintViolationException>()),
        );
      });
    }
  });

  test('a name and a guard are compared as columns, not as one text: '
      '"admin (x)" of web is not "admin" of "x) (web"', () async {
    final after = await upgradeAfter(() async {
      await dropGlobalUnique();
      await insertRole('admin (x)');
      await insertRole('admin', guard: 'x) (web');
    });
    await after.run(() => App.make<Migrator>().run());
    await after.run(() async {
      expect(await indexNames('roles'), contains(globalIndex));
    });
  });

  test('the global role names index of roles is looked for on this roles '
      "table: another schema's index of that name does not count "
      '(PostgreSQL)', () async {
    if (!postgres) {
      markTestSkipped('PostgreSQL schemas');
      return;
    }
    // A schema of this test's own: one of that name in the database is
    // neither used nor dropped.
    final other = 'daravel_test_${DateTime.now().microsecondsSinceEpoch}';
    var made = false;
    final after = await upgradeAfter(() async {
      await dropGlobalUnique();
      await DB.statement('CREATE SCHEMA $other');
      made = true;
      await DB.statement(
        'CREATE TABLE $other.roles (id int, name text, guard_name text)',
      );
      await DB.statement(
        'CREATE UNIQUE INDEX $globalIndex '
        'ON $other.roles (name, guard_name)',
      );
    });
    try {
      await after.run(() => App.make<Migrator>().run());
      await after.run(() async {
        await insertRole('admin');
        await expectLater(
          insertRole('admin'),
          throwsA(isA<UniqueConstraintViolationException>()),
        );
      });
    } finally {
      if (made) {
        await after.run(() => DB.statement('DROP SCHEMA $other CASCADE'));
      }
    }
  });

  test('the generated column itself, left without its index by a run '
      'that stopped, is taken and indexed', () async {
    if (databaseUrl == null || !databaseUrl.startsWith('mysql')) {
      markTestSkipped('MySQL and MariaDB');
      return;
    }
    final after = await upgradeAfter(() async {
      await dropGlobalUnique();
      await DB.statement(
        'ALTER TABLE `roles` ADD COLUMN `global_role` TINYINT AS '
        '(CASE WHEN `team_id` IS NULL THEN 1 END) VIRTUAL',
      );
    });
    await after.run(() => App.make<Migrator>().run());
    await after.run(() async {
      expect(await indexNames('roles'), contains(globalIndex));
      await insertRole('admin');
      await expectLater(
        insertRole('admin'),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
    });
  });

  group('a global_role column that is not the generated one is refused, '
      'never indexed (MariaDB)', () {
    Future<bool> mariadb() async {
      if (databaseUrl == null || !databaseUrl.startsWith('mysql')) {
        return false;
      }
      final app = await boot();
      final version = await app.run(serverVersion);
      return version.contains('mariadb');
    }

    test('a column of the application named so', () async {
      if (!await mariadb()) {
        markTestSkipped('the generated column is made on MariaDB');
        return;
      }
      final after = await upgradeAfter(() async {
        await dropGlobalUnique();
        await DB.statement(
          'ALTER TABLE `roles` ADD COLUMN `global_role` TINYINT NULL',
        );
      });
      await expectLater(
        after.run(() => App.make<Migrator>().run()),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('global_role'),
          ),
        ),
      );
      await after.run(() async {
        expect(await indexNames('roles'), isNot(contains(globalIndex)));
      });
    });

    test('a generated column of another value', () async {
      if (!await mariadb()) {
        markTestSkipped('the generated column is made on MariaDB');
        return;
      }
      final after = await upgradeAfter(() async {
        await dropGlobalUnique();
        await DB.statement(
          'ALTER TABLE `roles` ADD COLUMN `global_role` TINYINT AS '
          '(CASE WHEN `team_id` IS NOT NULL THEN 1 END) VIRTUAL',
        );
      });
      await expectLater(
        after.run(() => App.make<Migrator>().run()),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('global_role'),
          ),
        ),
      );
    });

    test('a generated column whose expression names another column, '
        'one that holds a space', () async {
      if (!await mariadb()) {
        markTestSkipped('the generated column is made on MariaDB');
        return;
      }
      final after = await upgradeAfter(() async {
        await dropGlobalUnique();
        await DB.statement(
          'ALTER TABLE `roles` ADD COLUMN `team_ id` BIGINT DEFAULT 1, '
          'ADD COLUMN `global_role` TINYINT AS '
          '(CASE WHEN `team_ id` IS NULL THEN 1 END) VIRTUAL',
        );
      });
      await expectLater(
        after.run(() => App.make<Migrator>().run()),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('global_role'),
          ),
        ),
      );
    });

    test('the generated column written with ISNULL, as MySQL 5.7 writes it '
        'back, is taken', () async {
      if (!await mariadb()) {
        markTestSkipped('the generated column is made on MariaDB');
        return;
      }
      final after = await upgradeAfter(() async {
        await dropGlobalUnique();
        await DB.statement(
          'ALTER TABLE `roles` ADD COLUMN `global_role` TINYINT AS '
          '(CASE WHEN ISNULL(`team_id`) THEN 1 END) VIRTUAL',
        );
      });
      await after.run(() async {
        final rows = await DB.select(
          'SELECT GENERATION_EXPRESSION AS e FROM information_schema.COLUMNS '
          "WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'roles' "
          "AND COLUMN_NAME = 'global_role'",
        );
        printOnFailure('written back: ${rows.single['e']}');
        await App.make<Migrator>().run();
        await insertRole('admin');
        await expectLater(
          insertRole('admin'),
          throwsA(isA<UniqueConstraintViolationException>()),
        );
      });
    });

    test('on tables without teams, before anything is changed, in any '
        'case', () async {
      if (!await mariadb()) {
        markTestSkipped('the generated column is made on MariaDB');
        return;
      }
      final before = await boot(env: const {});
      await migrate(before);
      await before.run(
        () => DB.statement(
          'ALTER TABLE `roles` ADD COLUMN `Global_Role` TINYINT NULL',
        ),
      );
      await before.shutdown();
      apps.remove(before);
      final after = await boot(
        tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
      );
      await expectLater(
        after.run(() => App.make<Migrator>().run()),
        throwsA(isA<StateError>()),
      );
      await after.run(() async {
        final schema = await Schema.builder();
        expect(await schema.hasColumn('roles', 'team_id'), isFalse);
        await insertGlobal('admin');
        await expectLater(
          insertGlobal('admin'),
          throwsA(isA<UniqueConstraintViolationException>()),
          reason: 'the unique index on the name and the guard is kept',
        );
      });
    });
  });

  for (final team in ['global_role', 'GLOBAL_ROLE']) {
    test('a team column named $team is refused before any table is '
        'made', () async {
      final app = await boot(
        env: {'PERMISSION_TEAMS': 'true', 'PERMISSION_TEAM_FOREIGN_KEY': team},
      );
      await expectLater(
        migrate(app),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('PERMISSION_TEAM_FOREIGN_KEY'),
          ),
        ),
      );
      await app.run(() async {
        final schema = await Schema.builder();
        expect(await schema.hasTable('permissions'), isFalse);
        expect(await schema.hasTable('roles'), isFalse);
      });
    });
  }

  for (final upgrade in [false, true]) {
    final when = upgrade ? 'after upgrade' : 'on fresh tables';
    test('global as team column keeps both unique indexes $when', () async {
      const env = {
        'PERMISSION_TEAMS': 'true',
        'PERMISSION_TEAM_FOREIGN_KEY': 'global',
      };
      final app = upgrade
          ? await upgradeAfter(() async {}, env: env, beforeEnv: const {})
          : await migrated(env: env);
      await app.run(() async {
        if (upgrade) {
          await App.make<Migrator>().run();
        }
        Future<void> inTeam(int team) => DB.table('roles').insert({
          'name': 'admin',
          'guard_name': 'web',
          'global': team,
        });
        final duplicate = throwsA(isA<UniqueConstraintViolationException>());
        await insertGlobal('admin');
        await expectLater(insertGlobal('admin'), duplicate);
        await inTeam(1);
        await inTeam(2);
        await expectLater(inTeam(1), duplicate);
      });
    });
  }

  Future<void> checkGlobalUpgrade(Application app) => app.run(() async {
    await App.make<Migrator>().run();
    await insertGlobal('admin');
    await expectLater(
      insertGlobal('admin'),
      throwsA(isA<UniqueConstraintViolationException>()),
    );
  });

  if (databaseUrl == null) {
    test('a global role names index whose predicate is IS "NULL" (a column '
        'of that name) is made again', () async {
      final after = await upgradeAfter(() async {
        await dropGlobalUnique();
        await DB.statement(
          'ALTER TABLE roles ADD COLUMN "NULL" INTEGER DEFAULT 0',
        );
        await DB.statement(
          'CREATE UNIQUE INDEX $globalIndex ON roles (name, guard_name) '
          'WHERE team_id IS "NULL"',
        );
      });
      await checkGlobalUpgrade(after);
    });

    test(
      'the global role names index under its name in capitals is taken',
      () async {
        final after = await upgradeAfter(() async {
          await dropGlobalUnique();
          await DB.statement(
            'CREATE UNIQUE INDEX ${globalIndex.toUpperCase()} ON roles '
            '(name, guard_name) WHERE team_id IS NULL',
          );
        });
        await checkGlobalUpgrade(after);
      },
    );
  }

  if (postgres) {
    test('a global role names index that is not valid (a CREATE INDEX '
        'CONCURRENTLY that stopped) is made again', () async {
      var allowed = true;
      final after = await upgradeAfter(() async {
        try {
          await DB.statement(
            'UPDATE pg_index SET indisvalid = false, indisready = false '
            "WHERE indexrelid = '$globalIndex'::regclass",
          );
        } on QueryException {
          allowed = false; // Not a superuser.
        }
      });
      if (!allowed) {
        await after.shutdown();
        markTestSkipped('pg_index needs a superuser to change');
        return;
      }
      await checkGlobalUpgrade(after);
    });
  }

  if (databaseUrl == null || postgres) {
    test('upgrade keeps app_api_roles', () async {
      final after = await upgradeAfter(() async {
        await DB.statement(
          'CREATE UNIQUE INDEX app_api_roles ON roles (name, guard_name) '
          "WHERE guard_name = 'api'",
        );
      });
      await after.run(() async {
        await App.make<Migrator>().run();
        expect(await indexNames('roles'), contains('app_api_roles'));
        await insertRole('admin', team: 1, guard: 'api');
        await expectLater(
          insertRole('admin', team: 2, guard: 'api'),
          throwsA(isA<UniqueConstraintViolationException>()),
        );
      });
    });

    test('upgrade replaces an extra expression key', () async {
      final after = await upgradeAfter(() async {
        await dropGlobalUnique();
        final expression = postgres ? '(id + 0)' : 'id + 0';
        await DB.statement(
          'CREATE UNIQUE INDEX $globalIndex ON roles '
          '(name, guard_name, $expression) WHERE team_id IS NULL',
        );
      });
      await checkGlobalUpgrade(after);
    });
  } else {
    test('upgrade replaces a fourth MySQL key part', () async {
      final after = await upgradeAfter(() async {
        await DB.statement('DROP INDEX $globalIndex ON roles');
        final key = expressionKeys(await serverVersion())
            ? '(CASE WHEN team_id IS NULL THEN 1 END)'
            : 'global_role';
        await DB.statement(
          'CREATE UNIQUE INDEX $globalIndex ON roles '
          '($key, name, guard_name, id)',
        );
      });
      await checkGlobalUpgrade(after);
    });
  }

  if (postgres) {
    test('upgrade replaces an index with INCLUDE', () async {
      final after = await upgradeAfter(() async {
        await dropGlobalUnique();
        await DB.statement(
          'CREATE UNIQUE INDEX $globalIndex ON roles '
          '(name, guard_name) INCLUDE (id) WHERE team_id IS NULL',
        );
      });
      await after.run(() async {
        await App.make<Migrator>().run();
        final rows = await DB.select(
          'SELECT indnatts FROM pg_index WHERE indexrelid = ?::regclass',
          [globalIndex],
        );
        expect(rows.single['indnatts'], 2);
      });
    });
  }

  if (databaseUrl == null) {
    test('upgrade rejects team_idisnull as a predicate', () async {
      final after = await upgradeAfter(() async {
        await dropGlobalUnique();
        await DB.statement(
          'ALTER TABLE roles ADD COLUMN team_idisnull INTEGER',
        );
        await DB.statement(
          'CREATE UNIQUE INDEX $globalIndex ON roles '
          '(name, guard_name) WHERE team_idisnull',
        );
      });
      await checkGlobalUpgrade(after);
    });

    test('upgrade keeps WHERE(team_id IS NULL) verbatim', () async {
      Future<Object?> definition() async => (await DB.select(
        "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = ?",
        [globalIndex],
      )).single['sql'];
      late Object? original;
      final after = await upgradeAfter(() async {
        await dropGlobalUnique();
        await DB.statement(
          'CREATE UNIQUE INDEX $globalIndex ON roles '
          '(name, guard_name) WHERE(team_id IS NULL)',
        );
        original = await definition();
      });
      await after.run(() async {
        await App.make<Migrator>().run();
        expect(await definition(), original);
      });
    });
  }

  test('an index under the global role names index\'s name made otherwise '
      '(another predicate, expression or column) is made again', () async {
    final after = await upgradeAfter(() async {
      await dropGlobalUnique();
      final dialect = (await Schema.builder()).grammar.dialect;
      if (dialect == SqlDialect.sqlite || dialect == SqlDialect.postgres) {
        await DB.statement(
          'CREATE UNIQUE INDEX $globalIndex '
          "ON roles (name, guard_name) WHERE team_id IS NULL AND guard_name = 'api'",
        );
      } else if (expressionKeys(await serverVersion())) {
        await DB.statement(
          'CREATE UNIQUE INDEX $globalIndex ON roles '
          '((CASE WHEN team_id IS NOT NULL THEN 1 END), name, guard_name)',
        );
      } else {
        await DB.statement(
          'ALTER TABLE roles ADD COLUMN team_flag TINYINT AS '
          '(CASE WHEN team_id IS NOT NULL THEN 1 END) VIRTUAL',
        );
        await DB.statement(
          'CREATE UNIQUE INDEX $globalIndex '
          'ON roles (team_flag, name, guard_name)',
        );
      }
    });
    await after.run(() => App.make<Migrator>().run());
    await after.run(() async {
      await insertRole('admin', team: 1);
      await insertRole('admin', team: 2);
      await insertRole('admin');
      await expectLater(
        insertRole('admin'),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
    });
  });

  test('a rollback of the add-teams migration loses no assignment, and the '
      'next run finds each step done', () async {
    final before = await boot(env: const {});
    await migrate(before);
    await before.run(() async {
      await (await member('Ana')).assignRole(await Role.create('admin'));
    });
    await before.shutdown();
    apps.remove(before);
    final after = await boot(
      tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
    );
    await after.run(() async {
      final migrator = App.make<Migrator>();
      await migrator.run();
      // The same role in another team too: without the team it would be one.
      final given = (await rows('model_has_roles')).single;
      await DB.table('model_has_roles').insert({...given, 'team_id': 2});
      final held = await DB.table('model_has_roles').orderBy('team_id').get();
      const name = '2026_12_20_000000_add_teams_fields';
      expect(await migrator.rollback(), [name]);
      expect(await DB.table('model_has_roles').orderBy('team_id').get(), held);
      expect(await indexNames('roles'), contains(globalIndex));
      expect(await migrator.run(), [name]);
      expect(await DB.table('model_has_roles').orderBy('team_id').get(), held);
    });
  });

  test('a rollback of the add-teams migration says what holds everywhere once '
      'teams are turned off, and that the same role of two teams is one '
      'then', () async {
    final app = await boot(
      tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
    );
    await migrate(app);
    await app.run(() async {
      final admin = await Role.create('admin');
      final edit = await Permission.create('posts.edit');
      final ana = await member('Ana');
      final ben = await member('Ben');
      final down = const AddPermissionTeamFields().down;
      Future<List<String>> said() async {
        final spy = Log.spy();
        await down(await Schema.builder());
        return [for (final record in spy.records) record.message];
      }

      setPermissionsTeamId(1);
      await ana.assignRole(admin);
      await ben.givePermissionTo(edit);
      expect(await said(), isEmpty, reason: 'one team: nothing is joined');

      setPermissionsTeamId(2);
      await ana.assignRole(admin);
      await ben.assignRole(admin);
      final held = await DB.table('model_has_roles').count();
      expect(await said(), [
        allOf(
          contains('in 2 teams'),
          contains('3 in model_has_roles, 1 in model_has_permissions'),
          contains('and 1 of them'),
          contains('PERMISSION_TEAMS'),
        ),
      ]);
      expect(await DB.table('model_has_roles').count(), held);
    });
  });

  test('a role is replicated without the generated column that MySQL before '
      '8.0.13 shows among its attributes', () async {
    final app = await migrated();
    await app.run(() async {
      final schema = await Schema.builder();
      if (schema.grammar.dialect == SqlDialect.postgres) {
        return; // It has the partial index in every version.
      }
      if (!await schema.hasColumn('roles', 'global_role')) {
        await DB.statement(
          'ALTER TABLE roles ADD COLUMN global_role TINYINT AS '
          '(CASE WHEN team_id IS NULL THEN 1 END) VIRTUAL',
        );
      } else {
        await DB.statement(
          'ALTER TABLE roles MODIFY COLUMN global_role TINYINT AS '
          '(CASE WHEN team_id IS NULL THEN 1 END) VIRTUAL',
        );
      }
      final admin = await Role.create('admin');
      final read = (await Role.query().find(admin.id))!;
      expect(read.attributes, containsPair('global_role', 1));
      final copy = read.replicate()..setAttr('name', 'editor');
      await copy.save();
      expect((await Role.findByName('editor')).id, isNot(admin.id));
    });
    // The column stays when teams are turned off.
    final off = await boot(env: const {});
    await off.run(() async {
      if ((await Schema.builder()).grammar.dialect == SqlDialect.postgres) {
        return;
      }
      final read = await Role.findByName('admin');
      final copy = read.replicate()..setAttr('name', 'writer');
      await copy.save();
      expect((await Role.findByName('writer')).id, isNot(read.id));
    });
  });

  group('a role given once teams are turned off names no team: on a pivot', () {
    // The guide says what becomes of it.
    Future<Object?> givenWithoutTeams() async {
      final off = await boot(env: const {});
      return off.run(() async {
        final ana = await member('Ana');
        try {
          await ana.assignRole('admin');
        } on QueryException catch (error) {
          // not_null_violation, and MySQL's name for a missing default.
          return '${error.previous}'.contains(RegExp('23502|1364'))
              ? 'refused'
              : error;
        }
        final row = await DB.table('model_has_roles').first();
        return row == null ? 'left out' : row['team_id'];
      });
    }

    test("made with teams on, as Laravel's: no default", () async {
      final app = await migrated();
      final dialect = await app.run(() async {
        await Role.create('admin', global: true);
        return (await Schema.builder()).grammar.dialect;
      });
      expect(await givenWithoutTeams(), switch (dialect) {
        SqlDialect.sqlite => 'left out',
        _ => 'refused',
      });
    });

    test("upgraded: the default of Spatie's migration", () async {
      final app = await upgradeAfter(
        beforeEnv: const {},
        () => insertGlobal('admin'),
      );
      await app.run(() => App.make<Migrator>().run());
      expect(await givenWithoutTeams(), 1);
    });
  });

  test("a role is replicated with an application's own column global_role "
      'while teams are off', () async {
    final app = await migrated(env: const {});
    await app.run(() async {
      await DB.statement('ALTER TABLE roles ADD COLUMN global_role INTEGER');
      final admin = await Role.create('admin');
      await DB.table('roles').where('id', admin.id).update({'global_role': 5});
      final read = (await Role.query().find(admin.id))!;
      final copy = read.replicate()..setAttr('name', 'editor');
      await copy.save();
      final row = await DB.table('roles').where('name', 'editor').first();
      expect(row, containsPair('global_role', 5));
    });
  });

  test("tables without the foreign keys that a stopped run of Laravel's "
      'migration did not come to are not taken for made', () async {
    final app = await migrated();
    await app.run(() async {
      await const CreatePermissionTables().up(await Schema.builder());
      for (final (table, column) in [
        ('model_has_roles', 'role_id'),
        ('role_has_permissions', 'permission_id'),
      ]) {
        await DB.statement(
          'ALTER TABLE $table DROP FOREIGN KEY ${table}_${column}_foreign',
        );
      }
      await expectLater(
        const CreatePermissionTables().up(await Schema.builder()),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains(
              'model_has_roles.role_id, role_has_permissions.permission_id',
            ),
          ),
        ),
      );
    });
  }, skip: databaseUrl == null || postgres ? 'MySQL and MariaDB only' : null);

  test('tables that a stopped run left half made are not taken for made: '
      'MySQL commits each CREATE TABLE', () async {
    final app = await migrated();
    await app.run(() async {
      final schema = await Schema.builder();
      await schema.drop('role_has_permissions');
      await schema.drop('model_has_roles');
      await expectLater(
        const CreatePermissionTables().up(schema),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('without model_has_roles, role_has_permissions'),
          ),
        ),
      );
    });
  });

  test('an index of the global role names with another collation than a '
      'column that takes Admin for admin is made again (PostgreSQL)', () async {
    final after = await upgradeAfter(() async {
      await DB.statement(
        'CREATE COLLATION IF NOT EXISTS daravel_any_case '
        "(provider = icu, locale = 'und-u-ks-level2', deterministic = false)",
      );
      await dropGlobalUnique();
      await DB.statement(
        'ALTER TABLE roles '
        'ALTER COLUMN name TYPE VARCHAR(255) COLLATE daravel_any_case',
      );
      await DB.statement(
        'CREATE UNIQUE INDEX $globalIndex ON roles '
        '(name COLLATE "C", guard_name) WHERE team_id IS NULL',
      );
    });
    await after.run(() async {
      await App.make<Migrator>().run();
      await insertRole('admin');
      await expectLater(
        insertRole('Admin'),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
    });
  }, skip: postgres ? null : 'PostgreSQL only');

  test('--team with teams off changes nothing and says so: the role would '
      'hold everywhere', () async {
    final app = await migrated(env: const {});
    await app.run(() async {
      await member('Ana');
      await Role.create('agent');
    });
    Future<int?> run(List<String> args) => DartisanRunner(
      () => builder(
        {'LOG_LEVEL': 'error'},
        const [CreatePermissionTables()],
      ).create(),
      commands: permissionCommands,
    ).run(args);

    expect(await run(['permission:assign', '1', 'agent', '--team=5']), 1);
    expect(await run(['permission:create-role', 'boss', '--team=5']), 1);
    await app.run(() async {
      expect(await DB.table('model_has_roles').count(), 0);
      expect(await DB.table('roles').where('name', 'boss').count(), 0);
    });
    expect(await run(['permission:assign', '1', 'agent']), 0);
    expect(await run(['permission:revoke', '1', 'agent', '--team=5']), 1);
    await app.run(() async {
      expect(await DB.table('model_has_roles').count(), 1);
    });
  });

  group('the add-teams migration keeps the columns of a pivot as they are:', () {
    // Its primary key compares model_type as the column does. One made on a
    // column of the default kind instead is stricter than the rows it takes.
    Future<void> alter(String mysql, String postgres) async => DB.statement(
      'ALTER TABLE model_has_roles '
      '${(await Schema.builder()).grammar.dialect == SqlDialect.postgres ? postgres : mysql}',
    );

    // What the server says of each column: its type and its collation.
    Future<Map<Object?, List<Object?>>> kinds() async => {
      for (final row in await DB.select(
        postgres
            ? 'SELECT a.attname AS name, a.attcollation::regcollation::text '
                  'AS collation, format_type(a.atttypid, a.atttypmod) AS type '
                  'FROM pg_attribute a WHERE a.attnum > 0 AND NOT a.attisdropped '
                  "AND a.attrelid = 'model_has_roles'::regclass "
                  "AND a.attname <> 'team_id'"
            : 'SELECT COLUMN_NAME AS name, COLUMN_TYPE AS type, '
                  'COLLATION_NAME AS collation FROM information_schema.COLUMNS '
                  'WHERE TABLE_SCHEMA = DATABASE() '
                  "AND TABLE_NAME = 'model_has_roles' "
                  "AND COLUMN_NAME <> 'team_id'",
      ))
        row['name']: [row['type'], row['collation']],
    };
    late Map<Object?, List<Object?>> were;

    Future<Application> givenTo(
      List<(String, Object)> models,
      String mysql,
      String postgres,
    ) => upgradeAfter(beforeEnv: const {}, () async {
      await alter(mysql, postgres);
      were = await kinds();
      await insertGlobal('admin');
      for (final (type, id) in models) {
        await DB.table('model_has_roles').insert({
          'role_id': 1,
          'model_type': type,
          'model_id': id,
        });
      }
    });

    Future<Set<(String, String)>> held() async => {
      for (final row in await DB.table('model_has_roles').get())
        ('${row['model_type']}', '${row['model_id']}'),
    };

    for (final (what, models, mysql, postgres) in [
      (
        'its collation',
        [('Shop', 1), ('shop', 1)],
        'MODIFY model_type VARCHAR(255) CHARACTER SET utf8mb4 '
            'COLLATE utf8mb4_bin NOT NULL',
        'ALTER COLUMN model_type TYPE VARCHAR(255) COLLATE "C"',
      ),
      (
        'its length',
        [('A' * 300, 1), ('${'A' * 299}B', 1)],
        'MODIFY model_type VARCHAR(400) NOT NULL',
        'ALTER COLUMN model_type TYPE VARCHAR(400)',
      ),
      (
        'a length that fits the primary key only beside a short model key',
        [('A' * 763, 1), ('${'A' * 762}B', 1)],
        'MODIFY model_type VARCHAR(763) NOT NULL, '
            'MODIFY model_id INT UNSIGNED NOT NULL',
        'ALTER COLUMN model_type TYPE VARCHAR(763), '
            'ALTER COLUMN model_id TYPE INTEGER',
      ),
      (
        'the type of the model key',
        [
          ('User', '9b1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d'),
          ('User', '9c1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d'),
        ],
        'MODIFY model_id CHAR(36) NOT NULL',
        'ALTER COLUMN model_id TYPE uuid USING NULL',
      ),
    ]) {
      test(
        what,
        () async {
          final after = await givenTo(models, mysql, postgres);
          await after.run(() async {
            await App.make<Migrator>().run();
            expect(await held(), {
              for (final (type, id) in models) (type, '$id'),
            });
            expect(await kinds(), were);
            expect(
              await DB.table('model_has_roles').where('team_id', 1).count(),
              2,
            );
            expect(
              await indexNames('model_has_roles'),
              containsAll([
                'model_has_roles_model_id_model_type_index',
                'model_has_roles_team_foreign_key_index',
              ]),
            );
          });
        },
        skip: databaseUrl == null
            ? 'SQLite keeps what a column is given'
            : null,
      );
    }

    test(
      'an empty new pivot left with the default columns gets them',
      () async {
        // As 1.36.0 left it on MySQL: the copy refused, the old rows kept.
        final after = await givenTo(
          [('Shop', 1), ('shop', 1)],
          'MODIFY model_type VARCHAR(255) CHARACTER SET utf8mb4 '
              'COLLATE utf8mb4_bin NOT NULL',
          'ALTER COLUMN model_type TYPE VARCHAR(255) COLLATE "C"',
        );
        await after.run(() async {
          final schema = await Schema.builder();
          await schema.table('model_has_roles', (table) {
            table.dropForeign('model_has_roles_role_id_foreign');
            table.dropIndex('model_has_roles_model_id_model_type_index');
          });
          await schema.rename(
            'model_has_roles',
            'model_has_roles_before_teams',
          );
          await schema.create(
            'model_has_roles',
            (table) => CreatePermissionTables.modelHasRoles(
              table,
              team: 'team_id',
              teamDefault: 1,
            ),
          );
          await App.make<Migrator>().run();
          expect(await held(), {('Shop', '1'), ('shop', '1')});
        });
      },
      skip: databaseUrl == null || postgres ? 'MySQL commits each step' : null,
    );

    test(
      'a new pivot filled already is refused while its columns differ, with '
      'the statement that changes them',
      () async {
        // As 1.36.0 left it on MySQL when it stopped after the copy.
        final after = await givenTo(
          const [],
          'MODIFY model_type VARCHAR(400) CHARACTER SET utf8mb4 '
              'COLLATE utf8mb4_bin NOT NULL',
          '',
        );
        await after.run(() async {
          final schema = await Schema.builder();
          await schema.table('model_has_roles', (table) {
            table.dropForeign('model_has_roles_role_id_foreign');
            table.dropIndex('model_has_roles_model_id_model_type_index');
          });
          await schema.rename(
            'model_has_roles',
            'model_has_roles_before_teams',
          );
          await schema.create(
            'model_has_roles',
            (table) => CreatePermissionTables.modelHasRoles(
              table,
              team: 'team_id',
              teamDefault: 1,
            ),
          );
          await DB.table('model_has_roles').insert({
            'role_id': 1,
            'model_type': 'Shop',
            'model_id': 7,
          });
          late String change;
          await expectLater(
            App.make<Migrator>().run(),
            throwsA(
              isA<StateError>().having(
                (e) =>
                    change = RegExp(r'ALTER TABLE \S+ MODIFY .*? NOT NULL')
                        .firstMatch(e.message)![0]!,
                'the statement',
                contains('varchar(400)'),
              ),
            ),
          );
          expect(await schema.hasTable('model_has_roles_before_teams'), isTrue);
          await DB.statement(change);
          await App.make<Migrator>().run();
          expect(await kinds(), were);
          expect(await held(), {('Shop', '7')});
          expect(
            await schema.hasTable('model_has_roles_before_teams'),
            isFalse,
          );
        });
      },
      skip: databaseUrl == null || postgres ? 'MySQL commits each step' : null,
    );

    test(
      'the type of the role key, which its foreign key has to share',
      () async {
        // `increments('id')`, as Laravel and Spatie made it before `id()`.
        final after = await upgradeAfter(beforeEnv: const {}, () async {
          for (final table in ['role_has_permissions', 'model_has_roles']) {
            await DB.statement(
              'ALTER TABLE $table DROP FOREIGN KEY ${table}_role_id_foreign',
            );
            await DB.statement(
              'ALTER TABLE $table MODIFY role_id INT UNSIGNED NOT NULL',
            );
          }
          await DB.statement(
            'ALTER TABLE roles MODIFY id INT UNSIGNED NOT NULL AUTO_INCREMENT',
          );
          for (final table in ['role_has_permissions', 'model_has_roles']) {
            await DB.statement(
              'ALTER TABLE $table ADD CONSTRAINT ${table}_role_id_foreign '
              'FOREIGN KEY (role_id) REFERENCES roles (id) ON DELETE CASCADE',
            );
          }
          await insertGlobal('admin');
          await DB.table('model_has_roles').insert({
            'role_id': 1,
            'model_type': 'User',
            'model_id': 7,
          });
        });
        await after.run(() async {
          await App.make<Migrator>().run();
          expect(await held(), {('User', '7')});
          await DB.table('roles').where('id', 1).delete();
          expect(await held(), isEmpty, reason: 'the foreign key is there');
        });
      },
      skip: databaseUrl == null || postgres ? 'MySQL and MariaDB only' : null,
    );
  });

  test('a global role names index over the beginning of a name only is made '
      'again: it refused two names that begin alike', () async {
    final after = await upgradeAfter(() async {
      final expression = expressionKeys(await serverVersion());
      await DB.statement('DROP INDEX $globalIndex ON roles');
      await DB.statement(
        'CREATE UNIQUE INDEX $globalIndex ON roles '
        '(${expression ? '(CASE WHEN team_id IS NULL THEN 1 END)' : 'global_role'}, '
        'name(5), guard_name)',
      );
    });
    await after.run(() async {
      await App.make<Migrator>().run();
      await insertRole('admin-a');
      await insertRole('admin-b');
      await expectLater(
        insertRole('admin-b'),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
    });
  }, skip: databaseUrl == null || postgres ? 'MySQL and MariaDB only' : null);

  test('an index of the global role names with another collation than the '
      'columns is made again (SQLite)', () async {
    // What the index takes for two names has to be two names to the
    // queries, and the other way round.
    final before = await boot(env: const {});
    await migrate(before);
    late String skipped;
    await before.run(() async {
      final dialect = (await Schema.builder()).grammar.dialect;
      skipped = dialect == SqlDialect.sqlite ? '' : dialect.name;
      if (skipped.isNotEmpty) {
        return;
      }
      await DB.statement('DROP TABLE role_has_permissions');
      await DB.statement('DROP TABLE model_has_roles');
      await DB.statement('DROP TABLE roles');
      await DB.statement(
        'CREATE TABLE roles (id INTEGER PRIMARY KEY AUTOINCREMENT, '
        'team_id INTEGER, name VARCHAR(255) COLLATE NOCASE NOT NULL, '
        'guard_name VARCHAR(255) NOT NULL, created_at DATETIME, '
        'updated_at DATETIME)',
      );
      await DB.statement(
        'CREATE TABLE model_has_roles (role_id INTEGER NOT NULL, '
        'model_type VARCHAR(255) NOT NULL, model_id INTEGER NOT NULL, '
        'PRIMARY KEY (role_id, model_id, model_type))',
      );
      await DB.statement(
        'CREATE UNIQUE INDEX $globalIndex ON roles '
        '(name COLLATE BINARY, guard_name) WHERE team_id IS NULL',
      );
    });
    if (skipped.isNotEmpty) {
      markTestSkipped('SQLite compares by the collation of a column: $skipped');
      return;
    }
    await before.shutdown();
    apps.remove(before);
    final after = await boot(
      tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
    );
    Future<Object?> sql() async => (await DB.select(
      'SELECT rowid AS id, sql FROM sqlite_master WHERE name = ?',
      [globalIndex],
    )).single.toString();
    await after.run(() async {
      await App.make<Migrator>().run();
      await insertRole('admin');
      await expectLater(
        insertRole('Admin'),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
      await insertRole('Admin', team: 1);
      final made = await sql();
      await AddPermissionTeamFields().up(await Schema.builder());
      expect(await sql(), made, reason: 'made again once only');
    });
  });

  test('a second run of the add-teams migration keeps the global role '
      'names index it made: it is not taken for the old one and made '
      'again', () async {
    final after = await upgradeAfter(() async {});
    await after.run(() => App.make<Migrator>().run());
    Future<Object?> identity() async {
      final dialect = (await Schema.builder()).grammar.dialect;
      final rows = switch (dialect) {
        SqlDialect.postgres => await DB.select(
          "SELECT CAST('$globalIndex' AS regclass)"
          '::oid::text AS id',
        ),
        SqlDialect.sqlite => await DB.select(
          'SELECT rowid AS id FROM sqlite_master WHERE name = ?',
          [globalIndex],
        ),
        _ => [
          {'id': 'kept by its columns'},
        ],
      };
      return rows.single['id'];
    }

    await after.run(() async {
      final first = await identity();
      await AddPermissionTeamFields().up(await Schema.builder());
      expect(await identity(), first, reason: 'the same index, never dropped');
    });
  });

  test('tables upgraded to teams keep global role names unique', () async {
    final before = await boot(env: const {});
    await migrate(before);
    await before.run(() async {
      await Role.create('admin');
    });
    await before.shutdown();
    apps.remove(before);
    final after = await boot(
      tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
    );
    await after.run(() async {
      await App.make<Migrator>().run();
      await expectLater(
        insertRole('admin'),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
      await insertRole('admin', team: 1);
      // Run again: the index is kept, not taken for the old one on the
      // name and the guard.
      await AddPermissionTeamFields().up(await Schema.builder());
      expect(await indexNames('roles'), contains(globalIndex));
    });
  });

  test('tables upgraded to teams whose unique index on the name and the '
      "guard bears the global role names index's name: it is the old one, "
      'dropped, and two teams share a role name', () async {
    final before = await boot(env: const {});
    await migrate(before);
    await before.run(
      () => DB.statement(
        'CREATE UNIQUE INDEX $globalIndex '
        'ON roles (name, guard_name)',
      ),
    );
    await before.shutdown();
    apps.remove(before);
    final after = await boot(
      tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
    );
    await after.run(() async {
      await App.make<Migrator>().run();
      await insertRole('admin', team: 1);
      await insertRole('admin', team: 2);
      await insertRole('admin');
      await expectLater(
        insertRole('admin'),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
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
      expect(await version(), isNot(start));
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

  test('permission:assign and permission:revoke write in the team they '
      'looked the role up in', () async {
    final app = await migrated();
    late Object id;
    await app.run(() async {
      await Role.create('agent', team: 3);
      id = (await member('Ana')).key!;
    });
    // Code of the application that runs once the role is read, a listener of
    // its queries here, leaves another team behind.
    Future<int?> run(String command, [StringBuffer? err]) =>
        IOOverrides.runZoned(
          () => DartisanRunner(
            () => builder(
              {'PERMISSION_TEAMS': 'true', 'LOG_LEVEL': 'error'},
              const [CreatePermissionTables()],
            ).withProviders([_TeamSwitch()]).create(),
            commands: permissionCommands,
          ).run([command, '$id', 'agent', '--team=3']),
          stderr: err == null ? null : () => _Capture(err),
        );
    Future<List<Object?>> teams() => app.run(
      () async => [
        for (final row in await rows('model_has_roles')) row['team_id'],
      ],
    );
    expect(await run('permission:assign'), 0);
    expect(await teams(), [3]);
    final err = StringBuffer();
    expect(await run('permission:revoke', err), 0, reason: '$err');
    expect(await teams(), isEmpty);
    expect(await run('permission:revoke', err), 1);
    expect('$err', contains('in team 3'));
  });

  test('the add-teams migration that an assignment made meanwhile stops '
      'half way does not say that nothing was changed (SQLite)', () async {
    final before = await boot(env: const {});
    final sqlite = await before.run(
      () async => (await Schema.builder()).grammar.dialect == SqlDialect.sqlite,
    );
    if (!sqlite) {
      markTestSkipped('the write between the two checks is timed for SQLite');
      return;
    }
    await migrate(before);
    late int writer;
    await before.run(() async {
      final schema = await Schema.builder();
      writer = (await Role.create('writer')).id;
      // As a run left it that stopped before the copy.
      await schema.rename('model_has_roles', 'model_has_roles_before_teams');
      await schema.table(
        'model_has_roles_before_teams',
        (table) => table.dropIndex('model_has_roles_model_id_model_type_index'),
      );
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
    });
    await before.shutdown();
    apps.remove(before);
    final after = await boot(
      tables: const [CreatePermissionTables(), AddPermissionTeamFields()],
    );
    await after.run(() async {
      Future<void>? written;
      final stop = DB.listen((query) {
        // The first change of `roles`, after the first check of the pivots.
        if (written == null && query.sql.startsWith('ALTER TABLE "roles"')) {
          written = DB.table('model_has_roles').insert({
            'role_id': writer,
            'model_type': r'App\Models\User',
            'model_id': 8,
            'team_id': 2,
          });
        }
      });
      try {
        await expectLater(
          App.make<Migrator>().run(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('has been written to'),
                contains('No assignment was lost'),
                isNot(contains('Nothing was changed')),
              ),
            ),
          ),
        );
      } finally {
        stop();
      }
      await written;
      final schema = await Schema.builder();
      expect(await schema.hasColumn('roles', 'team_id'), isTrue);
      expect(await DB.table('model_has_roles_before_teams').count(), 1);
      // What the message says to do, and the next run goes on from there.
      await DB.table('model_has_roles').insert({
        'role_id': writer,
        'model_type': r'App\Models\User',
        'model_id': 7,
        'team_id': 1,
      });
      await DB.table('model_has_roles_before_teams').delete();
      await App.make<Migrator>().run();
      expect(await schema.hasTable('model_has_roles_before_teams'), isFalse);
      expect(await DB.table('model_has_roles').count(), 2);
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

/// Sets another team once a role was read, as code of an application may.
final class _TeamSwitch extends ServiceProvider {
  @override
  void boot(Container container) {
    container.make<DatabaseManager>().listen((query) {
      if (query.sql.startsWith('SELECT') && query.sql.contains('roles')) {
        setPermissionsTeamId(9);
      }
    });
  }
}
