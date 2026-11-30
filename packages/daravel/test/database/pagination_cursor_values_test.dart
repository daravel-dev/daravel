import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

void main() => forEachDatabase(cursorValueTests);

/// Cursors over columns that hold NULL, and cursors whose values are of
/// another type than their column, against a real database: SQLite and,
/// with `DARAVEL_TEST_PG`, PostgreSQL, which sorts NULL at the other end
/// and checks a value against its column's type. Also run on MySQL and
/// MariaDB by daravel_mysql/test/orm_matrix_test.dart.
///
/// The expectations are taken from the database's own order, so they hold
/// wherever it puts NULL.
void cursorValueTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    final schema = await freshSchema(db, ['cursor_rows']);
    await schema.create('cursor_rows', (t) {
      t.id();
      t.string('title').nullable();
      t.integer('rank').nullable();
    });
    await db.table('cursor_rows').insert([
      {'id': 1, 'title': null, 'rank': null},
      {'id': 2, 'title': 'b', 'rank': 20},
      {'id': 3, 'title': null, 'rank': 30},
      {'id': 4, 'title': 'a', 'rank': 40},
      {'id': 5, 'title': null, 'rank': 50},
      {'id': 6, 'title': 'c', 'rank': 60},
      {'id': 7, 'title': 'a', 'rank': 70},
    ]);
  });
  tearDown(() async {
    await freshSchema(db, ['cursor_rows']);
    await db.closeAll();
  });

  QueryBuilder rows() => db.table('cursor_rows');
  List<Object?> ids(CursorPaginator<Map<String, Object?>> page) => [
    for (final row in page.items) row['id'],
  ];

  /// [cursor] as a client sends it back.
  Cursor? sent(Cursor? cursor) => Cursor.decode(cursor?.encode());

  final orders = <String, QueryBuilder Function()>{
    'title, id': () => rows().orderBy('title').orderBy('id'),
    'title descending, id': () => rows().orderByDesc('title').orderBy('id'),
    'title, id descending': () => rows().orderBy('title').orderByDesc('id'),
    'title descending, id descending': () =>
        rows().orderByDesc('title').orderByDesc('id'),
  };
  orders.forEach((name, query) {
    test('by $name: the page after a row that holds NULL holds the rows '
        'that follow it, and its previous page the rows before', () async {
      final all = await query().get();
      final order = [for (final row in all) row['id']];
      // The first page ends at the first row whose title is NULL.
      final perPage = all.indexWhere((row) => row['title'] == null) + 1;
      expect(perPage, inInclusiveRange(1, order.length - 1));

      final first = await query().cursorPaginate(perPage: perPage);
      expect(ids(first), order.sublist(0, perPage));
      expect(first.nextCursor!.values['title'], isNull);

      final second = await query().cursorPaginate(
        perPage: perPage,
        cursor: sent(first.nextCursor),
      );
      final end = perPage * 2 < order.length ? perPage * 2 : order.length;
      expect(ids(second), order.sublist(perPage, end));
      expect(second.items, isNotEmpty);

      final back = await query().cursorPaginate(
        perPage: perPage,
        cursor: sent(second.previousCursor),
      );
      expect(ids(back), order.sublist(0, perPage));
    });
  });

  test('a value of another type than its column gives a page', () async {
    final nul = String.fromCharCode(0);
    final cursors = <String, List<Object?>>{
      'rank': [
        'abc',
        '',
        '12abc',
        true,
        false,
        2.5,
        99999999999,
        1e30,
        'a' * 300,
      ],
      'id': ['abc', true, 2.5, 1e30, '9223372036854775808'],
      'title': [5, 2.5, true, 'a${nul}b', String.fromCharCode(0xD800), ''],
    };
    for (final MapEntry(key: column, value: values) in cursors.entries) {
      for (final value in values) {
        for (final pointsToNext in [true, false]) {
          final reason = '$column ${jsonEncode('$value')} $pointsToNext';
          final CursorPaginator<Map<String, Object?>> page;
          try {
            page = await rows()
                .orderBy(column)
                .orderBy('id')
                .cursorPaginate(
                  perPage: 2,
                  cursor: sent(
                    Cursor({
                      column: value,
                      'id': 3,
                    }, pointsToNext: pointsToNext),
                  ),
                );
          } on Object catch (error) {
            fail('$reason: $error');
          }
          expect(page.items.length, lessThanOrEqualTo(2), reason: reason);
          expect(
            ids(page).every((id) => id is int && id >= 1 && id <= 7),
            isTrue,
            reason: reason,
          );
          expect(jsonEncode(page.toJson()), isNotEmpty, reason: reason);
        }
      }
    }
  });

  test('inside a transaction such a cursor gives a page, and the '
      'transaction goes on', () async {
    final count = await db.transaction(() async {
      for (final value in ['abc', true, 99999999999]) {
        final page = await rows()
            .orderBy('rank')
            .cursorPaginate(perPage: 2, cursor: sent(Cursor({'rank': value})));
        expect(page.items.length, lessThanOrEqualTo(2));
      }
      await rows().insert({'id': 8, 'title': 'd', 'rank': 80});
      return rows().count();
    });
    expect(count, 8);
    expect(await rows().count(), 8);
  });
}
