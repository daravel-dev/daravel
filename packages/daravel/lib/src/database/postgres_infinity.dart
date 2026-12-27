import 'dart:async';
import 'dart:typed_data';

import 'package:postgres/postgres.dart' as pg;

import '../foundation/clock.dart';

const int _date = 1082, _timestamp = 1114, _timestamptz = 1184;

/// The types of a driver connection: those of `package:postgres`, with dates
/// that a [DateTime] cannot hold read as PostgreSQL's text.
///
/// These are `infinity` and `-infinity`, and the finite dates past September
/// 275760: a `date` goes on to the year 5874897, a `timestamp` to 294276.
/// `package:postgres` gives the infinities undecoded, reads a far `date` as
/// another year, and closes the connection for a far `timestamp`.
final pg.TypeRegistry postgresTypes = pg.TypeRegistry(
  codecs: const {
    _date: _DateCodec(_date),
    _timestamp: _DateCodec(_timestamp),
    _timestamptz: _DateCodec(_timestamptz),
    1182: _DateArrayCodec(_date),
    1115: _DateArrayCodec(_timestamp),
    1185: _DateArrayCodec(_timestamptz),
    3912: _DateRangeCodec(_date), // daterange
    3908: _DateRangeCodec(_timestamp), // tsrange
    3910: _DateRangeCodec(_timestamptz), // tstzrange
  },
);

/// The types of `package:postgres` itself.
final pg.TypeRegistry _builtIn = pg.TypeRegistry();

const int _microsPerDay = 24 * 3600 * 1000000;

/// 2000-01-01, from which PostgreSQL counts, in microseconds since 1970.
const int _epoch = 10957 * _microsPerDay;

/// The last [DateTime], 275760-09-13, counted from [_epoch]. The first one
/// lies before the first date of PostgreSQL, 4714 BC.
const int _lastMicros = 8640000000000000000 - _epoch;
const int _lastDay = 100000000 - 10957;

/// The value of a `date` (its days, in four bytes), `timestamp` or
/// `timestamptz` (microseconds, in eight) at [at].
int _valueAt(ByteData data, int at, int length) =>
    length == 4 ? data.getInt32(at) : data.getInt64(at);

/// Whether a [DateTime] can hold [value], of [length] bytes.
bool _fits(int value, int length) => length == 4
    ? value <= _lastDay && value != -0x80000000
    : value <= _lastMicros && value != -0x8000000000000000;

DateTime _dateTime(int value, int length) =>
    DateTime.fromMicrosecondsSinceEpoch(
      _epoch + (length == 4 ? value * _microsPerDay : value),
      isUtc: true,
    );

/// [value] as PostgreSQL prints it for the type [oid], whether a [DateTime]
/// can hold it or not: `5874897-01-01`, `294276-01-01 00:00:00+00`,
/// `0044-03-15 BC`, `infinity`.
String _textOf(int value, int length, int oid) {
  if (!_fits(value, length)) {
    if (value == (length == 4 ? 0x7FFFFFFF : 0x7FFFFFFFFFFFFFFF)) {
      return 'infinity';
    }
    if (value < 0) {
      return '-infinity';
    }
  }
  final micros = length == 4 ? 0 : value % _microsPerDay;
  final day = length == 4 ? value : (value - micros) ~/ _microsPerDay;
  // The calendar repeats every 400 years, which are 146097 days: the date is
  // that of a year from 2000 to 2399.
  const cycle = 146097;
  final date = DateTime.utc(2000, 1, 1 + day % cycle);
  final year = date.year + (day - day % cycle) ~/ cycle * 400;
  String digits(int value, [int width = 2]) =>
      value.toString().padLeft(width, '0');
  final text = StringBuffer(digits(year > 0 ? year : 1 - year, 4))
    ..write('-${digits(date.month)}-${digits(date.day)}');
  if (oid != _date) {
    final seconds = micros ~/ 1000000;
    text.write(
      ' ${digits(seconds ~/ 3600)}:${digits(seconds ~/ 60 % 60)}'
      ':${digits(seconds % 60)}',
    );
    if (micros % 1000000 case final fraction when fraction != 0) {
      text.write('.${digits(fraction, 6).replaceFirst(RegExp(r'0+$'), '')}');
    }
    if (oid == _timestamptz) {
      text.write('+00');
    }
  }
  if (year <= 0) {
    text.write(' BC');
  }
  return text.toString();
}

/// A date of any year as a row has it: [value] is that of a `date`
/// ([isDate], in days) or of a timestamp (in microseconds, [zoned] with a time
/// zone), counted from 2000-01-01. A [DatabaseDateTime], or its text when no
/// [DateTime] can hold it.
Object farDate(int value, {required bool isDate, required bool zoned}) {
  final length = isDate ? 4 : 8;
  final oid = isDate
      ? _date
      : zoned
      ? _timestamptz
      : _timestamp;
  final text = _textOf(value, length, oid);
  return _fits(value, length)
      ? DatabaseDateTime(_dateTime(value, length), text)
      : text;
}

/// Whether [text] is a date of [postgresTypes] that no [DateTime] can hold:
/// `infinity`, `-infinity`, or one from the year 275760 on. The part of that
/// year which a [DateTime] holds is never read as text.
bool isOutsideDateTime(String text) =>
    text == 'infinity' ||
    text == '-infinity' ||
    switch (_farDate.firstMatch(text)?.group(1)) {
      final year? => int.parse(year) >= 275760,
      null => false,
    };

final RegExp _farDate = RegExp(r'^(\d{6,7})-\d\d-\d\d(?: |$)');

/// [date] as a parameter, in UTC: the ISO 8601 text that every date type of
/// PostgreSQL reads and a text type keeps, `2024-07-01T17:30:00.000Z`, with
/// `BC` for a year before 1 and no sign for one of six digits.
///
/// It is the text `package:postgres` writes, which puts quotes around it when
/// it is not in a list.
String dateParameter(DateTime date) {
  final utc = date.isUtc && date.runtimeType == DateTime
      ? date
      : DateTime.fromMicrosecondsSinceEpoch(
          date.microsecondsSinceEpoch,
          isUtc: true,
        );
  final text = utc.toIso8601String();
  if (utc.year < 1) {
    final year = '${1 - utc.year}'.padLeft(4, '0');
    return '$year${text.substring(text.indexOf('-', 1))} BC';
  }
  return text.startsWith('+') ? text.substring(1) : text;
}

/// Reads a date type; every value written is left to the package.
abstract base class _Codec implements pg.Codec {
  const _Codec(this._element);

  /// The date type read, or that of the elements or bounds.
  final int _element;

  @override
  FutureOr<pg.EncodedValue?> encode(
    pg.TypedValue input,
    pg.CodecContext context,
  ) => _builtIn.encode(input, context);

  @override
  FutureOr<Object?> decode(pg.EncodedValue input, pg.CodecContext context) {
    final bytes = input.bytes;
    if (bytes == null || !input.isBinary) {
      return _builtIn.decode(input, context);
    }
    return read(ByteData.sublistView(bytes)) ?? _builtIn.decode(input, context);
  }

  /// The value of [data], null to leave it to the package.
  Object? read(ByteData data);
}

/// A single date: the [DateTime], or its text.
final class _DateCodec extends _Codec {
  const _DateCodec(super._element);

  @override
  Object? read(ByteData data) => _dateOrText(data, 0, data.lengthInBytes);
}

extension on _Codec {
  Object _dateOrText(ByteData data, int at, int length) {
    final value = _valueAt(data, at, length);
    return _fits(value, length)
        ? _dateTime(value, length)
        : _textOf(value, length, _element);
  }
}

/// An array with an element that no [DateTime] can hold, which is its text
/// beside the [DateTime]s of the others.
final class _DateArrayCodec extends _Codec {
  const _DateArrayCodec(super._element);

  @override
  Object? read(ByteData data) {
    if (!_holdsText(data)) {
      return null;
    }
    final dimensions = data.getInt32(0);
    var at = _firstElement(dimensions);
    Object? readFrom(int dimension) {
      if (dimension < dimensions) {
        // Its size, and its lower bound, which a Dart list does not have.
        final size = data.getInt32(12 + 8 * dimension);
        return [for (var i = 0; i < size; i++) readFrom(dimension + 1)];
      }
      final length = data.getInt32(at);
      at += 4;
      if (length < 0) {
        return null;
      }
      final element = _dateOrText(data, at, length);
      at += length;
      return element;
    }

    return readFrom(0);
  }

  /// Where the elements of an array start: after the number of dimensions,
  /// the null flag, the element type, and a size and lower bound for each
  /// dimension. An element is its length (-1 for NULL) and its bytes.
  static int _firstElement(int dimensions) => 12 + 8 * dimensions;

  static bool _holdsText(ByteData data) {
    var at = _firstElement(data.getInt32(0));
    while (at < data.lengthInBytes) {
      final length = data.getInt32(at);
      at += 4;
      if (length > 0) {
        if (!_fits(_valueAt(data, at, length), length)) {
          return true;
        }
        at += length;
      }
    }
    return false;
  }
}

/// The [pg.DateTimeRange]s that were read from a `tstzrange`, which they do
/// not say themselves, not from a `tsrange`.
final Expando<bool> zonedRanges = Expando('tstzrange');

/// A range with a bound that no [DateTime] can hold: the text of the whole
/// range, `["2024-01-01 00:00:00",infinity)`, since a `DateRange` of
/// `package:postgres` takes only dates.
final class _DateRangeCodec extends _Codec {
  const _DateRangeCodec(super._element);

  @override
  FutureOr<Object?> decode(pg.EncodedValue input, pg.CodecContext context) {
    final value = super.decode(input, context);
    if (value is pg.DateTimeRange && _element == _timestamptz) {
      zonedRanges[value] = true;
    }
    return value;
  }

  // The flags in the first byte. A bound that is there follows as its length
  // and its bytes, the lower one first.
  static const int _empty = 0x01;
  static const int _lowerInclusive = 0x02, _upperInclusive = 0x04;
  static const int _lowerOpen = 0x08, _upperOpen = 0x10;

  @override
  Object? read(ByteData data) {
    final flags = data.getUint8(0);
    if (flags & _empty != 0) {
      return null;
    }
    var at = 1;
    var fits = true;
    String bound({required bool open}) {
      if (open) {
        return '';
      }
      final length = data.getInt32(at);
      final value = _valueAt(data, at + 4, length);
      at += 4 + length;
      fits &= _fits(value, length);
      final text = _textOf(value, length, _element);
      return text.contains(' ') ? '"$text"' : text;
    }

    final lower = bound(open: flags & _lowerOpen != 0);
    final upper = bound(open: flags & _upperOpen != 0);
    return fits
        ? null
        : '${flags & _lowerInclusive != 0 ? '[' : '('}$lower,'
              '$upper${flags & _upperInclusive != 0 ? ']' : ')'}';
  }
}
