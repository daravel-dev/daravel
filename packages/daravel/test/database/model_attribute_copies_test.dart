import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `attributes`, `original` and `relations` hand out read-only maps that
/// stay as they were when returned: Laravel's `getAttributes()` returns a
/// PHP array, which is a value. The model shares its maps with them until
/// its next write, which copies first (#750); these tests hold every write
/// to that.
final class Owner extends Model {
  static final ModelDefinition<Owner> definition = ModelDefinition<Owner>(
    table: 'owners',
    factory: Owner.new,
    guarded: [],
    hidden: ['secret'],
    casts: {'created_at': Cast.dateTime, 'updated_at': Cast.dateTime},
  );
  @override
  ModelDefinition<Owner> get modelDefinition => definition;
}

final class Note extends Model {
  static final ModelDefinition<Note> definition = ModelDefinition<Note>(
    table: 'notes',
    factory: Note.new,
    guarded: [],
    casts: {
      'created_at': Cast.dateTime,
      'updated_at': Cast.dateTimeFormat('Y-m-d H:i'),
      'flags': Cast.json,
    },
    appends: ['shout'],
    accessors: {'shout': (n) => '${n.attributes['body']}!'.toUpperCase()},
    relations: {'owner': () => BelongsTo<Owner>(() => Owner.definition)},
  );
  @override
  ModelDefinition<Note> get modelDefinition => definition;
}

/// Without timestamps: `save()` writes nothing but the inserted id.
final class Tag extends Model {
  static final ModelDefinition<Tag> definition = ModelDefinition<Tag>(
    table: 'tags',
    factory: Tag.new,
    guarded: [],
    timestamps: false,
  );
  @override
  ModelDefinition<Tag> get modelDefinition => definition;
}

/// What the cast of [Watched] saw of the model while it wrote.
Map<String, Object?>? _seenByCast;
Watched? _watched;

/// A cast whose setter reads the model's attributes, as a closure can.
final class Watched extends Model {
  static final ModelDefinition<Watched> definition = ModelDefinition<Watched>(
    table: 'tags',
    factory: Watched.new,
    guarded: [],
    timestamps: false,
    casts: {
      'name': Cast.custom<String>(
        get: (raw) => raw as String?,
        set: (value) {
          _seenByCast = _watched?.attributes;
          return value?.toUpperCase();
        },
      ),
    },
  );
  @override
  ModelDefinition<Watched> get modelDefinition => definition;
}

/// The same columns with a `visible` list.
final class VisibleNote extends Model {
  static final ModelDefinition<VisibleNote> definition =
      ModelDefinition<VisibleNote>(
        table: 'notes',
        factory: VisibleNote.new,
        visible: ['id', 'body', 'owner'],
        appends: ['shout', 'shout'],
        accessors: {'shout': (n) => 'loud'},
        relations: {'owner': () => BelongsTo<Owner>(() => Owner.definition)},
      );
  @override
  ModelDefinition<VisibleNote> get modelDefinition => definition;
}

Future<DatabaseManager> _database() async {
  final db = DatabaseManager(
    const DatabaseConfig(
      defaultConnection: 'sqlite',
      connections: {
        'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
      },
    ),
  );
  final schema = SchemaBuilder(await db.executor());
  await schema.create('owners', (t) {
    t.id();
    t.string('name');
    t.string('secret').nullable();
    t.integer('score').defaultTo(0);
    t.timestamps();
  });
  await schema.create('tags', (t) {
    t.id();
    t.string('name');
  });
  await schema.create('notes', (t) {
    t.id();
    t.integer('owner_id');
    t.string('body');
    t.text('flags').nullable();
    t.timestamps();
  });
  return db;
}

Map<String, Object?> _ownerRow([int id = 1]) => {
  'id': id,
  'name': 'Ana $id',
  'secret': 's$id',
  'score': 3,
  'created_at': DatabaseDateTime(
    DateTime.utc(2026, 1, 2, 3, 4, 5),
    '2026-01-02 03:04:05',
  ),
  'updated_at': DateTime.utc(2026, 1, 2, 3, 4, 5, 6, 7),
};

Map<String, Object?> _noteRow(int id, int ownerId) => {
  'id': id,
  'owner_id': ownerId,
  'body': 'note "$id" é/ü',
  'flags': '{"a":[1,2],"b":null}',
  'created_at': '2026-02-03 04:05:06',
  'updated_at': DatabaseDateTime(
    DateTime.utc(2026, 2, 3, 4, 5, 6),
    '2026-02-03 04:05:06',
  ),
};

void main() {
  group('attributes', () {
    test('a map returned before a write keeps its values', () {
      final owner = Owner.definition.hydrate(_ownerRow());
      final before = owner.attributes;
      owner.setAttr('name', 'Budi');
      owner['score'] = 9;
      expect(before['name'], 'Ana 1');
      expect(before['score'], 3);
      expect(owner.attributes['name'], 'Budi');
      expect(owner.attributes['score'], 9);
    });

    test('every returned map is read-only', () {
      final owner = Owner.definition.hydrate(_ownerRow());
      expect(() => owner.attributes['name'] = 'x', throwsUnsupportedError);
      expect(() => owner.original['name'] = 'x', throwsUnsupportedError);
      expect(() => owner.relations['x'] = 1, throwsUnsupportedError);
      expect(owner.attributes['name'], 'Ana 1');
    });

    test('a write after a write still leaves the earlier map alone', () {
      final owner = Owner.definition.hydrate(_ownerRow());
      owner.setAttr('name', 'one');
      final first = owner.attributes;
      owner.setAttr('name', 'two');
      final second = owner.attributes;
      owner.forceFill({'name': 'three', 'score': 4});
      expect(first['name'], 'one');
      expect(second['name'], 'two');
      expect(owner.attributes, containsPair('name', 'three'));
    });

    test('hydration copies the row both ways', () {
      final row = _ownerRow();
      final owner = Owner.definition.hydrate(row);
      row['name'] = 'changed row';
      expect(owner.attributes['name'], 'Ana 1');
      expect(owner.original['name'], 'Ana 1');
      owner.setAttr('score', 10);
      expect(row['score'], 3);
    });

    test('a cast that reads attributes does not see its own write', () {
      final model = Watched.definition.hydrate({'id': 1, 'name': 'A'});
      addTearDown(() => _watched = _seenByCast = null);
      _watched = model;
      model.setAttr('name', 'b');
      expect(_seenByCast, {'id': 1, 'name': 'A'});
      expect(model.attributes['name'], 'B');
    });

    test('the id an insert gets leaves an earlier map alone', () async {
      final db = await _database();
      addTearDown(db.closeAll);
      final tag = Tag.definition.newInstance({'name': 'dart'}, db);
      final unsaved = tag.attributes;
      await tag.save();
      expect(unsaved, {'name': 'dart'});
      expect(tag.attributes, {'name': 'dart', 'id': 1});
      expect(tag.isDirty(), isFalse);
    });

    test('replicate gives the copy its own attributes', () {
      final owner = Owner.definition.hydrate(_ownerRow());
      final seen = owner.attributes;
      final copy = owner.replicate() as Owner;
      copy.setAttr('name', 'Copy');
      expect(owner.attributes['name'], 'Ana 1');
      expect(seen['name'], 'Ana 1');
      owner.setAttr('name', 'Source');
      expect(copy.attributes['name'], 'Copy');
      expect(copy.attributes.containsKey('id'), isFalse);
    });

    test('pivot columns leave attributes and original', () {
      final owner = Owner.definition.hydrate({
        ..._ownerRow(),
        'pivot_note_id': 7,
        'pivot_role': 'admin',
      });
      expect(owner.pivot, {'note_id': 7, 'role': 'admin'});
      expect(owner.attributes.keys, isNot(contains('pivot_role')));
      expect(owner.original.keys, isNot(contains('pivot_role')));
      expect(owner.isDirty(), isFalse);
      // A row without pivot columns keeps the pivot of an earlier one.
      owner.hydrateFrom(_ownerRow(2));
      expect(owner.pivot, {'note_id': 7, 'role': 'admin'});
      expect(owner.attributes['name'], 'Ana 2');
    });
  });

  group('original', () {
    test('a write after hydration leaves original alone', () {
      final owner = Owner.definition.hydrate(_ownerRow());
      final original = owner.original;
      expect(owner.isDirty(), isFalse);
      owner.setAttr('name', 'Budi');
      expect(original['name'], 'Ana 1');
      expect(owner.original['name'], 'Ana 1');
      expect(owner.isDirty('name'), isTrue);
      expect(owner.isDirty('score'), isFalse);
      expect(owner.getDirty(), {'name': 'Budi'});
    });

    test('a write after syncOriginal leaves original alone', () {
      final owner = Owner.definition.hydrate(_ownerRow());
      owner.setAttr('name', 'Budi');
      owner.syncOriginal();
      final attributes = owner.attributes;
      expect(owner.isDirty(), isFalse);
      owner.setAttr('name', 'Cita');
      expect(owner.original['name'], 'Budi');
      expect(attributes['name'], 'Budi');
      expect(owner.getDirty(), {'name': 'Cita'});
    });

    test('save, increment and refresh keep the maps apart', () async {
      final db = await _database();
      addTearDown(db.closeAll);
      final owner = Owner.definition.newInstance({'name': 'Ana'}, db);
      final unsaved = owner.attributes;
      await owner.save();
      expect(unsaved.containsKey('id'), isFalse);
      expect(owner.attributes['id'], 1);
      expect(owner.isDirty(), isFalse);

      final saved = owner.attributes;
      final savedOriginal = owner.original;
      await owner.increment('score', 2);
      expect(saved['score'], isNot(2));
      expect(savedOriginal['score'], isNot(2));
      expect(owner.attributes['score'], 2);
      expect(owner.original['score'], 2);
      expect(owner.isDirty(), isFalse);

      owner.setAttr('name', 'Local');
      final local = owner.attributes;
      await owner.refresh();
      expect(local['name'], 'Local');
      expect(owner.attributes['name'], 'Ana');
      expect(owner.isDirty(), isFalse);
      owner.setAttr('name', 'After');
      expect(owner.original['name'], 'Ana');

      owner.setAttr('name', 'Saved again');
      final dirty = owner.attributes;
      await owner.save();
      expect(dirty['name'], 'Saved again');
      owner.setAttr('name', 'Dirty again');
      expect(owner.original['name'], 'Saved again');
      expect(owner.getChanges(), contains('name'));
    });
  });

  group('relations', () {
    test('a map returned before setRelation keeps its entries', () {
      final note = Note.definition.hydrate(_noteRow(1, 1));
      final none = note.relations;
      final owner = Owner.definition.hydrate(_ownerRow());
      note.setRelation('owner', owner);
      final some = note.relations;
      note.setRelation('owner', null);
      expect(none, isEmpty);
      expect(some['owner'], same(owner));
      expect(note.relations['owner'], isNull);
      expect(note.relationLoaded('owner'), isTrue);
    });

    test('refresh drops relations, not those of an earlier map', () async {
      final db = await _database();
      addTearDown(db.closeAll);
      final owner = await Owner.definition.query(db: db).create({'name': 'A'});
      final note = await Note.definition.query(db: db).create({
        'owner_id': owner.key,
        'body': 'b',
      });
      await note.load(['owner']);
      final loaded = note.relations;
      await note.refresh();
      expect(loaded.keys, ['owner']);
      expect(note.relations, isEmpty);
      expect(note.relationLoaded('owner'), isFalse);
      // Written at once: reading `relations` would share the map again.
      await note.refresh();
      note.setRelation('owner', owner);
      expect(Note().relations, isEmpty);
    });

    test('a relation of one model is not one of the next', () {
      Note().setRelation('owner', 1);
      Note().replicate().setRelation('owner', 1);
      expect(Note().relations, isEmpty);
      expect(Note().relationLoaded('owner'), isFalse);
    });
  });

  group('toJson', () {
    // The bytes the encoders wrote before #750 for these models, kept to
    // the byte: the change must not move a key or a value.
    List<Note> page() => [
      for (var id = 1; id <= 3; id++)
        Note.definition.hydrate(_noteRow(id, id))
          ..setRelation('owner', Owner.definition.hydrate(_ownerRow(id))),
    ];

    test('a page with a relation, as Response.json writes it', () {
      final notes = page();
      notes[1].makeHidden(['flags']);
      notes[2]
        ..makeVisible(['secret'])
        ..append(['shout']);
      (notes[2].related<Owner?>('owner')!).makeVisible(['secret']);
      final body = {'data': notes};
      expect(Response.encodeJson(body), _pageJson);
      expect(Response.encodePhpJson(body), _pagePhpJson);
    });

    test('visible, repeated appends and pivot', () {
      final note = VisibleNote.definition.hydrate({
        ..._noteRow(5, 1),
        'pivot_tag_id': 2,
      })..setRelation('owner', Owner.definition.hydrate(_ownerRow()));
      expect(Response.encodeJson(note), _visibleJson);
      note.makeVisible(['owner_id', 'pivot']);
      expect(Response.encodeJson(note), _visibleShownJson);
      note.makeHidden(['body']);
      expect(Response.encodeJson(note), _visibleHiddenJson);
    });
  });
}

const _pageJson =
    r'''{"data":[{"id":1,"owner_id":1,"body":"note \"1\" é/ü","flags":{"a":[1,2],"b":null},"created_at":"2026-02-03T04:05:06.000000Z","updated_at":"2026-02-03 04:05","shout":"NOTE \"1\" É/Ü!","owner":{"id":1,"name":"Ana 1","score":3,"created_at":"2026-01-02T03:04:05.000000Z","updated_at":"2026-01-02T03:04:05.006007Z"}},{"id":2,"owner_id":2,"body":"note \"2\" é/ü","created_at":"2026-02-03T04:05:06.000000Z","updated_at":"2026-02-03 04:05","shout":"NOTE \"2\" É/Ü!","owner":{"id":2,"name":"Ana 2","score":3,"created_at":"2026-01-02T03:04:05.000000Z","updated_at":"2026-01-02T03:04:05.006007Z"}},{"id":3,"owner_id":3,"body":"note \"3\" é/ü","flags":{"a":[1,2],"b":null},"created_at":"2026-02-03T04:05:06.000000Z","updated_at":"2026-02-03 04:05","shout":"NOTE \"3\" É/Ü!","owner":{"id":3,"name":"Ana 3","secret":"s3","score":3,"created_at":"2026-01-02T03:04:05.000000Z","updated_at":"2026-01-02T03:04:05.006007Z"}}]}''';
const _pagePhpJson =
    r'''{"data":[{"id":1,"owner_id":1,"body":"note \"1\" \u00e9\/\u00fc","flags":{"a":[1,2],"b":null},"created_at":"2026-02-03T04:05:06.000000Z","updated_at":"2026-02-03 04:05","shout":"NOTE \"1\" \u00c9\/\u00dc!","owner":{"id":1,"name":"Ana 1","score":3,"created_at":"2026-01-02T03:04:05.000000Z","updated_at":"2026-01-02T03:04:05.006007Z"}},{"id":2,"owner_id":2,"body":"note \"2\" \u00e9\/\u00fc","created_at":"2026-02-03T04:05:06.000000Z","updated_at":"2026-02-03 04:05","shout":"NOTE \"2\" \u00c9\/\u00dc!","owner":{"id":2,"name":"Ana 2","score":3,"created_at":"2026-01-02T03:04:05.000000Z","updated_at":"2026-01-02T03:04:05.006007Z"}},{"id":3,"owner_id":3,"body":"note \"3\" \u00e9\/\u00fc","flags":{"a":[1,2],"b":null},"created_at":"2026-02-03T04:05:06.000000Z","updated_at":"2026-02-03 04:05","shout":"NOTE \"3\" \u00c9\/\u00dc!","owner":{"id":3,"name":"Ana 3","secret":"s3","score":3,"created_at":"2026-01-02T03:04:05.000000Z","updated_at":"2026-01-02T03:04:05.006007Z"}}]}''';
const _visibleJson =
    r'''{"id":5,"body":"note \"5\" é/ü","owner":{"id":1,"name":"Ana 1","score":3,"created_at":"2026-01-02T03:04:05.000000Z","updated_at":"2026-01-02T03:04:05.006007Z"}}''';
const _visibleShownJson =
    r'''{"id":5,"owner_id":1,"body":"note \"5\" é/ü","owner":{"id":1,"name":"Ana 1","score":3,"created_at":"2026-01-02T03:04:05.000000Z","updated_at":"2026-01-02T03:04:05.006007Z"},"pivot":{"tag_id":2}}''';
const _visibleHiddenJson =
    r'''{"id":5,"owner_id":1,"owner":{"id":1,"name":"Ana 1","score":3,"created_at":"2026-01-02T03:04:05.000000Z","updated_at":"2026-01-02T03:04:05.006007Z"},"pivot":{"tag_id":2}}''';
