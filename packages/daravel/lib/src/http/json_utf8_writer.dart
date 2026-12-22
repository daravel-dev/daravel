// Follows the JSON stringifier of the Dart SDK (`_JsonStringifier` in
// sdk/lib/convert/json.dart): the order in which values are tested, the
// cycle check, the try/catch around toEncodable with its partial result,
// how lists and maps are written, and the escapes.
// Copyright (c) 2013, the Dart project authors.
//
// The Dart SDK's license (its LICENSE file):
//
// Copyright 2012, the Dart project authors.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//     * Redistributions of source code must retain the above copyright
//       notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
//       copyright notice, this list of conditions and the following
//       disclaimer in the documentation and/or other materials provided
//       with the distribution.
//     * Neither the name of Google LLC nor the names of its
//       contributors may be used to endorse or promote products derived
//       from this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../database/column_rows.dart';

/// The UTF-8 bytes of `jsonEncode(value, toEncodable: toEncodable)`, written
/// in one pass without the intermediate string: the bytes of
/// `utf8.encode(JsonEncoder(toEncodable).convert(value))` for every input,
/// and the same errors ([JsonUnsupportedObjectError] with the same cause
/// chain and partial result, [JsonCyclicError]) for every input it rejects.
/// Only the nesting depth at which the stack overflows differs a little.
///
/// Not exported: `Response.json` uses it. It follows `dart:convert`'s
/// `_JsonStringifier` step for step (the order in which values are tested,
/// when [toEncodable] runs, how a map's entries are read before any is
/// written), so only the sink differs. Plain ASCII runs of a string are
/// copied by one tight loop and other characters are encoded to UTF-8 in
/// place, which is why it beats `JsonUtf8Encoder` for long strings: that
/// encoder adds every byte through a chunk-boundary check.
Uint8List encodeJsonUtf8(
  Object? value,
  Object? Function(Object? nonEncodable) toEncodable,
) {
  // One scratch buffer per isolate, kept between calls; a nested call (a
  // `toJson` that encodes JSON itself) gets its own.
  final writer = _JsonUtf8Writer._idle ?? _JsonUtf8Writer();
  _JsonUtf8Writer._idle = null;
  try {
    writer._writeObject(value, toEncodable);
    return writer._buffer.sublist(0, writer._length);
  } finally {
    writer._reset();
    if (writer._buffer.length <= _JsonUtf8Writer._keepBytes) {
      _JsonUtf8Writer._idle = writer;
    }
  }
}

/// The size of the buffer kept for the next call, or null when none is kept
/// (after a body that grew it past 1 MiB, until the next call).
@visibleForTesting
int? get idleJsonUtf8BufferBytes => _JsonUtf8Writer._idle?._buffer.length;

final class _JsonUtf8Writer {
  /// The scratch writer waiting for the next call, if any.
  static _JsonUtf8Writer? _idle;

  /// A buffer larger than this (one very large response) is not kept for
  /// the next call.
  static const int _keepBytes = 1 << 20;

  static const int _initialBytes = 16 * 1024;

  /// Code units of a string's escaped or non-ASCII part handled per
  /// capacity check: each becomes at most 6 bytes.
  static const int _sliceUnits = 4096;

  Uint8List _buffer = Uint8List(_initialBytes);
  int _length = 0;

  /// Lists, maps and converted objects being written, for cycle detection
  /// (identity, as `dart:convert`).
  final List<Object?> _seen = <Object?>[];

  void _reset() {
    _length = 0;
    _seen.clear();
  }

  /// What `dart:convert` reports as the partial result: the text written
  /// so far.
  String get _partialResult =>
      utf8.decode(Uint8List.sublistView(_buffer, 0, _length));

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

  void _checkCycle(Object? object) {
    for (var i = 0; i < _seen.length; i++) {
      if (identical(object, _seen[i])) {
        throw JsonCyclicError(object);
      }
    }
    _seen.add(object);
  }

  /// `_JsonStringifier.writeObject`: a JSON value as it is, anything else
  /// through [toEncodable] once.
  void _writeObject(
    Object? object,
    Object? Function(Object? nonEncodable) toEncodable,
  ) {
    if (_writeJsonValue(object, toEncodable)) {
      return;
    }
    _checkCycle(object);
    try {
      final custom = toEncodable(object);
      if (!_writeJsonValue(custom, toEncodable)) {
        throw JsonUnsupportedObjectError(object, partialResult: _partialResult);
      }
      _seen.removeLast();
    } catch (error) {
      throw JsonUnsupportedObjectError(
        object,
        cause: error,
        partialResult: _partialResult,
      );
    }
  }

  /// `_JsonStringifier.writeJsonValue`: `false` when [object] is not a
  /// JSON value (or is a map with a key that is not a string).
  bool _writeJsonValue(
    Object? object,
    Object? Function(Object? nonEncodable) toEncodable,
  ) {
    // A string cannot also be a number, a list or a map, so testing it
    // first (the most common value) changes no outcome.
    if (object is String) {
      _writeString(object);
      return true;
    }
    if (object is num) {
      if (!object.isFinite) {
        return false;
      }
      if (object is int) {
        _writeInt(object);
      } else {
        _writeAscii(object.toString());
      }
      return true;
    }
    if (identical(object, true)) {
      _writeAscii('true');
      return true;
    }
    if (identical(object, false)) {
      _writeAscii('false');
      return true;
    }
    if (object == null) {
      _writeAscii('null');
      return true;
    }
    // A list before a map: an object that is both is written as a list.
    if (object is List) {
      _checkCycle(object);
      _writeList(object, toEncodable);
      _seen.removeLast();
      return true;
    }
    if (object is Map) {
      _checkCycle(object);
      final written = _writeMap(object, toEncodable);
      _seen.removeLast();
      return written;
    }
    return false;
  }

  void _writeList(
    List<Object?> list,
    Object? Function(Object? nonEncodable) toEncodable,
  ) {
    if (list is ColumnRows) {
      _writeRows(list, toEncodable);
      return;
    }
    _writeByte(0x5B); // [
    if (list.isNotEmpty) {
      _writeObject(list[0], toEncodable);
      for (var i = 1; i < list.length; i++) {
        _writeByte(0x2C); // ,
        _writeObject(list[i], toEncodable);
      }
    }
    _writeByte(0x5D); // ]
  }

  // The driver owns these rows. No application code can mutate them
  // while a value is written, so no per-row snapshot is needed.
  void _writeRows(
    ColumnRows page,
    Object? Function(Object? nonEncodable) toEncodable,
  ) {
    _writeByte(0x5B); // [
    final names = page.names;
    final rows = page.rows;
    for (var i = 0; i < rows.length; i++) {
      if (i != 0) _writeByte(0x2C); // ,
      _writeByte(0x7B); // {
      final row = rows[i];
      for (var j = 0; j < names.length; j++) {
        if (j != 0) _writeByte(0x2C); // ,
        _writeString(names[j]);
        _writeByte(0x3A); // :
        _writeObject(row[j], toEncodable);
      }
      _writeByte(0x7D); // }
    }
    _writeByte(0x5D); // ]
  }

  /// Every key and value is read before anything is written, as
  /// `dart:convert` does: a key that is not a string sends the whole map to
  /// `toEncodable`, and a `toJson` that changes the map does not disturb
  /// its encoding.
  bool _writeMap(
    Map<Object?, Object?> map,
    Object? Function(Object? nonEncodable) toEncodable,
  ) {
    if (map.isEmpty) {
      _writeAscii('{}');
      return true;
    }
    final keyValueList = List<Object?>.filled(map.length * 2, null);
    var i = 0;
    var allStringKeys = true;
    map.forEach((Object? key, Object? value) {
      if (key is! String) {
        allStringKeys = false;
      }
      keyValueList[i++] = key;
      keyValueList[i++] = value;
    });
    if (!allStringKeys) {
      return false;
    }
    _writeByte(0x7B); // {
    for (var i = 0; i < keyValueList.length; i += 2) {
      if (i > 0) {
        _writeByte(0x2C); // ,
      }
      _writeString(keyValueList[i]! as String);
      _writeByte(0x3A); // :
      _writeObject(keyValueList[i + 1], toEncodable);
    }
    _writeByte(0x7D); // }
    return true;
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

  /// `int.toString()`'s digits, without the string.
  void _writeInt(int value) {
    if (value >= 0 && value < 10) {
      _writeByte(0x30 + value);
      return;
    }
    // 19 digits and a sign at most.
    _ensure(20);
    final buffer = _buffer;
    var position = _length;
    // Counted on the negative side, which holds every int's magnitude
    // (the minimum int has no positive counterpart).
    var negative = value;
    if (value < 0) {
      buffer[position++] = 0x2D; // -
    } else {
      negative = -value;
    }
    var digits = 1;
    for (var rest = negative ~/ 10; rest != 0; rest ~/= 10) {
      digits++;
    }
    var end = position + digits;
    _length = end;
    while (end > position) {
      buffer[--end] = 0x30 - negative.remainder(10);
      negative ~/= 10;
    }
  }

  /// A JSON string: the escapes `dart:convert` writes (`\"`, `\\`,
  /// `\b \t \n \f \r`, `\u00xx` for other control characters, `\udxxx` for
  /// a lone surrogate), every other character as UTF-8.
  void _writeString(String text) {
    final length = text.length;
    // Enough for the common case, plain ASCII, and the quotes around it.
    _ensure(length + 2);
    final buffer = _buffer;
    var position = _length;
    buffer[position++] = 0x22; // "
    var i = 0;
    for (; i < length; i++) {
      final unit = text.codeUnitAt(i);
      if (unit < 0x20 || unit >= 0x80 || unit == 0x22 || unit == 0x5C) {
        break;
      }
      buffer[position++] = unit;
    }
    _length = position;
    if (i < length) {
      _writeStringRest(text, i);
    }
    _writeByte(0x22); // "
  }

  /// The rest of [text] from [start], where the first unit that is not
  /// plain ASCII stands, in slices of [_sliceUnits] code units.
  void _writeStringRest(String text, int start) {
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
      while (i < end) {
        final unit = text.codeUnitAt(i++);
        if (unit < 0x80) {
          if (unit >= 0x20 && unit != 0x22 && unit != 0x5C) {
            buffer[position++] = unit;
            continue;
          }
          buffer[position++] = 0x5C; // \
          switch (unit) {
            case 0x22 || 0x5C:
              buffer[position++] = unit;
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
              buffer[position++] = _hexDigit(unit >> 4);
              buffer[position++] = _hexDigit(unit & 0xF);
          }
        } else if (unit < 0x800) {
          buffer[position++] = 0xC0 | (unit >> 6);
          buffer[position++] = 0x80 | (unit & 0x3F);
        } else if (unit & 0xF800 != 0xD800) {
          buffer[position++] = 0xE0 | (unit >> 12);
          buffer[position++] = 0x80 | ((unit >> 6) & 0x3F);
          buffer[position++] = 0x80 | (unit & 0x3F);
        } else if (unit < 0xDC00 &&
            i < length &&
            text.codeUnitAt(i) & 0xFC00 == 0xDC00) {
          // A surrogate pair: one 4-byte character. Its second unit may lie
          // past [end]; 4 bytes for 2 units stays within the slice's room.
          final rune =
              0x10000 + ((unit & 0x3FF) << 10) + (text.codeUnitAt(i++) & 0x3FF);
          buffer[position++] = 0xF0 | (rune >> 18);
          buffer[position++] = 0x80 | ((rune >> 12) & 0x3F);
          buffer[position++] = 0x80 | ((rune >> 6) & 0x3F);
          buffer[position++] = 0x80 | (rune & 0x3F);
        } else {
          // A lone surrogate (a low one here was not preceded by a high
          // one, which would have taken it): `\udxxx`, as `dart:convert`.
          buffer[position++] = 0x5C; // \
          buffer[position++] = 0x75; // u
          buffer[position++] = 0x64; // d
          buffer[position++] = _hexDigit((unit >> 8) & 0xF);
          buffer[position++] = _hexDigit((unit >> 4) & 0xF);
          buffer[position++] = _hexDigit(unit & 0xF);
        }
      }
      _length = position;
    }
  }

  /// `0-9a-f`, lower case as `dart:convert` writes.
  static int _hexDigit(int digit) => digit < 10 ? 0x30 + digit : 0x57 + digit;
}
