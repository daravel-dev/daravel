// Daravel's own (not part of mysql_dart): the rows of a result set, read
// from the bytes the socket delivered. See
// packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:convert';
import 'dart:typed_data';

import '../../exception.dart';
import '../../mysql_protocol.dart';
import 'column_utils.dart';

/// The values of the text-protocol row whose payload is
/// `buffer[start..end)`: a string, or a view of the bytes where [binary] is
/// true for the column, or null. Bytes after the last value are ignored.
///
/// Where [integers] is true for the column, a value of an optional `-` and
/// up to 18 digits is an `int`; any other stays text.
///
/// Throws a [MySQLProtocolException] when a value ends after the row.
List<dynamic> readTextRow(
  Uint8List buffer,
  int start,
  int end,
  List<bool> binary, {
  int? count,
  List<bool>? integers,
}) {
  final columns = count ?? binary.length;
  final values = List<dynamic>.filled(columns, null, growable: false);
  var at = start;
  for (var i = 0; i < columns; i++) {
    if (at >= end) {
      _throwTruncated();
    }
    var length = buffer[at];
    if (length == 0xfb) {
      at++;
      continue;
    }
    if (length < 0xfb) {
      at++;
    } else {
      final header = readLengthHeader(buffer, at, end);
      at += header.$1;
      length = header.$2;
    }
    if (length > end - at) {
      _throwBeyondRow();
    }
    final to = at + length;
    if (binary[i]) {
      values[i] = Uint8List.sublistView(buffer, at, to);
    } else if (integers != null && integers[i]) {
      values[i] = _integer(buffer, at, to) ?? _text(buffer, at, to);
    } else {
      values[i] = _text(buffer, at, to);
    }
    at = to;
  }
  return values;
}

/// The values of the binary-protocol row whose payload is
/// `buffer[start..end)`, as [parseBinaryColumnData] reads them: numbers,
/// dates and times as text. [textual] says for each column of a string or
/// blob type whether it holds text ([columnShouldBeTextual], asked here for
/// the columns it leaves out). Bytes after the last value are ignored.
///
/// With [numbers], an integer of a column [columnIsInteger] is true for is
/// an `int`, unless it is an unsigned one above 2^63 - 1, and a FLOAT or
/// DOUBLE a `double`; any other value is as without it.
///
/// Throws a [MySQLProtocolException] when the row does not start with 0 or
/// a value ends after it.
List<dynamic> readBinaryRow(
  Uint8List buffer,
  int start,
  int end,
  List<MySQLColumnDefinitionPacket> columns,
  List<bool>? textual, {
  bool numbers = false,
}) {
  if (buffer[start] != 0) {
    throw const MySQLProtocolException(
      'Cannot decode MySQLBinaryResultSetRowPacket: packet type is not 0x00',
    );
  }
  final count = columns.length;
  final values = List<dynamic>.filled(count, null, growable: false);
  if (count == 0) {
    return values;
  }

  // The null bitmap follows the header; its first two bits are unused.
  final nulls = start + 1;
  var at = nulls + ((count + 9) >> 3);
  if (at > end) {
    throw const MySQLProtocolException(
      'Cannot decode MySQLBinaryResultSetRowPacket: truncated null bitmap',
    );
  }

  ByteData? row;
  for (var i = 0; i < count; i++) {
    final bit = i + 2;
    if (buffer[nulls + (bit >> 3)] & (1 << (bit & 7)) != 0) {
      continue;
    }
    final column = columns[i];
    final type = column.type.intVal;
    if (!_isLengthEncoded(type)) {
      if (numbers) {
        final size = _numberSize(type);
        if (size > 0 && size <= end - at) {
          final number = _number(
              row ??= ByteData.sublistView(buffer, 0, end), at, column, type);
          if (number != null) {
            values[i] = number;
            at += size;
            continue;
          }
        }
      }
      final read = parseBinaryColumnData(
        type,
        row ??= ByteData.sublistView(buffer, 0, end),
        buffer,
        at,
        unsigned: column.flags & _unsignedFlag != 0,
      );
      values[i] = read.$1;
      at += read.$2;
      continue;
    }

    if (at >= end) {
      _throwTruncated();
    }
    var length = buffer[at];
    if (length < 0xfb) {
      at++;
    } else if (length == 0xfb) {
      throw const MySQLProtocolException(
        'Invalid 0xfb NULL marker in binary length-encoded field',
      );
    } else {
      final header = readLengthHeader(buffer, at, end);
      at += header.$1;
      length = header.$2;
    }
    if (length > end - at) {
      _throwBeyondRow();
    }
    final to = at + length;
    values[i] = _isText(column, type,
            textual != null && i < textual.length ? textual[i] : null)
        ? _text(buffer, at, to)
        : Uint8List.sublistView(buffer, at, to);
    at = to;
  }
  return values;
}

/// The next [count] length-encoded strings of [buffer] from [offset], and
/// the offset after them.
///
/// Throws a [MySQLProtocolException] for NULL and when one ends after the
/// buffer.
(List<String>, int) readTexts(Uint8List buffer, int offset, int count) {
  final end = buffer.length;
  var at = offset;
  final texts = List<String>.filled(count, '');
  for (var i = 0; i < count; i++) {
    final (header, length) = readLength(buffer, at, end);
    at += header;
    if (length > end - at) {
      _throwBeyondRow();
    }
    texts[i] = _text(buffer, at, at + length);
    at += length;
  }
  return (texts, at);
}

/// The bytes the length-encoded integer at [at] takes, and the integer.
///
/// Throws a [MySQLProtocolException] for NULL and when it ends after [end].
@pragma('vm:prefer-inline')
(int, int) readLength(Uint8List buffer, int at, int end) {
  if (at >= end) {
    _throwTruncated();
  }
  final first = buffer[at];
  if (first < 0xfb) {
    return (1, first);
  }
  if (first == 0xfb) {
    throw const MySQLProtocolException(
      'Invalid 0xfb NULL marker in a length-encoded integer',
    );
  }
  return readLengthHeader(buffer, at, end);
}

Never _throwTruncated() => throw const MySQLProtocolException(
      'Truncated packet while reading length-encoded field',
    );

Never _throwBeyondRow() => throw const MySQLProtocolException(
      'Length-encoded field exceeds packet bounds',
    );

/// The integer `buffer[start..end)` spells, or null when it is not an
/// optional `-` and 1 to 18 digits, which always fit an `int`.
int? _integer(Uint8List buffer, int start, int end) {
  final negative = end > start && buffer[start] == 0x2d;
  var i = negative ? start + 1 : start;
  if (i == end || end - i > 18) {
    return null;
  }
  var value = 0;
  for (; i < end; i++) {
    final digit = buffer[i] - 0x30;
    if (digit < 0 || digit > 9) {
      return null;
    }
    value = value * 10 + digit;
  }
  return negative ? -value : value;
}

/// The bytes a number of [type] takes in the binary protocol, 0 for any
/// other type.
@pragma('vm:prefer-inline')
int _numberSize(int type) {
  switch (type) {
    case mysqlColumnTypeLongLong:
    case mysqlColumnTypeDouble:
      return 8;
    case mysqlColumnTypeLong:
    case mysqlColumnTypeInt24:
    case mysqlColumnTypeFloat:
      return 4;
    case mysqlColumnTypeShort:
    case mysqlColumnTypeYear:
      return 2;
    case mysqlColumnTypeTiny:
      return 1;
    default:
      return 0;
  }
}

/// The number at [at] of [row], or null when it is to stay text.
num? _number(
  ByteData row,
  int at,
  MySQLColumnDefinitionPacket column,
  int type,
) {
  final unsigned = column.flags & _unsignedFlag != 0;
  switch (type) {
    case mysqlColumnTypeLongLong:
      final value = row.getInt64(at, Endian.little);
      return unsigned && value < 0 ? null : value;
    case mysqlColumnTypeLong:
    case mysqlColumnTypeInt24:
      return unsigned
          ? row.getUint32(at, Endian.little)
          : row.getInt32(at, Endian.little);
    case mysqlColumnTypeShort:
      return unsigned
          ? row.getUint16(at, Endian.little)
          : row.getInt16(at, Endian.little);
    case mysqlColumnTypeYear:
      return row.getUint16(at, Endian.little);
    case mysqlColumnTypeTiny:
      if (column.columnLength == 1) {
        return null;
      }
      return unsigned ? row.getUint8(at) : row.getInt8(at);
    case mysqlColumnTypeDouble:
      return row.getFloat64(at, Endian.little);
    case mysqlColumnTypeFloat:
      return row.getFloat32(at, Endian.little);
    default:
      return null;
  }
}

const _utf8 = Utf8Decoder(allowMalformed: true);

/// Up to this many bytes, looking at each of them for one outside ASCII and
/// copying them is faster than starting a decoder.
const _shortText = 64;

/// `buffer[start..end)` as UTF-8, with U+FFFD for what is not.
@pragma('vm:prefer-inline')
String _text(Uint8List buffer, int start, int end) {
  if (end - start <= _shortText) {
    var bits = 0;
    for (var i = start; i < end; i++) {
      bits |= buffer[i];
    }
    if (bits < 0x80) {
      return String.fromCharCodes(buffer, start, end);
    }
  }
  return _utf8.convert(buffer, start, end);
}

@pragma('vm:prefer-inline')
bool _isLengthEncoded(int type) {
  switch (type) {
    case mysqlColumnTypeString:
    case mysqlColumnTypeVarString:
    case mysqlColumnTypeVarChar:
    case mysqlColumnTypeEnum:
    case mysqlColumnTypeSet:
    case mysqlColumnTypeJson:
    case mysqlColumnTypeDecimal:
    case mysqlColumnTypeNewDecimal:
    case mysqlColumnTypeLongBlob:
    case mysqlColumnTypeMediumBlob:
    case mysqlColumnTypeBlob:
    case mysqlColumnTypeTinyBlob:
    case mysqlColumnTypeGeometry:
    case mysqlColumnTypeBit:
      return true;
    default:
      return false;
  }
}

@pragma('vm:prefer-inline')
bool _isText(MySQLColumnDefinitionPacket column, int type, bool? textual) {
  switch (type) {
    case mysqlColumnTypeEnum:
    case mysqlColumnTypeSet:
    case mysqlColumnTypeJson:
    case mysqlColumnTypeDecimal:
    case mysqlColumnTypeNewDecimal:
      return true;
    // BINARY(n) and VARBINARY(n) are STRING and VAR_STRING in the binary
    // character set: bytes, as BLOB (#522).
    case mysqlColumnTypeString:
    case mysqlColumnTypeVarString:
    case mysqlColumnTypeVarChar:
    case mysqlColumnTypeLongBlob:
    case mysqlColumnTypeMediumBlob:
    case mysqlColumnTypeBlob:
    case mysqlColumnTypeTinyBlob:
      return textual ?? columnShouldBeTextual(column);
    default:
      return false;
  }
}

/// Column definition flag UNSIGNED_FLAG.
const int _unsignedFlag = 0x20;
