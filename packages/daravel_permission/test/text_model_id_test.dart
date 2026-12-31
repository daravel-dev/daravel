import 'dart:io';

import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_permission/commands.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:test/test.dart';

/// Makes `model_id` a text, as an application with such keys does.
final class _TextModelIds extends Migration {
  const _TextModelIds();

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

/// `model_id` made a text, for models whose keys are texts.
void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('text_model_id_');
    addTearDown(() => dir.delete(recursive: true));
  });

  Future<Application> boot(
    List<Migration> migrations, {
    bool teams = false,
  }) async {
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          if (teams) 'PERMISSION_TEAMS': 'true',
        })
        .withPermissions()
        .withMigrations(migrations)
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    return app;
  }

  test('the add-teams migration keeps keys that are texts on SQLite', () async {
    const tables = [CreatePermissionTables(), _TextModelIds()];
    final before = await boot(tables);
    await before.run(() async {
      final role = await Role.create('writer');
      final permission = await Permission.create('read');
      await DB.table('model_has_roles').insert({
        'role_id': role.id,
        'model_type': 'Doc',
        'model_id': '007',
      });
      await DB.table('model_has_permissions').insert({
        'permission_id': permission.id,
        'model_type': 'Doc',
        'model_id': '007',
      });
    });
    await before.shutdown();

    final after = await boot([
      ...tables,
      const AddPermissionTeamFields(),
    ], teams: true);
    addTearDown(after.shutdown);
    await after.run(() async {
      for (final table in ['model_has_roles', 'model_has_permissions']) {
        final row = (await DB.table(table).first())!;
        expect((row['model_id'], row['team_id']), ('007', 1), reason: table);
        final schema = await Schema.builder();
        expect(await schema.getForeignKeys(table), hasLength(1));
        expect(await schema.hasTable('${table}_before_teams'), isFalse);
        // The key is that of the teams shape.
        await DB.table(table).insert({...row, 'team_id': 2});
        await expectLater(
          DB.table(table).insert(row),
          throwsA(isA<QueryException>()),
        );
      }
    });
  });

  test('the text null is the key of a model for the commands', () async {
    const tables = [CreatePermissionTables(), _TextModelIds()];
    final app = await boot(tables);
    addTearDown(app.shutdown);
    await app.run(() => Role.create('agent'));

    // As any other text for which there is no user: said, not a crash.
    for (final id in ['ana', 'null']) {
      Object? failure;
      try {
        await DartisanRunner(
          () => Application.configure(basePath: dir.path)
              .withEnv({
                'APP_ENV': 'testing',
                'DB_DATABASE': '${dir.path}/app.sqlite',
                'LOG_LEVEL': 'error',
              })
              .withPermissions()
              .withMigrations(tables)
              .create(),
          commands: permissionCommands,
        ).run(['permission:assign', '--', id, 'agent']);
      } on Object catch (error) {
        failure = error;
      }
      expect(failure, isNot(isA<TypeError>()), reason: id);
    }
  });
}
