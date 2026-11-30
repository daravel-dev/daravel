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

/// Twelve rows. `a` holds NULL in none, some (every third row) or all of
/// them, `b` likewise (every fourth row); `g` is never NULL; `u` is unique
/// where it is not NULL and NULL in every third row.
List<_Row> _dataset(String aNulls, String bNulls) => [
  for (var i = 1; i <= 12; i++)
    {
      'id': i,
      'a': switch (aNulls) {
        'none' => ['x', 'y', 'z'][i % 3],
        'some' => i % 3 == 0 ? null : ['x', 'y'][i % 2],
        _ => null,
      },
      'b': switch (bNulls) {
        'none' => i * 7 % 5,
        'some' => i % 4 == 1 ? null : i % 3,
        _ => null,
      },
      'g': i % 3,
      'u': i % 3 == 0 ? null : 'u${(i * 5) % 12}',
    },
];

const _asc = 'asc';
const _desc = 'desc';

/// What a walk leaves out on SQLite, which sorts NULL before the values:
/// for an order over [_dataset] with NULL in `a`, in `b` or in `u`, the ids
/// a forward walk never visits and the ids a walk back from its last page
/// never visits, by page size (a size that is not named leaves none out).
///
/// Measured, not designed: a cursor made from a row that holds a value is
/// compared with `<` or `>`, which is never true for NULL, so the rows that
/// hold NULL where the database sorts NULL after the values are not
/// reached. A change of the conditions shows here.
final _leftOut =
    <
      (String, String, List<(String, String)>),
      ({Map<int, List<int>> forward, Map<int, List<int>> backward})
    >{
      // NULL in the first column, the key as tie-breaker. Ascending, NULL
      // comes first: forward is complete, back from the end the NULL rows
      // are not reached. Descending is the mirror.
      ('some', 'none', [('a', _asc), ('id', _asc)]): (
        forward: {},
        backward: {
          1: [3, 6, 9, 12],
          2: [3, 6, 9, 12],
          3: [3, 6, 9, 12],
          4: [3, 6, 9, 12],
          5: [3, 6, 9, 12],
        },
      ),
      ('some', 'none', [('a', _asc), ('id', _desc)]): (
        forward: {},
        backward: {
          1: [12, 9, 6, 3],
          2: [12, 9, 6, 3],
          3: [12, 9, 6, 3],
          4: [12, 9, 6, 3],
          5: [12, 9, 6, 3],
        },
      ),
      ('some', 'none', [('a', _desc), ('id', _asc)]): (
        forward: {
          1: [3, 6, 9, 12],
          2: [3, 6, 9, 12],
          3: [3, 6, 9, 12],
          4: [3, 6, 9, 12],
          5: [3, 6, 9, 12],
        },
        backward: {},
      ),
      ('some', 'none', [('a', _desc), ('id', _desc)]): (
        forward: {
          1: [12, 9, 6, 3],
          2: [12, 9, 6, 3],
          3: [12, 9, 6, 3],
          4: [12, 9, 6, 3],
          5: [12, 9, 6, 3],
        },
        backward: {},
      ),
      // NULL in the second column, once a group of the first: the same per
      // group, and where a page ends on a NULL row the walk goes on.
      ('none', 'some', [('g', _asc), ('b', _asc), ('id', _asc)]): (
        forward: {},
        backward: {
          1: [9, 1, 5],
          2: [9, 1, 5],
          3: [9, 1, 5],
          5: [5],
        },
      ),
      ('none', 'some', [('g', _asc), ('b', _asc), ('id', _desc)]): (
        forward: {},
        backward: {
          1: [9, 1, 5],
          2: [9, 1, 5],
          3: [9, 1, 5],
          5: [5],
        },
      ),
      ('none', 'some', [('g', _asc), ('b', _desc), ('id', _asc)]): (
        forward: {
          1: [9, 1, 5],
          2: [9, 1, 5],
          3: [9, 1, 5],
          5: [1, 5],
        },
        backward: {
          3: [3, 6, 12, 4, 7, 10],
          5: [3, 6, 12, 9, 4],
        },
      ),
      ('none', 'some', [('g', _asc), ('b', _desc), ('id', _desc)]): (
        forward: {
          1: [9, 1, 5],
          2: [9, 1, 5],
          3: [9, 1, 5],
          5: [1, 5],
        },
        backward: {
          3: [12, 6, 3, 10, 7, 4],
          5: [12, 6, 3, 9, 10],
        },
      ),
      ('none', 'some', [('g', _desc), ('b', _asc), ('id', _asc)]): (
        forward: {},
        backward: {
          1: [5, 1, 9],
          2: [5, 1, 9],
          3: [5, 1, 9],
          5: [9],
        },
      ),
      ('none', 'some', [('g', _desc), ('b', _asc), ('id', _desc)]): (
        forward: {},
        backward: {
          1: [5, 1, 9],
          2: [5, 1, 9],
          3: [5, 1, 9],
          5: [9],
        },
      ),
      ('none', 'some', [('g', _desc), ('b', _desc), ('id', _asc)]): (
        forward: {
          1: [5, 1, 9],
          2: [5, 1, 9],
          3: [5, 1, 9],
          5: [1, 9],
        },
        backward: {
          3: [2, 8, 11, 4, 7, 10],
          5: [2, 8, 11, 5, 4],
        },
      ),
      ('none', 'some', [('g', _desc), ('b', _desc), ('id', _desc)]): (
        forward: {
          1: [5, 1, 9],
          2: [5, 1, 9],
          3: [5, 1, 9],
          5: [1, 9],
        },
        backward: {
          3: [11, 8, 2, 10, 7, 4],
          5: [11, 8, 2, 5, 10],
        },
      ),
      // One column that is unique where it is not NULL, without and with
      // the key as tie-breaker: without it the NULL rows are not told
      // apart, and a page that ends among them leaves the others out.
      ('none', 'none', [('u', _asc)]): (
        forward: {
          1: [6, 9, 12],
          2: [9, 12],
          3: [12],
        },
        backward: {
          1: [3],
          2: [3, 6],
          3: [3, 6, 9],
          4: [3, 6, 9, 12],
          5: [3, 6, 9, 12],
        },
      ),
      ('none', 'none', [('u', _asc), ('id', _asc)]): (
        forward: {},
        backward: {
          1: [3, 6, 9, 12],
          2: [3, 6, 9, 12],
          3: [3, 6, 9, 12],
          4: [3, 6, 9, 12],
          5: [3, 6, 9, 12],
        },
      ),
      ('none', 'none', [('u', _desc)]): (
        forward: {
          1: [3, 6, 9, 12],
          2: [3, 6, 9, 12],
          3: [3, 6, 9, 12],
          4: [3, 6, 9, 12],
          5: [3, 6, 9, 12],
        },
        backward: {},
      ),
      ('none', 'none', [('u', _desc), ('id', _asc)]): (
        forward: {
          1: [3, 6, 9, 12],
          2: [3, 6, 9, 12],
          3: [3, 6, 9, 12],
          4: [3, 6, 9, 12],
          5: [3, 6, 9, 12],
        },
        backward: {},
      ),
    };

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

  test('walks over generated rows, orders, selects and page sizes end, '
      'or stop at a column the rows do not hold', () async {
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
        // With an ordered column that the rows do not hold, only a table
        // without rows gives a page.
        if (absent.isNotEmpty) {
          expect(count, 0, reason: label);
          expect(walk.forward, [isEmpty], reason: label);
        }
      } on StateError catch (error) {
        refused++;
        expect(absent, isNotEmpty, reason: '$label: $error');
        expect(count, greaterThan(0), reason: label);
        expect(error.message, contains('[${absent.first}]'), reason: label);
      }
    }
    // Both outcomes are reached.
    expect(walks, greaterThan(200));
    expect(refused, greaterThan(30));
  });

  group('NULL in an ordered column (SQLite sorts it before the values)', () {
    /// The ids a forward walk of [size] never visits, then the ids a walk
    /// back from its last page with rows never visits among those before
    /// that page.
    Future<List<List<int>>> leftOut(
      List<(String, String)> orders,
      int size,
    ) async {
      final all = [
        for (final row in await ordered(orders).get()) row['id']! as int,
      ];
      final walk = await _walk(
        () => ordered(orders),
        size,
        all.length,
        'order $orders, page size $size',
      );
      final seen = _ids(walk.forward).cast<int>();
      final last = walk.forward.lastWhere(
        (page) => page.isNotEmpty,
        orElse: () => const [],
      );
      final before = last.isEmpty
          ? const <int>[]
          : seen.sublist(0, seen.indexOf(last.first['id']! as int));
      final back = _ids(walk.backward);
      return [
        [
          for (final id in all)
            if (!seen.contains(id)) id,
        ],
        [
          for (final id in before)
            if (!back.contains(id)) id,
        ],
      ];
    }

    test('without NULL, and with nothing but NULL, a walk visits every '
        'row in both directions', () async {
      for (final nulls in ['none', 'all']) {
        await db.table('w').delete();
        await db.table('w').insert(_dataset(nulls, 'none'));
        for (final first in [_asc, _desc]) {
          for (final second in [_asc, _desc]) {
            for (var size = 1; size <= 5; size++) {
              expect(await leftOut([('a', first), ('id', second)], size), [
                const <int>[],
                const <int>[],
              ], reason: 'a $nulls, a $first, id $second, page size $size');
            }
          }
        }
      }
    });

    test('with NULL among values, the rows a walk leaves out are these '
        '(measured)', () async {
      for (final MapEntry(key: (aNulls, bNulls, orders), value: expected)
          in _leftOut.entries) {
        await db.table('w').delete();
        await db.table('w').insert(_dataset(aNulls, bNulls));
        for (var size = 1; size <= 5; size++) {
          expect(await leftOut(orders, size), [
            expected.forward[size] ?? const <int>[],
            expected.backward[size] ?? const <int>[],
          ], reason: 'a $aNulls, b $bNulls, order $orders, page size $size');
        }
      }
    });

    test('going forward over an order the key makes unique, every row '
        'left out holds NULL in an ordered column', () {
      for (final MapEntry(key: (aNulls, bNulls, orders), value: expected)
          in _leftOut.entries) {
        if (orders.last.$1 != 'id') {
          continue;
        }
        final rows = {
          for (final row in _dataset(aNulls, bNulls)) row['id']: row,
        };
        for (final id in expected.forward.values.expand((ids) => ids)) {
          expect(
            [for (final (column, _) in orders) rows[id]![column]],
            contains(null),
            reason: 'order $orders, row $id',
          );
        }
      }
    });
  });
}
