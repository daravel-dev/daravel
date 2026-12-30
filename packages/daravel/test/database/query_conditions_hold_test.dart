import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

// A condition the caller wrote stands in the statement: over no columns, and
// beside an OR.

void main() => forEachDatabase((open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, ['ch_jobs']);
    addTearDown(() => schema.dropIfExists('ch_jobs'));
    await schema.create('ch_jobs', (t) {
      t.integer('id').primary();
      t.string('status');
    });
    await db.table('ch_jobs').insert([
      {'id': 1, 'status': 'open'},
      {'id': 2, 'status': 'closed'},
      {'id': 3, 'status': 'open'},
    ]);
  });

  QueryBuilder jobs() => db.table('ch_jobs');

  group('over no columns', () {
    test('whereAny() matches no row, so a delete keeps them all', () async {
      expect(await jobs().whereAny([], '=', 'closed').delete(), 0);
      expect(await jobs().count(), 3);
      expect(await jobs().whereAny([], '=', 'closed').get(), isEmpty);
    });

    test('orWhereAny() adds no row to the others', () async {
      final query = jobs().where('id', 2).orWhereAny([], '=', 'open');
      expect(await query.pluck('id'), [2]);
      expect(await jobs().orWhereAny([], '=', 'open').count(), 0);
    });

    test('whereAll() and whereNone() hold for every row', () async {
      expect(await jobs().whereAll([], '=', 'closed').count(), 3);
      expect(await jobs().whereNone([], '=', 'closed').count(), 3);
    });
  });

  group('find() beside an OR', () {
    QueryBuilder either() =>
        jobs().where('status', 'open').orWhere('status', 'pending');

    test('gives the row of that id or none', () async {
      expect(await either().find(999), isNull);
      expect(await either().find(2), isNull);
      expect((await either().find(3))?['id'], 3);
    });

    test('without an OR its SQL is as ever', () async {
      final read = <String>[];
      db.listen((query) => read.add(query.sql));
      await jobs().where('status', 'open').find(1);
      expect(read.single, isNot(contains('(')));
    });
  });
});
