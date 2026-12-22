// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// lib/src/mysql_protocol/mysql_column_type.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:convert';
import 'dart:typed_data';
import '../../exception.dart';
import 'column_utils.dart';

typedef _Nullable<X> = X?;

@pragma('vm:prefer-inline')
bool _matchesType<T, U>() => T == U || T == _Nullable<U>;

/// Constantes que representam os tipos de coluna do MySQL conforme o protocolo.
const mysqlColumnTypeDecimal = 0x00;
const mysqlColumnTypeTiny = 0x01;
const mysqlColumnTypeShort = 0x02;
const mysqlColumnTypeLong = 0x03;
const mysqlColumnTypeFloat = 0x04;
const mysqlColumnTypeDouble = 0x05;
const mysqlColumnTypeNull = 0x06;
const mysqlColumnTypeTimestamp = 0x07;
const mysqlColumnTypeLongLong = 0x08;
const mysqlColumnTypeInt24 = 0x09;
const mysqlColumnTypeDate = 0x0a;
const mysqlColumnTypeTime = 0x0b;
const mysqlColumnTypeDateTime = 0x0c;
const mysqlColumnTypeYear = 0x0d; // 13 decimal
const mysqlColumnTypeNewDate = 0x0e;
const mysqlColumnTypeVarChar = 0x0f;
const mysqlColumnTypeBit = 0x10;
const mysqlColumnTypeTimestamp2 = 0x11;
const mysqlColumnTypeDateTime2 = 0x12;
const mysqlColumnTypeTime2 = 0x13;

/// A partir do MySQL 5.7, colunas JSON podem ser reportadas como 0xf5
const mysqlColumnTypeJson = 0xf5;

const mysqlColumnTypeNewDecimal = 0xf6;
const mysqlColumnTypeEnum = 0xf7;
const mysqlColumnTypeSet = 0xf8;
const mysqlColumnTypeTinyBlob = 0xf9;
const mysqlColumnTypeMediumBlob = 0xfa;
const mysqlColumnTypeLongBlob = 0xfb;
const mysqlColumnTypeBlob = 0xfc;
const mysqlColumnTypeVarString = 0xfd;
const mysqlColumnTypeString = 0xfe;
const mysqlColumnTypeGeometry = 0xff;

/// Representa o tipo de uma coluna no MySQL.
///
/// Essa classe encapsula o valor numérico que identifica o tipo de coluna
/// e fornece métodos para converter valores lidos do MySQL para tipos Dart,
/// além de determinar o melhor tipo Dart para representar os dados.
class MySQLColumnType {
  final int _value;

  /// Construtor privado que define o valor interno.
  const MySQLColumnType._(int value) : _value = value;

  /// Cria uma instância de [MySQLColumnType] a partir de um valor inteiro.
  factory MySQLColumnType.create(int value) => MySQLColumnType._(value);

  /// Retorna o valor inteiro interno que representa o tipo.
  int get intVal => _value;

  // Constantes para cada tipo de coluna (mapeadas às acima)
  static const decimalType = MySQLColumnType._(mysqlColumnTypeDecimal);
  static const tinyType = MySQLColumnType._(mysqlColumnTypeTiny);
  static const shortType = MySQLColumnType._(mysqlColumnTypeShort);
  static const longType = MySQLColumnType._(mysqlColumnTypeLong);
  static const floatType = MySQLColumnType._(mysqlColumnTypeFloat);
  static const doubleType = MySQLColumnType._(mysqlColumnTypeDouble);
  static const nullType = MySQLColumnType._(mysqlColumnTypeNull);
  static const timestampType = MySQLColumnType._(mysqlColumnTypeTimestamp);
  static const longLongType = MySQLColumnType._(mysqlColumnTypeLongLong);
  static const int24Type = MySQLColumnType._(mysqlColumnTypeInt24);
  static const dateType = MySQLColumnType._(mysqlColumnTypeDate);
  static const timeType = MySQLColumnType._(mysqlColumnTypeTime);
  static const dateTimeType = MySQLColumnType._(mysqlColumnTypeDateTime);
  static const yearType = MySQLColumnType._(mysqlColumnTypeYear);
  static const newDateType = MySQLColumnType._(mysqlColumnTypeNewDate);
  static const varCharType = MySQLColumnType._(mysqlColumnTypeVarChar);
  static const bitType = MySQLColumnType._(mysqlColumnTypeBit);
  static const timestamp2Type = MySQLColumnType._(mysqlColumnTypeTimestamp2);
  static const dateTime2Type = MySQLColumnType._(mysqlColumnTypeDateTime2);
  static const time2Type = MySQLColumnType._(mysqlColumnTypeTime2);

  /// Novo: JSON
  static const jsonType = MySQLColumnType._(mysqlColumnTypeJson);

  static const newDecimalType = MySQLColumnType._(mysqlColumnTypeNewDecimal);
  static const enumType = MySQLColumnType._(mysqlColumnTypeEnum);
  static const setType = MySQLColumnType._(mysqlColumnTypeSet);
  static const tinyBlobType = MySQLColumnType._(mysqlColumnTypeTinyBlob);
  static const mediumBlobType = MySQLColumnType._(mysqlColumnTypeMediumBlob);
  static const longBlobType = MySQLColumnType._(mysqlColumnTypeLongBlob);
  static const blobType = MySQLColumnType._(mysqlColumnTypeBlob);
  static const varStringType = MySQLColumnType._(mysqlColumnTypeVarString);
  static const stringType = MySQLColumnType._(mysqlColumnTypeString);
  static const geometryType = MySQLColumnType._(mysqlColumnTypeGeometry);

  /// Converte um valor (normalmente lido do MySQL em formato string ou binário)
  /// para o tipo Dart desejado [T].
  ///
  /// [value]: valor lido (pode ser uma string ou Uint8List, dependendo da coluna).
  /// [columnLength]: (opcional) o tamanho da coluna, usado para decisões de conversão.
  ///
  /// Se o valor for nulo, retorna `null`.
  /// Se [T] for `Uint8List` e o valor já for do tipo `Uint8List`, retorna-o diretamente.
  /// Se [T] for `String` ou `dynamic`, retorna o valor como está.
  /// Para tipos numéricos, bool ou DateTime, o método tenta converter a string
  /// utilizando as funções parse correspondentes.
  ///
  /// Lança [MySQLProtocolException] se não for possível converter.
  T? convertStringValueToProvidedType<T>(dynamic value, [int? columnLength]) {
    if (value == null) {
      return null;
    }

    if (T == dynamic || _matchesType<T, Object>()) {
      return value as T;
    }

    if (_matchesType<T, Uint8List>()) {
      if (value is Uint8List) {
        return value as T;
      }
      throw MySQLProtocolException(
        'Cannot convert MySQL type $_value (${value.runtimeType}) to requested type $T',
      );
    }

    if (value is! String) {
      throw MySQLProtocolException(
        'Cannot convert MySQL type $_value (${value.runtimeType}) to requested type $T',
      );
    }

    return _convertStringToType<T>(value, columnLength);
  }

  T? _convertStringToType<T>(String value, int? columnLength) {
    if (_matchesType<T, String>()) {
      return value as T;
    }
    try {
      if (_matchesType<T, bool>() &&
          _value == mysqlColumnTypeTiny &&
          columnLength == 1) {
        return (int.parse(value) > 0) as T;
      }
      if (_matchesType<T, int>() && _canConvertToInt()) {
        return int.parse(value) as T;
      }
      if (_matchesType<T, double>() && _canConvertToNum()) {
        return double.parse(value) as T;
      }
      if (_matchesType<T, num>() && _canConvertToNum()) {
        return num.parse(value) as T;
      }
      if (_matchesType<T, DateTime>() && _canConvertToDateTime()) {
        return tryParseMySqlDateTime(value) as T?;
      }
    } on FormatException catch (e) {
      // A BIGINT UNSIGNED above 2^63-1 read as int, or a value that is not
      // in the format its column type implies.
      throw MySQLProtocolException(
        'Cannot convert MySQL type $_value value to requested type $T: '
        '${e.message}',
      );
    }

    throw MySQLProtocolException(
      'Cannot convert MySQL type $_value to requested type $T',
    );
  }

  bool _canConvertToInt() {
    switch (_value) {
      case mysqlColumnTypeTiny:
      case mysqlColumnTypeShort:
      case mysqlColumnTypeLong:
      case mysqlColumnTypeLongLong:
      case mysqlColumnTypeInt24:
      case mysqlColumnTypeYear:
        return true;
      default:
        return false;
    }
  }

  bool _canConvertToNum() {
    switch (_value) {
      case mysqlColumnTypeTiny:
      case mysqlColumnTypeShort:
      case mysqlColumnTypeLong:
      case mysqlColumnTypeLongLong:
      case mysqlColumnTypeInt24:
      case mysqlColumnTypeFloat:
      case mysqlColumnTypeDouble:
        return true;
      default:
        return false;
    }
  }

  bool _canConvertToDateTime() {
    switch (_value) {
      case mysqlColumnTypeDate:
      case mysqlColumnTypeDateTime2:
      case mysqlColumnTypeDateTime:
      case mysqlColumnTypeTimestamp:
      case mysqlColumnTypeTimestamp2:
        return true;
      default:
        return false;
    }
  }

  /// Retorna o melhor tipo Dart para representar os dados da coluna, levando
  /// em consideração o tamanho da coluna ([columnLength]) e o tipo MySQL (_value).
  ///
  /// Por exemplo, tipos textuais são mapeados para [String], enquanto tipos BLOB
  /// são mapeados para [Uint8List]. Alguns tipos numéricos são mapeados para [int]
  /// ou [double].
  Type getBestMatchDartType(int columnLength) {
    switch (_value) {
      // Para JSON, definimos como string:
      case mysqlColumnTypeJson:
        return String;

      // Tipos de texto e enumerações → String.
      case mysqlColumnTypeString:
      case mysqlColumnTypeVarString:
      case mysqlColumnTypeVarChar:
      case mysqlColumnTypeEnum:
      case mysqlColumnTypeSet:
        return String;

      // Tipos BLOB → Uint8List.
      case mysqlColumnTypeLongBlob:
      case mysqlColumnTypeMediumBlob:
      case mysqlColumnTypeBlob:
      case mysqlColumnTypeTinyBlob:
        return Uint8List;

      // Outros tipos que preferimos como String (ex.: DECIMAL, BIT, etc.).
      case mysqlColumnTypeGeometry:
      case mysqlColumnTypeBit:
      case mysqlColumnTypeDecimal:
      case mysqlColumnTypeNewDecimal:
        return String;

      // TINY(1) → bool; senão int.
      case mysqlColumnTypeTiny:
        if (columnLength == 1) {
          return bool;
        } else {
          return int;
        }

      case mysqlColumnTypeShort:
      case mysqlColumnTypeLong:
      case mysqlColumnTypeLongLong:
      case mysqlColumnTypeInt24:
      case mysqlColumnTypeYear:
        return int;

      case mysqlColumnTypeFloat:
      case mysqlColumnTypeDouble:
        return double;

      case mysqlColumnTypeDate:
      case mysqlColumnTypeDateTime2:
      case mysqlColumnTypeDateTime:
      case mysqlColumnTypeTimestamp:
      case mysqlColumnTypeTimestamp2:
        return DateTime;

      default:
        // Se não reconhecemos, devolvemos como String.
        return String;
    }
  }
}

/// Função auxiliar para analisar dados de coluna em formato binário.
///
/// [columnType]: O tipo da coluna (valor inteiro representando o tipo MySQL).
/// [data]: Um [ByteData] que fornece acesso aos bytes do buffer.
/// [buffer]: O [Uint8List] original contendo os dados.
/// [startOffset]: A posição inicial no buffer para leitura.
///
/// Retorna um record `(dynamic, int)` contendo:
/// - `$1`: O valor lido da coluna (geralmente convertido para string ou,
///   em casos binários, um [Uint8List]).
/// - `$2`: O número de bytes consumidos durante a leitura.
///
/// Caso o tipo da coluna não seja implementado, lança [MySQLProtocolException].
(dynamic, int) parseBinaryColumnData(
  int columnType,
  ByteData data,
  Uint8List buffer,
  int startOffset, {
  bool unsigned = false,
}) {
  final limit =
      data.lengthInBytes < buffer.length ? data.lengthInBytes : buffer.length;
  if (startOffset < 0) {
    throw const MySQLProtocolException(
      'Invalid negative startOffset while parsing binary column data',
    );
  }

  // [unsigned] comes from the column's UNSIGNED flag: without it a
  // TINYINT UNSIGNED 200 was read as -56 (and so on for every width).
  switch (columnType) {
    case mysqlColumnTypeTiny:
      _requireBinaryBytes(startOffset, 1, limit);
      final value =
          unsigned ? data.getUint8(startOffset) : data.getInt8(startOffset);
      return (value.toString(), 1);

    case mysqlColumnTypeShort:
      _requireBinaryBytes(startOffset, 2, limit);
      final value = unsigned
          ? data.getUint16(startOffset, Endian.little)
          : data.getInt16(startOffset, Endian.little);
      return (value.toString(), 2);

    case mysqlColumnTypeLong:
    case mysqlColumnTypeInt24:
      _requireBinaryBytes(startOffset, 4, limit);
      final value = unsigned
          ? data.getUint32(startOffset, Endian.little)
          : data.getInt32(startOffset, Endian.little);
      return (value.toString(), 4);

    case mysqlColumnTypeLongLong:
      return _parseBinaryLongLong(data, startOffset, limit, unsigned);

    case mysqlColumnTypeFloat:
      _requireBinaryBytes(startOffset, 4, limit);
      final value = data.getFloat32(startOffset, Endian.little);
      return (value.toString(), 4);

    case mysqlColumnTypeDouble:
      _requireBinaryBytes(startOffset, 8, limit);
      final value = data.getFloat64(startOffset, Endian.little);
      return (value.toString(), 8);

    case mysqlColumnTypeDate:
    case mysqlColumnTypeDateTime:
    case mysqlColumnTypeTimestamp:
      return _parseBinaryDateTime(data, startOffset, limit);

    case mysqlColumnTypeTime:
    case mysqlColumnTypeTime2:
      return _parseBinaryTime(data, startOffset, limit);

    case mysqlColumnTypeString:
    case mysqlColumnTypeVarString:
    case mysqlColumnTypeVarChar:
    case mysqlColumnTypeEnum:
    case mysqlColumnTypeSet:
    case mysqlColumnTypeJson:
    case mysqlColumnTypeDecimal:
    case mysqlColumnTypeNewDecimal:
      final slice = readLengthEncodedSlice(
        buffer,
        startOffset,
        limit,
        allowNullMarker: false,
      );
      final strValue = utf8.decode(slice.bytes!, allowMalformed: true);
      return (strValue, slice.nextOffset - startOffset);

    case mysqlColumnTypeLongBlob:
    case mysqlColumnTypeMediumBlob:
    case mysqlColumnTypeBlob:
    case mysqlColumnTypeTinyBlob:
    case mysqlColumnTypeGeometry:
    case mysqlColumnTypeBit:
      final slice = readLengthEncodedSlice(
        buffer,
        startOffset,
        limit,
        allowNullMarker: false,
      );
      return (slice.bytes!, slice.nextOffset - startOffset);

    case mysqlColumnTypeYear:
      _requireBinaryBytes(startOffset, 2, limit);
      final yearValue = data.getUint16(startOffset, Endian.little);
      return (yearValue.toString(), 2);
  }

  throw MySQLProtocolException(
    "Can not parse binary column data: column type $columnType is not implemented",
  );
}

void _requireBinaryBytes(int startOffset, int count, int limit) {
  if (startOffset < 0 || startOffset > limit - count) {
    throw const MySQLProtocolException(
      'Truncated buffer while parsing binary column data',
    );
  }
}

(String, int) _parseBinaryLongLong(
  ByteData data,
  int startOffset,
  int limit,
  bool unsigned,
) {
  _requireBinaryBytes(startOffset, 8, limit);
  final value = data.getInt64(startOffset, Endian.little);
  if (unsigned && value < 0) {
    // Above 2^63 - 1: the two's-complement int64 plus 2^64.
    return ((BigInt.from(value) + (BigInt.one << 64)).toString(), 8);
  }
  return (value.toString(), 8);
}

(String, int) _parseBinaryDateTime(
  ByteData data,
  int startOffset,
  int limit,
) {
  _requireBinaryBytes(startOffset, 1, limit);
  final numOfBytes = data.getUint8(startOffset);
  if (numOfBytes == 0) {
    return ('0000-00-00 00:00:00', 1);
  }
  if (numOfBytes != 4 && numOfBytes != 7 && numOfBytes != 11) {
    throw MySQLProtocolException(
      'Invalid binary date/datetime length: $numOfBytes',
    );
  }
  _requireBinaryBytes(startOffset, 1 + numOfBytes, limit);

  var offset = startOffset + 1;
  final year = data.getUint16(offset, Endian.little);
  final month = data.getUint8(offset + 2);
  final day = data.getUint8(offset + 3);
  offset += 4;

  var hour = 0, minute = 0, second = 0, microSecond = 0;
  if (numOfBytes >= 7) {
    hour = data.getUint8(offset);
    minute = data.getUint8(offset + 1);
    second = data.getUint8(offset + 2);
    offset += 3;
  }
  if (numOfBytes == 11) {
    microSecond = data.getUint32(offset, Endian.little);
  }

  if (year < 10000 &&
      month < 100 &&
      day < 100 &&
      hour < 100 &&
      minute < 100 &&
      second < 100 &&
      microSecond < 1000000) {
    final out = _dateTimeText;
    _putTwo(out, 0, year ~/ 100);
    _putTwo(out, 2, year % 100);
    _putTwo(out, 5, month);
    _putTwo(out, 8, day);
    _putTwo(out, 11, hour);
    _putTwo(out, 14, minute);
    _putTwo(out, 17, second);
    if (numOfBytes != 11) {
      return (String.fromCharCodes(out, 0, 19), 1 + numOfBytes);
    }
    _putTwo(out, 20, microSecond ~/ 10000);
    _putTwo(out, 22, microSecond ~/ 100 % 100);
    _putTwo(out, 24, microSecond % 100);
    return (String.fromCharCodes(out, 0, 26), 1 + numOfBytes);
  }

  // A field wider than its place: no real server sends one.
  //
  // Zero-padded like the text protocol: an unpadded year (999) failed
  // DateTime.parse, and unpadded microseconds (5000 -> ".5000") read
  // as half a second.
  final out = Uint8List(_temporalTextRoom);
  var at = _putPadded(out, 0, year, 4, 10000);
  out[at++] = _dash;
  at = _putPadded(out, at, month, 2, 100);
  out[at++] = _dash;
  at = _putPadded(out, at, day, 2, 100);
  out[at++] = _space;
  at = _putPadded(out, at, hour, 2, 100);
  out[at++] = _colon;
  at = _putPadded(out, at, minute, 2, 100);
  out[at++] = _colon;
  at = _putPadded(out, at, second, 2, 100);

  if (numOfBytes == 11) {
    out[at++] = _dot;
    at = _putPadded(out, at, microSecond, 6, 1000000);
  }

  return (String.fromCharCodes(out, 0, at), 1 + numOfBytes);
}

(String, int) _parseBinaryTime(
  ByteData data,
  int startOffset,
  int limit,
) {
  _requireBinaryBytes(startOffset, 1, limit);
  final numOfBytes = data.getUint8(startOffset);
  if (numOfBytes == 0) {
    return ('00:00:00', 1);
  }
  if (numOfBytes != 8 && numOfBytes != 12) {
    throw MySQLProtocolException(
      'Invalid binary time length: $numOfBytes',
    );
  }
  _requireBinaryBytes(startOffset, 1 + numOfBytes, limit);

  final offset = startOffset + 1;
  final isNegative = data.getUint8(offset) > 0;
  final days = data.getUint32(offset + 1, Endian.little);
  final hours = data.getUint8(offset + 5) + days * 24;
  final minutes = data.getUint8(offset + 6);
  final seconds = data.getUint8(offset + 7);

  final out = Uint8List(_temporalTextRoom);
  var at = 0;
  if (isNegative) {
    out[at++] = _minus;
  }
  at = _putPadded(out, at, hours, 2, 100);
  out[at++] = _colon;
  at = _putPadded(out, at, minutes, 2, 100);
  out[at++] = _colon;
  at = _putPadded(out, at, seconds, 2, 100);

  if (numOfBytes == 12) {
    final microSecond = data.getUint32(offset + 8, Endian.little);
    out[at++] = _dot;
    at = _putPadded(out, at, microSecond, 6, 1000000);
  }

  return (String.fromCharCodes(out, 0, at), 1 + numOfBytes);
}

// Daravel (#750): the text of a binary DATE, DATETIME, TIMESTAMP or TIME
// value is written as ASCII code units and copied into a string once,
// rather than built with padLeft, interpolation and a StringBuffer. The
// text is the same as before: each field is padded with zeros to its
// width, and one with more digits (a year above 9999, a TIME of 100 hours
// or more, a byte out of range) is written whole.

/// Room for the longest text: a DATETIME of 5 + 3 + 3 + 3 + 3 + 3 digits,
/// 5 separators and a fraction of '.' and 10 digits (36), or a TIME of a
/// sign, 12 digits of hours (2^32 - 1 days and 255 hours), 3 + 3 digits,
/// 2 separators and the same fraction (32).
const _temporalTextRoom = 40;

/// The text of a DATETIME whose fields all fit their places. Its digits are
/// written over for each value and copied into the string before anything
/// else runs, so one does for all.
final _dateTimeText = Uint8List(26)
  ..setAll(0, '0000-00-00 00:00:00.000000'.codeUnits);

/// Writes [value], 0 to 99, as two digits.
@pragma('vm:prefer-inline')
void _putTwo(Uint8List out, int at, int value) {
  // The tens digit: exact for every value under 100.
  final tens = (value * 205) >> 11;
  out[at] = _zero + tens;
  out[at + 1] = _zero + value - tens * 10;
}

const _zero = 0x30, _dash = 0x2d, _space = 0x20, _colon = 0x3a, _dot = 0x2e;
const _minus = 0x2d;

/// Writes [value] (not negative) at [at] of [out], padded with zeros to
/// [width] digits as `value.toString().padLeft(width, '0')` would be, and
/// returns the index after it. [limit] is 10 to the power of [width].
@pragma('vm:prefer-inline')
int _putPadded(Uint8List out, int at, int value, int width, int limit) {
  var digits = width;
  if (value >= limit) {
    for (var rest = value ~/ limit; rest > 0; rest ~/= 10) {
      digits++;
    }
  }
  final end = at + digits;
  for (var i = end - 1; i >= at; i--) {
    out[i] = _zero + value % 10;
    value ~/= 10;
  }
  return end;
}
