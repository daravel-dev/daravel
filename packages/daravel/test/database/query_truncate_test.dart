import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

// truncate() empties the table it is called on. What PostgreSQL's CASCADE
// empties beside it, rows that name no row of the table too, is asked for.

void main() {
  test('the statement of PostgreSQL cascades when it is asked to', () {
    const grammar = PostgresQueryGrammar();
    expect(
      grammar.compileTruncate('tr_customers').sql,
      'TRUNCATE TABLE "tr_customers" RESTART IDENTITY',
    );
    expect(
      grammar.compileTruncate('tr_customers', cascade: true).sql,
      'TRUNCATE TABLE "tr_customers" RESTART IDENTITY CASCADE',
    );
  });

  forEachDatabase((open) {
    late DatabaseManager db;

    setUp(() async {
      db = open();
      addTearDown(db.closeAll);
      final schema = await freshSchema(db, ['tr_customers', 'tr_orders']);
      addTearDown(() async {
        await schema.dropIfExists('tr_orders');
        await schema.dropIfExists('tr_customers');
      });
      await schema.create('tr_customers', (t) => t.id());
      await schema.create('tr_orders', (t) {
        t.integer('id').primary();
        t.foreignId('customer_id').nullable().constrained('tr_customers');
      });
      await db.table('tr_customers').insert({'id': 1});
      await db.table('tr_orders').insert([
        {'id': 10, 'customer_id': 1},
        {'id': 11, 'customer_id': null},
      ]);
    });

    test('a table that another one refers to is refused', () async {
      await expectLater(
        db.table('tr_customers').truncate(),
        throwsA(isA<QueryException>()),
      );
      expect(await db.table('tr_customers').count(), 1);
      expect(await db.table('tr_orders').count(), 2);
    });

    test('one that none refers to is emptied', () async {
      await db.table('tr_orders').truncate();
      expect(await db.table('tr_orders').count(), 0);
      expect(await db.table('tr_customers').count(), 1);
    });

    test('with cascade PostgreSQL empties those that refer to it', () async {
      final emptied = db.table('tr_customers').truncate(cascade: true);
      if (db.grammarFor().dialect != SqlDialect.postgres) {
        await expectLater(emptied, throwsA(isA<QueryException>()));
        return;
      }
      await emptied;
      expect(await db.table('tr_customers').count(), 0);
      expect(await db.table('tr_orders').count(), 0);
    });
  });
}
