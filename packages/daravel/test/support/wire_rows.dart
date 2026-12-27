import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/column_rows.dart';
import 'package:daravel/src/database/result_buffer.dart';

/// A result as a server could send it: [length] rows of [names], each column
/// of a random kind, made by [random].
ResultBuffer wireRows(Random random, List<String> names, int length) {
  final kinds = Uint8List.fromList([
    for (final _ in names)
      // Text and dates more often than the rest.
      switch (random.nextInt(10)) {
        < 3 => CellKind.text,
        3 || 4 => CellKind.pgDate + random.nextInt(11),
        _ => random.nextInt(CellKind.mysqlDateTime + 7),
      },
  ]);
  final bytes = BytesBuilder();
  final offsets = Int32List(2 * length * names.length);
  final boxed = <Object?>[];
  var at = 0;
  for (var row = 0; row < length; row++) {
    for (final kind in kinds) {
      if (random.nextInt(7) == 0) {
        offsets[at] = -1;
      } else if (kind == CellKind.boxed) {
        offsets[at] = boxed.length;
        boxed.add(_boxed(random));
      } else {
        offsets[at] = bytes.length;
        bytes.add(_cell(random, kind));
        offsets[at + 1] = bytes.length;
      }
      at += 2;
    }
  }
  return ResultBuffer(
    ColumnTable(names, kinds),
    length,
    bytes.takeBytes(),
    offsets,
    boxed: boxed,
  );
}

Object? _boxed(Random random) => switch (random.nextInt(7)) {
  0 => '12.50',
  1 => [1, 'two', null],
  2 => {'a': DateTime.utc(2026)},
  3 => DatabaseDateTime(DateTime.utc(2026, 1, 2), '2026-01-02 00:00:00+00'),
  4 => 1.5,
  5 => Uint8List.fromList([1, 2]),
  _ => 7,
};

T _pick<T>(Random random, List<T> values) =>
    values[random.nextInt(values.length)];

List<int> _text(Random random) => switch (random.nextInt(12)) {
  0 => const [],
  1 => ascii.encode('plain text'),
  2 => utf8.encode('Grüße, 世界 😀 \u2028 é'),
  3 => utf8.encode('quote " back \\ slash / \b\f\n\r\t \u0000 \u001f \u007f'),
  4 => utf8.encode('\ufeffwith a byte order mark'),
  5 => utf8.encode('a \ufeff inside'),
  // Bytes as they come, most of them no UTF-8.
  6 => [for (var i = 0; i < 6; i++) random.nextInt(256)],
  7 => [
    0x61,
    ..._pick(random, const [
      [0xC0, 0x80], [0xC2], [0xE0, 0x80, 0x80], [0xE0, 0xA0, 0x80], //
      [0xED, 0xA0, 0x80], [0xED, 0x9F, 0xBF], [0xEE, 0x80, 0x80], //
      [0xF0, 0x80, 0x80, 0x80], [0xF0, 0x90, 0x80, 0x80], [0xF0, 0x9F, 0x98], //
      [0xF4, 0x8F, 0xBF, 0xBF], [0xF4, 0x90, 0x80, 0x80], [0xF8, 0x88], //
      [0xEF, 0xBB], [0xEF, 0xBB, 0xBF], [0x80], [0xFF], [0xC2, 0x22], //
      [0xE2, 0x82, 0x5C],
    ]),
    if (random.nextBool()) 0x62,
  ],
  8 => ascii.encode('x' * random.nextInt(400)),
  9 || 10 => ascii.encode(
    _pick(random, const [
      '2026-02-28 23:59:59', '2024-02-29', '2026-02-29', '2026-01-02T03:04:05',
      '2026-01-02 03:04:05.1', '2026-01-02 03:04:05.123456', //
      '2026-01-02 03:04:05.1234567', '2026-01-02 03:04:05.', '0000-00-00', //
      '2026-13-01 00:00:00', '2026-01-01 24:00:00', '2026-01-01 10:00:0x', //
      '2026-01-01 10:00:00+07', '0001-01-01', '9999-12-31 23:59:59.999999', //
      '2026/01/01', '1', '0', 'true', '12.5', '{"a":1}', 'open',
    ]),
  ),
  _ => utf8.encode('2026-01-0é 03:04:05'),
};

List<int> _packed(int length, void Function(ByteData data) write) {
  final data = ByteData(length);
  write(data);
  return data.buffer.asUint8List();
}

List<int> _cell(Random random, int kind) {
  List<int> raw(int length) => [
    for (var i = 0; i < length; i++)
      _pick(random, [0, 1, 0x7F, 0x80, 0xFF, random.nextInt(256)]),
  ];
  const day = 86400000000;
  int days() => switch (random.nextInt(8)) {
    0 => _pick(random, const [
      -730119, -730120, 2921939, 2921940, 0, -1, -10957, -10958, //
      0x7FFFFFFF, -0x80000000,
    ]),
    1 => random.nextInt(3652059) - 730119,
    _ => 9000 + random.nextInt(1000),
  };
  int micros() => switch (random.nextInt(6)) {
    0 => _pick(random, const [
      0x7FFFFFFFFFFFFFFF, -0x8000000000000000, //
      -730119 * day, -730119 * day - 1, 2921940 * day - 1, 2921940 * day,
    ]),
    1 => days().clamp(-730119, 2921939) * day + random.nextInt(1 << 32) % day,
    2 => 800000000 * 1000000,
    _ => 800000000 * 1000000 + random.nextInt(1 << 31) * 10,
  };
  return switch (kind) {
    CellKind.text => _text(random),
    CellKind.bytes => raw(random.nextInt(5)),
    CellKind.digits || CellKind.flagDigits => ascii.encode(
      _pick(random, [
        '0', '1', '-1', '007', '-0', '-05', '123456789012345678', //
        '9223372036854775807', '-9223372036854775808', //
        '18446744073709551615', '${random.nextInt(1 << 32)}',
      ]),
    ),
    CellKind.boolean ||
    CellKind.flag ||
    CellKind.int8 ||
    CellKind.uint8 => raw(1),
    CellKind.int16Be || CellKind.int16Le || CellKind.uint16Le => raw(2),
    CellKind.int32Be ||
    CellKind.int32Le ||
    CellKind.uint32Le ||
    CellKind.float32Be ||
    CellKind.float32Le => raw(4),
    CellKind.pgDate => _packed(4, (data) => data.setInt32(0, days())),
    CellKind.pgTimestamp ||
    CellKind.pgTimestampTz => _packed(8, (data) => data.setInt64(0, micros())),
    >= CellKind.mysqlDate => _packed(
      kind == CellKind.mysqlDate ? 4 : _pick(random, const [4, 7, 11]),
      (data) {
        data
          ..setUint16(
            0,
            _pick(random, const [1, 1000, 2024, 2026, 9999]),
            Endian.little,
          )
          ..setUint8(2, random.nextInt(13))
          ..setUint8(3, random.nextInt(32));
        if (data.lengthInBytes > 4) {
          data
            ..setUint8(4, random.nextInt(24))
            ..setUint8(5, random.nextInt(60))
            ..setUint8(6, random.nextInt(60));
        }
        if (data.lengthInBytes > 7) {
          // A server sends no more digits than its column has.
          final digits = kind - CellKind.mysqlDateTime;
          final unit = digits == 0 ? 1 : pow(10, 6 - digits).toInt();
          data.setUint32(
            7,
            random.nextInt(1000000) ~/ unit * unit,
            Endian.little,
          );
        }
      },
    ),
    _ => raw(8),
  };
}
