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

  group('whereJsonContains', () {
    setUp(() async {
      await db.table(table).insert([
        {
          'name': 'ana',
          'meta': {
            'roles': ['admin', 'editor'],
            'address': {'city': 'Bandung', 'zip': 1},
            'cards': [
              {'id': 1, 'on': true},
              {'id': 2, 'on': false},
            ],
            'lang': 'id',
          },
        },
        {
          'name': 'bo',
          'meta': {
            'roles': ['editor'],
            'address': {'city': 'Medan', 'zip': 1},
            'cards': <Object?>[],
            'lang': 'en',
          },
        },
        {'name': 'cy', 'meta': null},
      ]);
    });

    Future<List<Object?>> names(Object? value, {bool not = false}) async =>
        await db
                .table(table)
                .whereJsonContains('meta', value, not: not)
                .orderBy('id')
                .pluck('name')
            as List<Object?>;

    test('a part of an object, at any depth', () async {
      expect(await names({'lang': 'id'}), ['ana']);
      expect(
        await names({
          'address': {'zip': 1},
        }),
        ['ana', 'bo'],
      );
      expect(
        await names({
          'lang': 'id',
          'address': {'city': 'Medan'},
        }),
        isEmpty,
      );
      expect(await names({'missing': 1}), isEmpty);
      expect(await names(<String, Object?>{}), ['ana', 'bo']);
    });

    test('every element of a list, in any order', () async {
      expect(
        await names({
          'roles': ['editor', 'admin'],
        }),
        ['ana'],
      );
      expect(
        await names({
          'roles': ['editor'],
        }),
        ['ana', 'bo'],
      );
      expect(await names({'roles': <Object?>[]}), ['ana', 'bo']);
      expect(
        await names({
          'cards': [
            {'id': 1, 'on': true},
          ],
        }),
        ['ana'],
      );
      // Not across two elements.
      expect(
        await names({
          'cards': [
            {'id': 1, 'on': false},
          ],
        }),
        isEmpty,
      );
    });

    test('a plain value is an element of a list, not of an object, and of '
        'its own type', () async {
      await db.table(table).delete();
      await db.table(table).insert([
        {
          'name': 'object',
          'meta': {'theme': 'dark', 'on': true, 'n': 1},
        },
        {
          'name': 'list',
          'meta': {
            'list': ['dark', true, 2],
          },
        },
      ]);
      expect(await names('dark'), isEmpty);
      expect(await names('dark', not: true), ['object', 'list']);
      Future<Object?> listed(Object? value) => db
          .table(table)
          .whereJsonContains('meta', {
            'list': [value],
          })
          .pluck('name');
      expect(await listed('dark'), ['list']);
      expect(await listed(true), ['list']);
      expect(await listed(false), isEmpty);
      expect(await listed(2), ['list']);
      expect(await listed(1), isEmpty);
      expect(await listed('2'), isEmpty);
    });

    test('looks for a map or a list among plain values', () async {
      if (db.dialectOf().isMySqlFamily) {
        // MariaDB 11.4 finds an object in a list of strings.
        return;
      }
      for (final value in [
        {'id': 1},
        ['admin'],
      ]) {
        expect(
          await names({
            'roles': [value],
          }),
          isEmpty,
        );
        expect(await names({'lang': value}), isEmpty);
      }
    });

    test('not: true leaves out a row whose column is NULL', () async {
      expect(await names({'lang': 'id'}, not: true), ['bo']);
      expect(
        await names({
          'roles': ['admin'],
        }, not: true),
        ['bo'],
      );
      expect(
        await db
            .table(table)
            .whereNot((q) => q.whereJsonContains('meta', {'lang': 'id'}))
            .pluck('name'),
        ['bo'],
      );
    });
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
