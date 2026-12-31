import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// A model that exists picks its row by the key it was read or last saved
// with, as Laravel's getKeyForSaveQuery() and getKeyForSelectQuery()
// (`original[key] ?? getKey()`): save(), delete(), a soft delete,
// forceDelete(), refresh() and fresh() (#837). A key changed on the model
// and not yet saved is written by save(), never used to find the row.

/// Run by the `hits` mutator, while it is set.
void Function()? _onHits;

final class Note extends Model {
  static final ModelDefinition<Note> definition = ModelDefinition<Note>(
    table: 'notes',
    factory: Note.new,
    guarded: [],
    mutators: {
      'hits': (_, v) {
        _onHits?.call();
        return v;
      },
    },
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

/// The notes table named with its schema.
final class SchemaNote extends Model {
  static final ModelDefinition<SchemaNote> definition =
      ModelDefinition<SchemaNote>(
        table: 'main.notes',
        factory: SchemaNote.new,
        guarded: [],
      );

  @override
  ModelDefinition<SchemaNote> get modelDefinition => SchemaNote.definition;
}

/// Soft deletes without timestamps.
final class Jot extends Model {
  static final ModelDefinition<Jot> definition = ModelDefinition<Jot>(
    table: 'jots',
    factory: Jot.new,
    guarded: [],
    softDeletes: true,
    timestamps: false,
  );

  @override
  ModelDefinition<Jot> get modelDefinition => Jot.definition;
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
        t.integer('hits').defaultTo(0);
        t.integer('oid').defaultTo(0);
        t.timestamps();
        if (table == 'memos') {
          t.softDeletes();
        }
      });
    }
    await SchemaBuilder(await db.executor()).create('jots', (t) {
      t.id();
      t.string('title').nullable();
      t.softDeletes();
    });
  });

  tearDown(() {
    _onHits = null;
    return db.closeAll();
  });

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

  test('save() that changes the key of a row somebody else deleted takes '
      'the new key for nothing', () async {
    final first = await notes().create({'title': 'first'});
    final other = await notes().create({'title': 'other'});
    final model = (await notes().find(first.key!))!;
    await db.table('notes').where('id', first.key).delete();

    // The other row goes too, and comes back once the save was refused.
    final kept = (await row('notes', other.key!))!;
    await db.table('notes').where('id', other.key).delete();
    model.setAttr('id', other.key);
    await expectLater(model.save(), throwsA(isA<ModelNotFoundException>()));
    await db.table('notes').insert(kept);

    expect(model.original['id'], first.key);
    expect(model.isDirty('id'), isTrue);
    await model.delete();
    expect((await row('notes', other.key!))!['title'], 'other');
  });

  test('and with the other row there all the time', () async {
    final first = await memos().create({'title': 'first'});
    final other = await memos().create({'title': 'other'});
    final model = (await memos().find(first.key!))!;
    await db.table('memos').where('id', first.key).delete();

    model.setAttr('id', other.key);
    await expectLater(model.save(), throwsA(isA<ModelNotFoundException>()));
    await model.forceDelete();
    expect((await row('memos', other.key!))!['title'], 'other');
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
    addTearDown(Clock.restore);
    Clock.travelTo(DateTime.utc(2026, 1, 1, 8));
    final first = await memos().create({'title': 'first'});
    final other = await memos().create({'title': 'other'});
    final model = (await memos().find(first.key!))!;

    model.setAttr('id', other.key);
    model.setAttr('title', 'edited');
    Clock.travelTo(DateTime.utc(2026, 1, 2, 9));
    expect(await model.delete(), isTrue);

    final trashed = (await row('memos', first.key!))!;
    expect('${trashed['deleted_at']}', contains('2026-01-02'));
    expect('${trashed['updated_at']}', contains('2026-01-02'));
    expect(trashed['title'], 'first');
    final untouched = (await row('memos', other.key!))!;
    expect(untouched['deleted_at'], isNull);
    expect('${untouched['updated_at']}', contains('2026-01-01'));
    expect(model.original['updated_at'], model.attributes['updated_at']);
    expect(model.original['deleted_at'], model.attributes['deleted_at']);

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

  test(
    'fresh() reads the row it was read as and leaves the model alone',
    () async {
      final first = await notes().create({'title': 'first'});
      final other = await notes().create({'title': 'other'});
      final model = (await notes().find(first.key!))!;

      model.setAttr('id', other.key);
      final copy = (await model.fresh())!;
      expect(copy.key, first.key);
      expect(copy.getAttr<String>('title'), 'first');
      expect(model.key, other.key);
      expect(model.isDirty('id'), isTrue);
    },
  );

  test('refresh() reads the row it was read as', () async {
    final first = await notes().create({'title': 'first'});
    final other = await notes().create({'title': 'other'});
    final model = (await notes().find(first.key!))!;

    model.setAttr('id', other.key);
    await model.refresh();
    expect(model.key, first.key);
    expect(model.getAttr<String>('title'), 'first');
    expect(model.isDirty(), isFalse);
  });

  test('restore() after a soft delete writes the changes left unsaved to '
      'the row it was read as', () async {
    final first = await memos().create({'title': 'first'});
    final model = (await memos().find(first.key!))!;
    final newKey = (first.key! as int) + 10;

    model.setAttr('id', newKey);
    model.setAttr('title', 'edited');
    await model.delete();
    expect(await model.restore(), isTrue);

    expect(await row('memos', first.key!), isNull);
    final restored = (await row('memos', newKey))!;
    expect(restored['deleted_at'], isNull);
    expect(restored['title'], 'edited');
    expect(model.isDirty(), isFalse);
  });

  test('a null original key falls back to the current key', () async {
    final first = await notes().create({'title': 'first'});
    final model = notes().make({'id': null, 'title': 'draft'})..syncOriginal();
    expect(model.original.containsKey('id'), isTrue);
    model
      ..setAttr('id', first.key)
      ..setAttr('title', 'edited')
      ..exists = true;
    expect(await model.save(), isTrue);
    expect((await row('notes', first.key!))!['title'], 'edited');
  });

  test(
    'a soft delete without timestamps writes and marks deleted_at only',
    () async {
      final first = await Jot.definition.query(db: db).create({'title': 'a'});
      final model = (await Jot.definition.query(db: db).find(first.key!))!;
      model.setAttr('title', 'edited');
      expect(await model.delete(), isTrue);

      final trashed = (await row('jots', first.key!))!;
      expect(trashed['deleted_at'], isNotNull);
      expect(trashed['title'], 'a');
      expect(model.isDirty('deleted_at'), isFalse);
      expect(model.getDirty().keys, ['title']);
      expect(model.original.containsKey('updated_at'), isFalse);
    },
  );

  test('increment() refuses extra that writes the primary key', () async {
    final first = await notes().create({'title': 'first'});
    final model = (await notes().find(first.key!))!;
    final newKey = (first.key! as int) + 10;

    for (final name in ['id', ' ID ']) {
      await expectLater(
        model.increment('hits', 1, {name: newKey}),
        throwsA(isA<ArgumentError>()),
      );
    }
    expect(await row('notes', newKey), isNull);
    final stored = (await row('notes', first.key!))!;
    expect(stored['hits'], 0);
    expect(model.isDirty(), isFalse);
  });

  test(
    'increment() refuses the key with its table and as a JSON path',
    () async {
      final first = await notes().create({'title': 'first'});
      final model = (await notes().find(first.key!))!;
      final newKey = (first.key! as int) + 10;

      for (final name in [
        'notes.id',
        ' NOTES.ID ',
        'id->x',
        'notes.id->x',
        'main.notes.id',
        'main . notes . id',
      ]) {
        await expectLater(
          model.increment('hits', 1, {name: newKey}),
          throwsA(isA<ArgumentError>()),
          reason: name,
        );
      }
      await expectLater(
        model.increment('notes.id'),
        throwsA(isA<ArgumentError>()),
      );
      expect(await row('notes', newKey), isNull);
      expect((await row('notes', first.key!))!['hits'], 0);
    },
  );

  test('increment() of a model whose table has its schema refuses the key '
      'with or without it', () async {
    final first = await notes().create({'title': 'first'});
    final model = (await SchemaNote.definition.query(db: db).find(first.key!))!;
    for (final name in [
      'id',
      'notes.id',
      'main.notes.id',
      ' main . notes.id',
    ]) {
      await expectLater(
        model.increment('hits', 1, {name: 99}),
        throwsA(isA<ArgumentError>()),
        reason: name,
      );
    }
    expect(await model.increment('hits', 1, {'title': 'x'}), 1);
    expect((await row('notes', first.key!))!['hits'], 1);
  });

  test('increment() takes the columns that only look like the key', () async {
    final first = await notes().create({'title': 'first'});
    final model = (await notes().find(first.key!))!;

    // A declared `oid` column, which SQLite reads before its row id.
    expect(await model.increment('oid'), 1);
    expect(await model.increment('hits', 1, {'oid': 5}), 1);
    final stored = (await row('notes', first.key!))!;
    expect(stored['oid'], 5);
    expect(stored['hits'], 1);
    // Another name's `id` (a PostgreSQL composite field) is not the key:
    // SQLite refuses the SQL, not the guard.
    await expectLater(
      model.increment('hits', 1, {'meta.id': 1}),
      throwsA(isNot(isA<ArgumentError>())),
    );
  });

  test('increment() writes extra as it was given: a mutator that adds to '
      'the caller\'s map changes nothing', () async {
    final first = await notes().create({'title': 'first'});
    final model = (await notes().find(first.key!))!;
    final newKey = (first.key! as int) + 10;
    final extra = <String, Object?>{};
    _onHits = () => extra['id'] = newKey;

    expect(await model.increment('hits', 1, extra), 1);
    expect(await row('notes', newKey), isNull);
    expect((await row('notes', first.key!))!['hits'], 1);
    expect(model.keyForSaveQuery, first.key);
  });

  test('increment() of a model that does not exist writes extra as it was '
      'given', () async {
    final first = await notes().create({'title': 'first'});
    final model = notes().make({'id': first.key, 'hits': 0});
    final extra = <String, Object?>{'title': 'edited'};
    final stop = db.listen((_) => extra['title'] = 'changed');
    addTearDown(stop);
    expect(await model.increment('hits', 1, extra), 1);
    expect((await row('notes', first.key!))!['title'], 'edited');
    expect(model.getAttr<String>('title'), 'edited');
  });
}
