import 'package:daravel/daravel.dart';

/// Creates the `notes` table of the workspace.
final class CreateNotesTable extends Migration {
  const CreateNotesTable();

  @override
  String get name => '2026_12_02_000002_create_notes_table';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('notes', (table) {
    table.id();
    table.foreignId('user_id').constrained().cascadeOnDelete();
    table.string('title', length: 120);
    table.text('body');
    table.timestamp('archived_at').nullable();
    table.timestamps();
    table.index(['user_id', 'archived_at']);
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('notes');
}
