import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/column_rows.dart';
import 'package:daravel/src/database/postgres_infinity.dart';
import 'package:daravel/src/database/result_buffer.dart';
import 'package:test/test.dart';

/// A result of one column of [kind] with a row for each of [cells].
ResultBuffer column(int kind, List<List<int>?> cells, {List<Object?>? boxed}) {
  final bytes = BytesBuilder();
  final offsets = Int32List(2 * cells.length);
  for (final (i, cell) in cells.indexed) {
    offsets[2 * i] = cell == null ? -1 : bytes.length;
    bytes.add(cell ?? const []);
    offsets[2 * i + 1] = bytes.length;
  }
  return ResultBuffer(
    ColumnTable(['c'], Uint8List.fromList([kind])),
    cells.length,
    bytes.takeBytes(),
    offsets,
    boxed: boxed ?? const [],
  );
}

List<int> packed(int length, void Function(ByteData data) write) {
  final data = ByteData(length);
  write(data);
  return data.buffer.asUint8List();
}

/// What [ResultBuffer.putAscii] writes for the only cell of [cells], null
/// when it leaves it to the caller.
String? ascii(int kind, List<int>? cell) {
  final out = Uint8List(3 + ResultBuffer.asciiRoom);
  final end = column(kind, [cell]).putAscii(0, 0, out, 3);
  return end < 0 ? null : ascii8(out, 3, end);
}

String ascii8(Uint8List out, int start, int end) =>
    latin1.decode(Uint8List.sublistView(out, start, end));

/// Checks the value of [cell] and, where [putAscii] writes it, its text.
void reads(int kind, List<int> cell, Object? value, {bool written = true}) {
  expect(column(kind, [cell]).value(0, 0), value);
  expect(column(kind, [cell]).value(0, 0).runtimeType, value.runtimeType);
  expect(ascii(kind, cell), written ? '$value' : null);
}

void main() {
  test('integers of every size keep their sign and range', () {
    const int64Min = -0x8000000000000000;
    const int64Max = 0x7fffffffffffffff;
    for (final n in [0, 1, -1, 9, 10, -10, 99, 127, -128]) {
      reads(CellKind.int8, packed(1, (d) => d.setInt8(0, n)), n);
    }
    reads(CellKind.uint8, [255], 255);
    for (final n in [0, 32767, -32768]) {
      reads(CellKind.int16Be, packed(2, (d) => d.setInt16(0, n)), n);
      reads(
        CellKind.int16Le,
        packed(2, (d) => d.setInt16(0, n, Endian.little)),
        n,
      );
    }
    reads(CellKind.uint16Le, [0xff, 0xff], 65535);
    for (final n in [0, 2147483647, -2147483648]) {
      reads(CellKind.int32Be, packed(4, (d) => d.setInt32(0, n)), n);
      reads(
        CellKind.int32Le,
        packed(4, (d) => d.setInt32(0, n, Endian.little)),
        n,
      );
    }
    reads(CellKind.uint32Le, [0xff, 0xff, 0xff, 0xff], 4294967295);
    // Beyond 2^53 too, where a double would lose digits.
    for (final n in [0, 9007199254740993, int64Max, -int64Max, int64Min]) {
      final written = n != int64Min;
      reads(
        CellKind.int64Be,
        packed(8, (d) => d.setInt64(0, n)),
        n,
        written: written,
      );
      final le = packed(8, (d) => d.setInt64(0, n, Endian.little));
      reads(CellKind.int64Le, le, n, written: written);
    }
    reads(
      CellKind.uint64Le,
      List.filled(8, 0xff),
      BigInt.parse('18446744073709551615'),
      written: false,
    );
  });

  test('digits are an int, or a BigInt when they do not fit one', () {
    for (final n in [0, 7, -7, 123456789012345678, -123456789012345678]) {
      reads(CellKind.digits, utf8.encode('$n'), n);
    }
    reads(
      CellKind.digits,
      utf8.encode('9223372036854775807'),
      0x7fffffffffffffff,
      written: false,
    );
    reads(
      CellKind.digits,
      utf8.encode('18446744073709551615'),
      BigInt.parse('18446744073709551615'),
      written: false,
    );
    // ZEROFILL: a number, but not one that JSON takes as it stands.
    reads(CellKind.digits, utf8.encode('0042'), 42, written: false);
  });

  test('flags and booleans', () {
    for (final (byte, value) in [(0, 0), (1, 1), (5, 1), (0xff, 0)]) {
      reads(CellKind.flag, [byte], value);
    }
    for (final (text, value) in [('0', 0), ('1', 1), ('5', 1), ('-1', 0)]) {
      reads(CellKind.flagDigits, utf8.encode(text), value, written: false);
    }
    reads(CellKind.boolean, [0], false, written: false);
    reads(CellKind.boolean, [1], true, written: false);
  });

  test('floating-point numbers', () {
    for (final x in [0.0, 1.5, -1e300, double.infinity]) {
      final be = packed(8, (d) => d.setFloat64(0, x));
      final le = packed(8, (d) => d.setFloat64(0, x, Endian.little));
      reads(CellKind.float64Be, be, x, written: false);
      reads(CellKind.float64Le, le, x, written: false);
    }
    final be = packed(4, (d) => d.setFloat32(0, 1.5));
    final le = packed(4, (d) => d.setFloat32(0, 1.5, Endian.little));
    reads(CellKind.float32Be, be, 1.5, written: false);
    reads(CellKind.float32Le, le, 1.5, written: false);
  });

  test('text, bytes and boxed values', () {
    for (final text in ['', 'a "quoted" \\ line\n', 'é日本語 🎉']) {
      reads(CellKind.text, utf8.encode(text), text, written: false);
    }
    final source = column(CellKind.bytes, [
      [1, 2, 0xff],
    ]);
    final value = source.value(0, 0)! as Uint8List;
    expect(value, [1, 2, 0xff]);
    // A copy: it does not keep the buffer, nor change with it.
    source.bytes[0] = 9;
    expect(value[0], 1);

    final boxed = ResultBuffer(
      ColumnTable(['c'], Uint8List.fromList([CellKind.boxed])),
      2,
      Uint8List(0),
      Int32List.fromList([1, 0, -1, 0]),
      boxed: const ['first', '1.50'],
    );
    expect(boxed.value(0, 0), '1.50');
    expect(boxed.value(1, 0), isNull);
  });

  group('PostgreSQL dates', () {
    const day = 24 * 3600 * 1000000;
    const epoch = 10957 * day;

    void same(int kind, int value) {
      final isDate = kind == CellKind.pgDate;
      final cell = isDate
          ? packed(4, (d) => d.setInt32(0, value))
          : packed(8, (d) => d.setInt64(0, value));
      final oid = isDate
          ? 1082
          : kind == CellKind.pgTimestamp
          ? 1114
          : 1184;
      final date = DateTime.fromMicrosecondsSinceEpoch(
        epoch + (isDate ? value * day : value),
        isUtc: true,
      );
      final text = PostgresDriver.dateText(date, oid);
      final read = column(kind, [cell]).value(0, 0)! as DatabaseDateTime;
      expect(read.text, text);
      expect(read.plain, date);
      expect(read.isUtc, isTrue);
      final usual = date.year >= 1 && date.year <= 9999;
      expect(ascii(kind, cell), usual ? text : null);
    }

    test('give the DateTime and the text of today', () {
      final random = Random(1);
      const first = -730119, last = 2921939;
      final days = [
        first,
        first - 1,
        last,
        last + 1,
        0,
        -1,
        59, 60, 365, 366, // Around the leap day of 2000.
        first + 58, first + 59,
        for (var i = 0; i < 3000; i++) first + random.nextInt(last - first),
      ];
      for (final value in days) {
        same(CellKind.pgDate, value);
        final micros = value * day + random.nextInt(86400) * 1000000;
        for (final kind in [CellKind.pgTimestamp, CellKind.pgTimestampTz]) {
          same(kind, value * day);
          same(kind, micros);
          same(kind, micros + 500000);
          same(kind, micros + random.nextInt(1000000));
          same(kind, value * day - 1);
        }
      }
    });

    test('are text when no DateTime can hold them', () {
      for (final (value, text) in [
        (0x7fffffff, 'infinity'),
        (-0x80000000, '-infinity'),
        (2145031948, '5874897-12-31'),
      ]) {
        final cell = packed(4, (d) => d.setInt32(0, value));
        reads(CellKind.pgDate, cell, text, written: false);
        expect(isOutsideDateTime(text), isTrue);
      }
      for (final (value, text) in [
        (0x7fffffffffffffff, 'infinity'),
        (-0x8000000000000000, '-infinity'),
      ]) {
        final cell = packed(8, (d) => d.setInt64(0, value));
        reads(CellKind.pgTimestamp, cell, text, written: false);
        reads(CellKind.pgTimestampTz, cell, text, written: false);
      }
    });
  });

  test('MySQL dates are the text of the server', () {
    const day = [0xe8, 0x07, 2, 29]; // 2024-02-29
    const time = [23, 5, 9];
    const micros = [0x88, 0x13, 0, 0]; // 5000
    reads(CellKind.mysqlDate, day, '2024-02-29');
    reads(CellKind.mysqlDate, [...day, ...time], '2024-02-29');
    reads(CellKind.mysqlDateTime, day, '2024-02-29 00:00:00');
    reads(CellKind.mysqlDateTime, [...day, ...time], '2024-02-29 23:05:09');
    reads(CellKind.mysqlDateTime, [
      ...day,
      ...time,
      ...micros,
    ], '2024-02-29 23:05:09.005000');
    reads(CellKind.mysqlDate, [0xe7, 0x03, 1, 1], '0999-01-01');
    // The digits of the column, also those that the server leaves out.
    for (final (digits, bytes, text) in [
      (1, [...day, ...time, ...micros], '2024-02-29 23:05:09.0'),
      (3, [...day, ...time, ...micros], '2024-02-29 23:05:09.005'),
      (6, [...day, ...time, ...micros], '2024-02-29 23:05:09.005000'),
      (3, [...day, ...time], '2024-02-29 23:05:09.000'),
      (2, day, '2024-02-29 00:00:00.00'),
    ]) {
      reads(CellKind.mysqlDateTime + digits, bytes, text);
    }
  });

  test('a result reads as a list of maps, NULL as null', () {
    final rows = ResultBuffer(
      ColumnTable([
        'id',
        'name',
      ], Uint8List.fromList([CellKind.uint8, CellKind.text])),
      2,
      Uint8List.fromList([7, 0x61, 0x62, 8]),
      // Room for more cells than there are, as a growing table has.
      Int32List.fromList([0, 1, 1, 3, 3, 4, -1, 0, 0, 0, 0, 0]),
    );
    expect(rows, [
      {'id': 7, 'name': 'ab'},
      {'id': 8, 'name': null},
    ]);
    expect(rows.values(0), [7, 'ab']);
    expect(rows.isNull(1, 1), isTrue);
    expect(rows.isNull(1, 0), isFalse);
    expect(rows.putAscii(1, 1, Uint8List(ResultBuffer.asciiRoom), 0), -1);
    expect(() => rows[2], throwsRangeError);
    expect(() => rows[-1], throwsRangeError);
    expect(() => rows[0] = {}, throwsUnsupportedError);
    expect(() => rows.length = 0, throwsUnsupportedError);
    expect(jsonEncode(rows), '[{"id":7,"name":"ab"},{"id":8,"name":null}]');
  });

  test('a column is found whatever was asked for before', () {
    final columns = ColumnTable(['id', 'name']);
    expect(columns.indexOf(null), isNull);
    // Of two equal names that are two objects the one is as good.
    final name = String.fromCharCodes('name'.codeUnits);
    for (var i = 0; i < 2; i++) {
      expect(columns.indexOf('id'), 0);
      expect(columns.indexOf('id'), 0);
      expect(columns.indexOf(name), 1);
      expect(columns.indexOf('name'), 1);
      expect(columns.indexOf('other'), isNull);
      expect(columns.indexOf('other'), isNull);
      expect(columns.indexOf(null), isNull);
    }
  });
}
