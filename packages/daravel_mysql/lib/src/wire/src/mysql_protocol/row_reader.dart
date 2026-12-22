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
/// Throws a [MySQLProtocolException] when a value ends after the row.
List<dynamic> readTextRow(
  Uint8List buffer,
  int start,
  int end,
  List<bool> binary, {
  int? count,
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
    values[i] = binary[i]
        ? Uint8List.sublistView(buffer, at, to)
        : _text(buffer, at, to);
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
/// Throws a [MySQLProtocolException] when the row does not start with 0 or
/// a value ends after it.
List<dynamic> readBinaryRow(
  Uint8List buffer,
  int start,
  int end,
  List<MySQLColumnDefinitionPacket> columns,
  List<bool>? textual,
) {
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
    if (at >= end) {
      _throwTruncated();
    }
    var length = buffer[at];
    if (length < 0xfb) {
      at++;
    } else if (length == 0xfb) {
      throw const MySQLProtocolException(
        'Invalid 0xfb NULL marker in a length-encoded string',
      );
    } else {
      final header = readLengthHeader(buffer, at, end);
      at += header.$1;
      length = header.$2;
    }
    if (length > end - at) {
      _throwBeyondRow();
    }
    texts[i] = _text(buffer, at, at + length);
    at += length;
  }
  return (texts, at);
}

Never _throwTruncated() => throw const MySQLProtocolException(
      'Truncated packet while reading length-encoded field',
    );

Never _throwBeyondRow() => throw const MySQLProtocolException(
      'Length-encoded field exceeds packet bounds',
    );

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
