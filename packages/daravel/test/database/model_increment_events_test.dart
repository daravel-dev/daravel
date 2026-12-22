import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// Model.increment() and decrement() fire `updating` before the write and
// `updated` after it, as Laravel's incrementOrDecrement does on a model that
// exists; `updating` returning false cancels the write (#485). Like Laravel,
// the write goes by the model's key without global scopes, as save() does.

// What the first read of `hits` saw of the model's attributes, while
// [_watched] is set: a cast that reads attributes, as a closure can.
Map<String, Object?>? _seenByGet;
Counter? _watched;

final class CounterObserver extends ModelObserver<Counter> {
  const CounterObserver();
  static final events = <String>[];
  static bool cancel = false;
  static void Function(Counter model)? onUpdating;
  static Future<void> Function(Counter model)? onUpdatingAsync;
  static void Function(Counter model)? onUpdated;
  static Future<void> Function(Counter model)? onUpdatedAsync;
  static int updatedCount = 0;

  @override
  FutureOr<bool?> updating(Counter model) {
    events.add(
      'updating:${model.getAttr<int>('hits')}:${_names(model.getDirty())}',
    );
    onUpdating?.call(model);
    final later = onUpdatingAsync;
    if (later != null) {
      return later(model).then((_) => cancel ? false : null);
    }
    return cancel ? false : null;
  }

  @override
  FutureOr<bool?> updated(Counter model) {
    updatedCount++;
    events.add(
      'updated:${model.getAttr<int>('hits')}:${_names(model.getChanges())}',
    );
    onUpdated?.call(model);
    final later = onUpdatedAsync;
    return later == null ? null : later(model).then((_) => null);
  }

  @override
  bool? saving(Counter model) {
    events.add('saving');
    return null;
  }

  @override
  bool? saved(Counter model) {
    events.add('saved');
    return null;
  }

  static String _names(Map<String, Object?> values) =>
      (values.keys.toList()..sort()).join(',');
}

final class Counter extends Model {
  static final ModelDefinition<Counter> definition = ModelDefinition<Counter>(
    table: 'counters',
    factory: Counter.new,
    guarded: [],
    observers: const [CounterObserver()],
    globalScopes: [(q) => q.where('tenant', 1)],
    mutators: {
      'label': (_, v) => v == null ? null : '$v'.trim(),
      'score': (_, v) => (v as num?) != null && v! < 0
          ? throw ArgumentError.value(v, 'score', 'negative')
          : v,
    },
    casts: {
      'meta': Cast.json,
      'hits': Cast.custom<int>(
        get: (raw) {
          _seenByGet ??= _watched?.attributes;
          return raw as int?;
        },
        set: (value) => value,
      ),
      // A setter that takes only doubles.
      'ratio': Cast.custom<double>(
        get: (raw) => (raw as num?)?.toDouble(),
        set: (value) => value,
      ),
      // Held as text: the increment goes through set, as in Laravel.
      'score': Cast.custom<int>(
        get: (raw) => raw == null ? null : int.parse('$raw'),
        set: (value) => value == null ? null : '$value',
      ),
    },
  );

  @override
  ModelDefinition<Counter> get modelDefinition => Counter.definition;
}

/// Timestamps off, and a plain counter that happens to be named updated_at.
final class Tally extends Model {
  static final ModelDefinition<Tally> definition = ModelDefinition<Tally>(
    table: 'tallies',
    factory: Tally.new,
    guarded: [],
    timestamps: false,
  );

  @override
  ModelDefinition<Tally> get modelDefinition => Tally.definition;
}

void main() {
  late DatabaseManager db;
  ModelQuery<Counter> counters() => Counter.definition.query(db: db);
  Future<Map<String, Object?>> stored(Counter counter) async =>
      (await db.table('counters').where('id', counter.key).first())!;
  Future<Counter> counter({int hits = 3, String? code}) async {
    final created = await counters().create({
      'tenant': 1,
      'hits': hits,
      'code': ?code,
    });
    CounterObserver.events.clear();
    return created;
  }

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    await SchemaBuilder(await db.executor()).create('counters', (t) {
      t.id();
      t.integer('tenant');
      t.integer('hits').defaultTo(0);
      t.string('label').nullable();
      t.string('code').nullable().unique();
      t.text('meta').nullable();
      t.string('score').nullable();
      t.integer('visits').nullable();
      t.float('ratio').nullable();
      t.timestamps();
    });
    await SchemaBuilder(await db.executor()).create('tallies', (t) {
      t.id();
      t.integer('updated_at');
    });
    CounterObserver.events.clear();
    CounterObserver.cancel = false;
    CounterObserver.onUpdating = null;
    CounterObserver.onUpdatingAsync = null;
    CounterObserver.onUpdated = null;
    CounterObserver.onUpdatedAsync = null;
    CounterObserver.updatedCount = 0;
  });

  tearDown(() => db.closeAll());

  test('increment fires updating then updated, not saving or saved, and '
      'writes the column, extra and updated_at', () async {
    final model = await counter();
    final other = await counter(hits: 10);
    final old = DateTime.utc(2020, 1, 2, 3, 4, 5);
    await model.withoutEvents(() => model.update({'updated_at': old}));
    CounterObserver.events.clear();
    Clock.fake(DateTime.utc(2026, 1, 2, 3, 4, 5));
    addTearDown(Clock.restore);
    expect(await model.increment('hits', 2, {'label': 'x'}), 1);
    expect(CounterObserver.events, [
      'updating:5:hits,label',
      'updated:5:hits,label,updated_at',
    ]);
    final row = await stored(model);
    expect(row['hits'], 5);
    expect(row['label'], 'x');
    expect('${row['updated_at']}', startsWith('2026-01-02 03:04:05'));
    expect((await stored(other))['hits'], 10);
    // As in Laravel, extra stays dirty; the column and updated_at are saved.
    expect(model.getDirty().keys, ['label']);
  });

  test('decrement passes its amount and extra on', () async {
    final model = await counter();
    // An old updated_at, so the new one differs on a coarse clock too.
    await model.withoutEvents(
      () => model.update({'updated_at': DateTime.utc(2020, 1, 2, 3, 4, 5)}),
    );
    CounterObserver.events.clear();
    Clock.fake(DateTime.utc(2026, 1, 2, 3, 4, 5));
    addTearDown(Clock.restore);
    expect(await model.decrement('hits', 2, {'label': 'd'}), 1);
    expect(CounterObserver.events, [
      'updating:1:hits,label',
      'updated:1:hits,label,updated_at',
    ]);
    final row = await stored(model);
    expect(row['hits'], 1);
    expect(row['label'], 'd');
    expect('${row['updated_at']}', startsWith('2026-01-02 03:04:05'));
  });

  test('updating returning false cancels the write', () async {
    final model = await counter();
    CounterObserver.cancel = true;
    expect(await model.increment('hits'), 0);
    expect(CounterObserver.events, ['updating:4:hits']);
    expect((await stored(model))['hits'], 3);
    // As in Laravel, the model keeps the value it was given, unsaved.
    expect(model.isDirty('hits'), isTrue);
  });

  test('withoutEvents keeps the quiet increment', () async {
    final model = await counter();
    await model.withoutEvents(() => model.increment('hits'));
    expect(CounterObserver.events, isEmpty);
    expect((await stored(model))['hits'], 4);
  });

  test('the write goes by key without global scopes, as save() does', () async {
    final model = await counter();
    // The row leaves the scope behind the model's back.
    await db.table('counters').where('id', model.key).update({'tenant': 2});
    expect(await model.increment('hits'), 1);
    expect((await stored(model))['hits'], 4);
  });

  test('an observer that changes the key does not move the write', () async {
    final model = await counter();
    final other = await counter(hits: 10);
    CounterObserver.onUpdating = (m) => m.setAttr('id', other.key);
    expect(await model.increment('hits'), 1);
    expect((await db.table('counters').where('id', 1).first())!['hits'], 4);
    expect((await stored(other))['hits'], 10);
  });

  test(
    'extra that names the key is refused before anything is written',
    () async {
      final model = await counter();
      final other = await counter(hits: 10);
      // Laravel marks only the column saved: a key written through extra
      // would leave the model naming a row that no longer has it (#837).
      for (final name in ['id', 'ID', ' id ']) {
        await expectLater(
          model.increment('hits', 1, {name: other.key}),
          throwsArgumentError,
        );
      }
      expect(CounterObserver.events, isEmpty);
      expect(model.isDirty(), isFalse);
      expect((await db.table('counters').where('id', 1).first())!['hits'], 3);
      expect((await stored(other))['hits'], 10);
    },
  );

  test('a failed write leaves the model as it was', () async {
    final model = await counter();
    await counter(code: 'taken');
    final updatedAt = model.attributes['updated_at'];
    Clock.fake(DateTime.utc(2030, 1, 2, 3, 4, 5));
    addTearDown(Clock.restore);
    await expectLater(
      model.increment('hits', 1, {'code': 'taken'}),
      throwsA(isA<UniqueConstraintViolationException>()),
    );
    expect(model.getAttr<int>('hits'), 3);
    expect(model.attributes['code'], isNull);
    expect(model.attributes['updated_at'], updatedAt);
    expect(model.isDirty(), isFalse);
    // A retry starts from what the database holds.
    await model.increment('hits');
    expect(model.getAttr<int>('hits'), 4);
    expect((await stored(model))['hits'], 4);
  });

  test('other unsaved changes stay unsaved, and save() writes them', () async {
    final model = await counter();
    model.setAttr('label', 'pending');
    CounterObserver.onUpdating = (m) => m.setAttr('code', 'audit');
    await model.increment('hits');
    expect(model.getChanges().keys, isNot(contains('label')));
    expect(model.getDirty().keys, containsAll(['label', 'code']));
    var row = await stored(model);
    expect(row['label'], isNull);
    expect(row['code'], isNull);
    await model.withoutEvents(model.save);
    row = await stored(model);
    expect(row['label'], 'pending');
    expect(row['code'], 'audit');
  });

  test('getChanges names only the columns that changed', () async {
    final model = await counter();
    await model.withoutEvents(() => model.update({'label': 'same'}));
    await model.increment('hits', 0, {'label': 'same'});
    expect(model.getChanges().keys, isNot(contains('hits')));
    expect(model.getChanges().keys, isNot(contains('label')));
  });

  test('an explicit updated_at is written as given', () async {
    final model = await counter();
    final given = DateTime.utc(2020, 1, 2, 3, 4, 5);
    Clock.fake(DateTime.utc(2026, 1, 2, 3, 4, 5));
    addTearDown(Clock.restore);
    Object? seen;
    CounterObserver.onUpdated = (m) => seen = m.original['updated_at'];
    await model.increment('hits', 1, {'updated_at': given});
    final row = await stored(model);
    expect('${row['updated_at']}', startsWith('2020-01-02 03:04:05'));
    expect('$seen', startsWith('2020-01-02 03:04:05'));
    expect(model.isDirty('updated_at'), isFalse);
    // The next call sets a fresh one.
    CounterObserver.onUpdated = null;
    Clock.travel(const Duration(days: 1));
    await model.increment('hits');
    expect(
      '${(await stored(model))['updated_at']}',
      startsWith('2026-01-03 03:04:05'),
    );
  });

  test('an updated_at set by an updating observer is written as set', () async {
    final model = await counter();
    CounterObserver.onUpdating = (m) =>
        m.setAttr('updated_at', DateTime.utc(2021, 5, 6, 7, 8, 9));
    await model.increment('hits');
    expect(
      '${(await stored(model))['updated_at']}',
      startsWith('2021-05-06 07:08:09'),
    );
  });

  test('an explicit updated_at equal to the current one is kept', () async {
    final model = await counter();
    final given = DateTime.utc(2020, 1, 2, 3, 4, 5);
    await model.withoutEvents(() => model.update({'updated_at': given}));
    // The row moves on behind the model: only a written updated_at puts
    // the given one back.
    await db.table('counters').where('id', model.key).update({
      'updated_at': '2021-01-01 00:00:00',
    });
    await model.increment('hits', 1, {'updated_at': given});
    expect(
      '${(await stored(model))['updated_at']}',
      startsWith('2020-01-02 03:04:05'),
    );
  });

  test('extra is written as the model holds it: mutators and casts', () async {
    final model = await counter();
    await model.increment('hits', 1, {
      'label': '  padded  ',
      'meta': {'a': 1},
    });
    final row = await stored(model);
    expect(row['label'], 'padded');
    expect(jsonDecode('${row['meta']}'), {'a': 1});
  });

  test(
    'an extra value for the column itself wins, as in the builder',
    () async {
      final model = await counter();
      await model.increment('hits', 1, {'hits': 99});
      expect((await stored(model))['hits'], 99);
      expect(model.getAttr<int>('hits'), 99);
    },
  );

  test('an unsaved change of the key does not move the write', () async {
    final model = await counter();
    final other = await counter(hits: 10);
    model.setAttr('id', other.key);
    await model.increment('hits');
    expect((await db.table('counters').where('id', 1).first())!['hits'], 4);
    expect((await stored(other))['hits'], 10);
  });

  test('an updating observer that throws leaves the model as it was', () async {
    final model = await counter();
    model.setAttr('label', 'pending');
    CounterObserver.onUpdating = (_) => throw StateError('observer');
    await expectLater(model.increment('hits'), throwsStateError);
    expect(model.getAttr<int>('hits'), 3);
    expect(model.getDirty().keys, ['label']);
    expect(CounterObserver.updatedCount, 0);
    expect((await stored(model))['hits'], 3);
  });

  test('a model that does not exist is written by its current key, with '
      'no event', () async {
    final row = await counter();
    final other = await counter(hits: 10);
    final model = Counter.definition.newInstance({'id': row.key}, db)
      ..syncOriginal();
    model.setAttr('id', other.key);
    expect(await model.increment('hits'), 1);
    expect((await stored(other))['hits'], 11);
    expect((await stored(row))['hits'], 3);
    expect(CounterObserver.events, isEmpty);
    expect(model.isDirty(), isFalse);
  });

  test('an updating observer that syncs the key and then throws does not '
      'move the next write', () async {
    final model = await counter();
    final other = await counter(hits: 10);
    CounterObserver.onUpdating = (m) {
      m.setAttr('id', other.key);
      m.syncOriginal();
      throw StateError('observer');
    };
    await expectLater(model.increment('hits'), throwsStateError);
    CounterObserver.onUpdating = null;
    expect(model.key, 1);
    expect(model.original['id'], 1);
    expect(model.isDirty(), isFalse);
    await model.increment('hits');
    expect((await db.table('counters').where('id', 1).first())!['hits'], 4);
    expect((await stored(other))['hits'], 10);
  });

  test('getChanges after an updating observer that saves and then throws '
      'is that of the last write', () async {
    final model = await counter();
    await model.increment('hits', 1, {'label': 'x'});
    final changes = model.getChanges();
    expect(changes.keys, containsAll(['hits', 'label']));
    // An async observer can save the model before it throws.
    CounterObserver.onUpdatingAsync = (m) async {
      await m.withoutEvents(m.save);
      throw StateError('observer');
    };
    await expectLater(model.increment('hits'), throwsStateError);
    expect(model.getChanges(), changes);
  });

  test('raising the primary key throws and writes nothing', () async {
    final model = await counter();
    await counter(hits: 10);
    await expectLater(model.increment('id'), throwsArgumentError);
    model.setAttr('id', 3);
    await expectLater(model.increment('id'), throwsArgumentError);
    expect(
      [
        for (final row in await db.table('counters').orderBy('id').get())
          row['id'],
      ],
      [1, 2],
    );
    expect(CounterObserver.events, isEmpty);
    expect(model.getDirty().keys, ['id']);
  });

  test('a key an observer sets is never taken as the saved key', () async {
    final model = await counter();
    final other = await counter(hits: 10);
    CounterObserver.onUpdated = (m) => m.setAttr('id', other.key);
    await model.increment('hits');
    CounterObserver.onUpdated = null;
    expect(model.original['id'], 1);
    await model.increment('hits');
    expect((await db.table('counters').where('id', 1).first())!['hits'], 5);
    expect((await stored(other))['hits'], 10);

    // A row that is gone matches nothing, and the key the observer set is
    // not adopted either.
    await db.table('counters').where('id', 1).delete();
    expect(await model.increment('hits'), 0);
    expect(model.original['id'], 1);
    expect(await model.increment('hits'), 0);
    expect((await stored(other))['hits'], 10);
  });

  test('the primary key is refused in any case', () async {
    final model = await counter();
    await expectLater(model.increment('ID'), throwsArgumentError);
    await expectLater(model.increment(' id '), throwsArgumentError);
    expect((await stored(model))['id'], 1);
  });

  test('on PostgreSQL a column differing from the key only in case is '
      'not the key', () async {
    // Nothing connects: the updating observer cancels before the write.
    final pg = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(driver: 'pgsql', database: 'none'),
        },
      ),
    );
    final model = Counter()
      ..setAttr('id', 1)
      ..setAttr('hits', 3)
      ..setAttr('ID', 5)
      ..syncOriginal()
      ..exists = true
      ..attachDatabase(pg);
    CounterObserver.cancel = true;
    expect(await model.increment('ID'), 0);
    await expectLater(model.increment('id'), throwsArgumentError);
  });

  test('extra is read as given, before observers run', () async {
    final model = await counter();
    final extra = <String, Object?>{'hits': 99, 'label': 'x'};
    CounterObserver.onUpdating = (_) => extra.clear();
    await model.increment('hits', 1, extra);
    final row = await stored(model);
    expect(row['hits'], 99);
    expect(row['label'], 'x');
  });

  test('an updating observer cannot change what extra writes', () async {
    final model = await counter();
    CounterObserver.onUpdating = (m) => m
      ..setAttr('hits', 77)
      ..setAttr('label', 'y');
    await model.increment('hits', 1, {'hits': 99, 'label': 'x'});
    final row = await stored(model);
    expect(row['hits'], 99);
    expect(row['label'], 'x');
  });

  test('updated_at is marked saved as written, not as an updated observer '
      'changed it', () async {
    final model = await counter();
    Clock.fake(DateTime.utc(2026, 1, 2, 3, 4, 5));
    addTearDown(Clock.restore);
    CounterObserver.onUpdated = (m) =>
        m.setAttr('updated_at', DateTime.utc(2028, 1, 1));
    await model.increment('hits');
    expect(
      '${(await stored(model))['updated_at']}',
      startsWith('2026-01-02 03:04:05'),
    );
    expect(model.isDirty('updated_at'), isTrue);
    expect(
      '${model.original['updated_at']}',
      startsWith('2026-01-02 03:04:05'),
    );
  });

  test('a column the model does not hold takes the amount as is', () async {
    final model = await counter();
    await db.table('counters').where('id', model.key).update({'ratio': 2.0});
    expect(model.attributes.containsKey('ratio'), isFalse);
    await model.increment('ratio');
    expect((await stored(model))['ratio'], 3.0);
    expect(model.attributes['ratio'], isA<int>().having((v) => v, 'value', 1));
    expect(model.original['ratio'], isA<int>().having((v) => v, 'value', 1));
  });

  test('with timestamps off, a column named updated_at is raised by the '
      'database like any other', () async {
    final tally = await Tally.definition.query(db: db).create({
      'updated_at': 10,
    });
    await db.table('tallies').where('id', tally.key).update({'updated_at': 20});
    await tally.increment('updated_at');
    expect(
      (await db.table('tallies').where('id', tally.key).first())!['updated_at'],
      21,
    );
  });

  test('the sum keeps the type the model holds', () async {
    final model = await counter();
    await model.increment('hits', 1.0);
    expect((await stored(model))['hits'], 4);
    expect(model.attributes['hits'], 4);

    final created = await counter(code: 'r');
    final held = (await counters().whereKey(created.key).first())!;
    expect(held.attributes['ratio'], isNull);
    await held.increment('ratio');
    // NULL + 1 is NULL in the database, as in Laravel; the model holds 1.
    expect((await stored(held))['ratio'], isNull);
    expect(held.attributes['ratio'], isA<int>().having((v) => v, 'value', 1));
    await db.table('counters').where('id', held.key).update({'ratio': 2.5});
    final half = (await counters().whereKey(held.key).first())!;
    await half.increment('ratio', 1);
    expect(half.attributes['ratio'], 3.5);
    expect((await stored(half))['ratio'], 3.5);
  });

  test('a mutator that throws leaves the model as it was', () async {
    final created = await counters().create({
      'tenant': 1,
      'hits': 3,
      'label': 'a',
      'score': 3,
    });
    final model = (await counters().whereKey(created.key).first())!;
    CounterObserver.events.clear();
    await expectLater(
      model.increment('hits', 1, {'label': 'changed', 'score': -1}),
      throwsArgumentError,
    );
    expect(model.getAttr<int>('hits'), 3);
    expect(model.getAttr<String>('label'), 'a');
    await expectLater(model.decrement('score', 5), throwsArgumentError);
    expect(model.getAttr<int>('score'), 3);
    expect(model.isDirty(), isFalse);
    expect(CounterObserver.events, isEmpty);
    expect('${(await stored(model))['score']}', '3');
  });

  test('updated sees the written columns dirty, with their old originals; '
      'then they are saved', () async {
    final model = await counter();
    Object? original;
    bool? dirty;
    CounterObserver.onUpdated = (m) {
      original = m.original['hits'];
      dirty = m.isDirty('hits');
    };
    await model.increment('hits');
    expect(original, 3);
    expect(dirty, isTrue);
    expect(model.original['hits'], 4);
    expect(model.isDirty(), isFalse);
  });

  test('a quiet increment an updated observer runs is kept', () async {
    final model = await counter();
    var once = true;
    CounterObserver.onUpdatedAsync = (m) async {
      if (once) {
        once = false;
        await m.withoutEvents(() => m.increment('hits'));
      }
    };
    await model.increment('hits');
    expect((await stored(model))['hits'], 5);
    expect(model.getAttr<int>('hits'), 5);
    expect(model.original['hits'], 5);
    expect(model.isDirty(), isFalse);
  });

  test('a newer updated_at a quiet nested increment saved stands', () async {
    Clock.fake(DateTime.utc(2026, 1, 2, 3, 4, 5));
    addTearDown(Clock.restore);
    final model = await counter();
    var once = true;
    CounterObserver.onUpdatedAsync = (m) async {
      if (once) {
        once = false;
        Clock.travel(const Duration(hours: 1));
        await m.withoutEvents(() => m.increment('hits'));
      }
    };
    await model.increment('hits');
    expect(
      '${(await stored(model))['updated_at']}',
      startsWith('2026-01-02 04:04:05'),
    );
    expect(model.isDirty(), isFalse);
    expect(
      '${model.original['updated_at']}',
      startsWith('2026-01-02 04:04:05'),
    );
  });

  test('a nested write that saves an updated_at equal to an older one '
      'still stands', () async {
    Clock.fake(DateTime.utc(2026, 1, 2, 3, 4, 5));
    addTearDown(Clock.restore);
    final model = await counter();
    final before = model.original['updated_at'];
    final older = DateTime.utc(2026, 1, 2, 2, 4, 5);
    model.setAttr('updated_at', older);
    var once = true;
    CounterObserver.onUpdatedAsync = (m) async {
      if (once) {
        once = false;
        m.setAttr('updated_at', before);
        await m.withoutEvents(() => m.increment('hits'));
      }
    };
    await model.increment('hits');
    expect(
      '${(await stored(model))['updated_at']}',
      startsWith('2026-01-02 03:04:05'),
    );
    expect(model.isDirty(), isFalse);
    model.setAttr('updated_at', older);
    expect(model.isDirty('updated_at'), isTrue);
  });

  test('an updating observer that deletes and throws leaves the model '
      'existing, without reinserting it', () async {
    final model = await counter();
    CounterObserver.onUpdatingAsync = (m) async {
      await m.withoutEvents(m.delete);
      throw StateError('observer');
    };
    await expectLater(
      db.transaction(() => model.increment('hits')),
      throwsStateError,
    );
    expect(model.exists, isTrue);
  });

  test('an updated observer that throws in a transaction leaves the '
      'columns dirty as the database rolls back', () async {
    final model = await counter();
    final changes = model.getChanges();
    CounterObserver.onUpdated = (_) => throw StateError('updated');
    await expectLater(
      db.transaction(() => model.increment('hits')),
      throwsStateError,
    );
    expect((await stored(model))['hits'], 3);
    expect(model.original['hits'], 3);
    expect(model.isDirty('hits'), isTrue);
    expect(model.getChanges(), changes);
    expect(model.exists, isTrue);
  });

  test('an updated observer that syncs another key and throws does not '
      'move the next write', () async {
    final model = await counter();
    final other = await counter(hits: 10);
    CounterObserver.onUpdated = (m) {
      m.setAttr('id', other.key);
      m.syncOriginal();
      throw StateError('updated');
    };
    await expectLater(
      db.transaction(() => model.increment('hits')),
      throwsStateError,
    );
    CounterObserver.onUpdated = null;
    expect(model.original['id'], 1);
    await model.increment('hits');
    expect((await db.table('counters').where('id', 1).first())!['hits'], 4);
    expect((await stored(other))['hits'], 10);
  });

  test('an updating observer that deletes and throws leaves the model '
      'existing', () async {
    final created = await counter();
    final model = (await counters().whereKey(created.key).first())!;
    CounterObserver.onUpdatingAsync = (m) async {
      await m.withoutEvents(m.delete);
      // Saved again: inserted, so recently created.
      await m.withoutEvents(m.save);
      throw StateError('observer');
    };
    await expectLater(
      db.transaction(() => model.increment('hits')),
      throwsStateError,
    );
    CounterObserver.onUpdatingAsync = null;
    expect(model.exists, isTrue);
    expect(model.wasRecentlyCreated, isFalse);
    CounterObserver.events.clear();
    await model.increment('hits');
    expect(CounterObserver.events.first, startsWith('updating:'));
    expect((await stored(model))['hits'], 4);
  });

  test('the column goes through its cast and mutator', () async {
    final created = await counters().create({'tenant': 1, 'score': 3});
    final model = (await counters().whereKey(created.key).first())!;
    expect(model.attributes['score'], '3');
    await model.increment('score', 2);
    expect(model.attributes['score'], '5');
    expect(model.getAttr<int>('score'), 5);
    expect('${(await stored(model))['score']}', '5');
    expect(model.isDirty(), isFalse);
  });

  test('a value an updating observer sets for the column is not what the '
      'database writes, as in Laravel: the database raises its own', () async {
    final model = await counter();
    CounterObserver.onUpdatingAsync = (m) async {
      m.setAttr('hits', 99);
      // Another writer raised the row meanwhile: both increments count.
      await db.table('counters').where('id', m.key).update({'hits': 10});
    };
    await model.increment('hits');
    expect((await stored(model))['hits'], 11);
  });

  test('a NULL column stays NULL, as in Laravel; one the model does not hold '
      'is raised by the database', () async {
    final created = await counter();
    final model = (await counters().whereKey(created.key).first())!;
    await model.increment('visits', 2);
    expect((await stored(model))['visits'], isNull);
    expect(model.getAttr<int>('visits'), 2);

    await db.table('counters').where('id', created.key).update({'visits': 2});
    expect(created.attributes.containsKey('visits'), isFalse);
    await created.increment('visits');
    expect((await stored(created))['visits'], 3);
  });

  test('a map handed out while reading the column does not change', () async {
    final model = await counter();
    addTearDown(() => _watched = _seenByGet = null);
    _watched = model;
    await model.increment('hits');
    expect(_seenByGet!['hits'], 3);
  });
}
