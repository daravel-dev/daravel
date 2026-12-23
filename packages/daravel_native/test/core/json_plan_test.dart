import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel_native/src/core/json.dart';
import 'package:daravel_native/src/core/result.dart';
import 'package:test/test.dart';

/// Rows of int64 and timestamp as PostgreSQL sends them.
CoreResult rows(List<(int, DateTime)> values) {
  final bytes = Uint8List(16 * values.length);
  final data = ByteData.sublistView(bytes);
  final cells = Int32List(4 * values.length);
  for (final (i, (number, at)) in values.indexed) {
    data
      ..setInt64(16 * i, number)
      ..setInt64(16 * i + 8, at.microsecondsSinceEpoch - 946684800000000);
    cells.setAll(4 * i, [16 * i, 16 * i + 8, 16 * i + 8, 16 * i + 16]);
  }
  return CoreResult(
    ColumnTable(const [
      'id',
      'created_at',
    ], Uint8List.fromList([CellKind.int64Be, CellKind.timestamp])),
    values.length,
    cells,
    bytes,
    0,
    0,
  );
}

void main() {
  test('the Dart writer writes numbers and dates as Laravel does', () {
    final values = <(int, DateTime)>[
      (0, DateTime.utc(2000)),
      (-1, DateTime.utc(1999, 12, 31, 23, 59, 59, 999, 999)),
      (-0x8000000000000000, DateTime.utc(1)),
      (0x7fffffffffffffff, DateTime.utc(9999, 12, 31, 23, 59, 59, 999, 999)),
      for (var i = 0; i < 5000; i++)
        (
          i * 7919,
          DateTime.utc(1890, 1, 1 + i * 13, i % 24, i % 60, i % 59, 0, i * 191),
        ),
    ];
    final result = rows(values);
    final none = rows(const []);
    final plan = JsonPlan.of(result.columns, dateTimes: {'created_at'})!;
    final json = jsonDecode(
      '[${utf8.decode(plan.dart(result, none, Int32List(0)))}]',
    ) as List;
    for (final (i, (number, at)) in values.indexed) {
      final date = at.toIso8601String().replaceFirst(
        RegExp(r'\.(\d{3})Z$'),
        '',
      );
      final row = json[i] as Map;
      expect(row['id'], number);
      expect(DateTime.parse(row['created_at'] as String), at, reason: date);
      expect(row['created_at'], hasLength(27));
    }
  });

  test('a column that cannot be written from its bytes gives no plan', () {
    final columns = ColumnTable(const ['a'], Uint8List.fromList([255]));
    expect(JsonPlan.of(columns), isNull);
  });
}
