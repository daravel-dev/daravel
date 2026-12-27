import 'dart:convert';
import 'dart:isolate';
import 'dart:math';

import 'package:daravel_excel/src/row_values.dart';
import 'package:daravel_excel/src/sparse_cells.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/growth.dart';

/// The key of a heading: its text, or the column when it is empty.
String _key(Object? cell, int column) =>
    cell == null || cell == '' ? '$column' : '$cell';

/// What a row is, as a map with an entry for each column: the headings in
/// their order, then the cells past them by their index. A later column with
/// the same key wins.
Map<String, Object?> _model(List<Object?>? headings, List<Object?> cells) => {
  if (headings != null)
    for (var i = 0; i < headings.length; i++)
      _key(headings[i], i): i < cells.length ? cells[i] : null,
  for (var i = headings?.length ?? 0; i < cells.length; i++) '$i': cells[i],
};

/// One for all rows, as the reader has it.
final CellsBuilder builder = CellsBuilder();

/// [cells] as the reader of a sheet hands them on, up to the last one there.
List<Object?> _asRead(List<Object?> cells, Random random) {
  final columns = [
    for (var i = 0; i < cells.length; i++)
      if (cells[i] != null) i,
  ];
  if (random.nextInt(4) == 0) {
    columns.shuffle(random);
  }
  for (final column in columns) {
    if (random.nextInt(9) == 0) {
      builder.put(column, 'set again');
    }
    builder.put(column, cells[column]!);
  }
  return builder.take();
}

void main() {
  test(
    'a row put together is a list of its cells, also when it is changed',
    () {
      var sparse = 0;
      for (var seed = 0; seed < 20000; seed++) {
        final random = Random(seed);
        final chance = 1 + random.nextInt(40);
        final cells = <Object?>[
          for (var i = random.nextInt(300); i > 0; i--)
            random.nextInt(chance) == 0 ? i : null,
        ];
        while (cells.isNotEmpty && cells.last == null) {
          cells.removeLast();
        }
        final row = _asRead(cells, random);
        expect(row, cells, reason: 'seed $seed');
        expect(
          {for (final (column, cell) in filledCells(row)) column: cell},
          {for (final (column, cell) in filledCells(cells)) column: cell},
        );
        if (row is SparseCells) {
          sparse++;
          expect(() => row[cells.length], throwsRangeError);
          expect(() => row[-1], throwsRangeError);
        } else {
          // No more places than four for each cell.
          expect(
            row.length,
            lessThanOrEqualTo(max(16, 4 * filledCells(row).length)),
          );
        }
        for (var i = random.nextInt(4); i > 0; i--) {
          switch (random.nextInt(4)) {
            case 0:
              row.add(i);
              cells.add(i);
            case 1 when cells.isNotEmpty:
              final at = random.nextInt(cells.length);
              row[at] = cells[at] = 'x';
            case 2 when cells.isNotEmpty:
              expect(row.removeAt(0), cells.removeAt(0));
            default:
              row.length = cells.length = random.nextInt(400);
          }
          expect(row, cells, reason: 'seed $seed');
          expect(filledCells(row), filledCells(cells));
        }
      }
      expect(sparse, greaterThan(3000));
    },
  );

  test('a random row is what a map with all its columns is, also when an '
      'application changes it', () {
    for (var seed = 0; seed < 40000; seed++) {
      final random = Random(seed);
      // Some alike, some that are the index of a column, some of none.
      Object? heading() => switch (random.nextInt(6)) {
        0 => null,
        1 => '',
        2 => '${random.nextInt(24)}',
        3 => '0${random.nextInt(9)}',
        4 => 'same',
        _ => 'h${random.nextInt(99)}',
      };
      int width() => random.nextInt(random.nextInt(4) == 0 ? 60 : 8);
      final filled = random.nextInt(11);
      final headings = random.nextInt(5) == 0
          ? null
          : [
              for (var i = width(); i > 0; i--)
                random.nextInt(10) <= filled ? heading() : null,
            ];
      final cells = <Object?>[
        for (var i = width(); i > 0; i--)
          random.nextInt(10) < filled ? random.nextInt(100) : null,
      ];
      // As a CSV gives them, or as a sheet does.
      final List<Object?> read;
      final List<Object?>? above;
      if (random.nextBool()) {
        (read, above) = (cells, headings);
      } else {
        read = _asRead(cells, random);
        above = headings == null ? null : _asRead(headings, random);
      }
      final model = _model(above, read);
      final row = RowValues(
        above == null ? Headings.none : Headings(above, _key),
        read,
      );

      void same(String what) {
        final reason = 'seed $seed, $what: $headings $cells';
        expect('$row', '$model', reason: reason);
        expect(row.length, model.length, reason: reason);
        expect(row.isEmpty, model.isEmpty, reason: reason);
        expect(row.keys.length, model.keys.length, reason: reason);
        for (final key in [...model.keys, '0', '7', '07', '70', '-1', 'no']) {
          expect(row[key], model[key], reason: '$reason: $key');
          expect(
            row.containsKey(key),
            model.containsKey(key),
            reason: '$reason: $key',
          );
          expect(
            row.keys.contains(key),
            model.containsKey(key),
            reason: '$reason: $key',
          );
        }
      }

      same('as read');
      for (var i = random.nextInt(8); i > 0; i--) {
        final keys = ['new', '70', '3', 'same', ...model.keys];
        final key = keys[random.nextInt(keys.length)];
        switch (random.nextInt(12)) {
          case 0:
            row.clear();
            model.clear();
            same('cleared');
          case 1:
            row.removeWhere((key, value) => value == null);
            model.removeWhere((key, value) => value == null);
            same('without null');
          case < 6:
            expect(row.remove(key), model.remove(key));
            same('without $key');
          default:
            row[key] = model[key] = random.nextInt(5) == 0 ? null : i;
            same('with $key');
        }
      }
    }
  });

  test('a row that is full is put together in a time that grows with it', () {
    // 40 of them took 4 seconds when the list was copied for each cell.
    final watch = Stopwatch()..start();
    for (var row = 0; row < 200; row++) {
      for (var column = 0; column < 16384; column++) {
        builder.put(column, 1);
      }
      expect(builder.take(), hasLength(16384));
    }
    expect(watch.elapsed, lessThan(const Duration(seconds: 6)));
  });

  test('one long heading for all columns costs its length once', () async {
    await expectLinear(16384, (columns) {
      final cells = List<Object?>.filled(columns, 'h' * columns);
      return () => RowValues(Headings(cells, _key), cells)['h'];
    });
  });

  // A row that an import hands to another isolate, as to `Isolate.run`.
  test('a row of a wide sheet finds its keys in another isolate', () async {
    final row = RowValues(
      Headings([for (var i = 0; i < 200; i++) 'h$i'], _key),
      [for (var i = 0; i < 200; i++) i],
    );
    expect(
      await Isolate.run(
        () => (row['h7'], row.containsKey('h199'), Map.of(row)['h70']),
      ),
      (7, true, 70),
    );
  });

  test('headings cost their length, the same ones and others', () async {
    for (final names in <List<String> Function(int)>[
      (columns) => List.filled(columns, 'the same'),
      (columns) => [for (var i = 0; i < columns; i++) 'h$i'],
    ]) {
      await expectLinear(16384, (columns) {
        final cells = names(columns);
        return () => RowValues(Headings(cells, _key), cells)['h'];
      });
    }
  });

  test('a row is counted without going through its columns', () {
    // Two headings alike, as far from each other as can be.
    final headings = Headings(['a', ...List.filled(16382, null), 'a'], _key);
    final watch = Stopwatch()..start();
    for (var i = 0; i < 100000; i++) {
      final row = RowValues(headings, const []);
      expect(row.isNotEmpty && row.length == 16383, isTrue);
    }
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
  });

  test('a row is a map to what an application gives it to', () {
    final row = RowValues(Headings(['name', null, 'age'], _key), ['Ayu']);
    expect(jsonEncode(row), '{"name":"Ayu","1":null,"age":null}');
    expect({...row, 'age': 7}, {'name': 'Ayu', '1': null, 'age': 7});
    expect(Map.of(row), row);
    expect(row.values, ['Ayu', null, null]);
    expect([for (final MapEntry(:key) in row.entries) key], row.keys);
    expect(row, equals({'name': 'Ayu', '1': null, 'age': null}));
    final Object other = 3;
    expect(row[other], isNull);
    expect(row.remove(other), isNull);
    expect(row.putIfAbsent('age', () => 7), isNull);
    expect(row.putIfAbsent('city', () => 'Ubud'), 'Ubud');
    expect(row.keys.last, 'city');
  });
}
