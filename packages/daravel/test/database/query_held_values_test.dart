import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

// A query holds the values it was given, not the list they came in: a list
// that the caller fills anew for the next query does not reach back into
// this one.

void main() => forEachDatabase(heldValueTests);

/// A query holds its values and not the list they came in.
void heldValueTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, ['hv_jobs', 'hv_picks']);
    addTearDown(() async {
      await schema.dropIfExists('hv_jobs');
      await schema.dropIfExists('hv_picks');
    });
    await schema.create('hv_jobs', (t) {
      t.integer('id').primary();
    });
    await schema.create('hv_picks', (t) {
      t.integer('job_id');
      t.integer('batch');
    });
    await db.table('hv_jobs').insert([
      {'id': 1},
      {'id': 2},
    ]);
    await db.table('hv_picks').insert([
      {'job_id': 1, 'batch': 10},
      {'job_id': 2, 'batch': 20},
    ]);
  });

  test('a delete by a subquery removes the rows it was made for', () async {
    final bindings = <Object?>[10];
    final picked = db
        .table('hv_picks')
        .select(['job_id'])
        .whereRaw('batch = ?', bindings);
    final query = db.table('hv_jobs').whereIn('id', picked);
    bindings[0] = 20;

    expect(query.getBindings(), [10]);
    await query.delete();
    expect(await db.table('hv_jobs').pluck('id'), [2]);
  });

  test('every raw part keeps its values', () {
    final given = <Object?>[1];
    QueryBuilder jobs() => db.table('hv_jobs');
    final queries = {
      'whereRaw': jobs().whereRaw('id = ?', given),
      'orWhereRaw': jobs().orWhereRaw('id = ?', given),
      'selectRaw': jobs().selectRaw('? AS n', given),
      'havingRaw': jobs().groupBy(['id']).havingRaw('id > ?', given),
      'orHavingRaw': jobs().groupBy(['id']).orHavingRaw('id > ?', given),
      'orderByRaw': jobs().orderByRaw('id = ?', given),
      'raw': jobs().select([db.raw('? AS n', given)]),
      'select': jobs().select([RawExpression('? AS n', given)]),
      'addSelect': jobs().addSelect([RawExpression('? AS n', given)]),
      'groupBy': jobs().groupBy([RawExpression('id + ?', given)]),
      'orderBy': jobs().orderBy(RawExpression('id + ?', given)),
      'where': jobs().where(RawExpression('id + ?', given), RawExpression('3')),
      'where value': jobs().where('id', RawExpression('? + 1', given)),
      'having': jobs()
          .groupBy(['id'])
          .having(RawExpression('id + ?', given), '>', RawExpression('3')),
    };
    given
      ..[0] = 2
      ..add(3);
    for (final MapEntry(key: name, value: query) in queries.entries) {
      expect(query.getBindings(), [1], reason: name);
    }
  });
}
