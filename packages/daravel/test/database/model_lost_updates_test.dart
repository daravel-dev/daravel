import 'dart:async';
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
      'meta': Cast.json,
      // A custom cast that hands on what it is given.
      'custom': Cast.custom<Object>(
        get: (raw) => raw is String ? jsonDecode(raw) as Object? : raw,
        set: (value) => value == null ? null : jsonEncode(value),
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
  FutureOr<bool?> deleted(Doc model) => _run('deleted', model);
}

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
      t.json('meta').nullable();
      t.json('free').nullable();
      t.json('custom').nullable();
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

    test('while the write is awaited stays dirty', () async {
      final doc = await make({'title': 'a'});
      doc.setAttr('title', 'b');
      final saving = doc.save();
      // Past the events, up to the statement.
      while (writes.isEmpty && doc.isDirty()) {
        doc.setAttr('slug', 'late');
        await Future<void>.delayed(Duration.zero);
      }
      await saving;
      if (await stored(doc, 'slug') == null) {
        expect(doc.isDirty('slug'), isTrue);
      }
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
