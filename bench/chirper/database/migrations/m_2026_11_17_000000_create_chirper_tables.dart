import 'package:daravel/daravel.dart';

/// The tables of Laravel's Chirper benchmark: `authors` and `chirps`.
final class CreateChirperTables extends Migration {
  const CreateChirperTables();

  @override
  String get name => '2026_11_17_000000_create_chirper_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('authors', (table) {
      table.id();
      table.string('username');
      table.timestamps();
    });
    await schema.create('chirps', (table) {
      table.id();
      table.string('text');
      table.foreignId('author_id').constrained();
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('chirps');
    await schema.dropIfExists('authors');
  }
}
