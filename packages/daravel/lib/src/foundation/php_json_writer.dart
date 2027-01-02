import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'php.dart';
import 'php_serialize.dart';

/// The bytes of [encoder]'s `convert(value)`, written straight into a byte
/// buffer: PHP's `json_encode()` output is ASCII (every unit above 0x7F is
/// escaped), so its UTF-8 bytes are its code units, and no string is built.
///
/// Not exported: `Response.json(phpCompatible: true)` uses it.
Uint8List encodePhpJsonUtf8(Object? value, PhpJsonEncoder encoder) =>
    _PhpJsonWriter._run(
      encoder,
      value,
      (writer) => writer._buffer.sublist(0, writer._length),
    );

/// [encoder]'s `convert(value)`: the bytes of [encodePhpJsonUtf8] as a
/// string, one copy.
String encodePhpJsonString(Object? value, PhpJsonEncoder encoder) =>
    _PhpJsonWriter._run(
      encoder,
      value,
      (writer) => String.fromCharCodes(writer._buffer, 0, writer._length),
    );

/// The size of the buffer kept for the next call, or null when none is kept
/// (after a body that grew it past 1 MiB, until the next call).
@visibleForTesting
int? get idlePhpJsonBufferBytes => _PhpJsonWriter._idle?._buffer.length;

final class _PhpJsonWriter {
  /// The writer waiting for the next call, if any.
  static _PhpJsonWriter? _idle;

  /// A buffer larger than this (one very large response) is not kept for
  /// the next call.
  static const int _keepBytes = 1 << 20;

  static const int _initialBytes = 16 * 1024;

  /// Code units of a string's escaped part handled per capacity check:
  /// each becomes at most 6 bytes (`\uxxxx`).
  static const int _sliceUnits = 4096;

  Uint8List _buffer = Uint8List(_initialBytes);
  int _length = 0;
  PhpJsonEncoder _encoder = const PhpJsonEncoder();

  /// Containers being written, for cycle detection (identity, as
  /// `dart:convert`).
  final List<Object> _seen = <Object>[];

  /// Writes [value] with [encoder] and gives [result] of the writer. One
  /// buffer per isolate, kept between calls; a nested call (a `toEncodable`
  /// that encodes PHP JSON itself) gets its own.
  static T _run<T>(
    PhpJsonEncoder encoder,
    Object? value,
    T Function(_PhpJsonWriter writer) result,
  ) {
    final writer = _idle ?? _PhpJsonWriter();
    _idle = null;
    writer._encoder = encoder;
    try {
      writer.writeObject(value);
      return result(writer);
    } finally {
      writer
        .._length = 0
        .._seen.clear();
      if (writer._buffer.length <= _keepBytes) {
        _idle = writer;
      }
    }
  }

  /// Room for [bytes] more bytes after [_length].
  void _ensure(int bytes) {
    final needed = _length + bytes;
    if (needed > _buffer.length) {
      var capacity = _buffer.length * 2;
      if (capacity < needed) {
        capacity = needed;
      }
      _buffer = Uint8List(capacity)..setRange(0, _length, _buffer);
    }
  }

  void _writeByte(int byte) {
    if (_length == _buffer.length) {
      _ensure(1);
    }
    _buffer[_length++] = byte;
  }

  /// [text] is ASCII (a number's digits, `true`, `null`...).
  void _writeAscii(String text) {
    final length = text.length;
    _ensure(length);
    final buffer = _buffer;
    var position = _length;
    for (var i = 0; i < length; i++) {
      buffer[position++] = text.codeUnitAt(i);
    }
    _length = position;
  }

  void writeObject(Object? object) {
    if (_writeValue(object)) {
      return;
    }
    _checkCycle(object!);
    final Object? custom;
    try {
      final convert = _encoder.toEncodable;
      if (convert == null) {
        throw JsonUnsupportedObjectError(object);
      }
      custom = convert(object);
    } on JsonUnsupportedObjectError {
      _seen.removeLast();
      rethrow;
    } on Object catch (error) {
      _seen.removeLast();
      throw JsonUnsupportedObjectError(object, cause: error);
    }
    if (!_writeValue(custom)) {
      _seen.removeLast();
      throw JsonUnsupportedObjectError(object);
    }
    _seen.removeLast();
  }

  void _checkCycle(Object object) {
    for (final seen in _seen) {
      if (identical(seen, object)) {
        throw JsonCyclicError(object);
      }
    }
    _seen.add(object);
  }

  /// Writes [object] when it is a JSON value; `false` otherwise.
  bool _writeValue(Object? object) {
    switch (object) {
      case null:
        _writeAscii('null');
      case true:
        _writeAscii('true');
      case false:
        _writeAscii('false');
      case final num number:
        if (!number.isFinite) {
          // PHP: PHP_JSON_ERROR_INF_OR_NAN, json_encode() fails
          // (ext/json/json_encoder.c, php_json_escape_double's caller).
          return false;
        }
        _writeAscii(
          number is int ? number.toString() : phpJsonDouble(number.toDouble()),
        );
      case final String text:
        _writeString(text);
      case final PhpObject php:
        _checkCycle(php);
        _writeProperties(php.properties);
        _seen.removeLast();
      case final List<Object?> list:
        _checkCycle(list);
        _writeList(list);
        _seen.removeLast();
      case final Map<Object?, Object?> map:
        if (map is! Map<String, Object?> &&
            map.keys.any((key) => key is! String)) {
          // As in `dart:convert`: [PhpJsonEncoder.toEncodable] has them.
          return false;
        }
        _checkCycle(map);
        _writeMap(map);
        _seen.removeLast();
      default:
        return false;
    }
    return true;
  }

  void _writeList(List<Object?> list) {
    _writeByte(0x5B); // [
    for (var i = 0; i < list.length; i++) {
      if (i > 0) {
        _writeByte(0x2C); // ,
      }
      writeObject(list[i]);
    }
    _writeByte(0x5D); // ]
  }

  void _writeMap(Map<Object?, Object?> map) {
    if (map.isEmpty) {
      _writeAscii(_encoder.emptyMapsAsArrays ? '[]' : '{}');
      return;
    }
    _writeProperties(map);
  }

  /// `forEach`, not `entries`: no `MapEntry` per field (a wide result set
  /// has tens of thousands). A key that is not a string fails the whole
  /// encoding, as in `dart:convert`.
  void _writeProperties(Map<Object?, Object?> map) {
    _writeByte(0x7B); // {
    var first = true;
    map.forEach((Object? key, Object? value) {
      if (key is! String) {
        throw JsonUnsupportedObjectError(
          map,
          cause: 'Map keys must be strings, found ${key.runtimeType}.',
        );
      }
      if (!first) {
        _writeByte(0x2C); // ,
      }
      first = false;
      _writeString(key);
      _writeByte(0x3A); // :
      writeObject(value);
    });
    _writeByte(0x7D); // }
  }

  /// `dart:convert`'s escapes (`\"`, `\\`, `\b \t \n \f \r`, `\u00xx` for
  /// other control characters) plus PHP's: `\/` and `\uxxxx` for every
  /// UTF-16 unit above 0x7F, lone surrogates included. The plain ASCII
  /// start is copied by one tight loop.
  void _writeString(String text) {
    final plain = _encoder.escapeSlashes ? _plainWithSlash : _plain;
    final length = text.length;
    // Enough for the common case, plain ASCII, and the quotes around it.
    _ensure(length + 2);
    final buffer = _buffer;
    var position = _length;
    buffer[position++] = 0x22; // "
    var i = 0;
    for (; i < length; i++) {
      final unit = text.codeUnitAt(i);
      if (unit >= 0x80 || plain[unit] == 0) {
        break;
      }
      buffer[position++] = unit;
    }
    _length = position;
    if (i < length) {
      _writeStringRest(text, i, plain);
    }
    _writeByte(0x22); // "
  }

  /// The rest of [text] from [start], where the first unit to escape
  /// stands, in slices of [_sliceUnits] code units.
  void _writeStringRest(String text, int start, Uint8List plain) {
    final length = text.length;
    var i = start;
    while (i < length) {
      var end = i + _sliceUnits;
      if (end > length) {
        end = length;
      }
      _ensure((end - i) * 6);
      final buffer = _buffer;
      var position = _length;
      for (; i < end; i++) {
        final unit = text.codeUnitAt(i);
        if (unit < 0x80 && plain[unit] != 0) {
          buffer[position++] = unit;
          continue;
        }
        buffer[position++] = 0x5C; // \
        if (unit > 0x7F) {
          buffer[position++] = 0x75; // u
          buffer[position++] = _hex[unit >> 12];
          buffer[position++] = _hex[(unit >> 8) & 0xF];
          buffer[position++] = _hex[(unit >> 4) & 0xF];
          buffer[position++] = _hex[unit & 0xF];
        } else if (unit >= 0x20) {
          buffer[position++] = unit; // " \ /
        } else {
          switch (unit) {
            case 0x08:
              buffer[position++] = 0x62; // b
            case 0x09:
              buffer[position++] = 0x74; // t
            case 0x0A:
              buffer[position++] = 0x6E; // n
            case 0x0C:
              buffer[position++] = 0x66; // f
            case 0x0D:
              buffer[position++] = 0x72; // r
            default:
              buffer[position++] = 0x75; // u
              buffer[position++] = 0x30;
              buffer[position++] = 0x30;
              buffer[position++] = _hex[unit >> 4];
              buffer[position++] = _hex[unit & 0xF];
          }
        }
      }
      _length = position;
    }
  }

  /// `0-9a-f`, lower case as PHP and `dart:convert` write.
  static final Uint8List _hex = Uint8List.fromList(
    '0123456789abcdef'.codeUnits,
  );

  /// ASCII units written as they are: 1 for every unit from 0x20 on except
  /// `"` and `\` (and `/` in [_plainWithSlash]).
  static final Uint8List _plain = _plainTable(escapeSlash: false);
  static final Uint8List _plainWithSlash = _plainTable(escapeSlash: true);

  static Uint8List _plainTable({required bool escapeSlash}) {
    final table = Uint8List(128);
    for (var unit = 0x20; unit < 0x80; unit++) {
      table[unit] =
          unit == 0x22 || unit == 0x5C || (escapeSlash && unit == 0x2F) ? 0 : 1;
    }
    return table;
  }
}
