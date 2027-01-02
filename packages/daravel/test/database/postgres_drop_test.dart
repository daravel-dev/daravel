@Tags(['integration'])
@TestOn('vm')
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _CreateOwners extends Migration {
  const _CreateOwners();

  @override
  String get name => '2026_01_01_000000_create_drop_owners_table';

  @override
  Future<void> up(SchemaBuilder schema) async =>
      schema.create('drop_owners', (t) => t.id());

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('drop_owners');
}

/// Dropping a table drops that table. What another application has built on it,
/// a view or a foreign key, is refused by PostgreSQL, as with Laravel's
/// `drop table`, and is not dropped along without a word.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null) {
    test('the tables of PostgreSQL', () {}, skip: 'set DARAVEL_TEST_PG');
    return;
  }
  const schemaName = 'daravel_drop';
  late DatabaseManager db;

  DatabaseManager open(String searchPath) {
    final uri = Uri.parse(url);
    final [user, password] = uri.userInfo.split(':');
    return DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(
            driver: 'pgsql',
            host: uri.host,
            port: uri.port,
            database: uri.path.substring(1),
            username: user,
            password: password,
            options: {
              'pool': 2,
              'sslmode': 'disable',
              'search_path': searchPath,
            },
          ),
        },
      ),
    );
  }

  /// Takes what a test put into an extension out of it, a run that was cut short
  /// too: `DROP SCHEMA ... CASCADE` would drop the extension along with it.
  Future<void> outOfExtension() async {
    for (final row in await db.select(
      "SELECT c.relname AS name FROM pg_depend d "
      "JOIN pg_class c ON d.classid = 'pg_class'::regclass AND d.objid = c.oid "
      "JOIN pg_namespace n ON n.oid = c.relnamespace "
      "WHERE d.deptype = 'e' AND n.nspname = '$schemaName'",
    )) {
      await db.statement(
        'ALTER EXTENSION plpgsql DROP TABLE $schemaName.${row['name']}',
      );
    }
  }

  setUp(() async {
    db = open(schemaName);
    addTearDown(db.closeAll);
    await outOfExtension();
    await db.statement('DROP SCHEMA IF EXISTS $schemaName CASCADE');
    await db.statement('CREATE SCHEMA $schemaName');
    addTearDown(() => db.statement('DROP SCHEMA $schemaName CASCADE'));
  });

  Future<bool> hasView() async =>
      SchemaBuilder(await db.executor()).hasView('drop_report');

  for (final (what, drop) in [
    ('drop', (SchemaBuilder s) => s.drop('drop_owners')),
    ('dropIfExists', (SchemaBuilder s) => s.dropIfExists('drop_owners')),
  ]) {
    test('$what() leaves the view of another application', () async {
      final schema = SchemaBuilder(await db.executor());
      await schema.create('drop_owners', (t) => t.id());
      await db.statement(
        'CREATE VIEW drop_report AS SELECT * FROM drop_owners',
      );
      await expectLater(drop(schema), throwsA(isA<QueryException>()));
      expect(await hasView(), isTrue);
      expect(await schema.hasTable('drop_owners'), isTrue);
    });

    test('$what() leaves the foreign key of another table', () async {
      final schema = SchemaBuilder(await db.executor());
      await schema.create('drop_owners', (t) => t.id());
      await schema.create('drop_pets', (t) {
        t.id();
        t.foreignId('owner_id').constrained('drop_owners');
      });
      await expectLater(drop(schema), throwsA(isA<QueryException>()));
      expect(await schema.getForeignKeys('drop_pets'), hasLength(1));
      await schema.drop('drop_pets');
      await drop(schema);
      expect(await schema.hasTable('drop_owners'), isFalse);
    });
  }

  test('a rollback that is refused leaves all as it was', () async {
    final migrator = Migrator(db, const [_CreateOwners()]);
    await migrator.run();
    await db.statement('CREATE VIEW drop_report AS SELECT * FROM drop_owners');
    await expectLater(migrator.rollback(), throwsA(isA<QueryException>()));
    expect(await hasView(), isTrue);
    expect((await migrator.status()).single.ran, isTrue);
  });

  test('migrate:fresh that cannot drop a table drops none', () async {
    final schema = SchemaBuilder(await db.executor());
    for (final table in ['drop_a', 'drop_m', 'drop_z']) {
      await schema.create(table, (t) => t.id());
    }
    // As a table that belongs to an extension.
    addTearDown(outOfExtension);
    await db.statement('ALTER EXTENSION plpgsql ADD TABLE drop_m');
    await expectLater(schema.dropAllTables(), throwsA(isA<QueryException>()));
    expect(await schema.getTables(), hasLength(3));
  });

  test('migrate:fresh leaves the table of PostGIS', () async {
    final schema = SchemaBuilder(await db.executor());
    await schema.create('spatial_ref_sys', (t) => t.id());
    await schema.create('drop_owners', (t) => t.id());
    await db.statement('CREATE VIEW drop_report AS SELECT * FROM drop_owners');
    await schema.dropAllTables();
    expect(await schema.getTables(), ['spatial_ref_sys']);
  });
}
