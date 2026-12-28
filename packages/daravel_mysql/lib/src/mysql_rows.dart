import 'dart:typed_data';

import 'package:daravel/database_driver.dart';

import 'wire/exception.dart';
import 'wire/mysql_dart.dart' as my;
import 'wire/mysql_protocol.dart';
import 'wire/src/mysql_protocol/column_utils.dart';
import 'wire/src/mysql_protocol/row_reader.dart';

/// Reads the text a value came as: see [readerOf].
typedef ColumnReader = Object? Function(String text);

/// What the driver has worked out for the columns of a statement's result.
final class MySqlColumns {
  MySqlColumns._(my.ResultColumns columns, {required this.binary})
    : names = [for (final column in columns.packets) column.name],
      readers = [for (final column in columns.packets) readerOf(column)],
      _types = [for (final column in columns.packets) column.type.intVal],
      _fractions = [for (final column in columns.packets) _digitsOf(column)],
      _lengths = [for (final column in columns.packets) _bitsOf(column)],
      _ways = Uint8List(columns.packets.length),
      _widths = Uint8List(columns.packets.length) {
    final kinds = Uint8List(names.length);
    for (final (i, column) in columns.packets.indexed) {
      final (kind, way, width) = binary ? _ofBinary(column) : _ofText(column);
      kinds[i] = kind;
      _ways[i] = way;
      _widths[i] = width;
    }
    table = names.toSet().length == names.length
        ? ColumnTable(names, kinds)
        : null;
  }

  /// Those of [columns], kept with them. What the ORM knows of a statement
  /// hangs on its [table], so that of [known] is taken over when its columns
  /// have the same names and are read in the same way: those of another
  /// tenant's database, for example.
  factory MySqlColumns.of(
    my.ResultColumns columns, {
    required bool binary,
    my.ResultColumns? known,
  }) {
    if (columns.plan case final MySqlColumns plan when plan.binary == binary) {
      return plan;
    }
    final plan = MySqlColumns._(columns, binary: binary);
    if (known?.plan case final MySqlColumns before when before._fits(plan)) {
      return columns.plan = before;
    }
    return columns.plan = plan;
  }

  /// Whether the rows are in the binary protocol, that of a prepared
  /// statement.
  final bool binary;

  /// The names of the columns.
  final List<String> names;

  /// How the text of each column is read, null for as it comes.
  final List<ColumnReader?> readers;

  /// The [value] that the client made for the column at [i], as the
  /// application gets it.
  @pragma('vm:prefer-inline')
  Object? read(int i, Object? value) {
    if (value is String) {
      final reader = readers[i];
      return reader == null ? value : reader(value);
    }
    return value is Uint8List && _types[i] == mysqlColumnTypeBit
        ? _bit(value, _lengths[i])
        : value;
  }

  /// The number of a `BIT` that came as [bytes]: a [BigInt] when it does not
  /// fit an `int`. [bits] is what [_bitsOf] gives for its column.
  ///
  /// A column comes as its bits, in as many bytes as its length takes. Many
  /// an expression over one (`COALESCE`, `IFNULL`, `GREATEST`, on MariaDB
  /// `MAX` too) comes in decimal digits, and its type is `BIT` all the same.
  /// Where the bytes can be both, a marked one is in digits. Those that are
  /// neither stay bytes: a copy, since [bytes] may be a part of what the
  /// socket gave.
  static Object _bit(Uint8List bytes, int bits) {
    final length = bits & ~_binaryFlag;
    final size = (length + 7) >> 3;
    var number = 0;
    for (final byte in bytes) {
      number = number << 8 | byte;
    }
    final isWhole = bytes.length == size && number >>> length == 0;
    if (!isWhole || bits != length) {
      if (bytes.length <= _mostDigits) {
        final text = String.fromCharCodes(bytes);
        if (_decimal.hasMatch(text)) {
          final decimal = BigInt.parse(text);
          if (decimal.bitLength <= length) {
            return decimal.isValidInt ? decimal.toInt() : decimal;
          }
        }
      }
      if (bytes.length > size) {
        return Uint8List.fromList(bytes);
      }
    }
    return number < 0 ? BigInt.from(number).toUnsigned(64) : number;
  }

  /// The digits of 2^64 - 1. More are not read as a number: that takes a time
  /// that grows with the square of their count.
  static const int _mostDigits = 20;

  static final RegExp _decimal = RegExp(r'^(?:0|[1-9]\d{0,19})$');

  /// The columns of the rows by position, null when two have one name.
  late final ColumnTable? table;

  final List<int> _types;
  final List<int> _fractions;
  final List<int> _lengths;

  /// How [MySqlRows] finds each value, and the bytes of a [_fixed] one.
  final Uint8List _ways;
  final Uint8List _widths;

  final RowBufferSize _size = RowBufferSize();

  bool _fits(MySqlColumns other) {
    if (binary != other.binary || names.length != other.names.length) {
      return false;
    }
    final kinds = table?.kinds;
    final others = other.table?.kinds;
    if (kinds == null || others == null) {
      return false;
    }
    for (var i = 0; i < names.length; i++) {
      if (names[i] != other.names[i] ||
          kinds[i] != others[i] ||
          // One kind can be read in two ways: a DATE and a DATETIME as text,
          // a TIME(2) and a TIME(3), a BIT(1) and a BIT(8).
          _types[i] != other._types[i] ||
          _fractions[i] != other._fractions[i] ||
          _lengths[i] != other._lengths[i]) {
        return false;
      }
    }
    return true;
  }

  /// A number of [_widths] bytes.
  static const int _fixed = 0;

  /// Bytes after their length.
  static const int _counted = 1;

  /// A date after its length: in the binary protocol its fields, in the text
  /// protocol the characters.
  static const int _date = 2;

  /// Decoded at once, as the client and [readers] do.
  static const int _decoded = 3;

  static (int, int, int) _ofBinary(MySQLColumnDefinitionPacket column) {
    final unsigned = column.flags & _unsignedFlag != 0;
    return switch (column.type.intVal) {
      mysqlColumnTypeTiny => (
        unsigned ? CellKind.uint8 : CellKind.int8,
        _fixed,
        1,
      ),
      mysqlColumnTypeShort => (
        unsigned ? CellKind.uint16Le : CellKind.int16Le,
        _fixed,
        2,
      ),
      mysqlColumnTypeYear => (CellKind.uint16Le, _fixed, 2),
      mysqlColumnTypeLong || mysqlColumnTypeInt24 => (
        unsigned ? CellKind.uint32Le : CellKind.int32Le,
        _fixed,
        4,
      ),
      mysqlColumnTypeLongLong => (
        unsigned ? CellKind.uint64Le : CellKind.int64Le,
        _fixed,
        8,
      ),
      mysqlColumnTypeFloat => (CellKind.float32Le, _fixed, 4),
      mysqlColumnTypeDouble => (CellKind.float64Le, _fixed, 8),
      mysqlColumnTypeDate => (CellKind.mysqlDate, _date, 0),
      mysqlColumnTypeDateTime || mysqlColumnTypeTimestamp => (
        CellKind.mysqlDateTime + _digitsOf(column),
        _date,
        0,
      ),
      mysqlColumnTypeEnum ||
      mysqlColumnTypeSet ||
      mysqlColumnTypeJson ||
      mysqlColumnTypeDecimal ||
      mysqlColumnTypeNewDecimal => (CellKind.text, _counted, 0),
      mysqlColumnTypeString ||
      mysqlColumnTypeVarString ||
      mysqlColumnTypeVarChar ||
      mysqlColumnTypeLongBlob ||
      mysqlColumnTypeMediumBlob ||
      mysqlColumnTypeBlob ||
      mysqlColumnTypeTinyBlob => (
        columnShouldBeTextual(column) ? CellKind.text : CellKind.bytes,
        _counted,
        0,
      ),
      mysqlColumnTypeGeometry => (CellKind.bytes, _counted, 0),
      _ => _boxed,
    };
  }

  static (int, int, int) _ofText(MySQLColumnDefinitionPacket column) {
    if (column.type.intVal == mysqlColumnTypeBit) {
      return _boxed;
    }
    if (columnShouldBeBinary(column)) {
      return (CellKind.bytes, _counted, 0);
    }
    if (columnIsInteger(column)) {
      return (CellKind.digits, _counted, 0);
    }
    return switch (column.type.intVal) {
      // TINYINT(1), which the client leaves as text.
      mysqlColumnTypeTiny => (CellKind.digits, _counted, 0),
      mysqlColumnTypeFloat || mysqlColumnTypeDouble => _boxed,
      mysqlColumnTypeDate ||
      _newDate ||
      mysqlColumnTypeDateTime ||
      mysqlColumnTypeTimestamp => (CellKind.text, _date, 0),
      _ => (CellKind.text, _counted, 0),
    };
  }

  static const (int, int, int) _boxed = (CellKind.boxed, _decoded, 0);
  static const int _unsignedFlag = 0x20;
  static const int _binaryFlag = 0x80;
  static const int _newDate = 0x0e;

  /// The digits of the second that a date or a time of [column] has; 0 for
  /// any other column too, whose `decimals` go up to 31 and 81.
  static int _digitsOf(MySQLColumnDefinitionPacket column) =>
      column.decimals <= 6 ? column.decimals : 0;

  /// The length of a `BIT`, 0 for another column. With [_binaryFlag] when
  /// [column] has that one: MariaDB marks an expression with it, MySQL says
  /// nothing.
  static int _bitsOf(MySQLColumnDefinitionPacket column) =>
      column.type.intVal == mysqlColumnTypeBit
      ? column.columnLength | column.flags & _binaryFlag
      : 0;

  /// [text] with [digits] digits of its second, as the text protocol has it:
  /// from the binary one the client writes six, and none for a zero.
  static String _withDigits(String text, int digits) {
    final dot = text.indexOf('.');
    final has = dot < 0 ? 0 : text.length - dot - 1;
    return digits == 0 || has == digits
        ? text
        : has > digits
        ? text.substring(0, dot + 1 + digits)
        : '$text${has == 0 ? '.' : ''}${'0' * (digits - has)}';
  }

  /// How the text of [column] is read, or `null` to keep it as it comes
  /// (strings, decimals, JSON, bytes). Both protocols deliver dates and times
  /// as text; the driver asks for numbers as numbers, and those that do not
  /// come so (TINYINT(1), an integer that may not fit an `int`, a FLOAT or
  /// DOUBLE of the text protocol) are read here.
  static ColumnReader? readerOf(MySQLColumnDefinitionPacket column) {
    final digits = _digitsOf(column);
    return switch (column.type.intVal) {
      // TINY, SHORT, LONG, LONGLONG, INT24, YEAR; BIGINT UNSIGNED above
      // 2^63 - 1 does not fit a Dart int. TINYINT(1) too: Laravel's
      // booleans, and what else an application counts in it.
      0x01 ||
      0x02 ||
      0x03 ||
      0x08 ||
      0x09 ||
      0x0d => (text) => int.tryParse(text) ?? BigInt.parse(text),
      // FLOAT, DOUBLE.
      0x04 || 0x05 => double.parse,
      // DATE and NEWDATE: the binary protocol decoder adds a midnight time
      // that Laravel never sees.
      0x0a || 0x0e =>
        (text) => !_representableDate(text)
            ? null
            : text.length > 10
            ? text.substring(0, 10)
            : text,
      // TIMESTAMP, DATETIME, TIMESTAMP2, DATETIME2.
      0x07 || 0x0c || 0x11 || 0x12 => (
        text,
      ) => _representableDate(text) ? _withDigits(text, digits) : null,
      // TIME, TIME2.
      0x0b || 0x13 when digits > 0 => (text) => _withDigits(text, digits),
      _ => null,
    };
  }

  /// Whether the date in [text] (`Y-m-d`, with or without a time) is one a
  /// `DateTime` can represent. The zero date `0000-00-00`, a zero month or
  /// day and an invalid day (`2024-02-30` under ALLOW_INVALID_DATES) read as
  /// null, as `mysql_dart`'s `ZeroDateBehavior.convertToNull` did. Text in
  /// another form is kept as it is.
  static bool _representableDate(String text) {
    if (text.length < 10) {
      return true;
    }
    final year = _digits(text, 0, 4);
    final month = _digits(text, 5, 7);
    final day = _digits(text, 8, 10);
    return year < 0 || month < 0 || day < 0 || isDay(year, month, day);
  }

  /// Whether the calendar has this day.
  static bool isDay(int year, int month, int day) {
    if (month < 1 || month > 12 || day < 1) {
      return false;
    }
    if (day <= 28) {
      return true;
    }
    if (month == 2) {
      return day == 29 && year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    }
    return day <= 30 ||
        day == 31 && month != 4 && month != 6 && month != 9 && month != 11;
  }

  /// The decimal number in `text[start, end)`, or -1 for a non-digit.
  static int _digits(String text, int start, int end) {
    var value = 0;
    for (var i = start; i < end; i++) {
      final digit = text.codeUnitAt(i) - 0x30;
      if (digit < 0 || digit > 9) {
        return -1;
      }
      value = value * 10 + digit;
    }
    return value;
  }
}

/// The rows of one result for the ORM: a [ResultBuffer], or [ColumnRows]
/// when they are more than one holds.
final class MySqlRows implements my.RowCollector {
  /// For a result with the columns of [_plan], whose table is not null.
  MySqlRows(this.columns, this._plan) : _buffer = RowBuffer(_plan._size);

  /// What [my.RowsWanted.collect] asks for; null, so that the client makes
  /// the rows, when two columns have one name.
  static MySqlRows? collect(
    my.ResultColumns columns,
    my.ResultColumns? known, {
    required bool binary,
  }) {
    final plan = MySqlColumns.of(columns, binary: binary, known: known);
    return plan.table == null ? null : MySqlRows(columns, plan);
  }

  /// The columns of the result, to be kept for the next one.
  final my.ResultColumns columns;

  final MySqlColumns _plan;
  final RowBuffer _buffer;

  static const String _tooShort = 'A row that ends before its values.';

  /// The rows once they do not go into [_buffer].
  List<List<Object?>>? _lists;

  /// The rows, once all are there.
  List<Map<String, Object?>> get rows {
    final table = _plan.table!;
    final lists = _lists;
    return lists == null ? _buffer.result(table) : ColumnRows.of(table, lists);
  }

  @override
  void add(Uint8List buffer, int start, int end) {
    if (_lists == null &&
        _buffer.takes(end - start) &&
        (_plan.binary
            ? _addBinary(buffer, start, end)
            : _addText(buffer, start, end))) {
      return;
    }
    (_lists ??= _buffer.lists(_plan.table!)).add(_values(buffer, start, end));
  }

  @override
  Iterable<Iterable<Object?>> get values => rows.map((row) => row.values);

  /// The values of a row in a list, as the client and then
  /// [MySqlColumns.read] read them.
  List<Object?> _values(Uint8List buffer, int start, int end) {
    final packets = columns.packets;
    final values = _plan.binary
        ? readBinaryRow(
            buffer,
            start,
            end,
            packets,
            columns.textual,
            numbers: true,
          )
        : readTextRow(
            buffer,
            start,
            end,
            columns.binary,
            integers: columns.integers,
          );
    for (var i = 0; i < values.length; i++) {
      values[i] = _own(_plan.read(i, values[i]));
    }
    return values;
  }

  /// Bytes that are a view keep the whole reply.
  static Object? _own(Object? value) =>
      value is Uint8List ? Uint8List.fromList(value) : value;

  /// Copies a row of the binary protocol and notes its cells; false, with
  /// nothing noted, for one with a date no server sends.
  bool _addBinary(Uint8List buffer, int start, int end) {
    final plan = _plan;
    final ways = plan._ways;
    final widths = plan._widths;
    final count = ways.length;
    // A header byte, then a bit for each column, from the third on.
    final nulls = start + 1;
    var at = nulls + ((count + 9) >> 3);
    if (at > end) {
      throw const MySQLProtocolException(_tooShort);
    }
    final rows = _buffer;
    final cells = rows.roomFor(end - start, count);
    final move = rows.size - start;
    final boxed = rows.boxed.length;
    ByteData? data;
    var cell = 2 * rows.length * count;
    for (var i = 0; i < count; i++, cell += 2) {
      final bit = i + 2;
      if (buffer[nulls + (bit >> 3)] & (1 << (bit & 7)) != 0) {
        cells[cell] = -1;
        continue;
      }
      final way = ways[i];
      if (way == MySqlColumns._fixed) {
        cells[cell] = at + move;
        at += widths[i];
        if (at > end) {
          throw const MySQLProtocolException(_tooShort);
        }
        cells[cell + 1] = at + move;
        continue;
      }
      if (way == MySqlColumns._decoded) {
        final column = columns.packets[i];
        final (value, size) = parseBinaryColumnData(
          column.type.intVal,
          data ??= ByteData.sublistView(buffer, 0, end),
          buffer,
          at,
          unsigned: column.flags & MySqlColumns._unsignedFlag != 0,
        );
        cells[cell] = rows.boxed.length;
        rows.boxed.add(_own(plan.read(i, value)));
        at += size;
        continue;
      }
      final (header, length) = readLength(buffer, at, end);
      at += header;
      final to = at + length;
      if (length > end - at) {
        throw const MySQLProtocolException(_tooShort);
      }
      if (way == MySqlColumns._date) {
        switch (_dateAt(buffer, at, length)) {
          case null:
            rows.boxed.length = boxed;
            return false;
          case false:
            cells[cell] = -1;
            at = to;
            continue;
          case true:
        }
      }
      cells[cell] = at + move;
      cells[cell + 1] = to + move;
      at = to;
    }
    _copied(buffer, start, end);
    return true;
  }

  /// Whether the calendar has the date of [length] bytes at [at]; null when
  /// its text has another form than usual.
  static bool? _dateAt(Uint8List buffer, int at, int length) {
    if (length == 0) {
      return false;
    }
    if (length != 4 && length != 7 && length != 11) {
      return null;
    }
    final year = buffer[at] | buffer[at + 1] << 8;
    final month = buffer[at + 2];
    final day = buffer[at + 3];
    if (year > 9999 ||
        month > 99 ||
        day > 99 ||
        length > 4 &&
            (buffer[at + 4] > 99 ||
                buffer[at + 5] > 99 ||
                buffer[at + 6] > 99) ||
        length > 7 &&
            // 999999 is 0x0F423F.
            (buffer[at + 10] != 0 ||
                buffer[at + 9] > 0x0f ||
                buffer[at + 9] == 0x0f &&
                    (buffer[at + 8] << 8 | buffer[at + 7]) > 0x423f)) {
      return null;
    }
    return MySqlColumns.isDay(year, month, day);
  }

  /// The same for a row of the text protocol; false for a date that is not
  /// `Y-m-d`, with or without a time.
  bool _addText(Uint8List buffer, int start, int end) {
    final plan = _plan;
    final ways = plan._ways;
    final count = ways.length;
    final rows = _buffer;
    final cells = rows.roomFor(end - start, count);
    final move = rows.size - start;
    final boxed = rows.boxed.length;
    var cell = 2 * rows.length * count;
    var at = start;
    for (var i = 0; i < count; i++, cell += 2) {
      if (at < end && buffer[at] == 0xfb) {
        cells[cell] = -1;
        at++;
        continue;
      }
      final (header, length) = readLength(buffer, at, end);
      at += header;
      final to = at + length;
      if (length > end - at) {
        throw const MySQLProtocolException(_tooShort);
      }
      final way = ways[i];
      if (way == MySqlColumns._decoded) {
        cells[cell] = rows.boxed.length;
        rows.boxed.add(
          plan.read(
            i,
            plan._types[i] == mysqlColumnTypeBit
                ? Uint8List.sublistView(buffer, at, to)
                : String.fromCharCodes(buffer, at, to),
          ),
        );
        at = to;
        continue;
      }
      if (way == MySqlColumns._date) {
        final year = _number(buffer, at, 4);
        final month = _number(buffer, at + 5, 2);
        final day = _number(buffer, at + 8, 2);
        if (length < 10 || year < 0 || month < 0 || day < 0) {
          rows.boxed.length = boxed;
          return false;
        }
        if (!MySqlColumns.isDay(year, month, day)) {
          cells[cell] = -1;
          at = to;
          continue;
        }
      }
      cells[cell] = at + move;
      cells[cell + 1] = to + move;
      at = to;
    }
    _copied(buffer, start, end);
    return true;
  }

  void _copied(Uint8List buffer, int start, int end) {
    final size = _buffer.size + end - start;
    _buffer.bytes.setRange(_buffer.size, size, buffer, start);
    _buffer
      ..size = size
      ..length += 1;
  }

  /// The number that [count] digits at [at] write, or -1.
  static int _number(Uint8List buffer, int at, int count) {
    if (at + count > buffer.length) {
      return -1;
    }
    var value = 0;
    for (var i = at; i < at + count; i++) {
      final digit = buffer[i] - 0x30;
      if (digit < 0 || digit > 9) {
        return -1;
      }
      value = value * 10 + digit;
    }
    return value;
  }
}
