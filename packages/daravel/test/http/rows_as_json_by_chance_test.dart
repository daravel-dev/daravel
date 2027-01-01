import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/column_rows.dart';
import 'package:daravel/src/database/result_buffer.dart';
import 'package:test/test.dart';

import '../support/by_chance.dart';

/// Rows of a database that become JSON without models or maps between,
/// against `jsonEncode` of the values that this file put into them.
void main() {
  byChance('rows in an answer say what the database holds', 250, _rows);
}

final class _Row extends Model {
  _Row();

  static late ModelDefinition<_Row> definition;

  @override
  ModelDefinition<_Row> get modelDefinition => definition;
}

final class _Resource extends JsonResource<_Row> {
  _Resource(super.resource);

  @override
  Map<String, Object?> toArray(Request? request) => resource.toJson();
}

/// The bytes of a cell, the value they are, and the moment, if they are one.
typedef _Cell = (List<int> bytes, Object? value, DateTime? moment);

List<int> _packed(int length, void Function(ByteData data) write) {
  final data = ByteData(length);
  write(data);
  return data.buffer.asUint8List();
}

String _digits(int number, int width) => '$number'.padLeft(width, '0');

String _day(DateTime at) =>
    '${_digits(at.year, 4)}-${_digits(at.month, 2)}-${_digits(at.day, 2)}';

String _clock(DateTime at) =>
    '${_digits(at.hour, 2)}:${_digits(at.minute, 2)}:${_digits(at.second, 2)}';

String _micros(DateTime at) =>
    _digits(at.millisecond * 1000 + at.microsecond, 6);

DateTime _moment(Random r) => DateTime.utc(
  oneOf(r, [1, 99, 999, 1582, 1900, 1969, 1970, 2000, 2024, 2026, 9999]),
  1 + r.nextInt(12),
  1 + r.nextInt(28),
  oneOf(r, [0, 23, r.nextInt(24)]),
  oneOf(r, [0, 59, r.nextInt(60)]),
  oneOf(r, [0, 59, r.nextInt(60)]),
  0,
  oneOf(r, [0, 0, 1, 10, 500000, 999999, r.nextInt(1000000)]),
);

int _integer(Random r) => oneOf(r, [
  0, 1, -1, 99, 100, 127, -128, 255, 32767, -32768, 65535, 2147483647, //
  4294967295, 9007199254740993, 0x7fffffffffffffff, -0x8000000000000000,
]);

String _text(Random r) {
  const odd = [
    '"', r'\', '/', '\n', '\b', '\u0000', '\u001f', '\u007f', 'é', '世', //
    '\u2028', '\ufffd', '😀', '\u{10ffff}', '<', ' ',
  ];
  if (r.nextInt(3) == 0) {
    return [for (var i = r.nextInt(7); i > 0; i--) oneOf(r, odd)].join('a');
  }
  // One of them somewhere in a plain text, which is read eight bytes at once.
  final plain = 'plain text and ' * (1 + r.nextInt(3)),
      at = r.nextInt(plain.length);
  return plain.replaceRange(
    at,
    at + 1,
    odd[r.nextInt(r.nextBool() ? 2 : odd.length)],
  );
}

final _y2k = DateTime.utc(2000);

/// Each kind of cell that this file writes, by its number in the buffer.
final Map<int, _Cell Function(Random r)> _cells = {
  CellKind.text: (r) {
    if (r.nextInt(3) > 0) {
      final text = _text(r);
      return (utf8.encode(text), text, null);
    }
    // As SQLite and MySQL keep a moment: in text, to the second or finer.
    final at = _moment(r);
    final text = '${_day(at)} ${_clock(at)}.${_micros(at)}';
    return (ascii.encode(text), text, at);
  },
  CellKind.digits: (r) {
    final number = _integer(r);
    return (ascii.encode('$number'), number, null);
  },
  CellKind.boolean: (r) {
    final yes = r.nextBool();
    return ([yes ? 1 : 0], yes, null);
  },
  CellKind.int16Be: (r) {
    final number = _integer(r).toSigned(16);
    return (_packed(2, (data) => data.setInt16(0, number)), number, null);
  },
  CellKind.int32Le: (r) {
    final number = _integer(r).toSigned(32);
    return (
      _packed(4, (data) => data.setInt32(0, number, Endian.little)),
      number,
      null,
    );
  },
  CellKind.int64Be: (r) {
    final number = _integer(r);
    return (_packed(8, (data) => data.setInt64(0, number)), number, null);
  },
  CellKind.float64Be: (r) {
    final number = oneOf(r, [
      0.0, -0.0, 1.0, 0.1, 1e20, 1e21, 1e-7, 5e-324, 123456789.125, 1e15, //
      1.7976931348623157e308, 9007199254740993.0, r.nextDouble(),
    ]);
    return (_packed(8, (data) => data.setFloat64(0, number)), number, null);
  },
  CellKind.pgDate: (r) {
    final at = _moment(r), day = DateTime.utc(at.year, at.month, at.day);
    final days = day.difference(_y2k).inDays;
    return (_packed(4, (data) => data.setInt32(0, days)), _day(day), day);
  },
  CellKind.pgTimestampTz: (r) {
    final at = _moment(r);
    final micros = at.microsecondsSinceEpoch - _y2k.microsecondsSinceEpoch;
    final part = _micros(at).replaceFirst(RegExp(r'0+$'), '');
    return (
      _packed(8, (data) => data.setInt64(0, micros)),
      '${_day(at)} ${_clock(at)}${part.isEmpty ? '' : '.$part'}+00',
      at,
    );
  },
  // `DATETIME(6)`.
  CellKind.mysqlDateTime + 6: (r) {
    final at = _moment(r);
    return (
      _packed(
        11,
        (data) => data
          ..setUint16(0, at.year, Endian.little)
          ..setUint8(2, at.month)
          ..setUint8(3, at.day)
          ..setUint8(4, at.hour)
          ..setUint8(5, at.minute)
          ..setUint8(6, at.second)
          ..setUint32(7, int.parse(_micros(at)), Endian.little),
      ),
      '${_day(at)} ${_clock(at)}.${_micros(at)}',
      at,
    );
  },
};

enum _As { itself, dateTime, date, custom }

void _rows(Random r) {
  final names = [
    for (var i = 0, width = r.nextInt(7); i < width; i++)
      oneOf(r, ['c$i', 'é "$i"', '$i', 'x' * (i + 9)]),
  ];
  final kinds = [
    for (final _ in names)
      r.nextInt(3) == 0 ? CellKind.text : oneOf(r, [..._cells.keys]),
  ];
  final length = oneOf(r, [0, 1, 2, 3, 9]);
  final bytes = BytesBuilder();
  final offsets = Int32List(2 * length * names.length);
  final cells = <List<_Cell?>>[];
  for (var row = 0, at = 0; row < length; row++) {
    cells.add([]);
    for (final kind in kinds) {
      final cell = r.nextInt(6) == 0 ? null : _cells[kind]!(r);
      cells.last.add(cell);
      if (cell == null) {
        offsets[at] = -1;
      } else {
        offsets[at] = bytes.length;
        bytes.add(cell.$1);
        offsets[at + 1] = bytes.length;
      }
      at += 2;
    }
  }
  // A cast of a moment for a column where every value is one.
  final casts = [
    for (var i = 0; i < names.length; i++)
      cells.every((row) => row[i] == null || row[i]!.$3 != null)
          ? oneOf(r, _As.values)
          : oneOf(r, [_As.itself, _As.itself, _As.custom]),
  ];
  final hidden = {
    for (final name in names)
      if (r.nextInt(6) == 0) name,
  };
  _Row.definition = ModelDefinition<_Row>(
    table: 'rows',
    factory: _Row.new,
    guarded: const [],
    timestamps: false,
    primaryKey: names.firstOrNull ?? 'id',
    hidden: [...hidden],
    casts: {
      for (final (i, name) in names.indexed)
        name: ?switch (casts[i]) {
          .itself => null,
          .dateTime => Cast.dateTime,
          .date => Cast.date,
          .custom => Cast.custom<Object>(
            get: (raw) => raw == null ? 'none' : 'some',
            set: (value) => value,
          ),
        },
    },
  );
  final models = _Row.definition.hydrateAll(
    ResultBuffer(
      ColumnTable(names, Uint8List.fromList(kinds)),
      length,
      bytes.takeBytes(),
      offsets,
    ),
  );
  // One that was written to is a row of its own from then on.
  final written = length > 0 && r.nextBool() ? r.nextInt(length) : -1;
  if (written >= 0) models[written].setAttr('added', 'é');

  Object? shown(_As cast, _Cell? cell) => switch ((cast, cell)) {
    (.custom, _) => cell == null ? 'none' : 'some',
    (_, null) => null,
    (.dateTime, (_, _, final at!)) =>
      '${_day(at)}T${_clock(at)}.${_micros(at)}Z',
    (.date, (_, _, final at!)) => '${_day(at)}T00:00:00.000000Z',
    (_, (_, final value, _)) => value,
  };
  final plain = [
    for (final (row, values) in cells.indexed)
      {
        for (final (i, name) in names.indexed)
          if (!hidden.contains(name)) name: shown(casts[i], values[i]),
        if (row == written) 'added': 'é',
      },
  ];

  String body(Object? value) => utf8.decode(
    ((value is Response ? value : Response.json(value)).body as BytesBody)
        .bytes,
  );
  final page = LengthAwarePaginator<_Row>(
    items: models,
    total: 100,
    perPage: 9,
    currentPage: 1 + r.nextInt(3),
    path: 'http://x.test/é',
  );
  final wanted = jsonEncode(plain);
  final reason = '$names $kinds $casts hidden $hidden';
  expect(body(models), wanted, reason: reason);
  expect(body([for (final m in models) m.toJson()]), wanted, reason: reason);
  expect(body([for (final m in models) _Resource(m)]), wanted, reason: reason);
  expect(
    body(page.toResponse(Request.fake())),
    jsonEncode({...page.toJson(), 'data': plain}),
    reason: reason,
  );
}
