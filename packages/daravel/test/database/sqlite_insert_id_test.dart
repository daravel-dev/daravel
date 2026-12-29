import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// `DB.insertGetId` with SQL of the application that writes no row: the key
/// SQLite still knew was that of another row, of whatever table.
void main() {
  late DatabaseManager db;
  setUp(() async {
    db = sqliteInMemory();
    await db.statement(
      'CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT UNIQUE)',
    );
    await db.statement("INSERT INTO users VALUES (41, 'a')");
    await db.statement("INSERT INTO users VALUES (99, 'b')");
  });
  tearDown(() => db.closeAll());

  test('no row, no key', () async {
    for (final sql in [
      'INSERT OR IGNORE INTO users (email) VALUES (?)',
      'INSERT INTO users (email) VALUES (?) ON CONFLICT DO NOTHING',
      'INSERT INTO users (email) SELECT email FROM users WHERE email = ? AND 0',
    ]) {
      expect(await db.insertGetId(sql, ['a']), isNull, reason: sql);
      expect(
        await db.transaction(() => db.insertGetId(sql, ['a'])),
        isNull,
        reason: sql,
      );
    }
  });

  test('one that is written has its key', () async {
    expect(
      await db.insertGetId('INSERT OR IGNORE INTO users (email) VALUES (?)', [
        'c',
      ]),
      100,
    );
    expect(
      await db.insertGetId('INSERT OR REPLACE INTO users VALUES (7, ?)', ['a']),
      7,
    );
  });
}
