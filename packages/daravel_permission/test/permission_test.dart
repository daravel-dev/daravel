import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_permission/commands.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

final class User extends Model with AuthenticatableModel, HasRoles {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name'],
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  int get id => getAttr<num>('id').toInt();
}

/// A model on another guard (an admin panel's `admin` guard).
final class Admin extends Model with AuthenticatableModel, HasRoles {
  static final ModelDefinition<Admin> definition = ModelDefinition<Admin>(
    table: 'users',
    factory: Admin.new,
    fillable: ['name'],
  );

  @override
  ModelDefinition<Admin> get modelDefinition => Admin.definition;

  @override
  String get guardName => 'admin';
}

/// A user of the same table that is soft deleted.
final class SoftUser extends Model with AuthenticatableModel, HasRoles {
  static final ModelDefinition<SoftUser> definition = ModelDefinition<SoftUser>(
    table: 'users',
    factory: SoftUser.new,
    fillable: ['name'],
    softDeletes: true,
  );

  @override
  ModelDefinition<SoftUser> get modelDefinition => SoftUser.definition;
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
    table.softDeletes();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('users');
}

/// SQLite always; PostgreSQL and MySQL / MariaDB with `DARAVEL_TEST_PG` and
/// `DARAVEL_TEST_MYSQL` (composite keys, cascades and insert-or-ignore on
/// every dialect).
void main() {
  group('sqlite', permissionTests);
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  if (pg != null && pg.isNotEmpty) {
    group('pgsql', () => permissionTests(databaseUrl: pg), tags: 'integration');
  }
  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (mysql != null && mysql.isNotEmpty) {
    group(
      'mysql',
      () => permissionTests(databaseUrl: mysql),
      tags: 'integration',
    );
  }
}

void permissionTests({String? databaseUrl}) {
  late Directory dir;
  final apps = <Application>[];

  Future<Application> boot({
    Map<String, String> env = const {},
    CoordinatorChannel? coordinator,
  }) async {
    final app = Application.configure(basePath: dir.path)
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
        .withMigrations(const [CreateUsers(), CreatePermissionTables()])
        .withAuth((auth) {
          auth.register(
            'token',
            ClosureGuard<User>(
              name: 'token',
              resolver: (request) async {
                final token = request.bearerToken();
                return token == null
                    ? null
                    : User.definition.query().find(int.parse(token));
              },
            ),
          );
        })
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/admin', (_) => {'ok': true}).middleware(const [
              'role:admin|editor',
            ]);
            router.get('/publish', (_) => {'ok': true}).middleware(const [
              'permission:posts.publish',
            ]);
            router.get('/either', (_) => {'ok': true}).middleware(const [
              'role_or_permission:admin|posts.edit',
            ]);
          },
        )
        .create();
    if (coordinator != null) {
      app.coordinator = coordinator;
    }
    await app.boot();
    apps.add(app);
    return app;
  }

  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_perm_'));

  tearDown(() async {
    for (final app in apps) {
      await app.shutdown();
    }
    apps.clear();
    Clock.restore();
    dir.deleteSync(recursive: true);
  });

  const tables = [
    'role_has_permissions',
    'model_has_roles',
    'model_has_permissions',
    'roles',
    'permissions',
    'users',
  ];

  /// No permission tables: a new SQLite file has none, a server database
  /// (shared between tests and runs) has them dropped.
  Future<void> dropTables(Application app) => app.run(() async {
    if (databaseUrl != null) {
      final schema = await Schema.builder();
      for (final table in tables) {
        await schema.dropIfExists(table);
      }
    }
  });

  /// Fresh tables (a server database is shared between runs).
  Future<void> migrate(Application app) => app.run(() async {
    if (databaseUrl != null) {
      await dropTables(app);
      final schema = await Schema.builder();
      if (await schema.hasTable('migrations')) {
        await DB.table('migrations').whereIn('migration', [
          const CreateUsers().name,
          const CreatePermissionTables().name,
        ]).delete();
      }
    }
    await App.make<Migrator>().run();
  });

  Future<Application> migrated([Map<String, String> env = const {}]) async {
    final app = await boot(env: env);
    await migrate(app);
    return app;
  }

  /// Shuts [app] down, for a test that boots another one afterwards: the
  /// SQLite file goes, and [migrate] drops a server's tables.
  Future<void> discard(Application app) async {
    await app.shutdown();
    apps.remove(app);
    final file = File('${dir.path}/app.sqlite');
    if (file.existsSync()) {
      file.deleteSync();
    }
  }

  /// A database that cannot be reached, on the driver under test.
  Map<String, String> unreachable() => databaseUrl == null
      ? {'DB_DATABASE': '${dir.path}/missing/dir/app.sqlite'}
      : {'DB_URL': Uri.parse(databaseUrl).replace(port: 1).toString()};

  Future<User> user(String name) =>
      User.definition.query().create({'name': name});

  test('roles and permissions, as spatie/laravel-permission', () async {
    final app = await migrated();
    await app.run(() async {
      final writer = await Role.create('writer');
      expect(writer.guardName, 'web');
      await Permission.create('posts.edit');
      await Permission.create('posts.publish');
      await writer.givePermissionTo('posts.edit');

      final ana = await user('Ana');
      await ana.assignRole('writer');
      await ana.givePermissionTo('posts.publish');

      expect(await ana.hasRole('writer'), isTrue);
      expect(await ana.hasRole('admin|writer'), isTrue);
      expect(await ana.hasAllRoles(['writer', 'admin']), isFalse);
      expect(await ana.getRoleNames(), ['writer']);
      expect(
        await ana.hasPermissionTo('posts.edit'),
        isTrue,
        reason: 'via role',
      );
      expect(
        await ana.hasPermissionTo('posts.publish'),
        isTrue,
        reason: 'direct',
      );
      expect(await ana.hasDirectPermission('posts.edit'), isFalse);
      expect(await ana.getAllPermissions(), ['posts.edit', 'posts.publish']);

      await expectLater(
        ana.hasPermissionTo('posts.fly'),
        throwsA(
          isA<PermissionDoesNotExist>().having(
            (e) => e.message,
            'message',
            'There is no permission named `posts.fly` for guard `web`.',
          ),
        ),
      );
      expect(await ana.checkPermissionTo('posts.fly'), isFalse);
      await expectLater(
        Role.create('writer'),
        throwsA(
          isA<RoleAlreadyExists>().having(
            (e) => e.message,
            'message',
            'A role `writer` already exists for guard `web`.',
          ),
        ),
      );
      await expectLater(
        ana.assignRole('ghost'),
        throwsA(
          isA<RoleDoesNotExist>().having(
            (e) => e.message,
            'message',
            'There is no role named `ghost` for guard `web`.',
          ),
        ),
      );

      // Rows as Laravel writes them.
      final row = await DB.table('model_has_roles').first();
      expect(row!['model_type'], r'App\Models\User');
      expect('${row['model_id']}', '${ana.id}');
    });
  });

  test('a permission is given by its id too', () async {
    final app = await migrated();
    await app.run(() async {
      final edit = await Permission.create('posts.edit');
      final publish = await Permission.create('posts.publish');
      final other = await Permission.create('posts.edit', guard: 'admin');
      final writer = await Role.create('writer');
      await writer.givePermissionTo([edit.id, 'posts.publish']);
      expect(await writer.permissionNames(), ['posts.edit', 'posts.publish']);
      await writer.syncPermissions(publish.id);
      expect(await writer.permissionNames(), ['posts.publish']);
      final ana = await user('Ana');
      await ana.givePermissionTo(edit.id);
      expect(await ana.hasDirectPermission('posts.edit'), isTrue);
      await ana.revokePermissionTo([edit.id]);
      expect(await ana.hasDirectPermission('posts.edit'), isFalse);
      for (final id in [other.id, 99]) {
        await expectLater(
          ana.givePermissionTo(id),
          throwsA(
            isA<PermissionDoesNotExist>().having(
              (e) => e.message,
              'message',
              'There is no [permission] with ID `$id` for guard `web`.',
            ),
          ),
        );
      }
      // Unlike in Spatie, a name that no permission has is no error here.
      expect(await ana.hasDirectPermission('ghost'), isFalse);
      expect(await writer.hasPermissionTo('ghost'), isFalse);
    });
  });

  test('assigning and syncing twice leaves one row each', () async {
    final app = await migrated();
    await app.run(() async {
      await Role.create('a');
      await Role.create('b');
      final bo = await user('Bo');
      await bo.assignRole(['a', 'b']);
      await bo.assignRole('a');
      await bo.syncRoles(['a', 'b']);
      await bo.syncRoles(['a', 'b']);
      expect(await DB.table('model_has_roles').count(), 2);
      await bo.syncRoles('b');
      expect(await bo.getRoleNames(), ['b']);
      await bo.removeRole('b');
      expect(await bo.getRoleNames(), isEmpty);
    });
  });

  test('guards keep their own roles', () async {
    final app = await migrated();
    await app.run(() async {
      await Role.create('admin');
      final adminRole = await Role.create('admin', guard: 'admin');
      final cy = await user('Cy');
      await cy.assignRole('admin');
      final panel = (await Admin.definition.query().find(cy.id))!;
      expect(await panel.hasRole('admin'), isFalse, reason: 'web role only');
      // A Role object of another guard is not the same role, whatever its
      // name (Spatie compares Role objects by key).
      expect(await cy.hasRole(adminRole), isFalse, reason: 'admin guard');
      expect(await cy.hasRole('admin'), isTrue);
      await panel.assignRole(adminRole);
      expect(await panel.hasRole('admin'), isTrue);
      expect(await panel.hasRole(adminRole), isTrue);
      await expectLater(
        cy.assignRole(adminRole),
        throwsA(
          isA<GuardDoesNotMatch>().having(
            (e) => e.message,
            'message',
            'The given role or permission should use guard `web` instead of '
                '`admin`.',
          ),
        ),
      );
    });
  });

  group('the default guard (#727)', () {
    test('an unset or empty PERMISSION_GUARD is web, whatever AUTH_GUARD '
        'is', () async {
      for (final env in [
        {'AUTH_GUARD': 'jwt'},
        {'AUTH_GUARD': 'jwt', 'PERMISSION_GUARD': ''},
      ]) {
        final app = await migrated(env);
        await app.run(() async {
          expect(PermissionRegistrar.current.config.guard, 'web');
          expect((await Role.create('writer')).guardName, 'web');
          await Role.create('jwt-only', guard: 'jwt');
          final ana = await user('Ana');
          expect(ana.guardName, 'web');
          await ana.assignRole('writer');
          expect(await ana.hasRole('writer'), isTrue);
          await expectLater(
            ana.assignRole('jwt-only'),
            throwsA(isA<RoleDoesNotExist>()),
          );
        });
        await discard(app);
      }
      expect(PermissionConfig.fromEnv(Env.fromMap(const {})).guard, 'web');
    });

    test('an explicit PERMISSION_GUARD wins', () async {
      final app = await migrated({'PERMISSION_GUARD': 'jwt'});
      await app.run(() async {
        expect(PermissionRegistrar.current.config.guard, 'jwt');
        expect((await Role.create('writer')).guardName, 'jwt');
      });
    });
  });

  test('CACHE_STORE=database: a role given in a transaction inside '
      'refreshDatabase does not wait for itself', () async {
    final app = await boot(env: {'CACHE_STORE': 'database'});
    await migrate(app);
    await app.run(() async {
      final schema = await Schema.builder();
      if (!await schema.hasTable('cache')) {
        await const CreateCacheTable().up(schema);
      }
      await DB.manager
          .rollbackAfter(() async {
            final user = await User.definition.query().create({'name': 'Ann'});
            await Role.findOrCreate('editor');
            Future<Object?> version() =>
                Cache.store().get('daravel_permission:version');
            final before = await version();
            await DB.transaction(() => user.assignRole(['editor']));
            // The other servers hear of the change by this.
            expect(await version(), isNot(before));
            expect(await user.hasRole('editor'), isTrue);
          })
          .timeout(const Duration(seconds: 10));
    });
  });

  group('the guard check (#727)', () {
    const check = {'PERMISSION_GUARD': 'web', 'PERMISSION_GUARD_CHECK': 'true'};

    List<String> warnings(MemoryHandler spy) => [
      for (final record in spy.matching(LogLevel.warning, 'Permission:'))
        record.message,
    ];

    /// The warnings once the check an entry point started (never awaited
    /// by it) is done: [expected] of them, or what came within 2 s.
    Future<List<String>> settled(MemoryHandler spy, [int expected = 0]) async {
      for (var i = 0; i < 200 && warnings(spy).length < expected; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      // Time for one too many to show.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      return warnings(spy);
    }

    String roles(int n, String found, {String? set}) =>
        "Permission: $n role${n == 1 ? ' exists' : 's exist'}, none for "
        "guard 'web' (found: $found). "
        '${set == null ? 'Set PERMISSION_GUARD to the guard_name your roles use' : 'Set PERMISSION_GUARD=$set'}'
        ', or every role check of this guard fails.';

    test('roles only for another guard: one warning naming it', () async {
      final app = await migrated(check);
      await app.run(() async {
        final spy = Log.spy();
        await Role.create('admin', guard: 'jwt');
        await Role.create('editor', guard: 'jwt');
        await Permission.create('posts.edit', guard: 'jwt');
        final ana = await user('Ana');
        expect(await ana.hasRole('admin'), isFalse);
        expect(await ana.hasRole('editor'), isFalse);
        await expectLater(
          ana.assignRole('admin'),
          throwsA(isA<RoleDoesNotExist>()),
        );
        expect(await settled(spy, 2), [
          roles(2, "'jwt'"),
          "Permission: 1 permission exists, none for guard 'web' "
              "(found: 'jwt'). Set PERMISSION_GUARD to the guard_name your "
              'permissions use, or every permission check of this guard '
              'fails.',
        ]);
      });
    });

    test('concurrent first checks run it once', () async {
      final app = await migrated(check);
      await app.run(() async {
        final spy = Log.spy();
        await Role.create('admin', guard: 'jwt');
        final people = [
          for (final name in ['A', 'B', 'C']) await user(name),
        ];
        await Future.wait([
          for (final person in people) person.hasRole('admin'),
          PermissionRegistrar.current.checkGuard(),
          PermissionRegistrar.current.checkGuard(),
        ]);
        expect(await settled(spy, 1), [roles(1, "'jwt'")]);
      });
    });

    test('a role or permission lookup that fails starts it too', () async {
      for (final give in <Future<void> Function(User)>[
        (ana) => ana.assignRole('admin'),
        (ana) => ana.givePermissionTo('posts.edit'),
      ]) {
        final app = await migrated(check);
        await app.run(() async {
          final spy = Log.spy();
          await Role.create('admin', guard: 'jwt');
          await Permission.create('posts.edit', guard: 'jwt');
          await expectLater(give(await user('Ana')), throwsException);
          expect(await settled(spy, 2), hasLength(2));
        });
        await discard(app);
      }
    });

    test('checks and lookups of another guard do not start it', () async {
      final app = await migrated(check);
      await app.run(() async {
        final spy = Log.spy();
        await Role.create('admin', guard: 'jwt');
        final cy = await user('Cy');
        final panel = (await Admin.definition.query().find(cy.id))!;
        expect(await panel.hasRole('admin'), isFalse);
        await expectLater(
          Role.findByName('ghost', guard: 'admin'),
          throwsA(isA<RoleDoesNotExist>()),
        );
        await expectLater(
          Permission.findByName('ghost', guard: 'admin'),
          throwsA(isA<PermissionDoesNotExist>()),
        );
        expect(await settled(spy), isEmpty);
        await PermissionRegistrar.current.checkGuard();
        expect(warnings(spy), [roles(1, "'jwt'")]);
      });
    });

    test('a check never waits for it, also inside a transaction', () async {
      final app = await migrated(check);
      await app.run(() async {
        final spy = Log.spy();
        await Role.create('admin', guard: 'jwt');
        final ana = await user('Ana');
        final bo = await user('Bo');
        final clock = Stopwatch()..start();
        await Future.wait([
          bo.hasRole('admin'),
          DB.transaction(() async {
            expect(await ana.hasRole('admin'), isFalse);
            await Future<void>.delayed(const Duration(milliseconds: 50));
            expect(await ana.hasRole('editor'), isFalse);
          }),
          DB.transaction(() async {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            expect(await bo.hasRole('editor'), isFalse);
          }),
        ]);
        expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
        expect(await settled(spy, 1), [roles(1, "'jwt'")]);
      });
    });

    test('a check inside a transaction does not run it there', () async {
      final app = await migrated(check);
      await app.run(() async {
        final spy = Log.spy();
        await Role.create('admin', guard: 'jwt');
        final ana = await user('Ana');
        await expectLater(
          DB.transaction(() async {
            // A `web` role only this transaction sees, then rolled back.
            await DB.table('roles').insert({
              'name': 'admin',
              'guard_name': 'web',
            });
            expect(await ana.hasRole('admin'), isFalse);
            throw StateError('roll back');
          }),
          throwsStateError,
        );
        expect(await settled(spy), isEmpty, reason: 'not started there');
        expect(await ana.hasRole('admin'), isFalse);
        expect(await settled(spy, 1), [roles(1, "'jwt'")]);
      });
    });

    test('checkGuard called inside a transaction runs outside it', () async {
      final app = await migrated(check);
      await app.run(() async {
        final spy = Log.spy();
        await Role.create('admin', guard: 'jwt');
        late Future<void> started;
        await expectLater(
          DB.transaction(() async {
            await DB.table('roles').insert({
              'name': 'admin',
              'guard_name': 'web',
            });
            // Not awaited here: it waits for this transaction to end.
            started = PermissionRegistrar.current.checkGuard();
            await Future<void>.delayed(const Duration(milliseconds: 50));
            throw StateError('roll back');
          }),
          throwsStateError,
        );
        await started;
        expect(warnings(spy), [roles(1, "'jwt'")]);
      });
    });

    test('a failed check is tried again when the wall clock was set back '
        'meanwhile', () async {
      final app = await boot(env: check);
      var wall = DateTime.utc(2026, 12, 14, 9);
      await dropTables(app);
      await app.run(() async {
        app.container.instance<PermissionRegistrar>(
          PermissionRegistrar(
            PermissionRegistrar.current.config,
            () => App.make<CacheManager>().store(),
            wallClock: () => wall,
          ),
        );
        await PermissionRegistrar.current.checkGuard(); // no tables yet
      });
      await migrate(app);
      await app.run(() async {
        final spy = Log.spy();
        await Role.create('admin', guard: 'jwt');
        wall = wall.subtract(const Duration(hours: 1));
        expect(await (await user('Ana')).hasRole('admin'), isFalse);
        expect(await settled(spy, 1), [roles(1, "'jwt'")]);
      });
    });

    test('a failed check is tried again, a minute later at most', () async {
      final app = await boot(env: check);
      // The retry measures the wall clock, not Clock: frozen here, it must
      // not stop it.
      var wall = DateTime.utc(2026, 12, 14, 9);
      Clock.travelTo(DateTime.utc(2026, 1, 1));
      await dropTables(app);
      await app.run(() async {
        app.container.instance<PermissionRegistrar>(
          PermissionRegistrar(
            PermissionRegistrar.current.config,
            () => App.make<CacheManager>().store(),
            wallClock: () => wall,
          ),
        );
        final spy = Log.spy();
        await PermissionRegistrar.current.checkGuard(); // no tables yet
        expect(
          spy.matching(LogLevel.debug, 'Permission: the guard check'),
          hasLength(1),
        );
      });
      await migrate(app);
      await app.run(() async {
        final spy = Log.spy();
        await Role.create('admin', guard: 'jwt');
        final ana = await user('Ana');
        wall = wall.add(const Duration(seconds: 59));
        expect(await ana.hasRole('admin'), isFalse);
        expect(await settled(spy), isEmpty, reason: 'within the minute');
        wall = wall.add(const Duration(seconds: 2));
        expect(await ana.hasRole('editor'), isFalse);
        expect(await settled(spy, 1), [roles(1, "'jwt'")]);
      });
    });

    test(
      'a guard found that is AUTH_GUARD is named as the one to set',
      () async {
        for (final (guards, found) in [
          (['jwt'], "'jwt', which is AUTH_GUARD"),
          (['api', 'jwt'], "'api', 'jwt', of which 'jwt' is AUTH_GUARD"),
        ]) {
          final app = await migrated({...check, 'AUTH_GUARD': 'jwt'});
          await app.run(() async {
            final spy = Log.spy();
            for (final guard in guards) {
              await Role.create('admin', guard: guard);
            }
            await PermissionRegistrar.current.checkGuard();
            expect(warnings(spy), [roles(guards.length, found, set: 'jwt')]);
          });
          await discard(app);
        }
      },
    );

    test('at most ten guards are named', () async {
      final app = await migrated(check);
      await app.run(() async {
        final spy = Log.spy();
        for (var i = 0; i < 12; i++) {
          await DB.table('roles').insert({
            'name': 'r',
            'guard_name': 'g${i.toString().padLeft(2, '0')}',
          });
        }
        await PermissionRegistrar.current.checkGuard();
        expect(warnings(spy), [
          "Permission: at least 11 roles exist, none for guard 'web' "
              "(found: 'g00', 'g01', 'g02', 'g03', 'g04', 'g05', 'g06', "
              "'g07', 'g08', 'g09', and more). Set PERMISSION_GUARD to the "
              'guard_name your roles use, or every role check of this guard '
              'fails.',
        ]);
      });
    });

    test('the configured guard is found past the eleventh guard', () async {
      final app = await migrated(check);
      await app.run(() async {
        final spy = Log.spy();
        for (var i = 0; i < 11; i++) {
          await DB.table('roles').insert({'name': 'r', 'guard_name': 'a$i'});
        }
        await Role.create('admin'); // `web`, after every `a…` in order
        await PermissionRegistrar.current.checkGuard();
        expect(warnings(spy), isEmpty);
      });
    });

    test('guard names are quoted, escaped and cut', () async {
      final app = await migrated(check);
      await app.run(() async {
        final spy = Log.spy();
        for (final guard in [
          '',
          'a\\b\u0085\u2028\u202a\u202e\u2066\u2069',
          "it's\n\x1b[31m",
          'x' * 80,
        ]) {
          await DB.table('roles').insert({'name': 'r', 'guard_name': guard});
        }
        await PermissionRegistrar.current.checkGuard();
        expect(warnings(spy), [
          roles(
            4,
            r"'', 'a\\b\x85\u{2028}\u{202a}\u{202e}\u{2066}\u{2069}', "
            r"'it\'s\n\x1b[31m', "
            "'${'x' * 64}...'",
          ),
        ]);
      });
    });

    test('roles for the configured guard: no warning', () async {
      final app = await migrated(check);
      await app.run(() async {
        final spy = Log.spy();
        await Role.create('admin', guard: 'jwt');
        await Role.create('admin');
        await Permission.create('posts.edit');
        final ana = await user('Ana');
        expect(await ana.hasRole('admin'), isFalse);
        expect(await ana.checkPermissionTo('posts.edit'), isFalse);
        await PermissionRegistrar.current.checkGuard();
        expect(warnings(spy), isEmpty);
      });
    });

    test('empty tables: no warning', () async {
      final app = await migrated(check);
      await app.run(() async {
        final spy = Log.spy();
        await PermissionRegistrar.current.checkGuard();
        expect(await (await user('Ana')).hasRole('admin'), isFalse);
        expect(warnings(spy), isEmpty);
      });
    });

    test('no tables yet, or no database: no error, no warning', () async {
      for (final (env, drop) in [
        (check, true),
        ({...check, ...unreachable()}, false),
      ]) {
        final app = await boot(env: env);
        if (drop) {
          await dropTables(app);
        }
        await app.run(() async {
          final spy = Log.spy();
          await PermissionRegistrar.current.checkGuard();
          expect(warnings(spy), isEmpty);
          expect(
            spy.matching(LogLevel.debug, 'Permission: the guard check'),
            hasLength(1),
          );
        });
      }
    });

    test('off in testing unless PERMISSION_GUARD_CHECK says so', () async {
      final app = await migrated(const {'PERMISSION_GUARD': 'web'});
      await app.run(() async {
        expect(PermissionRegistrar.current.config.guardCheck, isFalse);
        final spy = Log.spy();
        await Role.create('admin', guard: 'jwt');
        expect(await (await user('Ana')).hasRole('admin'), isFalse);
        await PermissionRegistrar.current.checkGuard();
        expect(warnings(spy), isEmpty);
      });
      expect(
        PermissionConfig.fromEnv(Env.fromMap(const {'APP_ENV': 'production'}))
            .guardCheck,
        isTrue,
      );
      expect(const PermissionConfig().guardCheck, isTrue);
    });

    test('a lookup with a guard needs no permission registrar', () async {
      // No withPermissions(): no PermissionRegistrar is bound.
      final app = Application.configure(basePath: dir.path)
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .withEnv({
            'APP_ENV': 'testing',
            if (databaseUrl == null)
              'DB_DATABASE': '${dir.path}/app.sqlite'
            else
              'DB_URL': databaseUrl,
          })
          .withMigrations(const [CreatePermissionTables()])
          .create();
      await app.boot();
      apps.add(app);
      await migrate(app);
      await app.run(() async {
        await expectLater(
          Role.findByName('ghost', guard: 'web'),
          throwsA(isA<RoleDoesNotExist>()),
        );
        await expectLater(
          Role.findById(1, guard: 'web'),
          throwsA(isA<RoleDoesNotExist>()),
        );
        await expectLater(
          Permission.findByName('ghost', guard: 'web'),
          throwsA(isA<PermissionDoesNotExist>()),
        );
      });
    });
  });

  test('a deleted model is given nothing, which the next one with its key '
      'would hold', () async {
    final app = await migrated();
    await app.run(() async {
      await Role.create('admin');
      await Permission.create('x');
      final di = await user('Di');
      await di.delete();
      for (final give in [
        () => di.assignRole('admin'),
        () => di.syncRoles('admin'),
        () => di.givePermissionTo('x'),
        () => di.syncPermissions('x'),
      ]) {
        await expectLater(give(), throwsA(isA<ModelNotFoundException>()));
      }
      expect(await DB.table('model_has_roles').count(), 0);
      expect(await DB.table('model_has_permissions').count(), 0);
      await di.syncRoles(const <Object>[]);

      // One made by hand for a row that is there is no deleted one.
      final bo = await user('Bo');
      await (User()..setAttr('id', bo.id)).assignRole('admin');
      expect(await bo.getRoleNames(), ['admin']);
    });
  });

  test('a deleted role takes its assignments with it', () async {
    final app = await migrated();
    await app.run(() async {
      final temp = await Role.create('temp');
      await Permission.create('x');
      await temp.givePermissionTo('x');
      final di = await user('Di');
      await di.assignRole(temp);
      await temp.delete();
      expect(await di.getRoleNames(), isEmpty);
      expect(await DB.table('role_has_permissions').count(), 0);
    });
  });

  test(
    'a role or permission that is not deleted keeps its assignments',
    () async {
      final app = await migrated();
      await app.run(() async {
        final keep = await Role.create('keep');
        final x = await Permission.create('x');
        await keep.givePermissionTo('x');
        final di = await user('Di');
        await di.assignRole(keep);
        await di.givePermissionTo('x');

        final ghostRole = Role()..setAttr('id', keep.id);
        expect(await ghostRole.delete(), isFalse);
        final ghostPermission = Permission()..setAttr('id', x.id);
        expect(await ghostPermission.delete(), isFalse);
        expect(await DB.table('role_has_permissions').count(), 1);
        expect(await DB.table('model_has_roles').count(), 1);
        expect(await DB.table('model_has_permissions').count(), 1);
      });
    },
  );

  test('forceDelete() of a role or permission is its delete()', () async {
    final app = await migrated();
    await app.run(() async {
      if (databaseUrl == null) {
        // The clean-up itself, not the cascades, is under test.
        await DB.statement('PRAGMA foreign_keys = OFF');
      }
      final temp = await Role.create('temp');
      final edit = await Permission.create('edit');
      await temp.givePermissionTo('edit');
      final di = await user('Di');
      await di.assignRole(temp);
      await di.givePermissionTo('edit');

      expect(await temp.forceDelete(), isTrue);
      expect(await edit.forceDelete(), isTrue);
      for (final table in [
        'role_has_permissions',
        'model_has_roles',
        'model_has_permissions',
      ]) {
        expect(await DB.table(table).count(), 0, reason: table);
      }
    });
  });

  test('a clock that is set back keeps no role that was taken away', () async {
    final app = await migrated();
    var now = DateTime.utc(2026, 12, 14, 9);
    void to(DateTime time) => Clock.travelTo(now = time);
    to(now);
    await app.run(() async {
      final store = CacheRepository(MemoryStore());
      PermissionRegistrar server() => PermissionRegistrar(
        PermissionRegistrar.current.config,
        () => store,
        wallClock: () => now,
      );
      final other = server();
      app.container.instance<PermissionRegistrar>(server());
      final ana = await user('Ana');
      await Role.create('admin');
      await Role.create('editor');
      await ana.assignRole(['admin', 'editor']);
      expect(await ana.getRoleNames(), ['admin', 'editor']);
      final admin = (await Role.findByName('admin')).id;

      // Another server takes it away, and says so.
      to(now.subtract(const Duration(hours: 1)));
      await DB.table('model_has_roles').where('role_id', admin).delete();
      await other.forgetCachedPermissions();
      expect(await ana.getRoleNames(), ['editor']);

      // Laravel does, and tells nobody: PERMISSION_CACHE_TTL is the bound.
      to(now.subtract(const Duration(hours: 1)));
      await DB.table('model_has_roles').delete();
      expect(await ana.getRoleNames(), isEmpty);
    });
  });

  test('a role or permission whose key was changed and not saved clears '
      'the assignments of the row it deletes', () async {
    final app = await migrated();
    await app.run(() async {
      if (databaseUrl == null) {
        // The clean-up itself, not the cascades, is under test.
        await DB.statement('PRAGMA foreign_keys = OFF');
      }
      final temp = await Role.create('temp');
      final keep = await Role.create('keep');
      await Permission.create('x');
      final y = await Permission.create('y');
      final z = await Permission.create('z');
      await temp.givePermissionTo('x');
      await keep.givePermissionTo(['x', 'y', 'z']);
      final di = await user('Di');
      await di.assignRole(temp);
      await di.assignRole(keep);
      await di.givePermissionTo('y');
      await di.givePermissionTo('z');
      final tempId = temp.id;
      final yId = y.id;

      temp.setAttr('id', keep.id);
      await temp.delete();
      expect(await DB.table('roles').where('id', tempId).first(), isNull);
      expect(await di.getRoleNames(), ['keep']);
      expect(
        await DB.table('model_has_roles').where('role_id', tempId).count(),
        0,
      );
      expect(
        await DB.table('model_has_roles').where('role_id', keep.id).count(),
        1,
      );
      expect(
        await DB
            .table('role_has_permissions')
            .where('role_id', keep.id)
            .count(),
        3,
      );
      expect(
        await DB.table('role_has_permissions').where('role_id', tempId).count(),
        0,
      );

      y.setAttr('id', z.id);
      await y.delete();
      expect(await DB.table('permissions').where('id', yId).first(), isNull);
      expect(
        await DB
            .table('model_has_permissions')
            .where('permission_id', z.id)
            .count(),
        1,
      );
      expect(
        await DB
            .table('model_has_permissions')
            .where('permission_id', yId)
            .count(),
        0,
      );
      expect(
        await DB
            .table('role_has_permissions')
            .where('permission_id', yId)
            .count(),
        0,
      );
      expect(
        await DB
            .table('role_has_permissions')
            .where('permission_id', z.id)
            .count(),
        1,
      );
    });
  });

  test('wildcards, as Spatie with enable_wildcard_permission', () async {
    final app = await migrated({'PERMISSION_WILDCARD': 'true'});
    await app.run(() async {
      final editor = await Role.create('editor');
      await Permission.create('posts.*');
      await Permission.create('reports.view,export');
      await editor.givePermissionTo(['posts.*', 'reports.view,export']);
      final ed = await user('Ed');
      await ed.assignRole('editor');
      expect(await ed.hasPermissionTo('posts.edit'), isTrue);
      expect(await ed.hasPermissionTo('posts.edit.own'), isTrue);
      expect(await ed.hasPermissionTo('reports.export'), isTrue);
      expect(await ed.hasPermissionTo('reports.delete'), isFalse);
      expect(await ed.hasPermissionTo('users.delete'), isFalse);
    });
  });

  test('the gate and the middleware see database permissions', () async {
    final app = await migrated({'PERMISSION_SUPER_ADMIN_ROLE': 'root'});
    late User fay;
    late User gil;
    late User root;
    await app.run(() async {
      await Role.create('editor');
      await Role.create('root');
      await Permission.create('posts.edit');
      await Permission.create('posts.publish');
      fay = await user('Fay');
      await fay.assignRole('editor');
      await fay.givePermissionTo('posts.edit');
      gil = await user('Gil');
      root = await user('Root');
      await root.assignRole('root');
      expect(
        await App.make<AuthorizationGate>().forUser(fay).allows('posts.edit'),
        isTrue,
      );
      expect(
        await App.make<AuthorizationGate>()
            .forUser(root)
            .allows('anything.at.all'),
        isTrue,
        reason: 'super admin',
      );
    });

    /// `<status> <message>`.
    Future<String> get(String path, User? as) async {
      final response = await app.handle(
        Request.fake(
          path: path,
          headers: {if (as != null) 'authorization': 'Bearer ${as.id}'},
        ),
      );
      final body = jsonDecode(await response.bodyText()) as Map;
      return '${response.status} ${body['message'] ?? 'ok'}';
    }

    expect(await get('/admin', fay), '200 ok');
    expect(await get('/admin', gil), '403 User does not have the right roles.');
    expect(await get('/admin', null), '403 User is not logged in.');
    expect(
      await get('/publish', fay),
      '403 User does not have the right permissions.',
    );
    expect(await get('/publish', root), '200 ok', reason: 'super admin');
    expect(await get('/either', fay), '200 ok');
    expect(
      await get('/either', gil),
      '403 User does not have any of the necessary access rights.',
    );
  });

  test('a change on one isolate shows on the others within a second; a '
      'change made '
      'outside Daravel within PERMISSION_CACHE_TTL', () async {
    final channel = LocalCoordinatorChannel(createStandardCoordinator());
    final first = await boot(coordinator: channel);
    await migrate(first);
    final second = await boot(coordinator: channel);
    final id = await first.run(() async {
      await Role.create('lead');
      await Role.create('outside');
      final hal = await user('Hal');
      expect(await hal.hasRole('lead'), isFalse);
      return hal.id;
    });
    Future<bool> has(String role) => second.run(() async {
      final hal = (await User.definition.query().find(id))!;
      return hal.hasRole(role);
    });
    expect(await has('lead'), isFalse); // cached on the second isolate

    await first.run(() async {
      await (await User.definition.query().find(id))!.assignRole('lead');
    });
    // The coordinator relays the invalidation at once; the shared version,
    // read at most once a second, is the fallback.
    final deadline = DateTime.now().add(const Duration(milliseconds: 500));
    while (!await has('lead') && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(
      await has('lead'),
      isTrue,
      reason: 'relayed through the coordinator',
    );

    // A Laravel application writes the pivot itself.
    final start = DateTime.now();
    Clock.fake(start);
    await second.run(() async {
      final outside = await Role.findByName('outside');
      await DB.table('model_has_roles').insert({
        'role_id': outside.id,
        'model_type': r'App\Models\User',
        'model_id': id,
      });
    });
    expect(await has('outside'), isFalse);
    Clock.travelTo(start.add(const Duration(minutes: 6)));
    expect(await has('outside'), isTrue);
  });

  test('the per-isolate access cache is bounded', () async {
    final app = await migrated();
    await app.run(() async {
      final registrar = PermissionRegistrar.current;
      for (var i = 0; i < PermissionRegistrar.maxCachedModels + 50; i++) {
        await registrar.accessOf(r'App\Models\User', i, 'web');
      }
      expect(
        registrar.cachedModels,
        lessThanOrEqualTo(PermissionRegistrar.maxCachedModels),
        reason: 'one entry per model ever checked used to stay for ever',
      );
    });
    // One query per model: over 30 s on a slow PostgreSQL connection.
  }, timeout: const Timeout(Duration(minutes: 3)));

  // Laravel stores `getMorphClass()`: the alias of the morph map. Rows from
  // before the application had one hold the class.
  group('a model with a morph alias', () {
    const className = r'App\Models\User';
    setUp(() => Relation.morphMap({'user': () => User.definition}));
    tearDown(() {
      Relation.morphMap({}, false);
      Relation.requireMorphMap(false);
    });

    Future<List<Object?>> types(String table) async => [
      for (final row in await DB.table(table).orderBy('model_type').get())
        row['model_type'],
    ];

    Future<User> withOldRows(Role role, Permission permission) async {
      final ana = await user('Ana');
      await DB.table('model_has_roles').insert({
        'role_id': role.id,
        'model_type': className,
        'model_id': ana.id,
      });
      await DB.table('model_has_permissions').insert({
        'permission_id': permission.id,
        'model_type': className,
        'model_id': ana.id,
      });
      return ana;
    }

    test('is stored under the alias', () async {
      final app = await migrated();
      await app.run(() async {
        await Role.create('writer');
        await Permission.create('posts.edit');
        final ana = await user('Ana');
        await ana.assignRole('writer');
        await ana.givePermissionTo('posts.edit');
        expect(await types('model_has_roles'), ['user']);
        expect(await types('model_has_permissions'), ['user']);
        expect(await ana.hasRole('writer'), isTrue);
        expect(await ana.hasDirectPermission('posts.edit'), isTrue);
      });
    });

    test('keeps what is stored under its class', () async {
      final app = await migrated();
      await app.run(() async {
        final writer = await Role.create('writer');
        await Role.create('editor');
        final edit = await Permission.create('posts.edit');
        final publish = await Permission.create('posts.publish');
        await writer.givePermissionTo(publish);
        final ana = await withOldRows(writer, edit);
        expect(await ana.getRoleNames(), ['writer']);
        expect(await ana.hasDirectPermission('posts.edit'), isTrue);
        expect(await ana.getAllPermissions(), ['posts.edit', 'posts.publish']);

        // Held under both, it is still one role.
        await ana.assignRole('writer');
        expect(await types('model_has_roles'), [className, 'user']);
        expect(
          await PermissionRegistrar.current.heldRoles(className, ana.id, 'web'),
          [(id: writer.id, name: 'writer')],
        );

        await ana.syncRoles('editor');
        expect(await ana.getRoleNames(), ['editor']);
        expect(await types('model_has_roles'), ['user']);
        await ana.syncPermissions('posts.publish');
        expect(await types('model_has_permissions'), ['user']);
        expect(await ana.hasDirectPermission('posts.edit'), isFalse);
      });
    });

    test('loses what is stored under its class', () async {
      final app = await migrated();
      await app.run(() async {
        final writer = await Role.create('writer');
        final edit = await Permission.create('posts.edit');
        final ana = await withOldRows(writer, edit);
        await ana.removeRole('writer');
        await ana.revokePermissionTo('posts.edit');
        expect(await types('model_has_roles'), isEmpty);
        expect(await types('model_has_permissions'), isEmpty);
        final budi = await withOldRows(writer, edit);
        await budi.delete();
        expect(await types('model_has_roles'), isEmpty);
        expect(await types('model_has_permissions'), isEmpty);
      });
    });

    test('the commands take its class and its alias', () async {
      final app = await migrated();
      final ana = await app.run(() async {
        await Role.create('writer');
        return user('Ana');
      });
      Future<int?> dartisan(List<String> args) => DartisanRunner(
        () => Application.configure(basePath: dir.path)
            .withPermissions()
            .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
            .withEnv({
              'APP_ENV': 'testing',
              'LOG_LEVEL': 'error',
              if (databaseUrl == null)
                'DB_DATABASE': '${dir.path}/app.sqlite'
              else
                'DB_URL': databaseUrl,
            })
            .create(),
        commands: permissionCommands,
      ).run(args);

      expect(await dartisan(['permission:assign', '${ana.id}', 'writer']), 0);
      await app.run(() async {
        expect(await types('model_has_roles'), ['user']);
        await DB.table('model_has_roles').update({'model_type': className});
      });
      expect(
        await dartisan([
          'permission:revoke',
          '${ana.id}',
          'writer',
          '--model=user',
        ]),
        0,
      );
      await app.run(() async {
        expect(await types('model_has_roles'), isEmpty);
      });
      // As `assignRole` of a model that the enforced map lacks.
      Relation.requireMorphMap();
      await expectLater(
        dartisan([
          'permission:assign',
          '${ana.id}',
          'writer',
          r'--model=App\Models\Guest',
        ]),
        throwsStateError,
      );
      await app.run(() async {
        expect(await types('model_has_roles'), isEmpty);
      });
      expect(await dartisan(['permission:assign', '${ana.id}', 'writer']), 0);
    });

    test('a model the enforced map lacks can be read, not written', () async {
      Relation.requireMorphMap();
      final app = await migrated();
      await app.run(() async {
        final writer = await Role.create('writer');
        final kept = await SoftUser.definition.query().create({'name': 'K'});
        expect(await kept.hasRole('writer'), isFalse);
        await expectLater(kept.assignRole('writer'), throwsStateError);
        await DB.table('model_has_roles').insert({
          'role_id': writer.id,
          'model_type': SoftUser.definition.morphClass,
          'model_id': kept.key,
        });
        await expectLater(kept.syncRoles('writer'), throwsStateError);
        // Refused before anything was taken away.
        expect(await types('model_has_roles'), [
          SoftUser.definition.morphClass,
        ]);
        expect(await kept.forceDelete(), isTrue);
        expect(await types('model_has_roles'), isEmpty);
      });
    });
  });

  test('the permission:* commands', () async {
    final app = await migrated();
    final id = await app.run(() async => (await user('Ivy')).id);
    Future<int?> dartisan(List<String> args) async {
      final runner = DartisanRunner(
        () => Application.configure(basePath: dir.path)
            .withPermissions()
            .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
            .withEnv({
              'APP_ENV': 'testing',
              'LOG_LEVEL': 'error',
              if (databaseUrl == null)
                'DB_DATABASE': '${dir.path}/app.sqlite'
              else
                'DB_URL': databaseUrl,
            })
            .create(),
        commands: permissionCommands,
      );
      return runner.run(args);
    }

    expect(
      await dartisan([
        'permission:create-role',
        'editor',
        '--permissions=posts.edit,posts.publish',
      ]),
      0,
    );
    expect(await dartisan(['permission:create-permission', 'posts.delete']), 0);
    expect(await dartisan(['permission:assign', '$id', 'editor']), 0);
    expect(await dartisan(['permission:show']), 0);
    expect(await dartisan(['permission:cache-reset']), 0);
    await app.run(() async {
      final ivy = (await User.definition.query().find(id))!;
      expect(await ivy.hasRole('editor'), isTrue);
      expect(await ivy.hasPermissionTo('posts.publish'), isTrue);
      expect(await ivy.hasPermissionTo('posts.delete'), isFalse);
    });
    expect(await dartisan(['permission:revoke', '$id', 'editor']), 0);
    // The command ran in another application: seen within a second.
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    await app.run(() async {
      final ivy = (await User.definition.query().find(id))!;
      expect(await ivy.hasRole('editor'), isFalse);
    });
  });

  group('wildcard matching', () {
    test('Spatie WildcardPermission cases', () {
      expect(wildcardImplies(['posts.*'], 'posts.edit'), isTrue);
      expect(wildcardImplies(['posts'], 'posts.edit'), isTrue);
      expect(wildcardImplies(['posts.edit'], 'posts'), isFalse);
      expect(wildcardImplies(['posts.edit,delete'], 'posts.delete'), isTrue);
      expect(wildcardImplies(['posts.*.own'], 'posts.edit.own'), isTrue);
      expect(wildcardImplies(['posts.*.own'], 'posts.edit.all'), isFalse);
      expect(wildcardImplies(['*'], 'anything.goes'), isTrue);
      expect(wildcardImplies(['users.view'], 'posts.view'), isFalse);
      expect(
        () => wildcardImplies(['posts..edit'], 'posts'),
        throwsFormatException,
      );
    });
  });

  group('a deleted model', () {
    Future<List<Object?>> holders(String table) async => [
      for (final row in await DB.table(table).orderBy('model_id').get())
        row['model_id'],
    ];

    test('takes its roles and permissions along', () async {
      final app = await migrated();
      await app.run(() async {
        await Role.create('writer');
        await Permission.create('posts.edit');
        final ana = await user('Ana');
        final budi = await user('Budi');
        final kept = await SoftUser.definition.query().create({'name': 'Kept'});
        for (final one in <HasRoles>[ana, budi, kept]) {
          await one.assignRole('writer');
          await one.givePermissionTo('posts.edit');
        }
        expect(await ana.hasRole('writer'), isTrue);

        expect(await ana.delete(), isTrue);
        expect(await holders('model_has_roles'), [budi.key, kept.key]);
        expect(await holders('model_has_permissions'), [budi.key, kept.key]);

        // Another with the same key starts without them.
        await DB.table('users').insert({'id': ana.key, 'name': 'Another'});
        final another = await User.definition.query().findOrFail(ana.key!);
        expect(await another.hasRole('writer'), isFalse);
        expect(await another.hasPermissionTo('posts.edit'), isFalse);

        // A soft delete keeps them, for restore().
        await kept.delete();
        expect(await holders('model_has_roles'), [budi.key, kept.key]);
        await kept.forceDelete();
        expect(await holders('model_has_roles'), [budi.key]);
        expect(await holders('model_has_permissions'), [budi.key]);
      });
    });

    test('without events leaves them, as in Laravel', () async {
      final app = await migrated();
      await app.run(() async {
        await Role.create('writer');
        final ana = await user('Ana');
        await ana.assignRole('writer');
        expect(await ana.deleteQuietly(), isTrue);
        expect(await holders('model_has_roles'), [ana.key]);
      });
    });

    test('after two withoutEvents() that overlapped takes them away', () async {
      final app = await migrated();
      await app.run(() async {
        await Role.create('writer');
        final ana = await user('Ana');
        await ana.assignRole('writer');
        final first = Completer<void>();
        final second = Completer<void>();
        final a = ana.withoutEvents(() => first.future);
        final b = ana.withoutEvents(() => second.future);
        first.complete();
        await a;
        second.complete();
        await b;
        expect(await ana.delete(), isTrue);
        expect(await holders('model_has_roles'), isEmpty);
      });
    });

    test(
      'leaves the model there when its roles cannot be taken away',
      () async {
        final app = await migrated();
        await app.run(() async {
          await (await user('Budi'))
              .delete(); // The tables are there, it knows.
          final ana = await user('Ana');
          final writer = await Role.create('writer');
          final edit = await Permission.create('edit articles');
          await writer.givePermissionTo(edit);
          await ana.assignRole(writer);
          final failed = throwsA(isA<QueryException>());

          final schema = await Schema.builder();
          await schema.dropIfExists('model_has_permissions');
          await expectLater(ana.delete(), failed);
          expect(await User.definition.query().count(), 1);
          expect(await DB.table('model_has_roles').count(), 1);
          await expectLater(edit.delete(), failed);
          expect(await writer.permissionNames(), ['edit articles']);
          // The same object can be deleted again.
          await expectLater(ana.delete(), failed);

          await schema.dropIfExists('model_has_roles');
          await expectLater(writer.delete(), failed);
          expect(await Role.query().count(), 1);
          expect(await writer.permissionNames(), ['edit articles']);
        });
      },
    );

    test('needs no permission tables', () async {
      final app = await migrated();
      await app.run(() async {
        final schema = await Schema.builder();
        await schema.dropIfExists('model_has_roles');
        await schema.dropIfExists('model_has_permissions');
        final ana = await user('Ana');
        expect(await ana.delete(), isTrue);
        expect(await User.definition.query().count(), 0);
        // In a transaction too, which goes on.
        final budi = await user('Budi');
        await DB.transaction(() async {
          await budi.delete();
          await user('Cici');
        });
        expect(await User.definition.query().count(), 1);
      });
    });
  });
}
