import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// #531: a `Map` or `List` the query builder writes into a JSON column.
/// SQLite encodes it as JSON as MySQL and MariaDB do: a `Map` is a JSON
/// object on every driver, a `List` a JSON array on SQLite, MySQL and
/// MariaDB, and bytes go in as a `Uint8List`. PostgreSQL has array
/// columns: a `List` there is an array.
void jsonColumnValueTests(DatabaseOpener open) {
  late DatabaseManager db;
  const table = 'jv531_widgets';

  setUp(() async {
    db = open();
    final schema = await freshSchema(db, [table]);
    await schema.create(table, (t) {
      t.id();
      t.string('name');
      t.json('meta').nullable();
      t.binary('data').nullable();
    });
  });
  tearDown(() => db.closeAll());

  /// The JSON a driver hands back: a `String` (SQLite, MySQL) or decoded
  /// already (PostgreSQL).
  Future<Object?> meta(String name) async {
    final value = await db
        .table(table)
        .where('name', name)
        .value<Object?>('meta');
    return value is String ? jsonDecode(value) : value;
  }

  test('a Map is a JSON object on insert, update and upsert', () async {
    await db.table(table).insert({
      'name': 'a',
      'meta': {
        'k': 1,
        'tags': ['x'],
      },
    });
    expect(await meta('a'), {
      'k': 1,
      'tags': ['x'],
    });
    await db.table(table).where('name', 'a').update({
      'meta': {'k': 2},
    });
    expect(await meta('a'), {'k': 2});
    expect(await db.table(table).where('meta->k', 2).count(), 1);
    await db.table(table).upsert(
      [
        {
          'id': 1,
          'name': 'a',
          'meta': {'k': 3},
        },
      ],
      ['id'],
      ['meta'],
    );
    expect(await meta('a'), {'k': 3});
  });

  test('a List is a JSON array, also a List<int> on SQLite (not a BLOB); '
      'an array on PostgreSQL', () async {
    if (db.dialectOf() == SqlDialect.postgres) {
      final rows = await db.select('select (?::int[])[2] as second', [
        [1, 2, 3],
      ]);
      expect(rows.single['second'], 2);
      return;
    }
    await db.table(table).insert({
      'name': 'a',
      'meta': [1, 2, 3],
    });
    expect(await meta('a'), [1, 2, 3]);
    expect(await db.table(table).whereJsonContains('meta', 2).count(), 1);
    await db.table(table).where('name', 'a').update({
      'meta': [
        {'id': 1},
        'two',
      ],
    });
    expect(await meta('a'), [
      {'id': 1},
      'two',
    ]);
  });

  test('bytes stay bytes as a Uint8List', () async {
    final bytes = Uint8List.fromList([1, 2, 3]);
    await db.table(table).insert({'name': 'b', 'data': bytes});
    final value = await db
        .table(table)
        .where('name', 'b')
        .value<Object?>('data');
    expect(value, isA<List<int>>());
    expect(List<int>.from(value as List), [1, 2, 3]);
  });
}

void main() {
  forEachDatabase(jsonColumnValueTests);
}
