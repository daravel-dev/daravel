import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

// increment() and decrement() of a model query write `updated_at` too, as
// Laravel's Eloquent\Builder does (addUpdatedAtColumn).

final class _Counter extends Model {
  static final List<BulkWrite<Model>> guarded = [];
  static final ModelDefinition<_Counter> definition = ModelDefinition<_Counter>(
    table: 'bi_counters',
    factory: _Counter.new,
    guarded: [],
    bulkWriteGuards: [guarded.add],
    relations: {
      'tags': () => BelongsToMany<_Tag>(
        () => _Tag.definition,
        pivotTable: 'bi_counter_tag',
        foreignPivotKey: 'counter_id',
        relatedPivotKey: 'tag_id',
        withTimestamps: true,
      ),
    },
  );
  @override
  ModelDefinition<_Counter> get modelDefinition => _Counter.definition;
}

final class _Tag extends Model {
  static final ModelDefinition<_Tag> definition = ModelDefinition<_Tag>(
    table: 'bi_tags',
    factory: _Tag.new,
    guarded: [],
    dateFormat: 'Y-m-d H:i',
  );
  @override
  ModelDefinition<_Tag> get modelDefinition => _Tag.definition;
}

/// Timestamps off, on a table that has the columns.
final class _Tally extends Model {
  static final ModelDefinition<_Tally> definition = ModelDefinition<_Tally>(
    table: 'bi_counters',
    factory: _Tally.new,
    guarded: [],
    timestamps: false,
  );
  @override
  ModelDefinition<_Tally> get modelDefinition => _Tally.definition;
}

/// Timestamps on, as they are unless told otherwise, on a table without
/// the columns.
final class _Bare extends Model {
  static ModelDefinition<_Bare> made() =>
      ModelDefinition<_Bare>(table: 'bi_bare', factory: _Bare.new, guarded: []);
  static final ModelDefinition<_Bare> definition = made();
  @override
  ModelDefinition<_Bare> get modelDefinition => _Bare.definition;
}

const _tables = ['bi_counters', 'bi_tags', 'bi_counter_tag', 'bi_bare'];

/// The suite, also run on MySQL and MariaDB
/// (`daravel_mysql/test/orm_matrix_test.dart`).
void bulkIncrementTests(DatabaseOpener open) {
  late DatabaseManager db;
  const old = '2020-01-02 03:04:05';

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, _tables);
    addTearDown(() async {
      for (final table in _tables.reversed) {
        await schema.dropIfExists(table);
      }
    });
    for (final table in ['bi_counters', 'bi_tags']) {
      await schema.create(table, (t) {
        t.id();
        t.integer('hits').defaultTo(0);
        t.string('label').nullable();
        t.timestamps();
      });
      await db.table(table).insert([
        {'id': 1, 'hits': 3, 'created_at': old, 'updated_at': old},
        {'id': 2, 'hits': 5, 'created_at': old, 'updated_at': old},
      ]);
    }
    await schema.create('bi_counter_tag', (t) {
      t.integer('counter_id');
      t.integer('tag_id');
      t.timestamps();
    });
    await schema.create('bi_bare', (t) {
      t.id();
      t.integer('hits').defaultTo(0);
    });
    await db.table('bi_bare').insert({'id': 1, 'hits': 3});
    _Counter.guarded.clear();
    Clock.fake(DateTime.utc(2026, 1, 2, 3, 4, 5));
    addTearDown(Clock.restore);
  });

  Future<List<Object?>> row(String table, int id) async {
    final row = (await db.table(table).where('id', id).first())!;
    final at = switch (row['updated_at']) {
      null => null,
      final DateTime at => at.toUtc().toIso8601String().substring(0, 19),
      final at => '$at'.replaceFirst(' ', 'T'),
    };
    return [row['hits'], row['label'], at];
  }

  test('increment() and decrement() stamp the rows they write', () async {
    final counters = _Counter.definition.query(db: db);
    expect(await counters.where('id', 1).increment('hits', 2), 1);
    expect(await row('bi_counters', 1), [5, null, '2026-01-02T03:04:05']);
    expect(await row('bi_counters', 2), [5, null, '2020-01-02T03:04:05']);
    Clock.fake(DateTime.utc(2026, 1, 2, 3, 4, 6));
    expect(await _Counter.definition.query(db: db).decrement('hits'), 2);
    expect(await row('bi_counters', 1), [4, null, '2026-01-02T03:04:06']);
    expect(await row('bi_counters', 2), [4, null, '2026-01-02T03:04:06']);
  });

  test('and set the other columns given, an updated_at among them', () async {
    final counters = _Counter.definition.query(db: db).where('id', 1);
    expect(await counters.increment('hits', 1, {'label': 'x'}), 1);
    expect(await row('bi_counters', 1), [4, 'x', '2026-01-02T03:04:05']);
    expect(await counters.decrement('hits', 1, {'updated_at': old}), 1);
    expect(await row('bi_counters', 1), [3, 'x', '2020-01-02T03:04:05']);
    await expectLater(
      counters.increment('hits', 1, {'updated_at': null}),
      completion(1),
    );
    expect(await row('bi_counters', 1), [4, 'x', null]);
  });

  test('the guards see the values', () async {
    await _Counter.definition.query(db: db).increment('hits', 2, {
      'label': 'x',
    });
    final write = _Counter.guarded.single;
    expect(write.kind, BulkWriteKind.increment);
    expect(write.values, {
      'hits': 2,
      'label': 'x',
      'updated_at': '2026-01-02 03:04:05',
    });
  });

  test('a relation over a pivot table with timestamps, and the format of '
      'the model', () async {
    await db.table('bi_counter_tag').insert({'counter_id': 1, 'tag_id': 2});
    final counter = await _Counter.definition.query(db: db).findOrFail(1);
    final tags = counter.relatedQuery<_Tag>('tags');
    expect(await tags.increment('hits'), 1);
    expect(await row('bi_tags', 1), [3, null, '2020-01-02T03:04:05']);
    final written = await row('bi_tags', 2);
    expect(written.first, 6);
    expect('${written.last}', startsWith('2026-01-02T03:04'));
  });

  test('a model without timestamps leaves the column alone', () async {
    expect(await _Tally.definition.query(db: db).increment('hits'), 2);
    expect(await row('bi_counters', 1), [4, null, '2020-01-02T03:04:05']);
  });

  test('a table without the column is written as before', () async {
    expect(await _Bare.definition.query(db: db).increment('hits', 2), 1);
    expect(await row('bi_bare', 1), [5, null, null]);
    // A transaction goes on: PostgreSQL ends one at a refused statement.
    await db.transaction(() async {
      expect(await _Bare.definition.query(db: db).decrement('hits'), 1);
      expect(await db.table('bi_bare').count(), 1);
    });
    expect(await row('bi_bare', 1), [4, null, null]);
  });

  test('a table without the column refuses the first write alone', () async {
    final bare = _Bare.made();
    var sent = 0;
    var done = 0;
    addTearDown(db.obstruct((_, {required holdsConnection}) async => sent++));
    addTearDown(db.listen((_) => done++));
    expect(await bare.query(db: db).increment('hits'), 1);
    expect(sent - done, 1);
    sent = done = 0;
    expect(await bare.query(db: db).increment('hits'), 1);
    expect(await bare.query(db: db).decrement('hits', 3), 1);
    expect(sent - done, 0);
    expect(await row('bi_bare', 1), [2, null, null]);

    // The column may come while the application runs.
    await SchemaBuilder(await db.executor()).table('bi_bare', (t) {
      t.timestamp('updated_at').nullable();
    });
    expect(await bare.query(db: db).increment('hits'), 1);
    expect(await row('bi_bare', 1), [3, null, '2026-01-02T03:04:05']);
  });

  test('what else is wrong is told as it is', () async {
    final counters = _Counter.definition.query(db: db);
    await expectLater(
      counters.increment('visits'),
      throwsA(
        isA<QueryException>().having(
          (e) => e.message,
          'message',
          contains('visits'),
        ),
      ),
    );
    expect(await row('bi_counters', 1), [3, null, '2020-01-02T03:04:05']);
  });
}

void main() => forEachDatabase(bulkIncrementTests);
