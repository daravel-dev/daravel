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

/// A change of roles or permissions takes several statements. Work cancelled
/// between two of them (`HTTP_CANCEL_ON_TIMEOUT=enforce`) finishes the
/// change; cancelled before the first, it changes nothing.
void main() {
  late Application app;
  late _User user;
  late Role writer;

  setUp(() async {
    final dir = Directory.systemTemp.createTempSync('cancelled_change_');
    addTearDown(() => dir.delete(recursive: true));
    app = Application.configure(basePath: dir.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withPermissions()
        .withMigrations(const [_CreateUsers(), CreatePermissionTables()])
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      await App.make<Migrator>().run();
      for (final name in ['read', 'write', 'publish']) {
        await Permission.create(name);
      }
      writer = await Role.create('writer');
      await Role.create('editor');
      await Role.create('admin');
      user = await _User.definition.query().create({'name': 'Ann'});
      await user.assignRole('writer');
      await user.givePermissionTo('read');
      await writer.givePermissionTo('read');
    });
  });

  /// Runs [change] under a token cancelled once a statement with [sql] ran.
  Future<void> cancelledAfter(String sql, Future<void> Function() change) =>
      app.run(() async {
        final token = CancellationToken();
        final stop = DB.listen((event) {
          if (event.sql.toLowerCase().startsWith(sql)) {
            token.cancel('timeout');
          }
        });
        try {
          await token.run(change);
        } on OperationCancelledException {
          // Whether it says so is not the point here: what it left is.
        } finally {
          stop();
        }
        expect(token.isCancelled, isTrue, reason: 'no statement `$sql`');
      });

  final changes = <String, (String, Future<void> Function(), Object)>{
    'syncRoles': (
      'delete from "model_has_roles"',
      () => user.syncRoles(['editor', 'admin']),
      {
        'roles': ['admin', 'editor'],
        'direct': ['read'],
        'writer': ['read'],
      },
    ),
    'assignRole with several': (
      'insert',
      () => user.assignRole(['editor', 'admin']),
      {
        'roles': ['admin', 'editor', 'writer'],
        'direct': ['read'],
        'writer': ['read'],
      },
    ),
    'syncPermissions of a user': (
      'delete from "model_has_permissions"',
      () => user.syncPermissions(['write', 'publish']),
      {
        'roles': ['writer'],
        'direct': ['publish', 'write'],
        'writer': ['read'],
      },
    ),
    'syncPermissions of a role': (
      'delete from "role_has_permissions"',
      () => writer.syncPermissions(['write', 'publish']),
      {
        'roles': ['writer'],
        'direct': ['read'],
        'writer': ['publish', 'write'],
      },
    ),
    'the delete of a role': (
      'delete from "roles"',
      () => writer.delete(),
      {
        'roles': <String>[],
        'direct': ['read'],
        'writer': <String>[],
      },
    ),
  };

  for (final MapEntry(key: name, value: (sql, change, left))
      in changes.entries) {
    test('$name, cancelled halfway, is finished', () async {
      // Read before, so that a change nobody hears of shows as the old one.
      await app.run(user.getRoleNames);
      await cancelledAfter(sql, change);
      await app.run(() async {
        Future<Object> names(String table, String pivot, String key) => DB
            .table(table)
            .whereIn('id', DB.table(pivot).select([key]))
            .orderBy('name')
            .pluck('name');
        expect({
          'roles': await user.getRoleNames(),
          'direct': await names(
            'permissions',
            'model_has_permissions',
            'permission_id',
          ),
          'writer': await names(
            'permissions',
            'role_has_permissions',
            'permission_id',
          ),
        }, left);
      });
    });
  }

  test('a change of work cancelled before it changes nothing', () async {
    await app.run(() async {
      final token = CancellationToken();
      final roles = [await Role.findByName('admin')];
      token.cancel('timeout');
      await expectLater(
        token.run(() => user.assignRole(roles)),
        throwsA(isA<OperationCancelledException>()),
      );
      expect(await user.getRoleNames(), ['writer']);
    });
  });
}
