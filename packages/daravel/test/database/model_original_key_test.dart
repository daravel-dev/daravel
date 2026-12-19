import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// A model that exists picks its row by the key it was read or last saved
// with, as Laravel's getKeyForSaveQuery() and getKeyForSelectQuery()
// (`original[key] ?? getKey()`): save(), delete(), a soft delete,
// forceDelete(), refresh() and fresh() (#837). A key changed on the model
// and not yet saved is written by save(), never used to find the row.

final class Note extends Model {
  static final ModelDefinition<Note> definition = ModelDefinition<Note>(
    table: 'notes',
    factory: Note.new,
    guarded: [],
  );

  @override
  ModelDefinition<Note> get modelDefinition => Note.definition;
}

final class Memo extends Model {
  static final ModelDefinition<Memo> definition = ModelDefinition<Memo>(
    table: 'memos',
    factory: Memo.new,
    guarded: [],
    softDeletes: true,
  );

  @override
  ModelDefinition<Memo> get modelDefinition => Memo.definition;
}

void main() {
  late DatabaseManager db;
  ModelQuery<Note> notes() => Note.definition.query(db: db);
  ModelQuery<Memo> memos() => Memo.definition.query(db: db);
  Future<Map<String, Object?>?> row(String table, Object id) =>
      db.table(table).where('id', id).first();

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    for (final table in ['notes', 'memos']) {
      await SchemaBuilder(await db.executor()).create(table, (t) {
        t.id();
        t.string('title').nullable();
        t.timestamps();
        if (table == 'memos') {
          t.softDeletes();
        }
      });
    }
  });

  tearDown(() => db.closeAll());

  test(
    'save() updates the row it was read as, and writes the new key',
    () async {
      final first = await notes().create({'title': 'first'});
      final other = await notes().create({'title': 'other'});
      final model = (await notes().find(first.key!))!;
      final newKey = (other.key! as int) + 10;

      model.setAttr('id', newKey);
      model.setAttr('title', 'edited');
      expect(await model.save(), isTrue);

      expect(await row('notes', first.key!), isNull);
      expect((await row('notes', newKey))!['title'], 'edited');
      expect((await row('notes', other.key!))!['title'], 'other');
      expect(model.original['id'], newKey);
      expect(model.isDirty(), isFalse);

      // Saved with its new key, the next save finds the row by it.
      model.setAttr('title', 'again');
      await model.save();
      expect((await row('notes', newKey))!['title'], 'again');
    },
  );

  test('save() never writes into the row that has the new key', () async {
    final first = await notes().create({'title': 'first'});
    final other = await notes().create({'title': 'other'});
    final model = (await notes().find(first.key!))!;

    model.setAttr('id', other.key);
    model.setAttr('title', 'edited');
    // The row it was read as takes the key another row has: the database
    // refuses it, as in Laravel, instead of the other row being edited.
    await expectLater(model.save(), throwsA(isA<QueryException>()));
    expect((await row('notes', other.key!))!['title'], 'other');
    expect((await row('notes', first.key!))!['title'], 'first');
  });

  test('touch() goes by the original key as save() does', () async {
    final first = await notes().create({'title': 'first'});
    final model = (await notes().find(first.key!))!;
    final newKey = (first.key! as int) + 10;
    model.setAttr('id', newKey);
    expect(await model.touch(), isTrue);
    expect(await row('notes', first.key!), isNull);
    expect(await row('notes', newKey), isNotNull);
  });

  test('a model built with its key and no original state saves by its '
      'current key', () async {
    final first = await notes().create({'title': 'first'});
    final model = notes().make()
      ..setAttr('id', first.key)
      ..setAttr('title', 'edited')
      ..exists = true;
    expect(model.original.containsKey('id'), isFalse);
    expect(await model.save(), isTrue);
    expect((await row('notes', first.key!))!['title'], 'edited');
  });

  test('delete() removes the row it was read as', () async {
    final first = await notes().create({'title': 'first'});
    final other = await notes().create({'title': 'other'});
    final model = (await notes().find(first.key!))!;

    model.setAttr('id', other.key);
    expect(await model.delete(), isTrue);
    expect(await row('notes', first.key!), isNull);
    expect(await row('notes', other.key!), isNotNull);
  });

  test('a soft delete marks the row it was read as, writes only deleted_at '
      'and updated_at, and leaves the other changes unsaved', () async {
    final first = await memos().create({'title': 'first'});
    final other = await memos().create({'title': 'other'});
    final model = (await memos().find(first.key!))!;

    model.setAttr('id', other.key);
    model.setAttr('title', 'edited');
    expect(await model.delete(), isTrue);

    final trashed = (await row('memos', first.key!))!;
    expect(trashed['deleted_at'], isNotNull);
    expect(trashed['title'], 'first');
    expect((await row('memos', other.key!))!['deleted_at'], isNull);

    // As Laravel's syncOriginalAttributes(['deleted_at', 'updated_at']).
    expect(model.isDirty('deleted_at'), isFalse);
    expect(model.isDirty('updated_at'), isFalse);
    expect(model.getDirty().keys, unorderedEquals(['id', 'title']));
    expect(model.original['id'], first.key);
    expect(model.original['title'], 'first');
  });

  test('forceDelete() removes the row it was read as', () async {
    final first = await memos().create({'title': 'first'});
    final other = await memos().create({'title': 'other'});
    final model = (await memos().find(first.key!))!;

    model.setAttr('id', other.key);
    expect(await model.forceDelete(), isTrue);
    expect(await db.table('memos').where('id', first.key).first(), isNull);
    expect(await row('memos', other.key!), isNotNull);
  });

  test('refresh() and fresh() read the row it was read as', () async {
    final first = await notes().create({'title': 'first'});
    final other = await notes().create({'title': 'other'});
    final model = (await notes().find(first.key!))!;

    model.setAttr('id', other.key);
    final copy = (await model.fresh())!;
    expect(copy.key, first.key);
    expect(copy.getAttr<String>('title'), 'first');

    await model.refresh();
    expect(model.key, first.key);
    expect(model.getAttr<String>('title'), 'first');
    expect(model.isDirty(), isFalse);
  });
}
