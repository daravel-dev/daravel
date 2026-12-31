import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:test/test.dart';

/// The migration keeps a `media` table it finds, for a Laravel application may
/// have made it, and so does its rollback, as long as there are rows in it.
void main() {
  test('a rollback drops the table only when it is empty', () async {
    final db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    addTearDown(db.closeAll);
    final schema = SchemaBuilder(await db.executor());
    const migration = CreateMediaTable();
    await migration.up(schema);
    await db.table('media').insert({
      'model_type': r'App\Models\Post',
      'model_id': 1,
      'collection_name': 'default',
      'name': 'a',
      'file_name': 'a.png',
      'disk': 'public',
      'size': 1,
      for (final json in [
        'manipulations',
        'custom_properties',
        'generated_conversions',
        'responsive_images',
      ])
        json: '[]',
    });

    await migration.up(schema);
    await migration.down(schema);
    expect(await db.table('media').count(), 1);

    await db.table('media').delete();
    await migration.down(schema);
    expect(await schema.hasTable('media'), isFalse);
  });

  test('a rollback leaves the empty table that a migration of Laravel '
      'made', () async {
    final db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    addTearDown(db.closeAll);
    final schema = SchemaBuilder(await db.executor());
    final migrator = Migrator(db, const [CreateMediaTable()]);
    await migrator.install();
    await schema.create('media', (table) => table.id());
    await db.table('migrations').insert({
      'migration': '2024_05_06_000000_create_media_table',
      'batch': 1,
    });
    await migrator.run();

    expect(await migrator.rollback(), hasLength(1));

    // Laravel does not make it again: its migration is recorded.
    expect(await schema.hasTable('media'), isTrue);
  });
}
