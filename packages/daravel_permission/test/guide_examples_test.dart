// The regions between `// #region name` and `// #endregion name` are copied
// into docs/guide/permissions.md by `dart run tool/docs/generate.dart`: they
// compile and run here, so the guide never shows code that does not work.
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final class User extends Model with AuthenticatableModel, HasRoles {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name'],
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;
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

/// What the example's comments say the checks answer.
typedef Checks = ({
  bool hasRole,
  bool hasEitherRole,
  bool hasAnyRole,
  bool hasAllRoles,
  bool hasPermissionTo,
  List<String> roleNames,
  List<String> allPermissions,
});

Future<Checks> rolesAndPermissions(User user) async {
  // #region permission-api
  final writer = await Role.create('writer');
  await Role.create('editor');
  await Permission.create('posts.edit');
  await Permission.create('posts.publish');
  await writer.givePermissionTo('posts.edit');

  await user.assignRole('writer'); // a name, a Role, an id or a list
  await user.givePermissionTo('posts.publish'); // directly, without a role

  await user.hasRole('writer'); // also 'admin|writer'
  await user.hasAnyRole(['admin', 'writer']);
  await user.hasAllRoles(['admin', 'writer']);
  await user.hasPermissionTo('posts.edit'); // through a role or directly
  await user.getRoleNames(); // ['writer']
  await user.getAllPermissions(); // ['posts.edit', 'posts.publish']
  // #endregion permission-api
  final checks = (
    hasRole: await user.hasRole('writer'),
    hasEitherRole: await user.hasRole('admin|writer'),
    hasAnyRole: await user.hasAnyRole(['admin', 'writer']),
    hasAllRoles: await user.hasAllRoles(['admin', 'writer']),
    hasPermissionTo: await user.hasPermissionTo('posts.edit'),
    roleNames: await user.getRoleNames(),
    allPermissions: await user.getAllPermissions(),
  );
  // #region permission-api-change
  await user.syncRoles(['editor']); // replaces the roles
  await user.removeRole('editor');
  await user.revokePermissionTo('posts.publish');
  // #endregion permission-api-change
  return checks;
}

final class AdminController {
  Object? index(Request request) => {'page': 'admin'};
}

final class PostController {
  Object? store(Request request) => {'stored': true};
  Object? update(Request request) => {'updated': true};
}

// #region permission-routes
// routes/api.dart
void apiRoutes(Router router) {
  final admin = AdminController();
  final posts = PostController();

  router.get('/admin', admin.index).middleware([
    Mw.auth(),
    'role:admin|editor',
  ]);
  router.post('/posts', posts.store).middleware([
    Mw.auth(),
    'permission:posts.create',
  ]);
  router.put('/posts/{id}', posts.update).middleware([
    Mw.auth(),
    'role_or_permission:admin|posts.edit',
  ]);
}
// #endregion permission-routes

void main() {
  late Directory dir;
  late Application app;
  late TestClient client;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_perm_guide_');
    app = Application.configure(basePath: dir.path)
        .withPermissions()
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
        })
        .withLogLevel(LogLevel.critical)
        .withMigrations(const [CreateUsers(), CreatePermissionTables()])
        .withAuth(
          (auth) => auth.register(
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
          ),
        )
        .withRouting(apiPrefix: '', api: apiRoutes)
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    client = TestClient(app);
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  Future<User> user(String name) =>
      app.run(() => User.definition.query().create({'name': name}));

  test('the roles and permissions example answers as its comments say', () {
    return app.run(() async {
      final ana = await User.definition.query().create({'name': 'Ana'});

      final checks = await rolesAndPermissions(ana);
      expect(checks.hasRole, isTrue);
      expect(checks.hasEitherRole, isTrue);
      expect(checks.hasAnyRole, isTrue);
      expect(checks.hasAllRoles, isFalse);
      expect(checks.hasPermissionTo, isTrue);
      expect(checks.roleNames, ['writer']);
      expect(
        checks.allPermissions,
        unorderedEquals(['posts.edit', 'posts.publish']),
      );

      // After the changes: no role, and the direct permission revoked.
      expect(await ana.getRoleNames(), isEmpty);
      expect(await ana.getAllPermissions(), isEmpty);

      // A permission or a role has to exist before it is given.
      await expectLater(
        ana.givePermissionTo('posts.delete'),
        throwsA(isA<PermissionDoesNotExist>()),
      );
      await expectLater(
        ana.assignRole('admin'),
        throwsA(isA<RoleDoesNotExist>()),
      );
    });
  });

  test('the route middleware lets the right users through', () async {
    final editor = await user('Editor');
    final writer = await user('Writer');
    final reader = await user('Reader');
    await app.run(() async {
      final editorRole = await Role.create('editor');
      await Permission.create('posts.create');
      await Permission.create('posts.edit');
      await editorRole.givePermissionTo('posts.edit');
      await editor.assignRole('editor');
      await writer.givePermissionTo('posts.create');
    });
    TestClient as(User user) => client.withToken('${user.key}');

    (await as(editor).get('/admin')).assertOk();
    (await as(writer).get('/admin'))
        .assertForbidden()
        .assertJsonPath('message', 'User does not have the right roles.');
    (await client.get('/admin')).assertUnauthorized();

    (await as(writer).post('/posts')).assertOk();
    (await as(editor).post('/posts')).assertForbidden();
    (await client.post('/posts')).assertUnauthorized();

    (await as(editor).put('/posts/1')).assertOk();
    (await as(reader).put('/posts/1')).assertForbidden();
    (await client.put('/posts/1')).assertUnauthorized();
  });
}
