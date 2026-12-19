import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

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

  group('an ordered column of any storage class (SQLite)', () {
    const kinds = [
      'integer',
      'big',
      'real',
      'infinite',
      'text',
      'blob',
      'null',
    ];
    const types = ['INTEGER', 'REAL', 'TEXT', 'BLOB', 'NUMERIC', ''];

    test('generated tables: a walk with the cursor passed on in code reads '
        'each page once and ends; over an order the key makes unique, '
        'without NULL, it visits every row, there and back; and a cursor '
        'is written for a client, or is the error that names its '
        'column', () async {
      final random = Random(20261201);
      var walks = 0;
      var whole = 0;
      var written = 0;
      var refused = 0;
      for (var table = 0; table < 90; table++) {
        final db = _sqlite();
        final typeV = types[random.nextInt(types.length)];
        final typeW = types[random.nextInt(types.length)];
        await db.unprepared(
          'CREATE TABLE t ("id" INTEGER PRIMARY KEY, "v" $typeV, "w" $typeW)',
        );
        // One class, or a mix of two or three, in each column.
        List<String> pick() => [
          for (var i = 1 + random.nextInt(3); i > 0; i--)
            kinds[random.nextInt(kinds.length)],
        ];
        final ofV = pick();
        final ofW = pick();
        final count = 1 + random.nextInt(8);
        for (var id = 1; id <= count; id++) {
          await db.table('t').insert([
            {
              'id': id,
              'v': _stored(random, ofV[random.nextInt(ofV.length)]),
              'w': _stored(random, ofW[random.nextInt(ofW.length)]),
            },
          ]);
        }
        for (final order in const [
          [('v', 'asc')],
          [('v', 'desc')],
          [('v', 'asc'), ('id', 'asc')],
          [('v', 'desc'), ('id', 'desc')],
          [('v', 'desc'), ('w', 'asc'), ('id', 'asc')],
          [('w', 'asc'), ('v', 'desc'), ('id', 'desc')],
        ]) {
          QueryBuilder query() {
            var builder = db.table('t');
            for (final (column, direction) in order) {
              builder = builder.orderBy(column, direction);
            }
            return builder;
          }

          final all = await query().get();
          final unique =
              order.last.$1 == 'id' &&
              all.every((row) => order.every((entry) => row[entry.$1] != null));
          for (final perPage in [1, 2, 3, count + 1]) {
            final label =
                'v $typeV $ofV, w $typeW $ofW, $count rows, order $order, '
                'page size $perPage';
            walks++;

            /// The page of [cursor] passed on in code; and, read from the
            /// text a client would send back, the same page, or the error.
            Future<CursorPaginator<_Row>> read(Cursor? cursor) async {
              final page = await query().cursorPaginate(
                perPage: perPage,
                cursor: cursor,
              );
              if (cursor == null) {
                return page;
              }
              final plain = order.every((entry) {
                final value = cursor.values[entry.$1];
                return value == null ||
                    value is String ||
                    value is int ||
                    (value is double && value.isFinite);
              });
              if (plain) {
                written++;
                final sent = await query().cursorPaginate(
                  perPage: perPage,
                  cursor: _sent(cursor),
                );
                expect(
                  [for (final row in sent.items) row['id']],
                  [for (final row in page.items) row['id']],
                  reason: '$label: the page of the cursor as text',
                );
              } else {
                refused++;
                expect(
                  cursor.encode,
                  throwsA(
                    isA<StateError>().having(
                      (error) => error.message,
                      'message',
                      anyOf(contains('[v]'), contains('[w]')),
                    ),
                  ),
                  reason: label,
                );
              }
              return page;
            }

            final forward = <List<Object?>>[];
            final backward = <List<Object?>>[];
            void add(List<List<Object?>> pages, CursorPaginator<_Row> page) {
              final ids = [for (final row in page.items) row['id']];
              expect(
                pages.map((seen) => '$seen'),
                isNot(contains('$ids')),
                reason: '$label: a page comes twice',
              );
              pages.add(ids);
              expect(pages.length, lessThanOrEqualTo(count + 2), reason: label);
            }

            var page = await read(null);
            add(forward, page);
            while (page.nextCursor != null) {
              page = await read(page.nextCursor);
              add(forward, page);
            }
            while (page.previousCursor != null) {
              page = await read(page.previousCursor);
              add(backward, page);
            }
            if (unique) {
              whole++;
              expect(forward.expand((ids) => ids), [
                for (final row in all) row['id'],
              ], reason: '$label: forward');
              expect(
                backward,
                forward.reversed.skip(1),
                reason: '$label: back',
              );
            }
          }
        }
        await db.closeAll();
      }
      // The generator reaches each of the three.
      expect(walks, 90 * 6 * 4);
      expect(whole, greaterThan(200));
      expect(written, greaterThan(1000));
      expect(refused, greaterThan(100));
    });
  });

  group('a driver whose rows hold a plain DateTime', () {
    test('generated rows microseconds apart: a walk through cursors as '
        'text shows no page twice, ends, and visits every row, there and '
        'back', () async {
      final random = Random(20261202);
      for (var run = 0; run < 120; run++) {
        final count = 1 + random.nextInt(9);
        // A few distinct times inside one second, so rows share one, and
        // steps of one microsecond.
        final offsets = [
          for (var i = 0; i < 4; i++)
            [0, 1, 2, 10, 100, 1000, 500000, 999999][random.nextInt(8)],
        ];
        final times = [
          for (var i = 0; i < count; i++)
            DateTime.utc(2026, 1, 1, 10).add(
              Duration(microseconds: offsets[random.nextInt(offsets.length)]),
            ),
        ];
        final db = DatabaseManager(
          const DatabaseConfig(
            defaultConnection: 'pgsql',
            connections: {
              'pgsql': ConnectionConfig(driver: 'pgsql', database: 'x'),
            },
          ),
          drivers: {'pgsql': (name, _) => _Moments(name, times)},
        );
        final timeOrder = random.nextBool() ? 'asc' : 'desc';
        final idOrder = random.nextBool() ? 'asc' : 'desc';
        final perPage = 1 + random.nextInt(4);
        final label =
            'times $offsets of $count rows, seen_at $timeOrder, id $idOrder, '
            'page size $perPage';
        QueryBuilder query() => db
            .table('moments')
            .orderBy('seen_at', timeOrder)
            .orderBy('id', idOrder);
        final all = [for (final row in await query().get()) row['id']];
        expect(all, hasLength(count), reason: label);

        final forward = <List<Object?>>[];
        final backward = <List<Object?>>[];
        void add(List<List<Object?>> pages, CursorPaginator<_Row> page) {
          final ids = [for (final row in page.items) row['id']];
          expect(
            pages.map((seen) => '$seen'),
            isNot(contains('$ids')),
            reason: '$label: a page comes twice',
          );
          pages.add(ids);
          expect(pages.length, lessThanOrEqualTo(count + 2), reason: label);
        }

        var page = await query().cursorPaginate(perPage: perPage);
        add(forward, page);
        while (page.nextCursor != null) {
          expect(page.nextCursor!.values['seen_at'], isA<String>());
          page = await query().cursorPaginate(
            perPage: perPage,
            cursor: _sent(page.nextCursor),
          );
          add(forward, page);
        }
        while (page.previousCursor != null) {
          page = await query().cursorPaginate(
            perPage: perPage,
            cursor: _sent(page.previousCursor),
          );
          add(backward, page);
        }
        expect(forward.expand((ids) => ids), all, reason: '$label: forward');
        expect(backward, forward.reversed.skip(1), reason: '$label: back');
      }
    });
  });
}

/// A value of the storage class [kind] for a generated SQLite table (a NaN
/// is stored as NULL).
Object? _stored(Random random, String kind) => switch (kind) {
  'integer' => random.nextInt(7) - 3,
  'big' => const [
    9007199254740993,
    -9007199254740993,
    9223372036854775807,
    -9223372036854775808,
    4611686018427387904,
  ][random.nextInt(5)],
  'real' => (random.nextInt(9) - 4) / 4 + (random.nextBool() ? 0.1 : 0),
  'infinite' => const [
    double.infinity,
    double.negativeInfinity,
    double.nan,
  ][random.nextInt(3)],
  'text' => const [
    'a',
    'b',
    'B',
    'a"q',
    r'c\d',
    '',
    ' lead',
    '10',
    '9',
    '1e3',
    'z/y',
    '2026-01-01 10:00:00.5',
  ][random.nextInt(12)],
  'blob' => Uint8List.fromList([
    for (var i = random.nextInt(3); i >= 0; i--) random.nextInt(4) * 80,
  ]),
  _ => null,
};

/// A PostgreSQL-dialect database of one table whose rows hold a plain
/// [DateTime] in `seen_at` (ids from 1). It answers a statement ordered by
/// `seen_at` and `id`, with or without the conditions of a cursor: a bound
/// text is read as a timestamp, as a server reads one.
final class _Moments implements DatabaseDriver {
  _Moments(this.name, this.times);

  @override
  final String name;

  final List<DateTime> times;

  @override
  SqlDialect get dialect => SqlDialect.postgres;

  @override
  bool get isConnected => true;

  @override
  Future<void> connect() async {}

  @override
  Future<void> close() async {}

  static final RegExp _order = RegExp(
    r'ORDER BY "seen_at" (ASC|DESC), "id" (ASC|DESC)',
  );
  static final RegExp _where = RegExp(
    r'WHERE \("seen_at" ([<>]) \$1 OR \("seen_at" = \$2 AND '
    r'\("id" ([<>]) \$3\)\)\)',
  );

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    final order = _order.firstMatch(sql)!;
    final timeSign = order[1] == 'ASC' ? 1 : -1;
    final idSign = order[2] == 'ASC' ? 1 : -1;
    var rows = [for (final (index, time) in times.indexed) (index + 1, time)]
      ..sort((a, b) {
        final byTime = a.$2.compareTo(b.$2) * timeSign;
        return byTime != 0 ? byTime : a.$1.compareTo(b.$1) * idSign;
      });
    var limit = rows.length;
    if (sql.contains('WHERE')) {
      final where = _where.firstMatch(sql)!;
      final from = DateTime.parse(
        '${'${bindings[0]}'.replaceFirst(' ', 'T')}Z',
      );
      expect(bindings[1], bindings[0]);
      final id = bindings[2]! as int;
      bool beyond(int compared, String operator) =>
          operator == '>' ? compared > 0 : compared < 0;
      rows = [
        for (final row in rows)
          if (beyond(row.$2.compareTo(from), where[1]!) ||
              (row.$2.isAtSameMomentAs(from) &&
                  beyond(row.$1.compareTo(id), where[2]!)))
            row,
      ];
    }
    if (sql.contains('LIMIT')) {
      limit = bindings.last! as int;
    }
    return [
      for (final (id, time) in rows.take(limit)) {'id': id, 'seen_at': time},
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
