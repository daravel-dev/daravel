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

  /// The body of [page]'s response, decoded: the page as a client reads
  /// it, each value written by the encoder of a response.
  Map<String, Object?> body(CursorPaginator<Map<String, Object?>> page) {
    final response = page.toResponse(Request.fake());
    return jsonDecode(utf8.decode((response.body as BytesBody).bytes))
        as Map<String, Object?>;
  }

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
          expect(
            body(page)['data'],
            hasLength(page.items.length),
            reason: reason,
          );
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

  for (final MapEntry(key: name, value: query) in orders.entries) {
    test('by $name: a walk ends, shows no row twice, and leaves out only '
        'rows that hold NULL', () async {
      final all = await query().get();
      final order = [for (final row in all) row['id']];
      for (var perPage = 1; perPage <= 4; perPage++) {
        final seen = <Object?>[];
        var pages = 0;
        var page = await query().cursorPaginate(perPage: perPage);
        seen.addAll(ids(page));
        while (page.nextCursor != null) {
          expect(
            ++pages,
            lessThanOrEqualTo(order.length + 2),
            reason: 'page size $perPage',
          );
          page = await query().cursorPaginate(
            perPage: perPage,
            cursor: sent(page.nextCursor),
          );
          seen.addAll(ids(page));
        }
        // In the database's order, each row once at most.
        expect(seen, [
          for (final id in order)
            if (seen.contains(id)) id,
        ], reason: 'page size $perPage');
        // What is left out holds NULL where the walk is ordered.
        for (final row in all) {
          if (!seen.contains(row['id'])) {
            expect(row['title'], isNull, reason: 'page size $perPage: $row');
          }
        }
      }
    });
  }

  group('columns of other types', () {
    const columns = ['seen_at', 'born_on', 'active', 'price'];

    setUp(() async {
      final schema = await freshSchema(db, ['cursor_typed']);
      await schema.create('cursor_typed', (t) {
        t.id();
        t.timestamp('seen_at');
        t.date('born_on');
        t.boolean('active');
        t.decimal('price', precision: 8, scale: 2);
      });
      await db.table('cursor_typed').insert([
        for (var id = 1; id <= 5; id++)
          {
            'id': id,
            'seen_at': '2026-01-0$id 10:00:00',
            'born_on': '2000-0${6 - id}-15',
            'active': id.isOdd ? 1 : 0,
            'price': id * 2.5,
          },
      ]);
    });
    tearDown(() => freshSchema(db, ['cursor_typed']));

    QueryBuilder typed() => db.table('cursor_typed');

    test('a walk by each of them visits every row', () async {
      for (final column in columns) {
        for (final direction in ['asc', 'desc']) {
          QueryBuilder query() =>
              typed().orderBy(column, direction).orderBy('id');
          final order = [for (final row in await query().get()) row['id']];
          final seen = <Object?>[];
          var page = await query().cursorPaginate(perPage: 2);
          seen.addAll(ids(page));
          var pages = 0;
          while (page.nextCursor != null && pages++ < 7) {
            page = await query().cursorPaginate(
              perPage: 2,
              cursor: sent(page.nextCursor),
            );
            seen.addAll(ids(page));
          }
          expect(seen, order, reason: '$column $direction');
        }
      }
    });

    test('a value of another type than the column gives a page: the first '
        'one where the database refuses the value, the one of its own '
        'comparison where it does not', () async {
      final statements = <String>[];
      db.listen((query) => statements.add(query.sql));
      // A word, a number, a bool, a date that is none, a date out of
      // range, the empty text, a float; and a date followed by a time zone
      // name no server knows, by an abbreviation none knows, and by an
      // offset out of range.
      final values = <String, List<Object?>>{
        'seen_at': [
          'abc',
          12345,
          true,
          '2026-02-30 00:00:00',
          '9999-99-99 99:99:99',
          '',
          2.5,
          '2026-01-01 10:00:00 Mars/Phobos',
          '2026-01-01 10:00:00 XYZ',
          '2026-01-01 10:00:00+99',
        ],
        'born_on': [
          'abc',
          12345,
          false,
          '2026-13-01',
          '9999-99-99',
          '',
          2.5,
          '2026-01-01 Mars/Phobos',
          '2026-01-01 XYZ',
          '2026-01-01 00:00:00+99',
        ],
        'active': ['abc', 12345, '2026-01-01', '', 2.5],
        'price': ['abc', true, '2026-01-01', '', 1e30, '12abc'],
      };
      final firstPage = ids(
        await typed().orderBy('id').cursorPaginate(perPage: 2),
      );
      for (final MapEntry(key: column, value: wrong) in values.entries) {
        final refused = <String>[];
        final compared = <String>[];
        for (final value in wrong) {
          for (final pointsToNext in [true, false]) {
            final reason = '$column ${jsonEncode(value)} $pointsToNext';
            statements.clear();
            final CursorPaginator<Map<String, Object?>> page;
            try {
              page = await typed()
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
              ids(page).every((id) => id is int && id >= 1 && id <= 5),
              isTrue,
              reason: reason,
            );
            // In the body of the response a date is the database's text of
            // it, whatever the driver gives a row for a date.
            final data = body(page)['data']! as List<Object?>;
            expect(data, hasLength(page.items.length), reason: reason);
            for (final item in data.cast<Map<String, Object?>>()) {
              final id = item['id']! as int;
              expect(item['seen_at'], '2026-01-0$id 10:00:00', reason: reason);
              expect(item['born_on'], '2000-0${6 - id}-15', reason: reason);
            }
            // A refused value leaves the first page's statement as the
            // only one that ran to its end.
            if (statements.last.toLowerCase().contains(' where ')) {
              compared.add(jsonEncode(value));
            } else {
              refused.add(jsonEncode(value));
              expect(page.items, hasLength(2), reason: reason);
              expect(page.previousCursor, isNull, reason: reason);
            }
          }
        }
        // Which of the two the database did, for the record of the run.
        // ignore: avoid_print
        print(
          '${db.config.defaultConnection} $column: refused '
          '${refused.toSet().join(' ')}; compared '
          '${compared.toSet().join(' ')}',
        );
      }
      expect(firstPage, hasLength(2));
    });
  });

  group('a timestamp column that keeps fractions of a second', () {
    // Microseconds after 10:00:00 of the rows 1 to 5: a tenth of a second
    // apart, and two of them a microsecond apart.
    const micros = [0, 100000, 100001, 200000, 300000];
    final start = DateTime.utc(2026, 1, 1, 10);

    setUp(() async {
      await freshSchema(db, ['cursor_moments']);
      // The schema builder writes a timestamp to the second; the column
      // type is written here, with six digits.
      final type = switch (db.dialectOf()) {
        SqlDialect.postgres => 'TIMESTAMP(6) WITHOUT TIME ZONE',
        SqlDialect.mysql || SqlDialect.mariadb => 'DATETIME(6)',
        SqlDialect.sqlite => 'TEXT',
      };
      await db.unprepared(
        'CREATE TABLE cursor_moments '
        '(id INTEGER PRIMARY KEY, seen_at $type NOT NULL)',
      );
      await db.table('cursor_moments').insert([
        for (final (index, micro) in micros.indexed)
          {
            'id': index + 1,
            'seen_at': '2026-01-01 10:00:00.${'$micro'.padLeft(6, '0')}',
          },
      ]);
    });
    tearDown(() => freshSchema(db, ['cursor_moments']));

    /// The microseconds after [start] of the time a cursor holds.
    int held(Cursor cursor) {
      final text = cursor.values['seen_at'];
      expect(text, isA<String>());
      return DateTime.parse('${'$text'.replaceFirst(' ', 'T')}Z')
          .difference(start)
          .inMicroseconds;
    }

    test('a walk of one row a page reads each row once, there and back, '
        'and its cursors hold the time to the microsecond', () async {
      for (final direction in ['asc', 'desc']) {
        QueryBuilder query() =>
            db.table('cursor_moments').orderBy('seen_at', direction);
        final order = direction == 'asc' ? [1, 2, 3, 4, 5] : [5, 4, 3, 2, 1];
        final seen = <Object?>[];
        final times = <int>[];
        var page = await query().cursorPaginate(perPage: 1);
        seen.addAll(ids(page));
        while (page.nextCursor != null && seen.length < 12) {
          times.add(held(page.nextCursor!));
          page = await query().cursorPaginate(
            perPage: 1,
            cursor: sent(page.nextCursor),
          );
          seen.addAll(ids(page));
        }
        expect(seen, order, reason: direction);
        expect(times, [
          for (final id in order.take(4)) micros[id - 1],
        ], reason: direction);

        final back = <Object?>[];
        while (page.previousCursor != null && back.length < 12) {
          page = await query().cursorPaginate(
            perPage: 1,
            cursor: sent(page.previousCursor),
          );
          back.addAll(ids(page));
        }
        expect(back, order.reversed.skip(1), reason: '$direction, back');
      }
    });
  });

  group('an unsigned 64-bit integer column', () {
    // Two above 2^53, which a row holds as an int, and three above 2^63,
    // which it holds as a BigInt and a cursor as their digits.
    const numbers = [
      '9007199254740993',
      '9007199254740994',
      '18446744073709551613',
      '18446744073709551614',
      '18446744073709551615',
    ];

    test('rows above 2^53 and above 2^63, one row a page, walked both '
        'ways', () async {
      final dialect = db.dialectOf();
      if (dialect != SqlDialect.mysql && dialect != SqlDialect.mariadb) {
        markTestSkipped(
          '${db.config.defaultConnection}: no unsigned 64-bit integer '
          'column (SQLite stores such a number as a float, PostgreSQL has '
          'no unsigned type).',
        );
        return;
      }
      await freshSchema(db, ['cursor_unsigned']);
      addTearDown(() => freshSchema(db, ['cursor_unsigned']));
      await db.unprepared(
        'CREATE TABLE cursor_unsigned '
        '(id BIGINT UNSIGNED NOT NULL PRIMARY KEY)',
      );
      await db.unprepared(
        'INSERT INTO cursor_unsigned (id) VALUES '
        '${[for (final number in numbers) '($number)'].join(', ')}',
      );
      for (final direction in ['asc', 'desc']) {
        QueryBuilder query() =>
            db.table('cursor_unsigned').orderBy('id', direction);
        final order = [for (final row in await query().get()) '${row['id']}'];
        expect(
          order,
          direction == 'asc' ? numbers : numbers.reversed,
          reason: direction,
        );

        final seen = <String>[];
        var page = await query().cursorPaginate(perPage: 1);
        seen.addAll(ids(page).map((id) => '$id'));
        var pages = 1;
        while (page.nextCursor != null && pages++ < 12) {
          page = await query().cursorPaginate(
            perPage: 1,
            cursor: sent(page.nextCursor),
          );
          seen.addAll(ids(page).map((id) => '$id'));
        }
        final back = <String>[];
        while (page.previousCursor != null && pages++ < 24) {
          page = await query().cursorPaginate(
            perPage: 1,
            cursor: sent(page.previousCursor),
          );
          back.addAll(ids(page).map((id) => '$id'));
        }
        // What the server made of the digits of a number above 2^63, for
        // the record of the run.
        // ignore: avoid_print
        print(
          '${db.config.defaultConnection} unsigned BIGINT $direction: '
          '${'$seen' == '$order' ? 'forward complete' : 'forward $seen'}; '
          '${'$back' == '${order.reversed.skip(1).toList()}' ? 'back complete' : 'back $back'}',
        );
        // The walk ends, shows no row twice in a direction, and goes
        // through the rows in their order.
        expect(pages, lessThan(24), reason: direction);
        expect(seen.toSet(), hasLength(seen.length), reason: direction);
        expect(back.toSet(), hasLength(back.length), reason: direction);
        expect(seen.first, order.first, reason: direction);
        expect(
          [
            for (final number in order)
              if (seen.contains(number)) number,
          ],
          seen,
          reason: direction,
        );
      }
    });
  });
}
