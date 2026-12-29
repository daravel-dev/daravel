import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// A script of `DB.unprepared` that begins a transaction and fails before its
/// `COMMIT`. SQLite has one connection for every request of the isolate: left
/// open, the transaction took in what the others wrote.
void main() {
  late DatabaseManager db;
  setUp(() async {
    db = sqliteInMemory();
    await db.statement('CREATE TABLE t (id INTEGER PRIMARY KEY)');
  });
  tearDown(() => db.closeAll());

  Future<List<Object?>> ids() async => [
    for (final row in await db.select('SELECT id FROM t ORDER BY id'))
      row['id'],
  ];
  Future<void> fails(String script) =>
      expectLater(db.unprepared(script), throwsA(isA<QueryException>()));

  test('nothing of it is left, and what comes after is saved', () async {
    for (final begin in ['BEGIN', 'BEGIN IMMEDIATE', 'SAVEPOINT a']) {
      await fails(
        '$begin; INSERT INTO t VALUES (1); INSERT INTO t VALUES (1); COMMIT',
      );
      await db.statement('INSERT INTO t VALUES (2)');
      await expectLater(
        db.statement('ROLLBACK'),
        throwsA(isA<QueryException>()),
        reason: '$begin: no transaction is open',
      );
      expect(await ids(), [2], reason: begin);
      await db.transaction(() => db.statement('DELETE FROM t'));
      expect(await ids(), isEmpty);
    }
  });

  test('what it had saved before stays', () async {
    await fails(
      'BEGIN; INSERT INTO t VALUES (1); COMMIT; '
      'BEGIN; INSERT INTO t VALUES (2); garbage',
    );
    expect(await ids(), [1]);
  });

  test('one that was open before it stays open', () async {
    await db.statement('BEGIN');
    await db.statement('INSERT INTO t VALUES (1)');
    await fails('INSERT INTO t VALUES (2); garbage');
    await db.statement('COMMIT');
    expect(await ids(), [1, 2]);
  });

  test('that of a DB.transaction goes on when its body catches it', () async {
    await db.transaction(() async {
      await db.statement('INSERT INTO t VALUES (1)');
      await fails('INSERT INTO t VALUES (2); garbage');
      await db.statement('INSERT INTO t VALUES (3)');
    });
    expect(await ids(), [1, 2, 3]);
  });

  test('one that it began behind a COMMIT of the body ends with the '
      'DB.transaction', () async {
    await db.transaction(() async {
      await db.unprepared('COMMIT');
      await fails('BEGIN; INSERT INTO t VALUES (1); garbage');
      await db.statement('INSERT INTO t VALUES (2)');
    });
    expect(await ids(), [1, 2]);
  });
}
