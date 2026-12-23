import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

/// How the bytes of a cell are read.
abstract final class CellKind {
  static const int text = 0;
  static const int digits = 1;
  static const int int64Le = 2;
  static const int int64Be = 3;
  static const int int32Le = 4;
  static const int int32Be = 5;
  static const int dateTimeText = 6;
  static const int mysqlDateTime = 7;
  static const int timestamp = 8;
  static const int boolean = 9;

  /// A type the prototype does not read.
  static const int unknown = 255;
}

/// The columns of a statement's result, one object for all its executions.
final class ColumnTable {
  ColumnTable(this.names, this.kinds);

  /// Reads the definitions the native side sent once.
  factory ColumnTable.read(Uint8List b, int at, int end) {
    final d = ByteData.sublistView(b);
    final protocol = b[at++];
    final names = <String>[];
    final kinds = <int>[];
    while (at < end) {
      final n = d.getUint16(at, Endian.little);
      names.add(utf8.decode(Uint8List.sublistView(b, at + 2, at + 2 + n)));
      at += 2 + n;
      if (protocol == 2) {
        kinds.add(switch (d.getUint32(at, Endian.little)) {
          20 => CellKind.int64Be,
          23 => CellKind.int32Be,
          16 => CellKind.boolean,
          1114 => CellKind.timestamp,
          25 || 1043 || 1042 || 19 => CellKind.text,
          _ => CellKind.unknown,
        });
        at += 8;
      } else {
        final binary = protocol == 1;
        final type = b[at];
        final unsigned = b[at + 2] & 0x20 != 0;
        kinds.add(switch (type) {
          3 || 9 when !binary => CellKind.digits,
          8 when !binary => CellKind.digits,
          8 => CellKind.int64Le,
          3 || 9 when !unsigned => CellKind.int32Le,
          7 || 12 => binary ? CellKind.mysqlDateTime : CellKind.dateTimeText,
          253 || 254 || 252 when b[at + 4] != 63 => CellKind.text,
          _ => CellKind.unknown,
        });
        at += 10;
      }
    }
    return ColumnTable(List.unmodifiable(names), Uint8List.fromList(kinds));
  }

  final List<String> names;
  final Uint8List kinds;

  /// Belongs to whoever writes JSON from it.
  Object? plan;
}

/// The result of one statement: one buffer and one table of offsets.
final class CoreResult {
  CoreResult(
    this.columns,
    this.length,
    this.cells,
    this.bytes,
    this.affected,
    this.insertId,
  );

  final ColumnTable columns;

  /// The number of rows.
  final int length;

  /// Start and end in [bytes] of each cell; a start of -1 is NULL.
  final Int32List cells;
  final Uint8List bytes;
  final int affected;
  final int insertId;

  static final Endian _le = Endian.little;
  late final ByteData _data = ByteData.sublistView(bytes);

  /// A cell that holds an integer.
  int integer(int row, int column) {
    final i = 2 * (row * columns.names.length + column);
    return value(columns.kinds[column], cells[i], cells[i + 1]) as int;
  }

  /// What `select` gives for a cell today.
  Object? value(int kind, int start, int end) {
    if (start < 0) return null;
    switch (kind) {
      case CellKind.digits:
        return _digits(start, end);
      case CellKind.text:
      case CellKind.dateTimeText:
        return _text(start, end);
      case CellKind.int64Le:
        return _data.getInt64(start, _le);
      case CellKind.int64Be:
        return _data.getInt64(start);
      case CellKind.int32Le:
        return _data.getInt32(start, _le);
      case CellKind.int32Be:
        return _data.getInt32(start);
      case CellKind.boolean:
        return bytes[start] != 0;
      case CellKind.mysqlDateTime:
        return _mysqlDate(start, end);
      case CellKind.timestamp:
        final at = DateTime.fromMicrosecondsSinceEpoch(
          _data.getInt64(start) + 946684800000000,
          isUtc: true,
        );
        return DatabaseDateTime(
          at,
          _dateText(
            at.year,
            at.month,
            at.day,
            at.hour,
            at.minute,
            at.second,
            at.millisecond * 1000 + at.microsecond,
          ),
        );
      default:
        throw UnsupportedError('A column type the prototype does not read');
    }
  }

  int _digits(int start, int end) {
    final b = bytes;
    var i = start;
    final negative = b[i] == 0x2D;
    if (negative) i++;
    var v = 0;
    while (i < end) {
      v = v * 10 + b[i++] - 0x30;
    }
    return negative ? -v : v;
  }

  String _text(int start, int end) {
    final b = bytes;
    var any = 0;
    for (var i = start; i < end; i++) {
      any |= b[i];
    }
    return any < 0x80
        ? String.fromCharCodes(b, start, end)
        : utf8.decode(
            Uint8List.sublistView(b, start, end),
            allowMalformed: true,
          );
  }

  String _mysqlDate(int start, int end) {
    final b = bytes;
    final n = end - start;
    if (n == 0) return '0000-00-00 00:00:00';
    return _dateText(
      _data.getUint16(start, _le),
      b[start + 2],
      b[start + 3],
      n > 4 ? b[start + 4] : 0,
      n > 4 ? b[start + 5] : 0,
      n > 4 ? b[start + 6] : 0,
      n > 7 ? _data.getUint32(start + 7, _le) : 0,
    );
  }

  static final Uint8List _date = Uint8List(32)
    ..setAll(0, '0000-00-00 00:00:00'.codeUnits);

  static void _two(int at, int v) {
    final tens = v ~/ 10;
    _date[at] = 48 + tens;
    _date[at + 1] = 48 + v - tens * 10;
  }

  static String _dateText(int y, int mo, int d, int h, int mi, int s, int us) {
    _two(0, y ~/ 100);
    _two(2, y % 100);
    _two(5, mo);
    _two(8, d);
    _two(11, h);
    _two(14, mi);
    _two(17, s);
    var end = 19;
    if (us != 0) {
      _date[19] = 0x2e;
      var v = us;
      for (var i = 25; i > 19; i--) {
        _date[i] = 48 + v % 10;
        v ~/= 10;
      }
      end = 26;
      while (_date[end - 1] == 48) {
        end--;
      }
    }
    return String.fromCharCodes(_date, 0, end);
  }

  /// A map per row, as `select` promises.
  List<Map<String, Object?>> maps() {
    final names = columns.names;
    final kinds = columns.kinds;
    final width = names.length;
    final out = <Map<String, Object?>>[];
    Map<String, Object?>? first;
    var i = 0;
    for (var r = 0; r < length; r++) {
      final row = first == null
          ? <String, Object?>{}
          : Map<String, Object?>.of(first);
      for (var c = 0; c < width; c++, i += 2) {
        row[names[c]] = value(kinds[c], cells[i], cells[i + 1]);
      }
      first ??= row;
      out.add(row);
    }
    return out;
  }

  /// The values of each row in a list, for a reader by position.
  List<List<Object?>> lists() {
    final kinds = columns.kinds;
    final width = kinds.length;
    var i = 0;
    return List.generate(length, (_) {
      final row = List<Object?>.filled(width, null);
      for (var c = 0; c < width; c++, i += 2) {
        row[c] = value(kinds[c], cells[i], cells[i + 1]);
      }
      return row;
    });
  }
}
