import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_permission/commands.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// A model whose key is a text.
final class Doc extends Model with HasRoles {
  static final ModelDefinition<Doc> definition = ModelDefinition<Doc>(
    table: 'docs',
    factory: Doc.new,
    fillable: ['id'],
    keyType: KeyType.string,
    morphClass: 'doc',
    timestamps: false,
  );

  @override
  ModelDefinition<Doc> get modelDefinition => Doc.definition;
}

/// A model whose key is a number.
final class Person extends Model with HasRoles {
  static final ModelDefinition<Person> definition = ModelDefinition<Person>(
    table: 'people',
    factory: Person.new,
    morphClass: 'person',
  );

  @override
  ModelDefinition<Person> get modelDefinition => Person.definition;
}

final class CreateDocs extends Migration {
  const CreateDocs();

  @override
  String get name => '2026_01_01_000000_create_docs';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('docs', (table) {
      table.string('id', length: 36).primary();
    });
    await schema.create('people', (table) => table.id());
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('people');
    await schema.dropIfExists('docs');
  }
}

/// Makes `model_id` a text, as an application with such keys does.
final class TextModelIds extends Migration {
  const TextModelIds();

  @override
  String get name => '2026_01_02_000000_text_model_ids';

  @override
  Future<void> up(SchemaBuilder schema) async {
    for (final table in ['model_has_roles', 'model_has_permissions']) {
      await schema.table(
        table,
        (t) => t.string('model_id', length: 36).change(),
      );
    }
  }

  @override
  Future<void> down(SchemaBuilder schema) async {}
}

final class _Lines implements LogHandler {
  final warnings = <String>[];

  @override
  void handle(LogRecord record) {
    if (record.level == LogLevel.warning) {
      warnings.add(record.message);
    }
  }

  @override
  Future<void> close() async {}
}

const nine = '9b1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d';
const nineToo = '9c1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d';

/// Two whole numbers of more than 64 bits.
const long = '9223372036854775808';
const longToo = '9223372036854775809';

/// SQLite always; PostgreSQL and MySQL / MariaDB with `DARAVEL_TEST_PG` and
/// `DARAVEL_TEST_MYSQL`.
void main() {
  group('sqlite', textKeyTests);
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  if (pg != null && pg.isNotEmpty) {
    group('pgsql', () => textKeyTests(databaseUrl: pg), tags: 'integration');
  }
  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (mysql != null && mysql.isNotEmpty) {
    group('mysql', () => textKeyTests(databaseUrl: mysql), tags: 'integration');
  }
}

void textKeyTests({String? databaseUrl}) {
  late Directory dir;
  late Application app;
  late _Lines log;

  Application create(List<Migration> migrations) =>
      Application.configure(basePath: dir.path)
          .withPermissions()
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .withEnv({
            'APP_ENV': 'testing',
            if (databaseUrl == null)
              'DB_DATABASE': '${dir.path}/app.sqlite'
            else
              'DB_URL': databaseUrl,
          })
          .withMigrations(migrations)
          .create();

  Future<void> start({required bool textIds}) async {
    final migrations = [
      const CreateDocs(),
      const CreatePermissionTables(),
      if (textIds) const TextModelIds(),
    ];
    app = create(migrations);
    await app.boot();
    addTearDown(app.shutdown);
    app.logger.addHandler(log = _Lines());
    await app.run(() async {
      if (databaseUrl != null) {
        final schema = await Schema.builder();
        for (final table in [
          'role_has_permissions',
          'model_has_roles',
          'model_has_permissions',
          'roles',
          'permissions',
          'docs',
          'people',
        ]) {
          await schema.dropIfExists(table);
        }
        if (await schema.hasTable('migrations')) {
          await DB.table('migrations').whereIn('migration', [
            for (final migration in [
              const CreateDocs(),
              const CreatePermissionTables(),
              const TextModelIds(),
            ])
              migration.name,
          ]).delete();
        }
      }
      await App.make<Migrator>().run();
      await Role.create('admin');
      await Permission.create('docs.edit');
      for (final id in ['7', '007', nine, nineToo, long, longToo]) {
        await Doc.definition.query().create({'id': id});
      }
    });
  }

  Future<Doc> doc(String id) async => (await Doc.definition.query().find(id))!;

  Future<int?> dartisan(List<String> args) => DartisanRunner(
    () => create(const []),
    commands: permissionCommands,
  ).run(args);

  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_perm_'));
  tearDown(() => dir.deleteSync(recursive: true));

  // What another model's number is made of in a column of whole numbers.
  final lost = {
    '007': '7',
    // SQLite keeps this text as it is.
    if (databaseUrl != null) nine: nineToo,
    // It keeps this one as a double, and so the next number.
    if (databaseUrl == null) long: longToo,
  };

  for (final MapEntry(key: id, value: other) in lost.entries) {
    test('whole numbers: what is given to $id is refused', () async {
      await start(textIds: false);
      await app.run(() async {
        final model = await doc(id);
        for (final give in [
          () => model.assignRole('admin'),
          () => model.syncRoles('admin'),
          () => model.givePermissionTo('docs.edit'),
          () => model.syncPermissions('docs.edit'),
        ]) {
          await expectLater(give(), throwsArgumentError);
        }
        expect(await (await doc(other)).hasRole('admin'), isFalse);
        expect(await DB.table('model_has_roles').count(), 0);
        expect(await DB.table('model_has_permissions').count(), 0);
      });
      expect(
        await dartisan(['permission:assign', id, 'admin', '--model=doc']),
        1,
      );
      await app.run(() async {
        expect(await DB.table('model_has_roles').count(), 0);
      });
    });
  }

  test('whole numbers: 007 neither has nor takes what 7 has', () async {
    await start(textIds: false);
    await app.run(() async {
      final seven = await doc('7');
      await seven.assignRole('admin');
      await seven.givePermissionTo('docs.edit');

      final model = await doc('007');
      expect(await model.hasRole('admin'), isFalse);
      expect(await model.getRoleNames(), isEmpty);
      expect(await model.hasPermissionTo('docs.edit'), isFalse);
      expect(await model.hasDirectPermission('docs.edit'), isFalse);
      // Once for each table, however often they are asked.
      expect(log.warnings, [
        contains('model_has_roles.model_id'),
        contains('model_has_permissions.model_id'),
      ]);

      await model.removeRole('admin');
      await model.revokePermissionTo('docs.edit');
      await model.syncRoles(const <String>[]);
      await model.syncPermissions(const <String>[]);
      await model.delete();
    });
    expect(
      await dartisan(['permission:revoke', '007', 'admin', '--model=doc']),
      1,
    );
    await app.run(() async {
      final seven = await doc('7');
      expect(await seven.hasRole('admin'), isTrue);
      expect(await seven.hasDirectPermission('docs.edit'), isTrue);
    });
  });

  test('a text column holds each key as it is', () async {
    await start(textIds: true);
    await app.run(() async {
      await (await doc(nine)).assignRole('admin');
      await (await doc('007')).givePermissionTo('docs.edit');
    });
    expect(
      await dartisan(['permission:assign', '007', 'admin', '--model=doc']),
      0,
    );
    await app.run(() async {
      for (final id in [nine, '007']) {
        expect(await (await doc(id)).hasRole('admin'), isTrue, reason: id);
      }
      for (final id in [nineToo, '7']) {
        expect(await (await doc(id)).hasRole('admin'), isFalse, reason: id);
        expect(
          await (await doc(id)).hasPermissionTo('docs.edit'),
          isFalse,
          reason: id,
        );
      }
      expect(await (await doc('007')).hasDirectPermission('docs.edit'), isTrue);
      expect(log.warnings, isEmpty);
    });
  });

  test('the commands take the key null as any other text', () async {
    await start(textIds: true);
    await app.run(() => Doc.definition.query().create({'id': 'null'}));
    expect(
      await dartisan(['permission:assign', 'null', 'admin', '--model=doc']),
      0,
    );
    await app.run(() async {
      expect(await (await doc('null')).hasRole('admin'), isTrue);
    });
  });

  test('a text column holds the keys that are numbers too', () async {
    await start(textIds: true);
    await app.run(() async {
      final person = Person()..forceFill({'id': 7});
      await person.assignRole('admin');
      await person.givePermissionTo('docs.edit');
      expect(await person.hasRole('admin'), isTrue);
      expect(await person.getRoleNames(), ['admin']);
      expect(await person.hasDirectPermission('docs.edit'), isTrue);
      expect(await (await doc('7')).hasRole('admin'), isFalse);
      await person.syncRoles([]);
      await person.revokePermissionTo('docs.edit');
      expect(await person.hasRole('admin'), isFalse);
      expect(await person.getAllPermissions(), isEmpty);
    });
    expect(
      await dartisan(['permission:assign', '8', 'admin', '--model=person']),
      0,
    );
    await app.run(() async {
      final person = Person()..forceFill({'id': 8});
      expect(await person.hasRole('admin'), isTrue);
    });
  });

  if (databaseUrl == null) {
    test('SQLite keeps a text that is no number in any column', () async {
      await start(textIds: false);
      await app.run(() async {
        await (await doc(nine)).assignRole('admin');
        expect(await (await doc(nine)).hasRole('admin'), isTrue);
        expect(await (await doc(nineToo)).hasRole('admin'), isFalse);
        expect(log.warnings, isEmpty);
      });
    });

    test('a long key is read once', () async {
      await start(textIds: false);
      await app.run(() async {
        final model = Doc()..forceFill({'id': '${'1' * 20000}x'});
        final watch = Stopwatch()..start();
        expect(await model.hasRole('admin'), isFalse);
        expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
      });
    });
  }

  test('an index of the application by which a model has one role keeps the '
      'first', () async {
    await start(textIds: false);
    await app.run(() async {
      await (await Schema.builder()).table('model_has_roles', (table) {
        table.unique(['model_type', 'model_id']);
      });
      final other = await Role.create('editor');
      await (await doc('7')).assignRole('admin');
      await (await doc('7')).assignRole(other);
      expect(await (await doc('7')).hasRole('admin'), isTrue);
      expect(await (await doc('7')).hasRole('editor'), isFalse);
    });
  });

  test('what is given twice is there once, what is gone is an error', () async {
    await start(textIds: false);
    await app.run(() async {
      final model = await doc('7');
      final role = await Role.findByName('admin');
      final permission = await Permission.findByName('docs.edit');
      for (var i = 0; i < 2; i++) {
        await model.assignRole(role);
        await model.givePermissionTo(permission);
        await role.givePermissionTo(permission);
      }
      for (final table in [
        'model_has_roles',
        'model_has_permissions',
        'role_has_permissions',
      ]) {
        expect(await DB.table(table).count(), 1, reason: table);
      }
      await DB.table('roles').where('id', role.id).delete();
      await expectLater(model.assignRole(role), throwsA(isA<QueryException>()));
      await expectLater(
        role.givePermissionTo(permission),
        throwsA(isA<QueryException>()),
      );
      await DB.table('permissions').where('id', permission.id).delete();
      await expectLater(
        model.givePermissionTo(permission),
        throwsA(isA<QueryException>()),
      );
    });
  });
}
