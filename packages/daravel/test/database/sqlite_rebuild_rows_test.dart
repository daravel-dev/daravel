import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// Which rows and values a SQLite table rebuild carries over, and what else
/// of the database it must not take with it.
void main() {
  late DatabaseManager db;
  late SchemaBuilder schema;

  setUp(() async {
    db = sqliteInMemory();
    schema = SchemaBuilder(await db.executor());
  });
  tearDown(() => db.closeAll());

  Future<void> run(List<String> statements) async {
    for (final sql in statements) {
      await db.statement(sql);
    }
  }

  group('a table of which no column stays', () {
    test('keeps its rows', () async {
      await run([
        'CREATE TABLE items (legacy TEXT)',
        "INSERT INTO items VALUES ('a'), ('b'), ('c')",
      ]);
      await schema.table('items', (t) {
        t.dropColumn('legacy');
        t.id();
        t.string('kind').defaultTo('normal');
      });
      expect(await db.select('SELECT * FROM items ORDER BY id'), [
        for (final id in [1, 2, 3]) {'id': id, 'kind': 'normal'},
      ]);
    });

    test('without rowids is refused when it has rows', () async {
      await run([
        'CREATE TABLE codes (code TEXT PRIMARY KEY) WITHOUT ROWID',
        "INSERT INTO codes VALUES ('a'), ('b')",
      ]);
      Future<void> replace() => schema.table('codes', (t) {
        t.dropColumn('code');
        t.string('name').primary();
      });
      await expectLater(replace(), throwsA(isA<StateError>()));
      expect(await db.table('codes').pluck('code'), ['a', 'b']);
      await db.table('codes').delete();
      await replace();
      expect(await schema.hasColumn('codes', 'name'), isTrue);
    });
  });

  test('a column dropped and added again in one change is empty', () async {
    await run([
      'CREATE TABLE accounts (id INTEGER PRIMARY KEY, token TEXT, name TEXT)',
      "INSERT INTO accounts VALUES (1, 'old', 'Ani')",
    ]);
    await schema.table('accounts', (t) {
      t.dropColumn('TOKEN');
      t.string('token').nullable().unique();
    });
    expect(await db.select('SELECT id, token, name FROM accounts'), [
      {'id': 1, 'token': null, 'name': 'Ani'},
    ]);
  });
}
