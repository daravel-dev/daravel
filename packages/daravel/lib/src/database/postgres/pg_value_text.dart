import 'dart:typed_data';

import 'package:postgres/postgres.dart' as pg;

import '../../foundation/clock.dart';
import '../postgres_infinity.dart';

/// The text PostgreSQL shows for a [value] that the driver reads as an object
/// of its own, which is what PDO gives: a `time` (`03:04:05.12`), an
/// `interval` (`1 day 02:03:04`), a range (`[1,5)`), a `point` (`(1,2)`) or
/// another shape, a `tsvector`; and for one that it leaves in bytes, when they
/// say it: a `timetz`, a `bit`, an `xml`, a `numrange`, a multirange, an enum.
/// Null for any other [value], a `money` too: its bytes do not say how many
/// decimals the server's `lc_monetary` has.
String? pgValueText(Object? value) => switch (value) {
  pg.Time(:final microseconds) => _clock(microseconds),
  pg.Interval() => _interval(value),
  pg.IntRange() => _range(value, (bound) => '$bound'),
  pg.DateRange() => _range(value, (bound) => _dateText(bound, _date)),
  pg.DateTimeRange() => _range(
    value,
    (bound) => _dateText(
      bound,
      zonedRanges[value] ?? false ? _timestamptz : _timestamp,
    ),
  ),
  pg.Point() => _point(value),
  pg.Line(:final a, :final b, :final c) =>
    '{${_float(a)},${_float(b)},${_float(c)}}',
  pg.LineSegment(:final p1, :final p2) => '[${_point(p1)},${_point(p2)}]',
  pg.Box(:final p1, :final p2) => '${_point(p1)},${_point(p2)}',
  pg.Path(:final points, open: true) => '[${points.map(_point).join(',')}]',
  // Also a closed path, which is a pg.Polygon.
  pg.Polygon(:final points) => '(${points.map(_point).join(',')})',
  pg.Circle(:final center, :final radius) =>
    '<${_point(center)},${_float(radius)}>',
  pg.TsVector(:final words) => words.map(_lexeme).join(' '),
  // The same query, though PostgreSQL writes `( 'a' | 'b' )` and `<->`.
  pg.TsQuery() => '$value',
  pg.UndecodedBytes() => _undecoded(value),
  _ => null,
};

const int _int4 = 23, _int8 = 20, _numeric = 1700;
const int _date = 1082, _timestamp = 1114, _timestamptz = 1184;

/// The first number of a type that is not PostgreSQL's own.
const int _firstOther = 16384;

/// The text of [value], bytes the driver does not read, or null.
String? _undecoded(pg.UndecodedBytes value) {
  if (!value.isBinary) {
    return value.asString;
  }
  final bytes = value.bytes;
  final data = ByteData.sublistView(bytes);
  return switch (value.typeOid) {
    142 => value.asString, // xml
    18 => bytes.first == 0 ? '' : String.fromCharCode(bytes.first), // "char"
    1266 => _clock(data.getInt64(0)) + _zone(data.getInt32(8)), // timetz
    1560 || 1562 => [
      for (var i = 0; i < data.getInt32(0); i++)
        bytes[4 + i ~/ 8] >> 7 - i % 8 & 1,
    ].join(), // bit, varbit
    3220 => '${pg.LSN(data.getInt64(0))}', // pg_lsn
    3906 => _rangeOf(bytes, _numeric), // numrange
    4451 => _multirangeOf(bytes, _int4),
    4536 => _multirangeOf(bytes, _int8),
    4532 => _multirangeOf(bytes, _numeric),
    4533 => _multirangeOf(bytes, _timestamp),
    4534 => _multirangeOf(bytes, _timestamptz),
    4535 => _multirangeOf(bytes, _date),
    >= _firstOther => _plainText(value),
    _ => null,
  };
}

/// The text of a type that was made in the database, which is what an enum
/// and a `citext` send; null when its bytes are no text.
String? _plainText(pg.UndecodedBytes value) {
  if (value.bytes.any(
    (byte) => byte < 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D,
  )) {
    return null;
  }
  try {
    return value.asString;
  } on FormatException {
    return null;
  }
}

String _range<T extends Object>(pg.Range<T> range, String Function(T) text) {
  final (lower, upper, bounds) = (range.lower, range.upper, range.bounds);
  if (lower != null &&
      lower == upper &&
      (bounds.lower == .exclusive || bounds.upper == .exclusive)) {
    return 'empty';
  }
  return '${bounds.lower == .inclusive ? '[' : '('}'
      '${lower == null ? '' : _quoted(text(lower))},'
      '${upper == null ? '' : _quoted(text(upper))}'
      '${bounds.upper == .inclusive ? ']' : ')'}';
}

/// A bound as a range has it: in quotes when it holds a blank.
String _quoted(String bound) => bound.contains(' ') ? '"$bound"' : bound;

/// The range in [bytes], of elements of the type [oid]: a byte of flags, then
/// each bound that is there as its length and its bytes.
String _rangeOf(Uint8List bytes, int oid) {
  final data = ByteData.sublistView(bytes);
  final flags = bytes[0];
  if (flags & 0x01 != 0) {
    return 'empty';
  }
  var at = 1;
  String bound({required bool open}) {
    if (open) {
      return '';
    }
    final length = data.getInt32(at);
    at += 4 + length;
    return _quoted(
      _element(Uint8List.sublistView(bytes, at - length, at), oid),
    );
  }

  final lower = bound(open: flags & 0x08 != 0);
  final upper = bound(open: flags & 0x10 != 0);
  return '${flags & 0x02 != 0 ? '[' : '('}$lower,'
      '$upper${flags & 0x04 != 0 ? ']' : ')'}';
}

/// The multirange in [bytes]: how many ranges there are, then each as its
/// length and its bytes.
String _multirangeOf(Uint8List bytes, int oid) {
  final data = ByteData.sublistView(bytes);
  final ranges = <String>[];
  for (var at = 4, i = 0; i < data.getInt32(0); i++) {
    final length = data.getInt32(at);
    at += 4 + length;
    ranges.add(_rangeOf(Uint8List.sublistView(bytes, at - length, at), oid));
  }
  return '{${ranges.join(',')}}';
}

String _element(Uint8List bytes, int oid) {
  final data = ByteData.sublistView(bytes);
  return switch (oid) {
    _int4 => '${data.getInt32(0)}',
    _int8 => '${data.getInt64(0)}',
    _numeric =>
      '${postgresTypes.decode(pg.EncodedValue.binary(bytes, typeOid: oid), _codecs)}',
    _date => _farText(data.getInt32(0), oid),
    _ => _farText(data.getInt64(0), oid),
  };
}

final pg.CodecContext _codecs = pg.CodecContext.withDefaults(
  typeRegistry: postgresTypes,
);

/// [date] as the text of the type [oid].
String _dateText(DateTime date, int oid) {
  final micros =
      date.microsecondsSinceEpoch - DateTime.utc(2000).microsecondsSinceEpoch;
  return _farText(
    oid == _date ? micros ~/ Duration.microsecondsPerDay : micros,
    oid,
  );
}

/// The days of a `date` or the microseconds of a timestamp, since 2000.
String _farText(int value, int oid) =>
    switch (farDate(value, isDate: oid == _date, zoned: oid == _timestamptz)) {
      DatabaseDateTime(:final text) => text,
      final text => '$text',
    };

String _point(pg.Point point) =>
    '(${_float(point.latitude)},${_float(point.longitude)})';

/// As `float8out` of PostgreSQL writes [number]: the fewest digits that say
/// it, with an exponent below 0.0001 and from 1e+15 on.
String _float(double number) {
  if (number == 0) {
    return number.isNegative ? '-0' : '0';
  }
  if (!number.isFinite) {
    return '$number';
  }
  final [digits, exponent] = number.toStringAsExponential().split('e');
  final power = int.parse(exponent);
  if (power < -4 || power >= 15) {
    return '${digits}e${power < 0 ? '-' : '+'}'
        '${power.abs().toString().padLeft(2, '0')}';
  }
  final text = '$number';
  return text.endsWith('.0') ? text.substring(0, text.length - 2) : text;
}

/// A word of a `tsvector`, `'cat':2A,3`.
String _lexeme(pg.TsWord word) {
  final text = word.text.replaceAll(r'\', r'\\').replaceAll("'", "''");
  final positions = word.positions ?? const [];
  return positions.isEmpty ? "'$text'" : "'$text':${positions.join(',')}";
}

/// `+07`, `-05:30` for the [seconds] a zone lies west of UTC.
String _zone(int seconds) {
  String two(int number) => number.toString().padLeft(2, '0');
  final all = seconds.abs();
  final (hours, minutes, rest) = (all ~/ 3600, all ~/ 60 % 60, all % 60);
  return '${seconds <= 0 ? '+' : '-'}${two(hours)}'
      '${minutes != 0 || rest != 0 ? ':${two(minutes)}' : ''}'
      '${rest != 0 ? ':${two(rest)}' : ''}';
}

/// `HH:mm:ss`, with the fraction of a second there is.
String _clock(int microseconds) {
  String two(int number) => number.toString().padLeft(2, '0');
  final seconds = microseconds ~/ Duration.microsecondsPerSecond;
  final fraction = microseconds % Duration.microsecondsPerSecond;
  final text =
      '${two(seconds ~/ 3600)}:${two(seconds ~/ 60 % 60)}:${two(seconds % 60)}';
  return fraction == 0
      ? text
      : '$text.${fraction.toString().padLeft(6, '0').replaceFirst(RegExp(r'0+$'), '')}';
}

/// As `EncodeInterval` of PostgreSQL writes the style `postgres`: a part after
/// a negative one has its sign, a `+` too.
String _interval(pg.Interval value) {
  final parts = <String>[];
  var isAfterMinus = false;
  void part(int number, String unit) {
    if (number != 0) {
      final plus = isAfterMinus && number > 0 ? '+' : '';
      parts.add('$plus$number $unit${number == 1 ? '' : 's'}');
      isAfterMinus = number < 0;
    }
  }

  part(value.months ~/ 12, 'year');
  part(value.months.remainder(12), 'mon');
  part(value.days, 'day');
  final time = value.microseconds;
  if (time != 0 || parts.isEmpty) {
    final sign = time < 0
        ? '-'
        : isAfterMinus
        ? '+'
        : '';
    parts.add('$sign${_clock(time.abs())}');
  }
  return parts.join(' ');
}
