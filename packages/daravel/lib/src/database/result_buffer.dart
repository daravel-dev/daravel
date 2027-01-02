import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../foundation/clock.dart';
import 'column_rows.dart';
import 'postgres_infinity.dart';

/// How the bytes of a cell of a [ResultBuffer] are read: one code for each
/// column ([ColumnTable.kinds]). `Be` is the byte order of PostgreSQL, `Le`
/// that of MySQL and of this machine.
abstract final class CellKind {
  /// UTF-8 text.
  static const int text = 0;

  /// Any bytes: a [Uint8List].
  static const int bytes = 1;

  /// No bytes: a value the driver has read already. The start of the cell is
  /// its index in [ResultBuffer.boxed].
  static const int boxed = 2;

  /// An integer in ASCII digits, as the text protocol of MySQL has it. One
  /// that does not fit an `int` is a [BigInt].
  static const int digits = 3;

  /// Such an integer read as 0 or 1: how `daravel_mysql` before 1.35 has
  /// `TINYINT(1)`.
  static const int flagDigits = 4;

  /// One byte, true unless it is 0.
  static const int boolean = 5;

  /// A signed byte read as 1 when it is above 0, else as 0, as [flagDigits].
  static const int flag = 6;

  /// Integers of one, two, four and eight bytes. A [uint64Le] above
  /// 2^63 - 1 is a [BigInt].
  static const int int8 = 7,
      uint8 = 8,
      int16Be = 9,
      int16Le = 10,
      uint16Le = 11,
      int32Be = 12,
      int32Le = 13,
      uint32Le = 14,
      int64Be = 15,
      int64Le = 16,
      uint64Le = 17;

  /// Floating-point numbers of four and eight bytes.
  static const int float32Be = 18,
      float32Le = 19,
      float64Be = 20,
      float64Le = 21;

  /// PostgreSQL's `date`: days since 2000-01-01, an `int32` in its byte
  /// order. A [DatabaseDateTime], or its text when no [DateTime] can hold it.
  static const int pgDate = 22;

  /// PostgreSQL's `timestamp`: microseconds since 2000-01-01, an `int64`.
  static const int pgTimestamp = 23;

  /// PostgreSQL's `timestamptz`, the same in UTC.
  static const int pgTimestampTz = 24;

  /// The 4, 7 or 11 bytes of a `DATE` in MySQL's binary protocol, without the
  /// length before them. Text, `2024-01-01`.
  static const int mysqlDate = 25;

  /// The same of a `DATETIME` or `TIMESTAMP`: `2024-01-01 10:00:00`, with six
  /// digits of a fraction when there are 11 bytes.
  ///
  /// For a column that keeps digits of the second, their number is added:
  /// `mysqlDateTime + 3` is a `DATETIME(3)`. It always has them, as in the
  /// text protocol: the binary one leaves out a fraction of zero.
  ///
  /// A date that no [DateTime] can hold (`0000-00-00`) is null in Daravel:
  /// the driver writes it as a NULL cell, here and for a date in [text].
  static const int mysqlDateTime = 26;
}

/// The rows of a result as they came from the server: one buffer, and where
/// each cell starts and ends in it. Nothing is made for a row or a cell
/// until it is read, and nothing that is read is kept.
///
/// Whoever does not know the form reads it as a list of maps, made on each
/// access. The buffer lives as long as the result: copy what outlives it
/// ([value] does).
final class ResultBuffer extends ListBase<Map<String, Object?>> {
  /// [length] rows of [columns], whose cells lie in [bytes] at [cells].
  ResultBuffer(
    this.columns,
    this.length,
    this.bytes,
    this.cells, {
    this.boxed = const <Object?>[],
    this.plain = false,
  }) : _kinds = columns.kinds!,
       _data = ByteData.sublistView(bytes),
       assert(
         cells.length >= 2 * length * columns.names.length,
         'two offsets for each cell',
       );

  /// The most bytes a driver gives in this form: [ColumnRows] above it. A
  /// model keeps the whole reply alive, and takes it along when it is sent to
  /// another isolate.
  static const int mostBytes = 64 * 1024;

  /// The columns, with their [ColumnTable.kinds].
  final ColumnTable columns;

  final Uint8List _kinds;

  /// The number of rows.
  @override
  final int length;

  /// What the cells point into. Written by nobody once the result is given.
  final Uint8List bytes;

  /// The start and the end of each cell in [bytes], row by row: cell `c` of
  /// row `r` has them at `2 * (r * columns.names.length + c)` and after it.
  /// A start below 0 is NULL. It may be longer than the cells need.
  final Int32List cells;

  /// The values of the [CellKind.boxed] columns.
  final List<Object?> boxed;

  /// Whether every [CellKind.text] cell is known to be ASCII without a byte
  /// that JSON escapes (below 0x20, `"`, `\`, `/`); false when nobody looked.
  final bool plain;

  final ByteData _data;

  /// Whether the cell is NULL.
  bool isNull(int row, int column) =>
      cells[2 * (row * columns.names.length + column)] < 0;

  /// Where the bytes of a cell start, below 0 for NULL.
  int startOf(int row, int column) => cells[2 * (row * _kinds.length + column)];

  /// Where they end.
  int endOf(int row, int column) =>
      cells[2 * (row * _kinds.length + column) + 1];

  /// The [CellKind] of [column].
  int kindOf(int column) => _kinds[column];

  /// Eight of [bytes] from [at] on, the first of them the lowest.
  @internal
  @pragma('vm:prefer-inline')
  int wordAt(int at) => _data.getUint64(at, Endian.little);

  /// Whether the cells of [column] are numbers of fixed size or booleans.
  bool isPlainNumber(int column) {
    final kind = _kinds[column];
    return kind >= CellKind.boolean && kind <= CellKind.float64Le;
  }

  /// The value of a cell, as `select` gives it.
  Object? value(int row, int column) {
    final at = 2 * (row * columns.names.length + column);
    final start = cells[at];
    if (start < 0) {
      return null;
    }
    final kind = _kinds[column];
    // A key first, which a load asks each row for: of PostgreSQL, of SQLite.
    return kind == CellKind.int64Be
        ? _int64Be(_data, start)
        : kind == CellKind.int64Le
        ? _data.getInt64(start, Endian.little)
        : _value(kind, start, cells[at + 1]);
  }

  /// The values of a row, in the order of the columns: a new list.
  List<Object?> values(int row) {
    final kinds = _kinds;
    final count = kinds.length;
    final out = List<Object?>.filled(count, null);
    var at = 2 * row * count;
    for (var i = 0; i < count; i++, at += 2) {
      final start = cells[at];
      if (start >= 0) {
        out[i] = _value(kinds[i], start, cells[at + 1]);
      }
    }
    return out;
  }

  @override
  Map<String, Object?> operator [](int index) {
    RangeError.checkValidIndex(index, this, null, length);
    return Map<String, Object?>.fromIterables(columns.names, values(index));
  }

  @override
  set length(int value) => throw UnsupportedError('Read-only rows');

  @override
  void operator []=(int index, Map<String, Object?> value) =>
      throw UnsupportedError('Read-only rows');

  Object? _value(int kind, int start, int end) => kind == CellKind.boxed
      ? boxed[start]
      : readCell(kind, bytes, _data, start, end);

  /// The room [putAscii] needs.
  static const int asciiRoom = 32;

  /// Writes an integer, or the text of a date, as ASCII into [out] from [at]
  /// on, without making its value, and gives the place after it. The bytes
  /// are those of `'${value(row, column)}'`, or of its `text` for a
  /// [DatabaseDateTime].
  ///
  /// Gives -1, with nothing to rely on in [out], for any other cell: NULL,
  /// another kind, or a value that does not have the usual form (a year
  /// outside 1 to 9999, digits with a leading zero or too many of them).
  /// [out] has [asciiRoom] bytes left.
  int putAscii(int row, int column, Uint8List out, int at) {
    final cell = 2 * (row * columns.names.length + column);
    final start = cells[cell];
    if (start < 0) {
      return -1;
    }
    final int number;
    switch (_kinds[column]) {
      case CellKind.int64Be:
        number = _int64Be(_data, start);
      case CellKind.int64Le:
        number = _data.getInt64(start, Endian.little);
      case CellKind.int32Be:
        number = _data.getInt32(start);
      case CellKind.int32Le:
        number = _data.getInt32(start, Endian.little);
      case CellKind.digits:
        return _putDigits(start, cells[cell + 1], out, at);
      case CellKind.pgDate:
        final days = _data.getInt32(start);
        return days < _firstDay || days > _lastDay
            ? -1
            : _putDay(days, out, at);
      case CellKind.pgTimestamp:
        return _putPgTimestamp(_int64Be(_data, start), false, out, at);
      case CellKind.pgTimestampTz:
        return _putPgTimestamp(_int64Be(_data, start), true, out, at);
      case final kind && >= CellKind.mysqlDate:
        return _putMysqlDate(
          kind,
          bytes,
          _data,
          start,
          cells[cell + 1],
          out,
          at,
        );
      case CellKind.flag:
        number = _data.getInt8(start) > 0 ? 1 : 0;
      case CellKind.int8:
        number = _data.getInt8(start);
      case CellKind.uint8:
        number = bytes[start];
      case CellKind.int16Be:
        number = _data.getInt16(start);
      case CellKind.int16Le:
        number = _data.getInt16(start, Endian.little);
      case CellKind.uint16Le:
        number = _data.getUint16(start, Endian.little);
      case CellKind.uint32Le:
        number = _data.getUint32(start, Endian.little);
      case CellKind.uint64Le:
        number = _data.getInt64(start, Endian.little);
        if (number < 0) {
          return -1;
        }
      default:
        return -1;
    }
    return _putNumber(number, out, at);
  }

  /// The date [start] to [end] of [bytes], a cell of the [CellKind] [kind] of
  /// PostgreSQL or MySQL, as one number: from the lowest bit on the
  /// microseconds (20 bits), the second and the minute (6 each), the hour and
  /// the day (5 each), the month (4) and the year. The digits of a second are
  /// those [putAscii] writes.
  ///
  /// Gives -1 for any other kind, and for what is no day of the calendar or
  /// lies outside the years 1 to 9999 (0 to 9999 for MySQL).
  @internal
  int momentAt(int kind, int start, int end) {
    switch (kind) {
      case CellKind.pgTimestamp || CellKind.pgTimestampTz:
        return _pgMoment(_int64Be(_data, start));
      case CellKind.pgDate:
        final days = _data.getInt32(start);
        return days < _firstDay || days > _lastDay ? -1 : _LastDay.moment(days);
      case >= CellKind.mysqlDate:
        return _mysqlMoment(kind, bytes, _data, start, end);
      default:
        return -1;
    }
  }

  /// Writes the moment [micros] since 1970 as [putAscii] writes a timestamp:
  /// in UTC, without a zone.
  static int putDateTime(int micros, Uint8List out, int at) =>
      _putPgTimestamp(micros - _epochMicros, false, out, at);

  /// The digits as they are, unless JSON would not take them: a leading
  /// zero (ZEROFILL) or more than fit every `int`.
  int _putDigits(int start, int end, Uint8List out, int at) {
    final first = bytes[start] == _minus ? start + 1 : start;
    final length = end - first;
    if (length < 1 || length > 18 || bytes[first] == _zero && end - start > 1) {
      return -1;
    }
    for (var i = first; i < end; i++) {
      final digit = bytes[i] - _zero;
      if (digit < 0 || digit > 9) {
        return -1;
      }
    }
    for (var i = start; i < end; i++) {
      out[at++] = bytes[i];
    }
    return at;
  }
}

/// `data.getInt64(at)`, whose bytes the SDK turns around in two halves.
@pragma('vm:prefer-inline')
int _int64Be(ByteData data, int at) {
  var value = data.getInt64(at, Endian.little);
  value =
      ((value & 0x00FF00FF00FF00FF) << 8) |
      ((value >>> 8) & 0x00FF00FF00FF00FF);
  value =
      ((value & 0x0000FFFF0000FFFF) << 16) |
      ((value >>> 16) & 0x0000FFFF0000FFFF);
  return (value << 32) | (value >>> 32);
}

/// The value of the cell `bytes[start..end)` of the [CellKind] [kind], which
/// is not [CellKind.boxed]. [data] is a view of [bytes] from its start.
Object? readCell(int kind, Uint8List bytes, ByteData data, int start, int end) {
  switch (kind) {
    case CellKind.text:
      return _utf8.convert(bytes, start, end);
    case CellKind.int64Be:
      return _int64Be(data, start);
    case CellKind.int64Le:
      return data.getInt64(start, Endian.little);
    case CellKind.int32Be:
      return data.getInt32(start);
    case CellKind.int32Le:
      return data.getInt32(start, Endian.little);
    case CellKind.digits:
      return _digits(bytes, start, end);
    case CellKind.pgDate:
    case CellKind.pgTimestamp:
    case CellKind.pgTimestampTz:
      return _pgDate(kind, data, start);
    case CellKind.bytes:
      return Uint8List.fromList(Uint8List.sublistView(bytes, start, end));
    case CellKind.boolean:
      return bytes[start] != 0;
    case CellKind.flag:
      return data.getInt8(start) > 0 ? 1 : 0;
    case CellKind.flagDigits:
      final number = _digits(bytes, start, end);
      return number is int && number > 0 ? 1 : 0;
    case CellKind.int8:
      return data.getInt8(start);
    case CellKind.uint8:
      return bytes[start];
    case CellKind.int16Be:
      return data.getInt16(start);
    case CellKind.int16Le:
      return data.getInt16(start, Endian.little);
    case CellKind.uint16Le:
      return data.getUint16(start, Endian.little);
    case CellKind.uint32Le:
      return data.getUint32(start, Endian.little);
    case CellKind.uint64Le:
      final number = data.getInt64(start, Endian.little);
      return number < 0 ? BigInt.from(number).toUnsigned(64) : number;
    case CellKind.float64Be:
      return data.getFloat64(start);
    case CellKind.float64Le:
      return data.getFloat64(start, Endian.little);
    case CellKind.float32Be:
      return data.getFloat32(start);
    case CellKind.float32Le:
      return data.getFloat32(start, Endian.little);
  }
  if (kind < CellKind.mysqlDate || kind > CellKind.mysqlDateTime + 6) {
    throw StateError('Unknown cell kind $kind');
  }
  return String.fromCharCodes(
    _scratch,
    0,
    _putMysqlDate(kind, bytes, data, start, end, _scratch, 0),
  );
}

/// The integer the cell spells: an `int` when it fits one.
Object _digits(Uint8List bytes, int start, int end) {
  final negative = end > start && bytes[start] == _minus;
  var i = negative ? start + 1 : start;
  if (i < end && end - i <= 18) {
    var number = 0;
    for (; i < end; i++) {
      final digit = bytes[i] - _zero;
      if (digit < 0 || digit > 9) {
        break;
      }
      number = number * 10 + digit;
    }
    if (i == end) {
      return negative ? -number : number;
    }
  }
  final text = _utf8.convert(bytes, start, end);
  return int.tryParse(text) ?? BigInt.parse(text);
}

Object _pgDate(int kind, ByteData data, int start) {
  final isDate = kind == CellKind.pgDate;
  final value = isDate ? data.getInt32(start) : _int64Be(data, start);
  final int end;
  if (isDate) {
    end = value < _firstDay || value > _lastDay
        ? -1
        : _putDay(value, _scratch, 0);
  } else {
    end = _putPgTimestamp(value, kind == CellKind.pgTimestampTz, _scratch, 0);
  }
  if (end < 0) {
    return farDate(
      value,
      isDate: isDate,
      zoned: kind == CellKind.pgTimestampTz,
    );
  }
  return DatabaseDateTime(
    DateTime.fromMicrosecondsSinceEpoch(
      _epochMicros + (isDate ? value * _microsPerDay : value),
      isUtc: true,
    ),
    String.fromCharCodes(_scratch, 0, end),
  );
}

int _putMysqlDate(
  int kind,
  Uint8List bytes,
  ByteData data,
  int start,
  int end,
  Uint8List out,
  int at,
) {
  final year = data.getUint16(start, Endian.little);
  _putTwo(out, at, year ~/ 100);
  _putTwo(out, at + 2, year % 100);
  out[at + 4] = _minus;
  _putTwo(out, at + 5, bytes[start + 2]);
  out[at + 7] = _minus;
  _putTwo(out, at + 8, bytes[start + 3]);
  if (kind == CellKind.mysqlDate) {
    return at + 10;
  }
  final timed = end - start >= 7;
  out[at + 10] = _space;
  _putTwo(out, at + 11, timed ? bytes[start + 4] : 0);
  out[at + 13] = _colon;
  _putTwo(out, at + 14, timed ? bytes[start + 5] : 0);
  out[at + 16] = _colon;
  _putTwo(out, at + 17, timed ? bytes[start + 6] : 0);
  final digits = kind - CellKind.mysqlDateTime;
  if (end - start < 11 && digits == 0) {
    return at + 19;
  }
  final micros = end - start < 11
      ? 0
      : data.getUint32(start + 7, Endian.little);
  out[at + 19] = _dot;
  _putTwo(out, at + 20, micros ~/ 10000);
  _putTwo(out, at + 22, micros ~/ 100 % 100);
  _putTwo(out, at + 24, micros % 100);
  return at + 20 + (digits == 0 ? 6 : digits);
}

/// [ResultBuffer.momentAt] for MySQL, whose server may have been told to
/// keep any day (`ALLOW_INVALID_DATES`).
int _mysqlMoment(int kind, Uint8List bytes, ByteData data, int start, int end) {
  final year = data.getUint16(start, Endian.little);
  final month = bytes[start + 2];
  final day = bytes[start + 3];
  if (year > 9999 ||
      month < 1 ||
      month > 12 ||
      day < 1 ||
      day > 28 && day > daysInMonth(year, month)) {
    return -1;
  }
  final date = year << 46 | month << 42 | day << 37;
  if (kind == CellKind.mysqlDate || end - start < 7) {
    return date;
  }
  final hour = bytes[start + 4];
  final minute = bytes[start + 5];
  final second = bytes[start + 6];
  if (hour > 23 || minute > 59 || second > 59) {
    return -1;
  }
  final moment = date | hour << 32 | minute << 26 | second << 20;
  if (end - start < 11) {
    return moment;
  }
  final micros = data.getUint32(start + 7, Endian.little);
  if (micros > 999999) {
    return -1;
  }
  return moment | micros - micros % _unit[kind - CellKind.mysqlDateTime];
}

/// The microseconds in the last digit of a `DATETIME` that keeps as many as
/// the index says; one that does not say has all six.
const List<int> _unit = [1, 100000, 10000, 1000, 100, 10, 1];

/// How many days [month] has in [year].
@internal
int daysInMonth(int year, int month) => month == 2
    ? (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28)
    : month == 4 || month == 6 || month == 9 || month == 11
    ? 30
    : 31;

const _utf8 = Utf8Decoder(allowMalformed: true);

/// Where a value's text is written before it becomes a string.
final Uint8List _scratch = Uint8List(ResultBuffer.asciiRoom);

const int _zero = 0x30,
    _minus = 0x2d,
    _space = 0x20,
    _colon = 0x3a,
    _dot = 0x2e,
    _plus = 0x2b;

const int _microsPerDay = 24 * 3600 * 1000000;

/// 2000-01-01 in microseconds since 1970.
const int _epochMicros = 10957 * _microsPerDay;

/// 0001-01-01 and 9999-12-31, in days since 2000-01-01.
const int _firstDay = -730119, _lastDay = 2921939;

@pragma('vm:prefer-inline')
void _putTwo(Uint8List out, int at, int value) {
  final tens = value ~/ 10;
  out[at] = _zero + tens;
  out[at + 1] = _zero + value - 10 * tens;
}

/// Writes the day that is [days] after 2000-01-01, `2024-01-01`, for one from
/// [_firstDay] to [_lastDay].
int _putDay(int days, Uint8List out, int at) {
  final date = days == _LastDay._days ? _LastDay._date : _LastDay.of(days);
  _putTwo(out, at, date >> 24);
  _putTwo(out, at + 2, (date >> 16) & 0xff);
  out[at + 4] = _minus;
  _putTwo(out, at + 5, (date >> 8) & 0xff);
  out[at + 7] = _minus;
  _putTwo(out, at + 8, date & 0xff);
  return at + 10;
}

/// The day written last. Often the next one is the same: `created_at` and
/// `updated_at` of a row, and the rows of a page.
abstract final class _LastDay {
  static int _days = 0;

  /// Its century, the year in that, the month and the day, a byte each.
  static int _date = 20 << 24 | 1 << 8 | 1;

  /// The day as [ResultBuffer.momentAt] has it.
  static int _moment = 2000 << 46 | 1 << 42 | 1 << 37;

  @pragma('vm:prefer-inline')
  static int moment(int days) {
    if (days != _days) {
      of(days);
    }
    return _moment;
  }

  static int of(int days) {
    // Days since 0000-03-01, in eras of 400 years, so that the leap day is
    // the last of a year (Howard Hinnant, "chrono-Compatible Low-Level Date
    // Algorithms", civil_from_days).
    final z = days + 730425;
    final era = z ~/ 146097;
    final dayOfEra = z - era * 146097;
    final yearOfEra =
        (dayOfEra -
            dayOfEra ~/ 1460 +
            dayOfEra ~/ 36524 -
            dayOfEra ~/ 146096) ~/
        365;
    final dayOfYear =
        dayOfEra - (365 * yearOfEra + yearOfEra ~/ 4 - yearOfEra ~/ 100);
    final shifted = (5 * dayOfYear + 2) ~/ 153;
    final month = shifted < 10 ? shifted + 3 : shifted - 9;
    final year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0);
    final day = dayOfYear - (153 * shifted + 2) ~/ 5 + 1;
    _days = days;
    _moment = year << 46 | month << 42 | day << 37;
    return _date = year ~/ 100 << 24 | year % 100 << 16 | month << 8 | day;
  }
}

/// Writes [micros] since 2000-01-01 as PostgreSQL prints a timestamp, the
/// zeros at the end of a fraction left out; -1 outside the years 1 to 9999.
int _putPgTimestamp(int micros, bool zoned, Uint8List out, int at) {
  if (micros < _firstDay * _microsPerDay ||
      micros >= (_lastDay + 1) * _microsPerDay) {
    return -1;
  }
  final time = micros % _microsPerDay;
  _putDay((micros - time) ~/ _microsPerDay, out, at);
  final seconds = time ~/ 1000000;
  final minutes = seconds ~/ 60;
  final hours = minutes ~/ 60;
  out[at + 10] = _space;
  _putTwo(out, at + 11, hours);
  out[at + 13] = _colon;
  _putTwo(out, at + 14, minutes - 60 * hours);
  out[at + 16] = _colon;
  _putTwo(out, at + 17, seconds - 60 * minutes);
  var end = at + 19;
  final fraction = time - 1000000 * seconds;
  if (fraction != 0) {
    out[end] = _dot;
    _putTwo(out, end + 1, fraction ~/ 10000);
    _putTwo(out, end + 3, fraction ~/ 100 % 100);
    _putTwo(out, end + 5, fraction % 100);
    end += 7;
    while (out[end - 1] == _zero) {
      end--;
    }
  }
  if (zoned) {
    out[end] = _plus;
    out[end + 1] = _zero;
    out[end + 2] = _zero;
    end += 3;
  }
  return end;
}

/// [ResultBuffer.momentAt] for [micros] since 2000-01-01.
int _pgMoment(int micros) {
  if (micros < _firstDay * _microsPerDay ||
      micros >= (_lastDay + 1) * _microsPerDay) {
    return -1;
  }
  final time = micros % _microsPerDay;
  final seconds = time ~/ 1000000;
  final minutes = seconds ~/ 60;
  final hours = minutes ~/ 60;
  return _LastDay.moment((micros - time) ~/ _microsPerDay) |
      hours << 32 |
      (minutes - 60 * hours) << 26 |
      (seconds - 60 * minutes) << 20 |
      time - 1000000 * seconds;
}

/// Writes [number] in decimal digits.
int _putNumber(int number, Uint8List out, int at) {
  if (number < 0) {
    if (number == -0x8000000000000000) {
      return -1; // It has no positive counterpart.
    }
    out[at++] = _minus;
    number = -number;
  }
  var digits = 1;
  for (var rest = number; rest >= 10; rest ~/= 10) {
    digits++;
  }
  final end = at + digits;
  for (var i = end - 1; i >= at; i--) {
    final rest = number ~/ 10;
    out[i] = _zero + number - 10 * rest;
    number = rest;
  }
  return end;
}
