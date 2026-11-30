import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

typedef _Row = Map<String, Object?>;

DatabaseManager _sqlite() => DatabaseManager(
  const DatabaseConfig(
    defaultConnection: 'sqlite',
    connections: {
      'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
    },
  ),
);

/// [cursor] as a client sends it back.
Cursor? _sent(Cursor? cursor) => Cursor.decode(cursor?.encode());

/// The pages a client reads by following `next_cursor` from the first page
/// and then, from the last page, `prev_cursor`: each page as its rows.
///
/// Fails when a page with rows comes twice in one direction or a direction
/// takes more than [rows] + 2 pages: a walk ends.
Future<({List<List<_Row>> forward, List<List<_Row>> backward})> _walk(
  QueryBuilder Function() query,
  int perPage,
  int rows,
  String label,
) async {
  final forward = <List<_Row>>[];
  final backward = <List<_Row>>[];
  void add(List<List<_Row>> pages, List<_Row> page, String direction) {
    if (page.isNotEmpty) {
      expect(
        pages.map(jsonEncode),
        isNot(contains(jsonEncode(page))),
        reason: '$label: a page comes twice going $direction',
      );
    }
    pages.add(page);
    expect(
      pages.length,
      lessThanOrEqualTo(rows + 2),
      reason: '$label: more pages than rows going $direction',
    );
  }

  var page = await query().cursorPaginate(perPage: perPage);
  add(forward, page.items, 'forward');
  while (page.nextCursor != null) {
    page = await query().cursorPaginate(
      perPage: perPage,
      cursor: _sent(page.nextCursor),
    );
    add(forward, page.items, 'forward');
  }
  var back = page.previousCursor;
  while (back != null) {
    final before = await query().cursorPaginate(
      perPage: perPage,
      cursor: _sent(back),
    );
    add(backward, before.items, 'backward');
    back = before.previousCursor;
  }
  return (forward: forward, backward: backward);
}

List<Object?> _ids(List<List<_Row>> pages) => [
  for (final page in pages)
    for (final row in page) row['id'],
];

void main() {
  late DatabaseManager db;

  setUp(() async {
    db = _sqlite();
    await db.statement(
      'CREATE TABLE w ("id" INTEGER PRIMARY KEY, "a" TEXT, "b" INTEGER, '
      '"g" INTEGER, "u" TEXT)',
    );
  });
  tearDown(() => db.closeAll());

  QueryBuilder ordered(List<(String, String)> orders, [List<String>? select]) {
    final query = db.table('w');
    if (select != null) {
      query.select(select);
    }
    for (final (column, direction) in orders) {
      query.orderBy(column, direction);
    }
    return query;
  }

  test('a walk ends, whatever the rows, the order, the columns selected '
      'and the page size', () async {
    final random = Random(20261130);
    T pick<T>(List<T> of) => of[random.nextInt(of.length)];
    const columns = ['id', 'a', 'b', 'g', 'u'];
    var walks = 0;
    var refused = 0;
    for (var round = 0; round < 400; round++) {
      await db.table('w').delete();
      final count = random.nextInt(15);
      // NULLs and duplicates in every column but the key.
      final rows = <_Row>[
        for (var id = 1; id <= count; id++)
          {
            'id': id,
            'a': pick([null, null, 'x', 'y', 'z']),
            'b': pick([null, 1, 2, 3]),
            'g': pick([0, 1, 2]),
            'u': pick([null, 'u$id']),
          },
      ];
      if (rows.isNotEmpty) {
        await db.table('w').insert(rows);
      }
      // One to three ordered columns, each in its direction; with or
      // without the key among them.
      final orders = [
        for (final column in (List.of(
          columns,
        )..shuffle(random)).take(1 + random.nextInt(3)))
          (column, pick(['asc', 'desc'])),
      ];
      // Every column, or some of them, one perhaps under another name.
      final select = switch (random.nextInt(4)) {
        0 => null,
        1 => (List.of(columns)..shuffle(random)).take(1 + random.nextInt(5)),
        2 => [
          for (final column in columns)
            random.nextInt(4) == 0 ? '$column as other_$column' : column,
        ],
        _ => [for (final (column, _) in orders) column, 'id'],
      }?.toSet().toList();
      final perPage = 1 + random.nextInt(5);
      final label =
          'round $round: $count rows, order $orders, select '
          '$select, page size $perPage';
      // The names the rows have.
      final names = {
        for (final column in select ?? columns) column.split(' as ').last,
      };
      final absent = [
        for (final (column, _) in orders)
          if (!names.contains(column)) column,
      ];
      try {
        final walk = await _walk(
          () => ordered(orders, select),
          perPage,
          count,
          label,
        );
        walks++;
        // No row twice in one direction, when a row can be told by its key.
        if (names.contains('id')) {
          for (final ids in [_ids(walk.forward), _ids(walk.backward)]) {
            expect(ids.toSet(), hasLength(ids.length), reason: label);
          }
        }
        // Without an ordered column missing from the rows, a walk either
        // issues no cursor or reads them all.
        if (absent.isNotEmpty) {
          expect(walk.forward, hasLength(1), reason: label);
          expect(count, lessThanOrEqualTo(perPage), reason: label);
        }
      } on StateError catch (error) {
        refused++;
        expect(absent, isNotEmpty, reason: '$label: $error');
        expect(error.message, contains('[${absent.first}]'), reason: label);
      }
    }
    // Both outcomes are reached.
    expect(walks, greaterThan(200));
    expect(refused, greaterThan(30));
  });
}
