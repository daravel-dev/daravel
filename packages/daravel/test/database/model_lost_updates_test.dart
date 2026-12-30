import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// #851: a change made to a model reaches its row, also where Laravel
/// takes it for saved without writing it. Each test reads the row back.
/// `daravel_mysql/test/orm_matrix_test.dart` runs these on MySQL.
const _table = 'lost_update_docs';

final class Doc extends Model {
  static final ModelDefinition<Doc> definition = ModelDefinition<Doc>(
    table: _table,
    factory: Doc.new,
    guarded: [],
    casts: {
      'price': Cast.decimalString(2),
      'meta': Cast.json,
      // A custom cast that hands on what it is given.
      'custom': Cast.custom<Object>(
        get: (raw) => raw is String ? jsonDecode(raw) as Object? : raw,
        set: (value) => value == null ? null : jsonEncode(value),
      ),
      // One that leaves the encoding to the driver.
      'handed': Cast.custom<Object>(
        get: (raw) => raw is String ? jsonDecode(raw) as Object? : raw,
        set: (value) => value,
      ),
    },
    accessors: {'raw_free': (model) => model.attributes['free']},
    observers: const [DocObserver()],
  );

  @override
  ModelDefinition<Doc> get modelDefinition => definition;
}

/// Runs the function a test gives for an event.
final class DocObserver extends ModelObserver<Doc> {
  const DocObserver();

  static final Map<String, FutureOr<void> Function(Doc)> on = {};

  Future<bool?> _run(String event, Doc model) async {
    await on[event]?.call(model);
    return null;
  }

  @override
  FutureOr<bool?> saving(Doc model) => _run('saving', model);
  @override
  FutureOr<bool?> saved(Doc model) => _run('saved', model);
  @override
  FutureOr<bool?> creating(Doc model) => _run('creating', model);
  @override
  FutureOr<bool?> created(Doc model) => _run('created', model);
  @override
  FutureOr<bool?> updating(Doc model) => _run('updating', model);
  @override
  FutureOr<bool?> updated(Doc model) => _run('updated', model);
  @override
  FutureOr<bool?> deleting(Doc model) => _run('deleting', model);
  @override
  FutureOr<bool?> deleted(Doc model) => _run('deleted', model);
}

/// Owners to touch that an application works out, and sometimes cannot.
final class Owners extends ListBase<String> {
  static bool fails = false;
  static List<String> names = const [];

  /// How often it was asked whether there are any.
  static int asked = 0;

  @override
  bool get isEmpty {
    asked++;
    return super.isEmpty;
  }

  @override
  int get length => fails ? throw StateError('touches') : names.length;
  @override
  set length(int length) => throw UnsupportedError('length');
  @override
  String operator [](int index) => names[index];
  @override
  void operator []=(int index, String value) => throw UnsupportedError('[]=');
}

/// A model that nobody hears of.
final class Unheard extends Model {
  static final ModelDefinition<Unheard> definition = ModelDefinition<Unheard>(
    table: _table,
    factory: Unheard.new,
    guarded: [],
    touches: Owners(),
    relations: {
      'owner': () =>
          BelongsTo<Unheard>(() => Unheard.definition, foreignKey: 'hits'),
    },
  );

  @override
  ModelDefinition<Unheard> get modelDefinition => definition;
}

/// A default of a type no copy has, and casts that read it by that type.
final class TypedDefaults extends Model {
  static final ModelDefinition<TypedDefaults> definition =
      ModelDefinition<TypedDefaults>(
        table: _table,
        factory: TypedDefaults.new,
        attributes: {
          'meta': <String, int>{'n': 1},
          'custom': <String, int>{'n': 1},
          'free': <String, int>{'n': 1},
          'handed': <String, dynamic>{'n': 1},
        },
        casts: {
          'meta': Cast.json,
          'custom': Cast.custom<Map<String, int>>(
            get: (raw) => raw as Map<String, int>?,
            set: (value) => value,
          ),
        },
      );

  @override
  ModelDefinition<TypedDefaults> get modelDefinition => definition;
}

/// The types of [value] and of all it holds.
String typesOf(Object? value) => switch (value) {
  final List<Object?> list => '${list.runtimeType}${list.map(typesOf)}',
  final Map<Object?, Object?> map =>
    '${map.runtimeType}${map.values.map(typesOf)}',
  _ => '${value.runtimeType}',
};

void modelLostUpdateTests(DatabaseOpener open) {
  late DatabaseManager db;
  late List<String> writes;

  setUp(() async {
    db = open();
    final schema = await freshSchema(db, [_table]);
    await schema.create(_table, (t) {
      t.id();
      t.string('title').nullable();
      t.string('slug').nullable();
      t.integer('hits').defaultTo(0);
      t.integer('score').nullable();
      t.decimal('price', precision: 8, scale: 2).nullable();
      t.json('meta').nullable();
      t.json('free').nullable();
      t.json('custom').nullable();
      t.json('handed').nullable();
      t.binary('data').nullable();
      t.timestamps(precision: 3);
    });
    if (db.dialectOf() == SqlDialect.postgres) {
      await db.statement('ALTER TABLE $_table ADD COLUMN nums integer[]');
    }
    writes = [];
    db.listen((event) {
      if (event.sql.toLowerCase().startsWith('update')) {
        writes.add(event.sql);
      }
    });
    // Whole seconds, and the same one for every stamp of a test.
    Clock.fake(DateTime.utc(2026, 1, 2, 3, 4, 5));
  });
  tearDown(() async {
    DocObserver.on.clear();
    Clock.restore();
    await db.closeAll();
  });

  Future<Doc> make(Map<String, Object?> values) async {
    final made = await Doc.definition.query(db: db).create(values);
    return (await Doc.definition.query(db: db).find(made.key!))!;
  }

  /// [column] of [doc]'s row, JSON decoded.
  Future<Object?> stored(Doc doc, String column) async {
    final row = (await db.table(_table).where('id', doc.key).first())!;
    final value = row[column];
    return value is String && '[{'.contains(value[0])
        ? jsonDecode(value)
        : value;
  }

  group('a value read, edited in place and set back is saved:', () {
    test('Cast.json, at any depth', () async {
      final doc = await make({
        'meta': {
          'views': 1,
          'tags': ['a'],
          'deep': {
            'list': [
              {'n': 1},
            ],
          },
        },
      });
      final meta = doc.getAttr<Map<String, Object?>>('meta');
      meta['views'] = 2;
      (meta['tags']! as List).add('b');
      (((meta['deep']! as Map)['list'] as List).single as Map)['n'] = 2;
      doc.setAttr('meta', meta);
      expect(doc.isDirty('meta'), isTrue);
      await doc.save();
      final expected = {
        'views': 2,
        'tags': ['a', 'b'],
        'deep': {
          'list': [
            {'n': 2},
          ],
        },
      };
      expect(await stored(doc, 'meta'), expected);

      // Again on the model just saved, and on one refreshed.
      for (final n in [3, 4]) {
        final again = doc.getAttr<Map<String, Object?>>('meta');
        again['views'] = n;
        doc.setAttr('meta', again);
        await doc.save();
        expect(await stored(doc, 'meta'), {...expected, 'views': n});
        await doc.refresh();
      }
    });

    test('only an element deep inside', () async {
      final doc = await make({
        'meta': [
          {
            'list': [
              [1],
            ],
          },
        ],
      });
      final meta = doc.getAttr<List<Object?>>('meta');
      (((meta.single! as Map)['list'] as List).single as List).add(2);
      doc.setAttr('meta', meta);
      await doc.save();
      expect(await stored(doc, 'meta'), [
        {
          'list': [
            [1, 2],
          ],
        },
      ]);
    });

    test('a JSON list, through operator []', () async {
      final doc = await make({
        'meta': [1, 2],
      });
      final list = doc['meta']! as List<Object?>;
      list.add(3);
      doc['meta'] = list;
      await doc.save();
      expect(await stored(doc, 'meta'), [1, 2, 3]);
    });

    test('a custom cast that returns what the driver gave', () async {
      final doc = await make({
        'custom': {
          'a': [1],
        },
      });
      final value = doc.getAttr<Map<String, Object?>>('custom');
      (value['a']! as List).add(2);
      doc.setAttr('custom', value);
      await doc.save();
      expect(await stored(doc, 'custom'), {
        'a': [1, 2],
      });
    });

    test('bytes', () async {
      final doc = await make({
        'data': Uint8List.fromList([1, 2, 3]),
      });
      for (final byte in [9, 8]) {
        final data = doc.getAttr<Uint8List>('data');
        data[0] = byte;
        doc.setAttr('data', data);
        expect(doc.isDirty('data'), isTrue);
        await doc.save();
        expect(await stored(doc, 'data'), [byte, 2, 3]);
      }
    });

    test('a JSON column without a cast, and the maps attributes, original, '
        'getDirty() and getChanges() hand out', () async {
      final doc = await make({
        'free': {'n': 0},
      });
      if (doc.attributes['free'] is String) {
        return; // Text on SQLite and MySQL: nothing to edit.
      }
      final readers = <String, Object? Function()>{
        'getAttr': () => doc.getAttr<Object?>('free'),
        'accessor': () => doc.getAttr<Object?>('raw_free'),
        'attributes': () => doc.attributes['free'],
        'attributes.values': () =>
            doc.attributes.values.whereType<Map<Object?, Object?>>().first,
        'attributes.entries': () => doc.attributes.entries
            .firstWhere((entry) => entry.key == 'free')
            .value,
        'original': () => doc.original['free'],
        'toMap': () => doc.toMap()['free'],
        'getChanges': () => doc.getChanges()['free'],
        'replicate': () => (doc.replicate() as Doc)['free'],
      };
      var n = 0;
      // The first save makes getChanges() hold the column.
      doc.setAttr('free', {'n': ++n});
      await doc.save();
      for (final MapEntry(key: name, value: read) in readers.entries) {
        final value = read()! as Map;
        value['n'] = ++n;
        doc.setAttr('free', value);
        await doc.save();
        expect(await stored(doc, 'free'), {'n': n}, reason: name);
        await doc.refresh();
        doc.setAttr('free', {'n': ++n});
        final dirty = doc.getDirty()['free']! as Map;
        await doc.save();
        dirty['n'] = ++n;
        doc.setAttr('free', dirty);
        await doc.save();
        expect(await stored(doc, 'free'), {'n': n}, reason: 'getDirty');
      }
    });

    test('the object a caller keeps after setting and saving it', () async {
      final doc = await make({});
      final value = <String, Object?>{'n': 1};
      doc.setAttr('free', value);
      await doc.save();
      value['n'] = 2;
      doc.setAttr('free', value);
      await doc.save();
      expect(await stored(doc, 'free'), {'n': 2});
      doc.syncOriginal();
      value['n'] = 3;
      doc.setAttr('free', value);
      await doc.save();
      expect(await stored(doc, 'free'), {'n': 3});
    });

    test('a PostgreSQL array', () async {
      if (db.dialectOf() != SqlDialect.postgres) {
        return;
      }
      final doc = await make({
        'nums': [1, 2],
      });
      for (final n in [3, 4]) {
        final nums = doc.getAttr<List<int?>>('nums');
        nums.add(n);
        doc.setAttr('nums', nums);
        await doc.save();
      }
      expect(await stored(doc, 'nums'), [1, 2, 3, 4]);
    });
  });

  group('a list or map of a type its copy cannot have:', () {
    // Each made anew: the tests edit them.
    final values = <String, Object Function(int n)>{
      'a list of maps': (n) => [
        {'n': n},
      ],
      'lists of lists of maps': (n) => [
        [
          {'n': n},
        ],
        <Map<String, int>>[],
      ],
      'a list of maps in a map': (n) => {
        'lines': [
          {'n': n},
        ],
      },
      'the same in a map as jsonDecode gives': (n) => <String, dynamic>{
        'lines': [
          {'n': n},
        ],
        'map': {'n': n},
      },
      'typed_data in a map': (n) => <String, dynamic>{
        'doubles': [
          Float64List.fromList([n + .5]),
        ],
        'ints': Int32List.fromList([n]),
        'bytes': Uint8List.fromList([n]).asUnmodifiableView(),
      },
      'a list of constant maps': (n) => <String, dynamic>{
        'lines': <Map<String, dynamic>>[const {}, const {}],
        'n': n,
      },
    };
    for (final MapEntry(key: name, value: of) in values.entries) {
      for (final column in ['free', 'handed']) {
        test('$name, $column', () async {
          if (of(1) is List && db.dialectOf() == SqlDialect.postgres) {
            return; // The driver sends a list as an array, never as JSON.
          }
          // As JSON gives it back, whatever the types.
          Object? json(int n) => jsonDecode(jsonEncode(of(n)));
          void readsAs(Doc doc, int n) {
            final read = doc.getAttr<Object?>(column);
            expect(read, of(n));
            expect(typesOf(read), typesOf(of(n)));
          }

          final doc = Doc()..attachDatabase(db);
          doc.setAttr(column, of(1));
          expect(doc.getDirty()[column], of(1));
          await doc.save();
          expect(await stored(doc, column), json(1));
          expect(doc.isDirty(), isFalse);
          readsAs(doc, 1);

          doc.setAttr(column, of(2));
          expect(doc.getDirty()[column], of(2));
          await doc.save();
          expect(doc.getChanges()[column], of(2));
          expect(await stored(doc, column), json(2));
          expect(doc.isDirty(), isFalse);
          readsAs(doc, 2);

          doc.setAttr(column, of(3));
          doc.syncOriginal();
          expect(doc.isDirty(), isFalse);
          expect(doc.original[column], of(3));
          readsAs(doc, 3);

          // The caller's own object, edited and set again.
          final value = of(4);
          doc.setAttr(column, value);
          await doc.save();
          if (value is Map<String, dynamic> && value['map'] is Map) {
            (value['map'] as Map)['n'] = 5;
            doc.setAttr(column, value);
            await doc.save();
            expect(await stored(doc, column), value);
          }
        });
      }
    }

    test('a set, which no driver stores, is kept as it is', () {
      final doc = Doc()
        ..setAttr('free', {
          'tags': [
            {'a'},
          ],
        });
      expect(doc.getDirty()['free'], {
        'tags': [
          {'a'},
        ],
      });
      doc.syncOriginal();
      expect(doc.isDirty(), isFalse);
      expect(doc.getAttr<Map<String, List<Set<String>>>>('free')['tags'], [
        {'a'},
      ]);
    });

    test('a default read by its type', () {
      final model = TypedDefaults();
      for (final column in ['meta', 'custom', 'free']) {
        expect(model.getAttr<Map<String, int>>(column), {'n': 1});
      }
    });

    test('bytes a driver gives as a view, under a custom cast', () {
      final buffer = Uint8List.fromList([0, 1, 2]);
      final doc = Doc()
        ..hydrateFrom({'id': 1, 'handed': Uint8List.sublistView(buffer, 1)});
      final bytes = doc.getAttr<Uint8List>('handed');
      bytes[0] = 9;
      doc.setAttr('handed', bytes);
      expect(doc.getDirty(), {
        'handed': [9, 2],
      });
    });

    test('a default edited in place is saved once it is set back', () async {
      Future<void> saves(int n, void Function(TypedDefaults) edit) async {
        final model = TypedDefaults()..attachDatabase(db);
        edit(model);
        await model.save();
        final row = (await db.table(_table).where('id', model.key).first())!;
        final value = row['handed'];
        expect(value is String ? jsonDecode(value) : value, {'n': n});
      }

      await saves(1, (m) => m.getAttr<Map<String, dynamic>>('handed')['n'] = 2);
      await saves(2, (m) {
        final value = m.getAttr<Map<String, dynamic>>('handed');
        value['n'] = 2;
        m.setAttr('handed', value);
      });
      // The definition's own is as it was.
      expect(TypedDefaults()['handed'], {'n': 1});
    });

    test('jsonb[] on PostgreSQL gets the maps as they were set', () async {
      if (db.dialectOf() != SqlDialect.postgres) {
        return;
      }
      await db.statement('ALTER TABLE $_table ADD COLUMN docs jsonb[]');
      final doc = Doc()..attachDatabase(db);
      // package:postgres encodes maps of two types, not of one.
      doc.setAttr('docs', [
        {'n': 1},
        {'s': 'a'},
      ]);
      await doc.save();
      expect(await stored(doc, 'docs'), [
        {'n': 1},
        {'s': 'a'},
      ]);
      doc.setAttr('docs', [
        {'n': 2},
        {'s': 'b'},
      ]);
      await doc.save();
      expect(await stored(doc, 'docs'), [
        {'n': 2},
        {'s': 'b'},
      ]);
    });
  });

  test('a value read and edited in place, but not set back, is not saved, '
      'on every database', () async {
    final doc = await make({
      'meta': {'n': 1},
      'free': {'n': 1},
    });
    Future<void> edit(String title) async {
      for (final column in ['meta', 'free']) {
        if (doc[column] case final Map<Object?, Object?> value) {
          value['n'] = 2;
        }
      }
      expect(doc.isDirty(), isFalse, reason: title);
      doc.setAttr('title', title);
      await doc.save();
      expect(await stored(doc, 'meta'), {'n': 1}, reason: title);
      expect(await stored(doc, 'free'), {'n': 1}, reason: title);
    }

    await edit('read');
    await doc.refresh();
    await edit('refreshed');
    doc.setAttr('free', <String, dynamic>{'n': 1, 'm': 1});
    await doc.save();
    doc.setAttr('free', <String, dynamic>{'n': 1});
    await doc.save();
    await edit('saved');
  });

  test('a list set on a model and edited before the save is saved as '
      'edited', () async {
    if (db.dialectOf() != SqlDialect.postgres) {
      return;
    }
    final doc = Doc()..attachDatabase(db);
    doc.setAttr('nums', <int>[1]);
    doc.getAttr<List<int>>('nums').add(2);
    await doc.save();
    expect(await stored(doc, 'nums'), [1, 2]);
  });

  group('an updating observer that leaves nothing to write', () {
    test('by putting the value back: no statement, no updated', () async {
      final doc = await make({'title': 'a'});
      final events = <String>[];
      DocObserver.on['updating'] = (m) =>
          m.setAttr('title', m.original['title']);
      DocObserver.on['updated'] = (m) => events.add('updated');
      DocObserver.on['saved'] = (m) => events.add('saved');
      doc.setAttr('title', 'b');
      expect(await doc.save(), isTrue);
      // Nor for updated_at alone, in a later second.
      Clock.fake(Clock.now().add(const Duration(seconds: 5)));
      doc.setAttr('title', 'b');
      expect(await doc.save(), isTrue);
      expect(writes, isEmpty);
      expect(events, ['saved', 'saved']);
      expect(doc.getChanges(), isEmpty);
      expect(await stored(doc, 'title'), 'a');
    });

    test('by saving the model itself', () async {
      final doc = await make({'title': 'a'});
      DocObserver.on['updating'] = (m) async {
        await m.saveQuietly();
        Clock.fake(Clock.now().add(const Duration(seconds: 5)));
      };
      doc.setAttr('title', 'b');
      expect(await doc.save(), isTrue);
      expect(writes, hasLength(1));
      expect(await stored(doc, 'title'), 'b');
      expect(doc.isDirty(), isFalse);
    });
  });

  group('a value an observer sets after the write', () {
    for (final event in ['created', 'saved']) {
      test('in $event of an insert stays dirty, and the next save writes '
          'it', () async {
        DocObserver.on[event] = (m) => m.setAttr('slug', 'doc-${m.key}');
        final doc = await Doc.definition.query(db: db).create({'title': 'a'});
        DocObserver.on.clear();
        expect(doc.getDirty(), {'slug': 'doc-${doc.key}'});
        expect(await stored(doc, 'slug'), isNull);
        await doc.save();
        expect(await stored(doc, 'slug'), 'doc-${doc.key}');
        expect(doc.isDirty(), isFalse);
      });
    }

    for (final event in ['updated', 'saved']) {
      test('in $event of an update stays dirty, also for a column the save '
          'wrote', () async {
        final doc = await make({'title': 'a'});
        DocObserver.on[event] = (m) =>
            m.forceFill({'title': 'late', 'slug': 's'});
        doc.setAttr('title', 'b');
        await doc.save();
        DocObserver.on.clear();
        expect(doc.original['title'], 'b');
        expect(doc.getDirty(), {'title': 'late', 'slug': 's'});
        await doc.save();
        expect(await stored(doc, 'title'), 'late');
        expect(await stored(doc, 'slug'), 's');
      });
    }

    test('in saved of a save with nothing to write stays dirty', () async {
      final doc = await make({'title': 'a'});
      DocObserver.on['saved'] = (m) => m.setAttr('slug', 's');
      await doc.save();
      DocObserver.on.clear();
      expect(doc.getDirty(), {'slug': 's'});
      await doc.save();
      expect(await stored(doc, 'slug'), 's');
    });

    test('in updated of an increment stays dirty', () async {
      final doc = await make({'hits': 1});
      DocObserver.on['updated'] = (m) => m.setAttr('hits', 50);
      await doc.increment('hits');
      DocObserver.on.clear();
      expect(await stored(doc, 'hits'), 2);
      expect(doc.getDirty(), {'hits': 50});
      await doc.save();
      expect(await stored(doc, 'hits'), 50);
    });

    test('while the statement runs stays dirty', () async {
      final doc = await make({'title': 'a'});
      db.listen((event) {
        if (event.sql.toLowerCase().startsWith('update')) {
          doc.setAttr('slug', 'late');
        }
      });
      doc.setAttr('title', 'b');
      await doc.save();
      expect(writes.single, isNot(contains('slug')));
      expect(doc.isDirty('slug'), isTrue);
      expect(await stored(doc, 'slug'), isNull);
      await doc.save();
      expect(await stored(doc, 'slug'), 'late');
    });
  });

  group('a save inside an observer', () {
    test('keeps its own result, and writes only what the row lacks', () async {
      final doc = await make({'title': 'a'});
      DocObserver.on['updated'] = (m) async {
        if (m['slug'] == null) {
          m.setAttr('slug', 's');
          await m.save();
          expect(m.isDirty(), isFalse);
        }
      };
      doc.setAttr('title', 'b');
      await doc.save();
      expect(writes, hasLength(2));
      expect(writes.last, isNot(contains('title')));
      expect(await stored(doc, 'title'), 'b');
      expect(await stored(doc, 'slug'), 's');
      expect(doc.isDirty(), isFalse);
      expect(doc.original['title'], 'b');
      expect(doc.original['slug'], 's');
    });

    test('writes a value put back to the one before the save', () async {
      final doc = await make({'title': 'a'});
      DocObserver.on['updated'] = (m) async {
        if (m['title'] == 'b') {
          m.setAttr('title', 'a');
          await m.save();
        }
      };
      doc.setAttr('title', 'b');
      await doc.save();
      expect(doc['title'], 'a');
      expect(await stored(doc, 'title'), 'a');
      expect(doc.isDirty(), isFalse);
    });

    test('with nothing new writes nothing', () async {
      final doc = await make({'title': 'a'});
      DocObserver.on['updated'] = (m) => m.save();
      doc.setAttr('title', 'b');
      await doc.save();
      expect(writes, hasLength(1));
      expect(await stored(doc, 'title'), 'b');
    });

    test('finds the row of a save that changed the key', () async {
      final doc = await make({'title': 'a'});
      DocObserver.on['updated'] = (m) async {
        if (m['slug'] == null) {
          expect(m.keyForSaveQuery, 77);
          expect((await m.fresh())!['title'], 'b');
          m.setAttr('slug', 's');
          await m.save();
        }
      };
      doc.forceFill({'id': 77, 'title': 'b'});
      await doc.save();
      expect(await stored(doc, 'slug'), 's');
    });

    test('that throws, and is caught, leaves the outer save its own', () async {
      final doc = await make({'title': 'a'});
      DocObserver.on['updated'] = (m) async {
        if (m['slug'] == null) {
          m.setAttr('slug', 's');
          await expectLater(m.save(), throwsStateError);
        } else {
          throw StateError('nested');
        }
      };
      doc.setAttr('title', 'b');
      await doc.save();
      DocObserver.on.clear();
      expect(doc.original['title'], 'b');
      expect(doc.isDirty('title'), isFalse);
      expect(doc.isDirty('slug'), isTrue);
      await doc.save();
      expect(await stored(doc, 'slug'), 's');
    });

    test('an increment in one keeps the updated_at it wrote', () async {
      final doc = await make({'title': 'a', 'hits': 1});
      final later = Clock.now().add(const Duration(seconds: 5));
      DocObserver.on['updated'] = (m) async {
        Clock.fake(later);
        await m.withoutEvents(() => m.increment('hits'));
      };
      doc.setAttr('title', 'b');
      await doc.save();
      expect(doc.isDirty(), isFalse);
      expect(doc.original['updated_at'], later);
    });

    test('later observers see what an increment left of the save', () async {
      final doc = await make({'title': 'a', 'hits': 1});
      Object? dirty;
      DocObserver.on['updated'] = (m) async {
        await m.withoutEvents(() => m.increment('hits'));
      };
      DocObserver.on['saved'] = (m) => dirty = m.isDirty('title');
      doc.setAttr('title', 'b');
      await doc.save();
      expect(dirty, isTrue);
      expect(doc.isDirty(), isFalse);
      expect(doc.original['hits'], 2);
      expect(await stored(doc, 'hits'), 2);
      expect(await stored(doc, 'title'), 'b');
    });
  });

  test('a save whose observer throws leaves what it wrote to be written '
      'again, also a value put back', () async {
    final doc = await make({'title': 'a'});
    DocObserver.on['updated'] = (m) => throw StateError('updated');
    doc.setAttr('title', 'b');
    await expectLater(doc.save(), throwsStateError);
    DocObserver.on.clear();
    expect(doc.original['title'], 'a');
    expect(doc.isDirty('title'), isTrue);
    // The row holds b, or a if a transaction rolled back: write either way.
    doc.setAttr('title', 'a');
    await doc.save();
    expect(await stored(doc, 'title'), 'a');
    // Once written, it is as any other.
    writes.clear();
    await doc.save();
    expect(writes, isEmpty);
  });

  group('what an observer wrote in a transaction that its error rolls back '
      'is written by the next save:', () {
    final kinds = <String, Future<void> Function(Doc)>{
      'a save': (m) => m.save(),
      'a quiet save': (m) => m.saveQuietly(),
    };
    for (final MapEntry(key: name, value: write) in kinds.entries) {
      for (final event in ['saving', 'updating', 'updated', 'saved']) {
        test('$name in $event', () async {
          final doc = await make({'title': 'a', 'slug': 'a', 'hits': 0});
          DocObserver.on[event] = (m) async {
            DocObserver.on.clear();
            m.setAttr('slug', 'b');
            await write(m);
            throw StateError(event);
          };
          doc.setAttr('title', 'b');
          await expectLater(db.transaction(doc.save), throwsStateError);
          expect(await stored(doc, 'slug'), 'a');
          await doc.save();
          expect(await stored(doc, 'title'), 'b');
          expect(await stored(doc, 'slug'), 'b');
        });
      }
    }

    test('a quiet save in saving, when updating throws', () async {
      final doc = await make({'title': 'a', 'slug': 'a', 'hits': 0});
      DocObserver.on['saving'] = (m) async {
        DocObserver.on.remove('saving');
        m.setAttr('slug', 'b');
        await m.saveQuietly();
        m.setAttr('hits', 1);
      };
      DocObserver.on['updating'] = (m) => throw StateError('updating');
      doc.setAttr('title', 'b');
      await expectLater(db.transaction(doc.save), throwsStateError);
      DocObserver.on.clear();
      await doc.save();
      expect(await stored(doc, 'title'), 'b');
      expect(await stored(doc, 'slug'), 'b');
    });

    test('an increment in updated', () async {
      final doc = await make({'title': 'a', 'hits': 1});
      DocObserver.on['updated'] = (m) async {
        DocObserver.on.clear();
        await m.increment('hits', 2);
        throw StateError('updated');
      };
      doc.setAttr('title', 'b');
      await expectLater(db.transaction(doc.save), throwsStateError);
      expect(await stored(doc, 'hits'), 1);
      await doc.save();
      expect(doc.getAttr<Object>('hits'), 3);
      expect(await stored(doc, 'hits'), 3);
    });

    test('a save in the updated of an increment', () async {
      final doc = await make({'slug': 'a', 'hits': 1});
      DocObserver.on['updated'] = (m) async {
        DocObserver.on.clear();
        m.setAttr('slug', 'b');
        await m.saveQuietly();
        throw StateError('updated');
      };
      await expectLater(
        db.transaction(() => doc.increment('hits')),
        throwsStateError,
      );
      await doc.save();
      expect(await stored(doc, 'slug'), 'b');
      expect(await stored(doc, 'hits'), 2);
    });

    test('and not once more after that', () async {
      final doc = await make({'title': 'a', 'slug': 'a'});
      DocObserver.on['updated'] = (m) async {
        DocObserver.on.clear();
        m.setAttr('slug', 'b');
        await m.saveQuietly();
      };
      doc.setAttr('title', 'b');
      await doc.save();
      DocObserver.on['updated'] = (m) => throw StateError('updated');
      doc.setAttr('title', 'c');
      await expectLater(doc.save(), throwsStateError);
      DocObserver.on.clear();
      writes.clear();
      await doc.save();
      expect(writes.single, isNot(contains('slug')));
    });
  });

  test('a save that nobody hears of asks once whether it has owners to '
      'touch', () async {
    final doc = await Unheard.definition.query(db: db).create({'title': 'a'});
    Owners.names = ['owner'];
    addTearDown(() => Owners.names = const []);
    doc.setAttr('title', 'b');
    Owners.asked = 0;
    await doc.save();
    expect(Owners.asked, 1);
  });

  test('a save that nobody hears of and whose owners to touch throw is '
      'written again after the rollback', () async {
    final doc = await Unheard.definition.query(db: db).create({'title': 'a'});
    addTearDown(() => Owners.fails = false);
    await expectLater(
      db.transaction(() async {
        doc.setAttr('title', 'b');
        Owners.fails = true;
        await doc.save();
      }),
      throwsStateError,
    );
    Owners.fails = false;
    Future<Object?> title() async =>
        (await db.table(_table).where('id', doc.key).first())!['title'];
    expect(await title(), 'a');
    await doc.save();
    expect(await title(), 'b');
  });

  group('a save that changed the key, and whose observer threw,', () {
    /// Row 1 saved as row 77 with title b, by a save that threw.
    Future<Doc> moved({bool rollBack = false}) async {
      final doc = await make({'title': 'a'});
      DocObserver.on['updated'] = (m) => throw StateError('updated');
      doc.forceFill({'id': 77, 'title': 'b'});
      await expectLater(
        rollBack ? db.transaction(() => doc.save()) : doc.save(),
        throwsStateError,
      );
      DocObserver.on.clear();
      expect(await db.table(_table).pluck('title'), [rollBack ? 'a' : 'b']);
      return doc;
    }

    for (final rollBack in [false, true]) {
      final state = rollBack ? 'rolled back' : 'written';
      final old = rollBack ? 1 : 77;

      test('$state: the next save writes the row', () async {
        final doc = await moved(rollBack: rollBack);
        doc.setAttr('title', 'c');
        expect(await doc.save(), isTrue);
        final rows = await db.table(_table).get();
        expect(rows.map((row) => (row['id'], row['title'])), [(77, 'c')]);
        expect(doc.isDirty(), isFalse);
        expect(doc.keyForSaveQuery, 77);
        writes.clear();
        await doc.save();
        expect(writes, isEmpty);
      });

      test('$state: the key put back is written', () async {
        final doc = await moved(rollBack: rollBack);
        doc.forceFill({'id': 1, 'title': 'c'});
        await doc.save();
        final rows = await db.table(_table).get();
        expect(rows.map((row) => (row['id'], row['title'])), [(1, 'c')]);
        expect(doc.isDirty(), isFalse);
      });

      test('$state: a third key', () async {
        final doc = await moved(rollBack: rollBack);
        doc.setAttr('id', 88);
        await doc.save();
        final rows = await db.table(_table).get();
        expect(rows.map((row) => (row['id'], row['title'])), [(88, 'b')]);
      });

      test('$state: a second save that throws, then a third', () async {
        final doc = await moved(rollBack: rollBack);
        DocObserver.on['updated'] = (m) => throw StateError('updated');
        doc.setAttr('id', 88);
        await expectLater(doc.save(), throwsStateError);
        DocObserver.on.clear();
        doc.setAttr('title', 'c');
        await doc.save();
        final rows = await db.table(_table).get();
        expect(rows.map((row) => (row['id'], row['title'])), [(88, 'c')]);
      });

      test('$state: delete() removes the row, and its observers see its '
          'key', () async {
        final doc = await moved(rollBack: rollBack);
        final keys = <Object?>[];
        DocObserver.on['deleting'] = (m) => keys.add(m.keyForSaveQuery);
        DocObserver.on['deleted'] = (m) => keys.add(m.keyForSaveQuery);
        expect(await doc.delete(), isTrue);
        expect(await db.table(_table).count(), 0);
        expect(doc.exists, isFalse);
        expect(keys, [old, old]);
      });

      test('$state: forceDelete() removes the row', () async {
        final doc = await moved(rollBack: rollBack);
        expect(await doc.forceDelete(), isTrue);
        expect(await db.table(_table).count(), 0);
      });

      test('$state: refresh() reads the row', () async {
        final doc = await moved(rollBack: rollBack);
        await doc.refresh();
        expect(doc.key, old);
        expect(doc['title'], rollBack ? 'a' : 'b');
        expect(doc.isDirty(), isFalse);
      });

      test('$state: fresh() finds the row, and leaves the model', () async {
        final doc = await moved(rollBack: rollBack);
        expect((await doc.fresh())!.key, old);
        expect(doc.key, 77);
        expect(doc.isDirty('title'), isTrue);
      });

      test('$state: increment() raises the row', () async {
        final doc = await moved(rollBack: rollBack);
        await doc.increment('hits');
        expect(await db.table(_table).pluck('hits'), [1]);
        await doc.save();
        final rows = await db.table(_table).get();
        expect(rows.map((row) => (row['id'], row['title'], row['hits'])), [
          (77, 'b', 1),
        ]);
      });
    }

    test('and whose row is gone: nothing is taken for saved', () async {
      final doc = await moved();
      await db.table(_table).delete();
      doc.setAttr('title', 'c');
      await expectLater(doc.save(), throwsA(isA<ModelNotFoundException>()));
      await expectLater(
        doc.increment('hits'),
        throwsA(isA<ModelNotFoundException>()),
      );
      expect(doc.isDirty('title'), isTrue);
      expect(doc.isDirty('hits'), isFalse);
      await expectLater(doc.refresh(), throwsA(isA<ModelNotFoundException>()));
      expect(await doc.fresh(), isNull);
      expect(await doc.delete(), isTrue);
      expect(doc.exists, isFalse);
    });

    test('and both keys have a row: no guess', () async {
      final doc = await moved();
      await db.table(_table).insert({'id': 1, 'title': 'other'});
      doc.setAttr('title', 'c');
      for (final use in [
        doc.save,
        doc.delete,
        doc.forceDelete,
        doc.refresh,
        doc.fresh,
        () => doc.increment('hits'),
      ]) {
        await expectLater(use(), throwsStateError);
      }
      expect(await db.table(_table).orderBy('id').pluck('title'), [
        'other',
        'b',
      ]);
      expect(doc.isDirty('title'), isTrue);
    });

    for (final (name, nested) in <(String, Future<void> Function(Doc))>[
      ('saveQuietly()', (m) => m.saveQuietly()),
      ('refresh()', (m) => m.refresh()),
      ('syncOriginal()', (m) async => m.syncOriginal()),
    ]) {
      test('rolled back, after a $name in an observer', () async {
        final doc = await make({'title': 'a'});
        DocObserver.on['updated'] = nested;
        DocObserver.on['saved'] = (m) {
          if (m.key == 77) {
            throw StateError('saved');
          }
        };
        doc.forceFill({'id': 77, 'title': 'b'});
        await expectLater(db.transaction(() => doc.save()), throwsStateError);
        DocObserver.on.clear();
        doc.setAttr('title', 'c');
        await doc.save();
        final rows = await db.table(_table).get();
        expect(rows.map((row) => row['title']), ['c']);
      });
    }

    test('rolled back, after a second key set in an observer', () async {
      final doc = await make({'title': 'a'});
      DocObserver.on['updated'] = (m) async {
        if (m.key == 88) {
          throw StateError('updated');
        }
        m.setAttr('id', 88);
        await m.save();
      };
      doc.forceFill({'id': 77, 'title': 'b'});
      await expectLater(db.transaction(() => doc.save()), throwsStateError);
      DocObserver.on.clear();
      await doc.refresh();
      expect((doc.key, doc['title']), (1, 'a'));
    });

    test('and which is deleted and saved as a new row', () async {
      final doc = await moved();
      await db.table(_table).delete();
      await doc.delete();
      await db.table(_table).insert({'id': 1, 'title': 'other'});
      doc.setAttr('id', 99);
      await doc.save();
      doc.setAttr('title', 'c');
      await doc.save();
      expect(await db.table(_table).orderBy('id').pluck('title'), [
        'other',
        'c',
      ]);
    });

    test('in an observer of another save that then throws', () async {
      final doc = await make({'title': 'a'});
      DocObserver.on['updated'] = (m) async {
        if (m.key != 77) {
          m.setAttr('id', 77);
          await m.save();
          throw StateError('updated');
        }
      };
      doc.setAttr('title', 'b');
      await expectLater(doc.save(), throwsStateError);
      DocObserver.on.clear();
      doc.setAttr('title', 'c');
      await doc.save();
      final rows = await db.table(_table).get();
      expect(rows.map((row) => (row['id'], row['title'])), [(77, 'c')]);
    });

    test('in an observer of an increment that then throws', () async {
      final doc = await make({'hits': 1});
      DocObserver.on['updated'] = (m) async {
        if (m.key != 77) {
          m.setAttr('id', 77);
          await m.save();
          throw StateError('updated');
        }
      };
      await expectLater(doc.increment('hits'), throwsStateError);
      DocObserver.on.clear();
      doc.setAttr('title', 'c');
      await doc.save();
      final rows = await db.table(_table).get();
      expect(rows.map((row) => (row['id'], row['title'], row['hits'])), [
        (77, 'c', 2),
      ]);
    });
  });

  group('increment() of a column with an unsaved value', () {
    test('leaves it dirty, and the next save writes it', () async {
      final doc = await make({'hits': 1});
      doc.setAttr('hits', 50);
      await doc.increment('hits');
      expect(await stored(doc, 'hits'), 2);
      expect(doc['hits'], 51);
      expect(doc.original['hits'], 2);
      expect(doc.getDirty(), {'hits': 51});
      await doc.save();
      expect(await stored(doc, 'hits'), 51);
      expect(doc.isDirty(), isFalse);
    });

    test('and the value read put back is written too', () async {
      final doc = await make({'hits': 1});
      doc.setAttr('hits', 50);
      await doc.decrement('hits', 3);
      doc.setAttr('hits', 1);
      expect(doc.isDirty('hits'), isTrue);
      await doc.save();
      expect(await stored(doc, 'hits'), 1);
    });

    test('that an updating observer set', () async {
      final doc = await make({'hits': 1});
      DocObserver.on['updating'] = (m) => m.setAttr('hits', 50);
      await doc.increment('hits');
      DocObserver.on.clear();
      expect(await stored(doc, 'hits'), 2);
      expect(doc.getDirty(), {'hits': 50});
      await doc.save();
      expect(await stored(doc, 'hits'), 50);
    });

    test('that an updating observer put back to the one read', () async {
      final doc = await make({'hits': 5});
      DocObserver.on['updating'] = (m) => m.setAttr('hits', 5);
      await doc.increment('hits');
      DocObserver.on.clear();
      expect(await stored(doc, 'hits'), 6);
      expect(doc.getDirty(), {'hits': 5});
      await doc.save();
      expect(await stored(doc, 'hits'), 5);
    });

    test('that an updating observer set and saved', () async {
      final doc = await make({'hits': 1});
      DocObserver.on['updating'] = (m) async {
        m.setAttr('hits', 50);
        await m.saveQuietly();
      };
      await doc.increment('hits');
      DocObserver.on.clear();
      expect(await stored(doc, 'hits'), 51);
      expect(doc['hits'], 51);
      expect(doc.isDirty(), isFalse);
      expect(doc.getChanges()['hits'], 51);
    });

    for (final (name, nested, row)
        in <(String, Future<void> Function(Doc), int)>[
          ('saves the model', (m) => m.saveQuietly(), 3),
          ('refreshes the model', (m) => m.refresh(), 2),
        ]) {
      test('that an updating observer took away: it $name', () async {
        final doc = await make({'hits': 1});
        DocObserver.on['updating'] = nested;
        await doc.increment('hits');
        DocObserver.on.clear();
        expect(await stored(doc, 'hits'), row);
        expect(doc['hits'], row);
        expect(doc.isDirty(), isFalse);
      });
    }

    test('that is NULL in the row, which stays NULL', () async {
      final doc = await make({'title': 'a'});
      doc.setAttr('score', 5);
      await doc.increment('score');
      expect(await stored(doc, 'score'), isNull);
      expect(doc.getDirty(), {'score': 6});
      await doc.save();
      expect(await stored(doc, 'score'), 6);
    });

    test('of decimals held as text', () async {
      final doc = await make({'price': '1.50'});
      doc.setAttr('price', '9.99');
      await doc.increment('price', 0.25);
      expect(doc.original['price'], '1.75');
      expect(doc.getDirty(), {'price': '10.24'});
      doc.setAttr('price', '1.75');
      expect(doc.isDirty('price'), isFalse);
      expect('${await stored(doc, 'price')}', '1.75');
    });

    test('twice in a row', () async {
      final doc = await make({'hits': 1});
      doc.setAttr('hits', 50);
      await doc.increment('hits');
      await doc.increment('hits');
      expect(await stored(doc, 'hits'), 3);
      expect(doc.original['hits'], 3);
      expect(doc.getDirty(), {'hits': 52});
    });

    test('that extra also gives: extra is what was written', () async {
      final doc = await make({'hits': 1});
      doc.setAttr('hits', 50);
      await doc.increment('hits', 1, {'hits': 9});
      expect(await stored(doc, 'hits'), 9);
      expect(doc['hits'], 9);
      expect(doc.isDirty(), isFalse);
      DocObserver.on['updating'] = (m) => m.setAttr('hits', 70);
      await doc.increment('hits', 1, {'hits': 10});
      DocObserver.on.clear();
      expect(await stored(doc, 'hits'), 10);
      expect(doc.getDirty(), {'hits': 70});
    });

    test('when the model did not read the column', () async {
      await make({'hits': 1});
      final doc = (await Doc.definition.query(db: db).select([
        'id',
        'title',
      ]).first())!;
      doc.setAttr('hits', 50);
      await doc.increment('hits');
      expect(await stored(doc, 'hits'), 2);
      expect(doc.isDirty('hits'), isTrue);
      await doc.save();
      expect(await stored(doc, 'hits'), 51);
    });

    test('a clean column is saved, as before', () async {
      final doc = await make({'hits': 1});
      doc.setAttr('title', 'b');
      await doc.increment('hits');
      expect(doc.original['hits'], 2);
      expect(doc.getDirty(), {'title': 'b'});
    });
  });

  test('an increment whose observer throws, then the value put back', () async {
    final doc = await make({'hits': 1});
    DocObserver.on['updated'] = (m) => throw StateError('updated');
    await expectLater(doc.increment('hits'), throwsStateError);
    DocObserver.on.clear();
    doc.setAttr('hits', 1);
    await doc.save();
    expect(await stored(doc, 'hits'), 1);
  });

  test('a second updated_at within one second is written', () async {
    final doc = await make({'title': 'a'});
    final later = Clock.now().add(const Duration(milliseconds: 250));
    Clock.fake(later);
    doc.setAttr('title', 'b');
    await doc.save();
    expect(doc.getChanges().keys, containsAll(['title', 'updated_at']));
    if (db.dialectOf() == SqlDialect.postgres) {
      final row = (await db.table(_table).first())!;
      expect((row['updated_at']! as DateTime).toUtc(), later);
    }
  });
}

void main() => forEachDatabase(modelLostUpdateTests);
