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
import '../database/orm/model.dart';
import '../database/result_buffer.dart';
import '../foundation/clock.dart';
import 'entry_map.dart';
import 'json_cells.dart';

/// The UTF-8 bytes of `jsonEncode(value, toEncodable: toEncodable)`, written
/// in one pass without the intermediate string: the bytes of
/// `utf8.encode(JsonEncoder(toEncodable).convert(value))` for every input,
/// and the same errors ([JsonUnsupportedObjectError] with the same cause
/// chain and partial result, [JsonCyclicError]) for every input it rejects.
/// Only the nesting depth at which the stack overflows differs a little.
///
/// With [dates], [toEncodable] gives `jsonDate` for a [DateTime], and is not
/// asked for one.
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
  Object? Function(Object? nonEncodable) toEncodable, {
  bool dates = false,
}) {
  final writer = JsonUtf8Writer._take(toEncodable).._writesDates = dates;
  try {
    writer._writeObject(value);
    return writer._written;
  } finally {
    writer._giveBack();
  }
}

/// The bytes of [model]'s JSON as it writes itself, or null when it is one
/// that cannot, or when something in it failed: its `toJson` is then what
/// to encode, and what to throw. [toEncodable] gives `jsonDate` for a date.
Uint8List? encodeModelJson(
  Model model,
  Object? Function(Object? nonEncodable) toEncodable,
) {
  final writer = JsonUtf8Writer._take(toEncodable).._writesDates = true;
  try {
    return writer._writeModel(model) ? writer._written : null;
  } finally {
    writer._giveBack();
  }
}

/// The size of the buffer kept for the next call, or null when none is kept
/// (after a body that grew it past 1 MiB, until the next call).
@visibleForTesting
int? get idleJsonUtf8BufferBytes => JsonUtf8Writer._idle?._buffer.length;

/// Lets the next call begin with a buffer of [bytes] bytes, which has to grow
/// at any place there is.
@visibleForTesting
void startJsonUtf8BufferWith(int bytes) =>
    JsonUtf8Writer._idle = JsonUtf8Writer._(bytes);

/// How models were written, counted with assertions on only: how many wrote
/// themselves (or were copied from where they had), how many were left to
/// their `toJson`, and how many answers began again after a failure. For the
/// tests, which compare the two ways and have to know which one was taken.
final class JsonModelTally {
  JsonModelTally._();

  /// The count of this isolate.
  static final JsonModelTally instance = JsonModelTally._();

  int direct = 0;
  int left = 0;
  int failed = 0;

  /// The cells of a result whose value was made, for want of a way to write
  /// them from their bytes; and how often the ways of a result were worked out.
  int values = 0;
  int plans = 0;

  /// The most names one definition kept of a sort.
  int names = 0;

  /// Begins again.
  void clear() => direct = left = failed = names = values = plans = 0;
}

/// The name of a JSON member as its bytes with what stands around it,
/// `,"name":`, for [JsonUtf8Writer.writeKey]: worked out once and written
/// eight bytes at a time.
final class JsonKey {
  /// The key [name].
  factory JsonKey(String name) => JsonKey._from(
    JsonUtf8Writer._(64)
      .._writeByte(0x2C)
      .._writeString(name)
      .._writeByte(0x3A),
  );

  factory JsonKey._from(JsonUtf8Writer writer, {int start = 0, int less = 0}) {
    final length = writer._length - start - less;
    final words = Uint64List((length + 7) >> 3);
    Uint8List.sublistView(words).setRange(0, length, writer._buffer, start);
    return JsonKey._(words, length);
  }

  JsonKey._(this._words, this._length);

  final Uint64List _words;
  final int _length;

  /// The bytes: `,"name":`.
  Uint8List get bytes => Uint8List.sublistView(_words, 0).sublist(0, _length);
}

/// A string that differs from others only in a number within it, as the URLs
/// of the pages do: what stands around that is worked out once.
final class JsonNumbered {
  /// The strings of [before], a number and [after].
  JsonNumbered(String before, String after)
    // Without the quote on the side of the number.
    : _before = JsonKey._from(
        JsonUtf8Writer._(64).._writeString(before),
        less: 1,
      ),
      _after = JsonKey._from(
        JsonUtf8Writer._(64).._writeString(after),
        start: 1,
      );

  final JsonKey _before;
  final JsonKey _after;

  /// The one with [number], for a value of [JsonMembers].
  JsonNumber operator [](int number) => JsonNumber._(this, number);
}

/// A string of [JsonNumbered].
final class JsonNumber {
  JsonNumber._(this._around, this._number);

  final JsonNumbered _around;
  final int _number;
}

/// The columns of a result as [JsonUtf8Writer.writeRow] writes them: what the
/// cast of an attribute makes of the kind its cells have is worked out once,
/// not for each row.
final class JsonRow {
  /// The [columns] in their order. One that is not `shown` is left out.
  JsonRow(
    List<({JsonKey key, JsonCellForm form, int cellKind, bool shown})> columns,
  ) : _keys = List.generate(
        columns.length,
        (i) => columns[i].key,
        growable: false,
      ),
      _kinds = Uint8List.fromList([for (final c in columns) c.cellKind]),
      _ways = Uint8List.fromList([
        for (final (key: _, :form, :cellKind, :shown) in columns)
          _way(form, cellKind) + (shown ? 0 : _hidden),
      ]);

  final List<JsonKey> _keys;
  final Uint8List _kinds;
  final Uint8List _ways;

  /// Not from its bytes: a value has to be made. Then those that are written
  /// from them.
  static const int _value = 0,
      _text = 1,
      _number = 2,
      _quoted = 3,
      _dateTime = 4,
      _date = 5;

  /// Added for a column that does not show.
  static const int _hidden = 8;

  static int _way(JsonCellForm form, int cell) => switch (form) {
    .plain || .string when cell == CellKind.text => _text,
    // PostgreSQL's dates are no strings, but are written as their text where
    // no cast reads them.
    .plain || .string when cell >= CellKind.mysqlDate => _quoted,
    .plain when cell >= CellKind.pgDate => _quoted,
    .plain || .integer
        when cell == CellKind.digits ||
            cell >= CellKind.flag && cell <= CellKind.uint64Le =>
      _number,
    .dateTime when cell == CellKind.text || cell >= CellKind.pgDate =>
      _dateTime,
    .date when cell == CellKind.text || cell >= CellKind.pgDate => _date,
    _ => _value,
  };
}

/// The members of an object whose names Daravel knows beforehand, for an
/// answer: written as a map of them is, without the map.
final class JsonMembers {
  /// The [values] of [keys], in that order; both are as long.
  const JsonMembers(this.keys, this.values);

  /// The names.
  final List<JsonKey> keys;

  /// What each of them is.
  final List<Object?> values;
}

/// What a writer's caller keeps while one value is written, cleared when
/// code of the application may have run.
abstract interface class JsonWriterState {
  /// Forgets what was kept.
  void clear();
}

/// Writes JSON as UTF-8 into one growing buffer: [encodeJsonUtf8], and what
/// a [Model] writes of itself through it ([Model.writeJson]).
final class JsonUtf8Writer {
  JsonUtf8Writer._([int bytes = _initialBytes]) : _buffer = Uint8List(bytes);

  /// The scratch writer waiting for the next call, if any.
  static JsonUtf8Writer? _idle;

  /// A buffer larger than this (one very large response) is not kept for
  /// the next call.
  static const int _keepBytes = 1 << 20;

  static const int _initialBytes = 16 * 1024;

  /// Code units of a string's escaped or non-ASCII part handled per
  /// capacity check: each becomes at most 6 bytes.
  static const int _sliceUnits = 4096;

  Uint8List _buffer;

  /// [_buffer], for eight bytes at a time.
  late ByteData _words = ByteData.sublistView(_buffer);
  int _length = 0;

  /// The date of a driver written last, as [ResultBuffer.momentAt] has it,
  /// and its 24 bytes from the year on. The next one is often the same:
  /// `updated_at` of a row that nobody changed after its `created_at`.
  int _moment = -1;
  int _yearMonth = 0;
  int _dayTime = 0;
  int _seconds = 0;

  /// The same for a date that is text (see [_writeMoment]): the words it was
  /// read in, of one that was found to be a date.
  int _textYearMonth = 0x2D31302D30303032; // 2000-01-
  int _textDayTime = 0x30303A3030203130; // 01 00:00
  int _textTime = 0x30303A30303A3030; // 00:00:00

  static Object? _refuse(Object? value) =>
      throw JsonUnsupportedObjectError(value);

  Object? Function(Object? nonEncodable) _toEncodable = _refuse;

  /// Whether a [DateTime] is written as `jsonDate` gives it, which is what
  /// [_toEncodable] does with it then.
  bool _writesDates = false;

  /// Whether models may write themselves: not any more once one of them
  /// failed to, so the error is the one [_toEncodable] gives.
  bool _modelsWrite = true;

  /// What the models keep between them while one value is written.
  JsonWriterState? modelState;

  /// Whether a model is writing itself.
  bool _inModel = false;

  /// Lists, maps and converted objects being written, for cycle detection
  /// (identity, as `dart:convert`): the first [_depth] of these.
  List<Object?> _seen = List<Object?>.filled(16, null);
  int _depth = 0;

  /// The writer of this isolate, whose buffer is kept between calls, for one
  /// document and until [_giveBack]; a nested call (a `toJson` that encodes
  /// JSON itself) gets one of its own.
  static JsonUtf8Writer _take(
    Object? Function(Object? nonEncodable) toEncodable,
  ) {
    final writer = _idle ?? JsonUtf8Writer._();
    _idle = null;
    return writer.._toEncodable = toEncodable;
  }

  void _giveBack() {
    _reset();
    if (_buffer.length <= _keepBytes) {
      _idle = this;
    }
  }

  /// A copy of what was written.
  Uint8List get _written => _buffer.sublist(0, _length);

  void _reset() {
    _length = 0;
    _closeTo(0);
    _toEncodable = _refuse;
    _writesDates = false;
    _modelsWrite = true;
    _inModel = false;
    modelState = null;
  }

  /// What `dart:convert` reports as the partial result: the text written
  /// so far.
  String get _partialResult =>
      utf8.decode(Uint8List.sublistView(_buffer, 0, _length));

  /// Room for [bytes] more bytes after [_length].
  @pragma('vm:prefer-inline')
  void _ensure(int bytes) {
    if (_length + bytes > _buffer.length) {
      _grow(_length + bytes);
    }
  }

  @pragma('vm:never-inline')
  void _grow(int needed) {
    var capacity = _buffer.length * 2;
    if (capacity < needed) {
      capacity = needed;
    }
    _buffer = Uint8List(capacity)..setRange(0, _length, _buffer);
    _words = ByteData.sublistView(_buffer);
  }

  void _checkCycle(Object? object) {
    final depth = _depth;
    for (var i = 0; i < depth; i++) {
      if (identical(object, _seen[i])) {
        throw JsonCyclicError(object);
      }
    }
    if (depth == _seen.length) {
      _seen = List<Object?>.filled(depth * 2, null)..setAll(0, _seen);
    }
    _seen[depth] = object;
    _depth = depth + 1;
  }

  /// The object of the last [_checkCycle] is written.
  void _close() => _seen[--_depth] = null;

  void _closeTo(int depth) {
    while (_depth > depth) {
      _close();
    }
  }

  /// `_JsonStringifier.writeObject`: a JSON value as it is, anything else
  /// through [toEncodable] once.
  void _writeObject(Object? object) {
    if (object is Model && _modelsWrite && _writeModel(object)) {
      return;
    }
    if (_writeJsonValue(object)) {
      return;
    }
    if (object is DateTime && _writesDates && _writeDateTime(object)) {
      return;
    }
    _checkCycle(object);
    try {
      final custom = _toEncodable(object);
      // It may have run code of the application, which may change a model.
      modelState?.clear();
      if (!_writeJsonValue(custom)) {
        throw JsonUnsupportedObjectError(object, partialResult: _partialResult);
      }
      _close();
    } catch (error) {
      throw JsonUnsupportedObjectError(
        object,
        cause: error,
        partialResult: _partialResult,
      );
    }
  }

  /// Has [model] write itself; false when it is one that cannot, or when
  /// anything in it failed. What it wrote is then taken back, and the whole
  /// model goes through [_toEncodable] after all, as `dart:convert` has it,
  /// with the error that way gives. Only the outermost model starts again,
  /// so a failure deep inside costs one more try, not one per level.
  bool _writeModel(Model model) {
    if (_inModel) {
      return Model.writeJson(model, this);
    }
    final start = _length;
    final depth = _depth;
    _inModel = true;
    try {
      if (Model.writeJson(model, this)) {
        return true;
      }
    } catch (_) {
      assert(++JsonModelTally.instance.failed > 0, 'counts');
      _modelsWrite = false;
    } finally {
      _inModel = false;
    }
    _length = start;
    _closeTo(depth);
    return false;
  }

  // ---------------------------------------------------------------------------
  // For a model that writes itself
  // ---------------------------------------------------------------------------

  /// Where the next byte goes.
  int get length => _length;

  /// Writes [key] with the comma before it: [closeObject] makes the first
  /// one the brace.
  @pragma('vm:prefer-inline')
  void writeKey(JsonKey key) {
    final words = key._words;
    _ensure(words.length << 3);
    final out = _words;
    var at = _length;
    for (var i = 0; i < words.length; i++) {
      out.setUint64(at, words[i], Endian.host);
      at += 8;
    }
    _length += key._length;
  }

  /// Ends the object whose members were written from [start] on.
  void closeObject(int start) {
    if (_length == start) {
      _writeByte(0x7B); // {
    } else {
      _buffer[start] = 0x7B;
    }
    _writeByte(0x7D); // }
  }

  /// Writes any value, as [encodeJsonUtf8] does.
  void writeValue(Object? value) => _writeObject(value);

  /// Writes a string.
  void writeString(String value) => _writeString(value);

  /// Writes an integer.
  void writeInt(int value) => _writeInt(value);

  /// Writes a finite number.
  void writeDouble(double value) => _writeAscii(value.toString());

  /// Writes a boolean.
  void writeBool(bool value) => _writeAscii(value ? 'true' : 'false');

  /// Writes `null`.
  void writeNull() => _writeAscii('null');

  /// Writes again what stands from [start] to [end].
  void writeCopy(int start, int end) {
    final count = end - start;
    _ensure(count);
    _buffer.setRange(_length, _length + count, _buffer, start);
    _length += count;
  }

  /// Writes one byte of punctuation.
  void writeByte(int byte) => _writeByte(byte);

  /// Writes the SQL text of a date as `jsonDate` writes the date it is read
  /// as, its day alone with [dateOnly]: `Y-m-d` and `Y-m-d H:i:s` (or with
  /// `T`) with a fraction of one to six digits. False, with nothing written,
  /// for any other text, a field out of range among it.
  bool writeSqlDate(String text, {required bool dateOnly}) {
    final length = text.length;
    if (length < 10 || length > 26) {
      return false;
    }
    _ensure(_dateRoom);
    final out = _buffer;
    final at = _length + 1;
    var units = 0;
    for (var i = 0; i < length; i++) {
      final unit = text.codeUnitAt(i);
      units |= unit;
      out[at + i] = unit;
    }
    // A unit past a byte would have lost its upper half.
    return units < 0x80 && _finishDate(length, dateOnly);
  }

  /// [writeSqlDate] for the date [start] to [end] of [buffer], a cell of the
  /// [CellKind] [kind]: text, or as PostgreSQL and MySQL send it.
  bool _writeDateCell(
    ResultBuffer buffer,
    int kind,
    int start,
    int end, {
    required bool dateOnly,
  }) {
    _ensure(_dateRoom);
    if (kind == CellKind.text) {
      final length = end - start;
      if (length == 19) {
        return _writeMoment(buffer, start, dateOnly);
      }
      if (length < 10 || length > 26) {
        return false;
      }
      final bytes = buffer.bytes;
      final out = _buffer;
      final at = _length + 1;
      for (var i = 0; i < length; i++) {
        out[at + i] = bytes[start + i];
      }
      return _finishDate(length, dateOnly);
    }
    var moment = buffer.momentAt(kind, start, end);
    if (moment < 0) {
      return false;
    }
    if (dateOnly) {
      moment &= -1 << 37;
    }
    if (moment != _moment) {
      _keepMoment(moment);
    }
    final micros = moment & 0xFFFFF;
    final at = _length;
    _words
      ..setUint8(at, 0x22) // "
      ..setUint64(at + 1, _yearMonth, Endian.little)
      ..setUint64(at + 9, _dayTime, Endian.little)
      ..setUint64(at + 17, _seconds, Endian.little)
      ..setUint32(
        at + 25,
        0x225A0000 | _digits(micros - 100 * (micros ~/ 100)),
        Endian.little,
      ); // ffZ"
    _length = at + 29;
    return true;
  }

  /// Works out the words of [moment].
  void _keepMoment(int moment) {
    final year = moment >> 46;
    final century = year ~/ 100;
    final hundredths = (moment & 0xFFFFF) ~/ 100;
    final first = hundredths ~/ 100;
    _yearMonth =
        0x2D00002D00000000 |
        _digits(century) |
        _digits(year - 100 * century) << 16 |
        _digits((moment >> 42) & 0xF) << 40; // YYYY-MM-
    _dayTime =
        0x00003A0000540000 |
        _digits((moment >> 37) & 0x1F) |
        _digits((moment >> 32) & 0x1F) << 24 |
        _digits((moment >> 26) & 0x3F) << 48; // DDTHH:MM
    _seconds =
        0x2E00003A |
        _digits((moment >> 20) & 0x3F) << 8 |
        _digits(first) << 32 |
        _digits(hundredths - 100 * first) << 48; // :SS.ffff
    _moment = moment;
  }

  /// The two digits of [value], below 100, the first in the lower byte.
  @pragma('vm:prefer-inline')
  static int _digits(int value) {
    final tens = value * 103 >> 10;
    return 0x3030 + tens + ((value - 10 * tens) << 8);
  }

  /// [_writeDateCell] for the 19 bytes `Y-m-d H:i:s` (or with `T`) that stand
  /// at [start], as nearly every date of SQLite does: read, looked at and
  /// written eight at a time. There is room for it.
  bool _writeMoment(ResultBuffer buffer, int start, bool dateOnly) {
    final yearMonth = buffer.wordAt(start); // YYYY-MM-
    final dayTime = buffer.wordAt(start + 8); // DD HH:MM
    final time = buffer.wordAt(start + 11); // HH:MM:SS
    if ((yearMonth != _textYearMonth ||
            dayTime != _textDayTime ||
            time != _textTime) &&
        !_isMoment(yearMonth, dayTime, time)) {
      return false;
    }
    final out = _words;
    final at = _length;
    out
      ..setUint8(at, 0x22) // "
      ..setUint64(at + 1, yearMonth, Endian.little)
      ..setUint64(
        at + 9,
        dateOnly
            ? 0x30303A3030540000 | dayTime & 0xFFFF
            : dayTime & -0xFF0001 | 0x540000,
        Endian.little,
      ) // DDTHH:MM
      ..setUint64(
        at + 17,
        0x303030302E000000 | (dateOnly ? 0x30303A : time >>> 40),
        Endian.little,
      ) // :SS.0000
      ..setUint32(at + 25, 0x225A3030, Endian.little); // 00Z"
    _length = at + 29;
    return true;
  }

  /// Whether the three words of [_writeMoment] are a date, which is kept then.
  bool _isMoment(int yearMonth, int dayTime, int time) {
    // XOR with the pattern leaves the number of a digit, and 0 for what
    // stands between them; adding what is missing to 0x80 for the least that
    // is too much (10 for most, 6 for the tens of minutes and seconds, 3 for
    // those of hours, 1 between) sets the top bit of a byte that is wrong.
    final a = yearMonth ^ 0x2D30302D30303030;
    final b = (dayTime & 0xFFFF) ^ 0x3030;
    final c = time ^ 0x30303A30303A3030;
    if (((a + 0x7F76767F76767676) |
                a |
                (b + 0x7676) |
                b |
                (c + 0x767A7F767A7F767D) |
                c) &
            -0x7F7F7F7F7F7F7F80 !=
        0) {
      return false;
    }
    final separator = (dayTime >> 16) & 0xFF;
    final month = ((a >> 40) & 0xF) * 10 + ((a >> 48) & 0xF);
    final day = (b & 0xF) * 10 + (b >> 8);
    if (separator != 0x20 && separator != 0x54 ||
        month < 1 ||
        month > 12 ||
        day < 1 ||
        (c & 0xF) * 10 + ((c >> 8) & 0xF) > 23 ||
        day > 28 &&
            day >
                daysInMonth(
                  ((a & 0xF) * 10 + ((a >> 8) & 0xF)) * 100 +
                      ((a >> 16) & 0xF) * 10 +
                      ((a >> 24) & 0xF),
                  month,
                )) {
      return false;
    }
    _textYearMonth = yearMonth;
    _textDayTime = dayTime;
    _textTime = time;
    return true;
  }

  /// A date with its quotes, and what [ResultBuffer.putAscii] asks for.
  static const int _dateRoom = ResultBuffer.asciiRoom + 2;

  /// Makes the [length] bytes of an SQL date behind the next byte the JSON
  /// of it; false when they are none.
  bool _finishDate(int length, bool dateOnly) {
    if (length != 10 && (length < 19 || length == 20 || length > 26)) {
      return false;
    }
    final out = _buffer;
    final at = _length + 1;
    if (length == 10) {
      _putMidnight(out, at);
    } else {
      final separator = out[at + 10];
      if (separator != 0x20 && separator != 0x54) {
        return false;
      }
      if (length > 19) {
        if (out[at + 19] != 0x2E) {
          return false;
        }
        for (var i = at + 20; i < at + length; i++) {
          if (!_isDigit(out[i])) {
            return false;
          }
        }
      }
    }
    out[at + 10] = 0x54; // T
    // `YYYY-MM-` and `DDTHH:MM`, eight bytes at a time. XOR with the pattern
    // leaves 0 to 9 for a digit and 0 for what stands between them; adding
    // 0x76 and 0x7F sets the top bit of a byte that is more.
    final yearMonth = _words.getUint64(at, Endian.little) ^ 0x2D30302D30303030;
    final dayTime =
        _words.getUint64(at + 8, Endian.little) ^ 0x30303A3030543030;
    if (((yearMonth + 0x7F76767F76767676) |
                yearMonth |
                (dayTime + 0x76767F76767F7676) |
                dayTime) &
            -0x7F7F7F7F7F7F7F80 !=
        0) {
      return false;
    }
    if (out[at + 16] != 0x3A ||
        !_isDigit(out[at + 17]) ||
        !_isDigit(out[at + 18])) {
      return false;
    }
    final month = _readTwo(out, at + 5);
    final day = _readTwo(out, at + 8);
    if (month < 1 ||
        month > 12 ||
        day < 1 ||
        day > 28 &&
            day >
                daysInMonth(
                  _readTwo(out, at) * 100 + _readTwo(out, at + 2),
                  month,
                ) ||
        _readTwo(out, at + 11) > 23 ||
        out[at + 14] > 0x35 ||
        out[at + 17] > 0x35) {
      return false;
    }
    _closeDate(length, dateOnly);
    return true;
  }

  /// [_finishDate] of a date known to be one, with its time.
  void _closeDate(int length, bool dateOnly) {
    final out = _buffer;
    final at = _length + 1;
    if (dateOnly) {
      _putMidnight(out, at);
    }
    out[at - 1] = 0x22; // "
    out[at + 10] = 0x54; // T
    out[at + 19] = 0x2E; // .
    for (var i = dateOnly || length <= 19 ? 20 : length; i < 26; i++) {
      out[at + i] = 0x30;
    }
    out[at + 26] = 0x5A; // Z
    out[at + 27] = 0x22;
    _length = at + 28;
  }

  /// Writes `T00:00:00` behind the day that starts at [at].
  static void _putMidnight(Uint8List out, int at) {
    out[at + 10] = 0x54; // T
    out[at + 11] = out[at + 12] = 0x30;
    out[at + 13] = 0x3A; // :
    out[at + 14] = out[at + 15] = 0x30;
    out[at + 16] = 0x3A;
    out[at + 17] = out[at + 18] = 0x30;
  }

  @pragma('vm:prefer-inline')
  static bool _isDigit(int byte) => byte >= 0x30 && byte <= 0x39;

  /// The number two ASCII digits write.
  @pragma('vm:prefer-inline')
  static int _readTwo(Uint8List bytes, int at) =>
      bytes[at] * 10 + bytes[at + 1] - 0x210;

  /// Writes the columns of [row] from [from] on, each with its key, by their
  /// [plan]; the column it stopped at, of which nothing is written: its value
  /// has to be made.
  int writeRow(JsonRow plan, ResultBuffer buffer, int row, int from) {
    final ways = plan._ways;
    for (var i = from; i < ways.length; i++) {
      final way = ways[i];
      if (way < JsonRow._hidden && !_writeCell(plan, way, buffer, row, i)) {
        return i;
      }
    }
    return ways.length;
  }

  /// [writeRow] for one [column], whether it shows or not; false for one it
  /// would stop at.
  bool writeCell(JsonRow plan, ResultBuffer buffer, int row, int column) =>
      _writeCell(
        plan,
        plan._ways[column] & (JsonRow._hidden - 1),
        buffer,
        row,
        column,
      );

  @pragma('vm:prefer-inline')
  bool _writeCell(
    JsonRow plan,
    int way,
    ResultBuffer buffer,
    int row,
    int column,
  ) {
    if (way == JsonRow._value) {
      return false;
    }
    final before = _length;
    writeKey(plan._keys[column]);
    final cells = buffer.cells;
    final at = 2 * (row * plan._ways.length + column);
    final start = cells[at];
    if (start < 0) {
      writeNull();
      return true;
    }
    final written = switch (way) {
      JsonRow._text => _writeTextCell(buffer, start, cells[at + 1]),
      JsonRow._number => _writeAsciiCell(buffer, row, column, quoted: false),
      JsonRow._quoted => _writeAsciiCell(buffer, row, column, quoted: true),
      _ => _writeDateCell(
        buffer,
        plan._kinds[column],
        start,
        cells[at + 1],
        dateOnly: way == JsonRow._date,
      ),
    };
    if (!written) {
      _length = before;
    }
    return written;
  }

  /// Writes a number of [buffer], or with [quoted] the text of a date; false,
  /// with nothing written, where [ResultBuffer.putAscii] gives none.
  bool _writeAsciiCell(
    ResultBuffer buffer,
    int row,
    int column, {
    required bool quoted,
  }) {
    _ensure(_dateRoom);
    if (!quoted) {
      final end = buffer.putAscii(row, column, _buffer, _length);
      if (end < 0) {
        return false;
      }
      _length = end;
      return true;
    }
    final end = buffer.putAscii(row, column, _buffer, _length + 1);
    if (end < 0) {
      return false;
    }
    _buffer[_length] = 0x22; // "
    _buffer[end] = 0x22;
    _length = end + 1;
    return true;
  }

  /// Writes the columns of [row] from [from] on with [cells], by its [plan];
  /// the column it stopped at.
  int writeCells(
    JsonCells cells,
    Uint8List plan,
    ResultBuffer buffer,
    int row,
    int from,
  ) {
    // Enough for most rows; a column that needs more makes the room itself.
    _ensure(plan.length + 512);
    final done = cells.write(
      plan,
      buffer.bytes,
      buffer.cells,
      2 * row * buffer.columns.names.length,
      from,
      _buffer,
      _length,
    );
    _length = done % JsonCells.columnUnit;
    return done ~/ JsonCells.columnUnit;
  }

  /// Writes the UTF-8 text [start] to [end] of [buffer] as a string. False, with nothing
  /// written, for bytes that are no UTF-8, and for a text that starts with a
  /// byte order mark, which its value is without.
  bool _writeTextCell(ResultBuffer buffer, int start, int end) {
    final bytes = buffer.bytes;
    var i = start;
    _ensure(end - i + 2);
    var out = _buffer;
    var at = _length;
    out[at++] = 0x22; // "
    // Eight bytes at a time as long as none of them is written otherwise than
    // it stands; the first that is, and the last few, one by one.
    final words = _words;
    while (i + 8 <= end) {
      final word = buffer.wordAt(i);
      if (!_isPlain(word)) {
        break;
      }
      words.setUint64(at, word, Endian.little);
      i += 8;
      at += 8;
    }
    for (; i < end; i++) {
      final byte = bytes[i];
      if (byte < 0x20 || byte >= 0x80 || byte == 0x22 || byte == 0x5C) {
        break;
      }
      out[at++] = byte;
    }
    if (i < end) {
      if (bytes[i] == 0xEF &&
          i == start &&
          end - i > 2 &&
          bytes[i + 1] == 0xBB &&
          bytes[i + 2] == 0xBF) {
        return false;
      }
      // Six bytes at most for one, and the quote. A new buffer takes over
      // what [_length] covers.
      final before = _length;
      _length = at;
      _ensure((end - i) * 6 + 1);
      out = _buffer;
      while (i < end) {
        final byte = bytes[i++];
        if (byte >= 0x80) {
          final more = _continuation(bytes, i, end, byte);
          if (more < 0) {
            _length = before;
            return false;
          }
          out[at++] = byte;
          for (final last = i + more; i < last; i++) {
            out[at++] = bytes[i];
          }
        } else if (byte < 0x20 || byte == 0x22 || byte == 0x5C) {
          at = _putEscape(out, at, byte);
        } else {
          out[at++] = byte;
        }
      }
    }
    out[at++] = 0x22; // "
    _length = at;
    return true;
  }

  /// Whether none of the eight bytes of [word] is a control character, a
  /// quote, a backslash or past ASCII. A byte that is one sets its top bit,
  /// and only from such a byte the subtraction borrows of the next. One past
  /// ASCII does so without being asked for: less 0x20 from 0xA0 on, and as no
  /// quote below.
  @pragma('vm:prefer-inline')
  static bool _isPlain(int word) =>
      ((word - 0x2020202020202020) |
              ((word ^ 0x2222222222222222) - 0x0101010101010101) |
              ((word ^ 0x5C5C5C5C5C5C5C5C) - 0x0101010101010101)) &
          -0x7F7F7F7F7F7F7F80 ==
      0;

  /// How many bytes from [at] on belong to the character that [first] starts,
  /// or -1 when they do not make one (Unicode, table 3-7).
  static int _continuation(Uint8List bytes, int at, int end, int first) {
    final int count;
    var lowest = 0x80;
    var highest = 0xBF;
    if (first < 0xC2 || first > 0xF4) {
      return -1;
    } else if (first < 0xE0) {
      count = 1;
    } else if (first < 0xF0) {
      count = 2;
      if (first == 0xE0) {
        lowest = 0xA0;
      } else if (first == 0xED) {
        highest = 0x9F; // The surrogates.
      }
    } else {
      count = 3;
      if (first == 0xF0) {
        lowest = 0x90;
      } else if (first == 0xF4) {
        highest = 0x8F;
      }
    }
    if (at + count > end || bytes[at] < lowest || bytes[at] > highest) {
      return -1;
    }
    for (var i = at + 1; i < at + count; i++) {
      if (bytes[i] & 0xC0 != 0x80) {
        return -1;
      }
    }
    return count;
  }

  /// Writes the instant [micros] microseconds after the epoch as `jsonDate`
  /// writes it. False, with nothing written, outside the years 0 to 9999.
  bool writeDate(int micros) {
    const day = 86400000000;
    final days = (micros - micros % day) ~/ day;
    // From -0000-01-01 up to the last day of 9999.
    if (days < -719528 || days > 2932896) {
      return false;
    }
    // The civil date of a day number: 400-year eras of 146097 days that
    // start on a March 1st.
    final shifted = days + 719468;
    final era = (shifted >= 0 ? shifted : shifted - 146096) ~/ 146097;
    final ofEra = shifted - era * 146097;
    final yearOfEra =
        (ofEra - ofEra ~/ 1460 + ofEra ~/ 36524 - ofEra ~/ 146096) ~/ 365;
    final ofYear =
        ofEra - (365 * yearOfEra + yearOfEra ~/ 4 - yearOfEra ~/ 100);
    final fromMarch = (5 * ofYear + 2) ~/ 153;
    final month = fromMarch < 10 ? fromMarch + 3 : fromMarch - 9;
    final year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0);
    _ensure(32);
    final out = _buffer;
    final at = _length;
    out[at] = 0x22; // "
    _two(out, at + 1, year ~/ 100);
    _two(out, at + 3, year % 100);
    out[at + 5] = 0x2D; // -
    _two(out, at + 6, month);
    out[at + 8] = 0x2D;
    _two(out, at + 9, ofYear - (153 * fromMarch + 2) ~/ 5 + 1);
    out[at + 11] = 0x54; // T
    var rest = micros % day;
    final fraction = rest % 1000000;
    rest = rest ~/ 1000000;
    _two(out, at + 12, rest ~/ 3600);
    out[at + 14] = 0x3A; // :
    _two(out, at + 15, rest ~/ 60 % 60);
    out[at + 17] = 0x3A;
    _two(out, at + 18, rest % 60);
    out[at + 20] = 0x2E; // .
    _two(out, at + 21, fraction ~/ 10000);
    _two(out, at + 23, fraction ~/ 100 % 100);
    _two(out, at + 25, fraction % 100);
    out[at + 27] = 0x5A; // Z
    out[at + 28] = 0x22;
    _length = at + 29;
    return true;
  }

  @pragma('vm:prefer-inline')
  static void _two(Uint8List out, int at, int value) {
    final tens = value ~/ 10;
    out[at] = 0x30 + tens;
    out[at + 1] = 0x30 + value - tens * 10;
  }

  // ---------------------------------------------------------------------------
  // The stringifier
  // ---------------------------------------------------------------------------

  /// `_JsonStringifier.writeJsonValue`: `false` when [object] is not a
  /// JSON value (or is a map with a key that is not a string).
  bool _writeJsonValue(Object? object) {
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
    if (object is JsonMembers) {
      final start = _length;
      final keys = object.keys;
      final values = object.values;
      for (var i = 0; i < keys.length; i++) {
        writeKey(keys[i]);
        _writeObject(values[i]);
      }
      closeObject(start);
      return true;
    }
    if (object is JsonNumber) {
      writeKey(object._around._before);
      _writeInt(object._number);
      writeKey(object._around._after);
      return true;
    }
    // A list before a map: an object that is both is written as a list.
    if (object is List) {
      _checkCycle(object);
      _writeList(object);
      _close();
      return true;
    }
    if (object is Map) {
      _checkCycle(object);
      final written = _writeMap(object);
      _close();
      return written;
    }
    return false;
  }

  void _writeList(List<Object?> list) {
    if (list is ColumnRows) {
      _writeRows(list.names, list.length, list.rows.elementAt);
      return;
    }
    if (list is ResultBuffer) {
      _writeRows(list.columns.names, list.length, list.values);
      return;
    }
    _writeByte(0x5B); // [
    if (list.isNotEmpty) {
      _writeObject(list[0]);
      for (var i = 1; i < list.length; i++) {
        _writeByte(0x2C); // ,
        _writeObject(list[i]);
      }
    }
    _writeByte(0x5D); // ]
  }

  // The driver owns these rows. No application code can mutate them
  // while a value is written, so no per-row snapshot is needed.
  void _writeRows(
    List<String> names,
    int length,
    List<Object?> Function(int row) cells,
  ) {
    _writeByte(0x5B); // [
    for (var i = 0; i < length; i++) {
      if (i != 0) _writeByte(0x2C); // ,
      _writeByte(0x7B); // {
      final row = cells(i);
      for (var j = 0; j < names.length; j++) {
        if (j != 0) _writeByte(0x2C); // ,
        _writeString(names[j]);
        _writeByte(0x3A); // :
        _writeObject(row[j]);
      }
      _writeByte(0x7D); // }
    }
    _writeByte(0x5D); // ]
  }

  /// Every key and value is read before anything is written, as
  /// `dart:convert` does: a key that is not a string sends the whole map to
  /// `toEncodable`, and a `toJson` that changes the map does not disturb
  /// its encoding.
  bool _writeMap(Map<Object?, Object?> map) {
    if (map.isEmpty) {
      _writeAscii('{}');
      return true;
    }
    if (map is EntryMap) {
      if (map.flat case final flat?) {
        _writeEntries(flat, map.used);
        return true;
      }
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
    _writeEntries(keyValueList, keyValueList.length);
    return true;
  }

  /// An object of the first [used] places of [entries]: a key, its value, the
  /// next key.
  void _writeEntries(List<Object?> entries, int used) {
    _writeByte(0x7B); // {
    for (var i = 0; i < used; i += 2) {
      if (i > 0) {
        _writeByte(0x2C); // ,
      }
      _writeString(entries[i]! as String);
      _writeByte(0x3A); // :
      _writeObject(entries[i + 1]);
    }
    _writeByte(0x7D); // }
  }

  /// Writes [time] as `jsonDate` gives it; false for one it takes longer
  /// for.
  bool _writeDateTime(DateTime time) {
    if (time is DatabaseDateTime) {
      _writeString(time.text);
      return true;
    }
    // Not a class of the application, whose getters are its own.
    if (time.runtimeType != DateTime) {
      return false;
    }
    _ensure(_dateRoom);
    final at = _length + 1;
    final end = ResultBuffer.putDateTime(
      time.microsecondsSinceEpoch,
      _buffer,
      at,
    );
    if (end < 0) {
      return false;
    }
    _closeDate(end - at, false);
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
          position = _putEscape(buffer, position, unit);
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

  /// Writes the escape of [unit], below 0x20, a quote or a backslash, and
  /// gives the place after it.
  static int _putEscape(Uint8List out, int at, int unit) {
    out[at++] = 0x5C; // \
    switch (unit) {
      case 0x22 || 0x5C:
        out[at++] = unit;
      case 0x08:
        out[at++] = 0x62; // b
      case 0x09:
        out[at++] = 0x74; // t
      case 0x0A:
        out[at++] = 0x6E; // n
      case 0x0C:
        out[at++] = 0x66; // f
      case 0x0D:
        out[at++] = 0x72; // r
      default:
        out[at++] = 0x75; // u
        out[at++] = 0x30;
        out[at++] = 0x30;
        out[at++] = _hexDigit(unit >> 4);
        out[at++] = _hexDigit(unit & 0xF);
    }
    return at;
  }

  /// `0-9a-f`, lower case as `dart:convert` writes.
  static int _hexDigit(int digit) => digit < 10 ? 0x30 + digit : 0x57 + digit;
}
