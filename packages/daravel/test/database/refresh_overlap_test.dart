import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// A write that is not waited for, and a `refresh()` of the same model right
/// behind it: the write is sent first, and the refresh reads what it wrote.
void main() {
  late DatabaseManager db;

  setUp(() async {
    db = sqliteInMemory();
    await db.unprepared(
      'create table notes (id integer primary key, body text, '
      'seen integer default 0, created_at text, updated_at text);'
      "insert into notes (id, body) values (1, 'old');",
    );
  });
  tearDown(() => db.closeAll());

  for (final (name, write) in <(String, Future<Object?> Function(Note))>[
    ('update()', (note) => note.update({'body': 'new', 'seen': 1})),
    ('save()', (note) => (note..fill({'body': 'new', 'seen': 1})).save()),
    ('increment()', (note) => note.increment('seen', 1, {'body': 'new'})),
  ]) {
    for (final inTransaction in [false, true]) {
      test('$name${inTransaction ? ' in a transaction' : ''}', () async {
        final note = (await Note.definition.query(db: db).find(1))!;
        Future<void> both() async {
          final written = write(note);
          final copy = note.fresh();
          final read = note.refresh();
          expect(await written, anyOf(isTrue, 1));
          expect((await copy)!.toJson(), containsPair('body', 'new'));
          await read;
          expect(
            (await db.table('notes').first()),
            containsPair('body', 'new'),
          );
          expect(note.toJson(), containsPair('body', 'new'));
          expect(note.toJson(), containsPair('seen', 1));
          expect(note.isDirty(), isFalse);
        }

        await (inTransaction ? db.transaction(both) : both());
      });
    }
  }

  test('delete()', () async {
    final note = (await Note.definition.query(db: db).find(1))!;
    final deleted = note.delete();
    await expectLater(note.refresh(), throwsA(isA<ModelNotFoundException>()));
    expect(await deleted, isTrue);
  });
}

final class Note extends Model {
  static final ModelDefinition<Note> definition = ModelDefinition<Note>(
    table: 'notes',
    factory: Note.new,
    guarded: const [],
  );

  @override
  ModelDefinition<Note> get modelDefinition => definition;
}
