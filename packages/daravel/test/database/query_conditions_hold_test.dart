import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

// A condition the caller wrote stands in the statement: over no columns, and
// beside an OR.

void main() => forEachDatabase(conditionHoldTests);

/// A condition stands over no columns and beside an OR.
void conditionHoldTests(DatabaseOpener open) {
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

    test('orWhereAny() leaves the conditions around it as they are', () async {
      QueryBuilder open() => jobs().where('status', 'open');
      final query = open().orWhereAny([], '=', 1).where('id', 3);
      expect(await query.delete(), 1);
      expect(await jobs().orderBy('id').pluck('id'), [1, 2]);
      expect(open().orWhereAny([], '=', 1).toSql(), open().toSql());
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

    test('holds for every query of a union', () async {
      final query = jobs()
          .where('id', 1)
          .orWhere('id', 2)
          .union(jobs().where('id', 3));
      expect(await query.find(999), isNull);
      expect((await query.find(3))?['id'], 3);
      expect((await query.find(2))?['status'], 'closed');
      expect((await query.find(3, column: 'ch_jobs.id'))?['id'], 3);
    });

    test('without an OR its SQL is as ever', () async {
      final read = <String>[];
      db.listen((query) => read.add(query.sql));
      await jobs().where('status', 'open').find(1);
      expect(read.single, isNot(contains('(')));
    });
  });

  group('updateOrInsert()', () {
    test('writes the row that is deleted after it was seen', () async {
      if (db.grammarFor().dialect != SqlDialect.sqlite) {
        markTestSkipped('two connections, whose order nothing decides');
        return;
      }
      // Its one connection takes the delete between the two statements.
      Future<int>? deleted;
      db.listen((query) {
        if (query.sql.startsWith('SELECT EXISTS')) {
          deleted ??= jobs().delete(1);
        }
      });
      final done = await jobs().updateOrInsert({'id': 1}, {'status': 'new'});
      expect(await deleted, 1);
      expect(done, isTrue);
      expect((await jobs().find(1))?['status'], 'new');
      expect(await jobs().count(), 3);
    });

    test('writes to the row that took the place of the one it saw', () async {
      if (db.grammarFor().dialect != SqlDialect.sqlite) {
        markTestSkipped('two connections, whose order nothing decides');
        return;
      }
      Future<Object?>? deleted;
      Future<Object?>? inserted;
      db.listen((query) {
        if (query.sql.startsWith('SELECT EXISTS')) {
          deleted ??= jobs().delete(1);
        } else if (query.sql.startsWith('UPDATE')) {
          inserted ??= jobs().insert({'id': 1, 'status': 'pending'});
        }
      });
      final done = await jobs().updateOrInsert({'id': 1}, {'status': 'new'});
      expect([await deleted, await inserted], [1, 1]);
      expect(done, isTrue);
      expect((await jobs().find(1))?['status'], 'new');
      expect(await jobs().count(), 3);
    });

    test('writes the row that is deleted before its second update', () async {
      if (db.grammarFor().dialect != SqlDialect.sqlite) {
        markTestSkipped('two connections, whose order nothing decides');
        return;
      }
      var seen = 0;
      final others = <Future<Object?>>[];
      db.listen((query) {
        if (query.sql.startsWith('SELECT EXISTS')) {
          seen++;
          if (seen < 3) {
            others.add(jobs().delete(1));
          }
        } else if (query.sql.startsWith('UPDATE') && seen == 1) {
          others.add(jobs().insert({'id': 1, 'status': 'pending'}));
        }
      });
      final done = await jobs().updateOrInsert({'id': 1}, {'status': 'new'});
      expect(await Future.wait(others), [1, 1, 1]);
      expect(done, isTrue);
      expect((await jobs().find(1))?['status'], 'new');
      expect(await jobs().count(), 3);
    });

    test('a row that a trigger keeps as it is is no second row', () async {
      switch (db.grammarFor().dialect) {
        case SqlDialect.sqlite:
          await db.unprepared(
            'CREATE TRIGGER ch_kept BEFORE UPDATE ON ch_jobs '
            'BEGIN SELECT RAISE(IGNORE); END',
          );
        case SqlDialect.postgres:
          await db.unprepared(
            'CREATE TRIGGER ch_kept BEFORE UPDATE ON ch_jobs FOR EACH ROW '
            'EXECUTE FUNCTION suppress_redundant_updates_trigger()',
          );
        case _:
          markTestSkipped('no trigger leaves an update out there');
          return;
      }
      expect(
        await jobs().updateOrInsert({'status': 'closed'}, {'id': 2}),
        isTrue,
      );
      expect(await jobs().count(), 3);
    });

    test('writes the row that is gone behind the snapshot of its '
        'transaction', () async {
      if (db.grammarFor().dialect == SqlDialect.sqlite) {
        markTestSkipped('one connection');
        return;
      }
      final other = open();
      addTearDown(other.closeAll);
      // MariaDB 11.6 and later refuse the update (1020: try restarting
      // transaction), so there it is written at the second attempt.
      var isFirst = true;
      await db.transaction(() async {
        if (isFirst) {
          isFirst = false;
          expect((await jobs().find(1))?['status'], 'open');
          expect(await other.table('ch_jobs').delete(1), 1);
        }
        await jobs().updateOrInsert({'id': 1}, {'status': 'new'});
      }, attempts: 2);
      expect((await jobs().find(1))?['status'], 'new');
      expect(await jobs().count(), 3);
    });

    test('a row that holds the values already is no second row', () async {
      expect(
        await jobs().updateOrInsert({'id': 1}, {'status': 'open'}),
        isTrue,
      );
      expect(await jobs().count(), 3);
    });

    test('an ordinary one reads once and writes once', () async {
      final sent = <String>[];
      db.listen((query) => sent.add(query.sql));
      await jobs().updateOrInsert({'id': 1}, {'status': 'new'});
      expect(sent, hasLength(2));
    });
  });
}
