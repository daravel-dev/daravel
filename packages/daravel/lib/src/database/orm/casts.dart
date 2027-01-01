import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:timezone/timezone.dart' as tz;

import '../../foundation/clock.dart';
import '../../foundation/container.dart';
import '../../foundation/string_encrypter.dart';
import '../../foundation/untrusted_json.dart';
import '../../foundation/wall_clock.dart';
import '../postgres/pg_value_text.dart';
import '../postgres_infinity.dart';
import '../query_executor.dart';
import 'decimal_text.dart';

/// Attribute casting (Laravel `$casts`). [get] converts a raw database
/// value into the Dart value exposed by the model; [set] converts a Dart
/// value into what is stored.
sealed class Cast {
  /// Casts are stateless; use the constants on [Cast].
  const Cast();

  /// An `int` attribute (`'integer'`).
  static const Cast integer = IntCast();

  /// A `double` attribute (`'float'`, `'double'`).
  static const Cast decimal = DoubleCast();

  /// Laravel's `decimal:N` cast: a string with exactly [places] decimals
  /// (`"12.50"`), rounded half up without going through a double, so
  /// `toJson` writes what Laravel writes and no precision is lost.
  static Cast decimalString(int places) => DecimalStringCast(places);

  /// A `bool` attribute; `1`/`0` and `'true'`/`'false'` are read as booleans.
  static const Cast boolean = BoolCast();

  /// A `String` attribute.
  static const Cast string = StringCast();

  /// A [DateTime] attribute, written as `Y-m-d H:i:s` in UTC.
  static const Cast dateTime = DateTimeCast();

  /// A date-only [DateTime] attribute, written as `Y-m-d`.
  static const Cast date = DateCast();

  /// A JSON attribute: a map or list in Dart, JSON text in the database.
  static const Cast json = JsonCast();

  /// Laravel's `encrypted`: a text that the database holds encrypted with
  /// `APP_KEY`, as `Crypt.encryptString` writes it, so that a Laravel
  /// application with the same key reads it, and the other way round. See
  /// [EncryptedCast].
  static const Cast encrypted = EncryptedCast();

  /// Laravel's `encrypted:array`, `encrypted:json`, `encrypted:collection`
  /// and `encrypted:object`, which store the same: [json], encrypted as
  /// [encrypted].
  static const Cast encryptedJson = EncryptedCast(json: true);

  /// Laravel's `AsVector`: a vector column as a `List<double>`.
  static const Cast vector = VectorCast();

  /// Laravel's `datetime:FORMAT` and `date:FORMAT` casts: the attribute
  /// reads as a [DateTime] and `Model.toJson` writes it with the PHP
  /// `date()` [format] (`'Y-m-d H:i:s'`, `'d/m/Y'`, ...), in UTC, as
  /// Laravel 8 to 13 write a formatted timestamp
  /// (`HasAttributes::addDateAttributesToArray` serializes it to UTC before
  /// `addCastAttributesToArray` formats it). The value is stored as
  /// `Y-m-d H:i:s`, like [dateTime].
  static Cast dateTimeFormat(String format) => DateTimeFormatCast(format);

  /// A `DATETIME` (or PostgreSQL `timestamp`) column that holds the wall
  /// clock of the IANA [zone] (`'Asia/Makassar'`), as a Laravel application
  /// whose `app.timezone` is that zone writes it. A [DateTime] is written as
  /// `Y-m-d H:i:s` in [zone], with its daylight saving time; text without a
  /// zone is read in [zone] and the attribute is that instant, in UTC.
  ///
  /// A time that occurs twice (when the clocks go back) is read as PHP and
  /// Carbon read it: the offset in effect at that wall-clock time taken as
  /// UTC, which is the first occurrence west of UTC and the second at or
  /// east of it. A time the clocks skip moves forward by the gap, as in PHP
  /// (`02:30` becomes `03:30`). In the hour the clocks repeat, two
  /// instants have the same wall clock, so one of them reads back as the
  /// other: west of UTC the second as the first (an hour early), at or east
  /// of UTC the first as the second (an hour late). A column without a zone
  /// cannot tell them apart.
  ///
  /// The zone data (`package:timezone`) ends in 2037: after it a zone with
  /// daylight saving time stays on its standard time, where PHP goes on
  /// with the zone's rule, so a summer time after 2037 is an hour off from
  /// what PHP writes and reads.
  ///
  /// `Model.toJson` still writes the instant (ISO-8601 UTC); with [format]
  /// it writes the wall clock in [zone] with that PHP `date()` format, as
  /// [dateTimeFormat] does in UTC. An unknown [zone] throws an
  /// [ArgumentError] here, and so does writing a [DateTime] whose wall
  /// clock in [zone] is outside the years 1 to 9999; text outside them
  /// reads as null.
  static Cast dateTimeIn(String zone, {String? format}) {
    Clock.timeZone(zone);
    return ZonedDateTimeCast(zone, format: format);
  }

  /// A `DATE` column that holds dates of the IANA [zone]: a [DateTime] is
  /// written as its `Y-m-d` there, and a date is read as the instant its
  /// day starts in [zone], in UTC (`2026-01-15` in `Asia/Makassar` is
  /// `2026-01-14T16:00:00Z`). [format], an unknown [zone], the years and
  /// the zone data ending in 2037 as in [dateTimeIn].
  static Cast dateIn(String zone, {String? format}) {
    Clock.timeZone(zone);
    return ZonedDateCast(zone, format: format);
  }

  /// Casts a backed string column to an enum by `name`.
  static Cast enumeration<E extends Enum>(List<E> values) =>
      EnumCast<E>(values);

  /// A custom cast with explicit conversions.
  static Cast custom<T>({
    required T? Function(Object? raw) get,
    required Object? Function(T? value) set,
  }) => CustomCast<T>(get, set);

  /// The attribute value for the raw database value [raw].
  Object? get(Object? raw);

  /// The database value for the attribute [value].
  Object? set(Object? value);
}

/// Reads and writes `int` values.
final class IntCast extends Cast {
  /// The integer cast; use [Cast.integer].
  const IntCast();
  @override
  Object? get(Object? raw) => switch (raw) {
    null => null,
    int() => raw,
    num() => raw.isFinite ? raw.toInt() : 0,
    String() => _fromString(raw),
    bool() => raw ? 1 : 0,
    _ => raw,
  };

  static final RegExp _numericPrefix = RegExp(
    r'^\s*[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?',
  );

  /// PHP's `(int) $string`: the leading number, truncated, or 0. A
  /// PostgreSQL `numeric` arrives as a string with decimals.
  static int _fromString(String raw) {
    final exact = int.tryParse(raw.trim());
    if (exact != null) {
      return exact;
    }
    final prefix = _numericPrefix.stringMatch(raw)?.trim();
    final number = prefix == null ? null : double.tryParse(prefix);
    return number == null || !number.isFinite ? 0 : number.toInt();
  }

  @override
  Object? set(Object? value) => get(value);
}

/// Reads and writes `double` values.
final class DoubleCast extends Cast {
  /// The double cast; use [Cast.decimal].
  const DoubleCast();
  @override
  Object? get(Object? raw) => switch (raw) {
    null => null,
    num() => raw.toDouble(),
    String() => double.tryParse(raw),
    _ => raw,
  };
  @override
  Object? set(Object? value) => get(value);
}

/// Laravel's `decimal:<places>`: a string with exactly [places] digits after
/// the point, so money keeps its precision.
final class DecimalStringCast extends Cast {
  /// Rounds to [places] digits after the point.
  const DecimalStringCast(this.places);

  /// The digits after the decimal point.
  final int places;

  @override
  Object? get(Object? raw) {
    if (raw == null) {
      return null;
    }
    // A double close to 0 or of 22 digits is written with an exponent.
    final number = DecimalText.tryParse('$raw'.trim());
    if (number == null) {
      throw FormatException('Unable to cast value to a decimal.', raw);
    }
    return number.toFixed(places);
  }

  @override
  Object? set(Object? value) => get(value);
}

/// Reads and writes `bool` values.
final class BoolCast extends Cast {
  /// The boolean cast; use [Cast.boolean].
  const BoolCast();
  @override
  Object? get(Object? raw) => switch (raw) {
    null => null,
    bool() => raw,
    num() => raw != 0,
    '1' || 'true' || 't' => true,
    '0' || 'false' || 'f' || '' => false,
    _ => raw,
  };
  @override
  Object? set(Object? value) => switch (value) {
    null => null,
    bool() => value,
    _ => get(value),
  };
}

/// Reads and writes `String` values.
final class StringCast extends Cast {
  /// The string cast; use [Cast.string].
  const StringCast();
  @override
  Object? get(Object? raw) => raw is String? ? raw : pgValueText(raw) ?? '$raw';
  @override
  Object? set(Object? value) => get(value);
}

/// `yyyy-MM-dd HH:mm:ss` in UTC (Laravel's default date format).
String formatDateTime(DateTime value) => _LastSecond.textOf(value);

/// The second formatted last. Often the next one is the same: `created_at`
/// and `updated_at` of a row, and the rows of a busy moment.
abstract final class _LastSecond {
  static int _second = 0;
  static String _text = '';

  static String textOf(DateTime value) {
    final second =
        value.microsecondsSinceEpoch ~/ Duration.microsecondsPerSecond;
    if (second > 0 && second == _second) {
      return _text;
    }
    final text = _formatDateTime(value);
    _second = second;
    return _text = text;
  }
}

String _formatDateTime(DateTime value) {
  final utc = value.toUtc();
  final year = utc.year;
  final out = Uint8List(19);
  void two(int at, int n) {
    out[at] = 0x30 + n ~/ 10;
    out[at + 1] = 0x30 + n % 10;
  }

  two(11, utc.hour);
  out[13] = 0x3A; // :
  two(14, utc.minute);
  out[16] = 0x3A;
  two(17, utc.second);
  if (year < 0 || year > 9999) {
    return '${formatDate(utc)} ${String.fromCharCodes(out, 11)}';
  }
  two(0, year ~/ 100);
  two(2, year % 100);
  out[4] = 0x2D; // -
  two(5, utc.month);
  out[7] = 0x2D;
  two(8, utc.day);
  out[10] = 0x20;
  return String.fromCharCodes(out);
}

/// `yyyy-MM-dd`.
String formatDate(DateTime value) {
  final utc = value.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-${two(utc.day)}';
}

/// Parses ISO-8601, `yyyy-MM-dd HH:mm:ss` and epoch values as UTC.
///
/// A string is read in the forms [DateTime.parse] accepts, surrounding
/// white space aside. Text without a zone is read as UTC, the zone the
/// framework writes in; text with `Z` or an offset is the instant it
/// names. The machine's time zone plays no part, so a wall-clock time its
/// clocks skip is read as written. As with [DateTime.parse], a fraction
/// past the microsecond is cut off and a value out of range carries over
/// (`2024-02-30` is March 1st); text that is not a date, or lies outside
/// the range of [DateTime], is null.
DateTime? parseDateTime(Object? raw) => switch (raw) {
  null => null,
  DateTime() => raw,
  int() => DateTime.fromMillisecondsSinceEpoch(raw, isUtc: true),
  String() => _readSqlDate(raw) ?? _readIsoDate(raw.trim()),
  _ => null,
};

/// [parseDateTime] for an attribute that is a [DateTime], with the dates of
/// PostgreSQL that lie outside it refused ([_refuseOutside]).
@internal
DateTime? castDateTime(Object? raw) {
  final date = parseDateTime(raw);
  if (date == null) {
    _refuseOutside(raw);
  }
  return date;
}

/// Throws for PostgreSQL's `infinity` and `-infinity`, as Carbon's parse does
/// in Laravel, and for its dates past the last [DateTime] in the year 275760:
/// null would read a date that never comes, or lies before all others, as no
/// date.
void _refuseOutside(Object? raw) {
  if (raw is String && isOutsideDateTime(raw)) {
    throw FormatException(
      "A DateTime cannot hold PostgreSQL's $raw. Read the column without a "
      'date cast, as text, or with a Cast.custom.',
    );
  }
}

/// `Y-m-d`, or `Y-m-d H:i:s` (or with `T` for the space) with a fraction of
/// one to nine digits and a `Z`, both optional: the forms databases and
/// `Model.toJson` write, read digit by digit. Null for anything else,
/// including a value out of range (`2024-02-30`), for [_readIsoDate].
DateTime? _readSqlDate(String text) {
  final length = text.length;
  if (length != 10 && length < 19 ||
      text.codeUnitAt(4) != 0x2d ||
      text.codeUnitAt(7) != 0x2d) {
    return null;
  }
  final year = _digits(text, 0, 4);
  final month = _digits(text, 5, 2);
  final day = _digits(text, 8, 2);
  if (year < 0 ||
      month < 1 ||
      month > 12 ||
      day < 1 ||
      day > 28 && day > _daysInMonth(year, month)) {
    return null;
  }
  if (length == 10) {
    return DateTime.utc(year, month, day);
  }
  final separator = text.codeUnitAt(10);
  if (separator != 0x20 && separator != 0x54 ||
      text.codeUnitAt(13) != 0x3a ||
      text.codeUnitAt(16) != 0x3a) {
    return null;
  }
  final hour = _digits(text, 11, 2);
  final minute = _digits(text, 14, 2);
  final second = _digits(text, 17, 2);
  if (hour < 0 ||
      hour > 23 ||
      minute < 0 ||
      minute > 59 ||
      second < 0 ||
      second > 59) {
    return null;
  }
  var at = 19;
  var microsecond = 0;
  if (at < length && text.codeUnitAt(at) == 0x2e) {
    final start = ++at;
    // As DateTime.parse: the first six digits, the rest cut off.
    var scale = 100000;
    while (at < length && at - start < 9) {
      final digit = text.codeUnitAt(at) - 0x30;
      if (digit < 0 || digit > 9) {
        break;
      }
      microsecond += digit * scale;
      scale ~/= 10;
      at++;
    }
    if (at == start) {
      return null;
    }
  }
  if (at < length && text.codeUnitAt(at) == 0x5a) {
    at++;
  }
  if (at != length) {
    return null;
  }
  return DateTime.utc(year, month, day, hour, minute, second, 0, microsecond);
}

/// The number the [count] ASCII digits of [text] at [start] write, or -1.
int _digits(String text, int start, int count) {
  var value = 0;
  for (var at = start; at < start + count; at++) {
    final digit = text.codeUnitAt(at) - 0x30;
    if (digit < 0 || digit > 9) {
      return -1;
    }
    value = value * 10 + digit;
  }
  return value;
}

int _daysInMonth(int year, int month) => month == 2
    ? (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28)
    : const [31, 0, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1];

/// The grammar of [DateTime.parse], as the SDK writes it: a signed year
/// of four to six digits, an optional time down to a fraction of any
/// length after `.` or `,`, and `Z` or an offset after it.
final RegExp _isoDate = RegExp(
  r'^([+-]?\d{4,6})-?(\d\d)-?(\d\d)'
  r'(?:[ T](\d\d)(?::?(\d\d)(?::?(\d\d)(?:[.,](\d+))?)?)?'
  r'( ?[zZ]| ?([-+])(\d\d)(?::?(\d\d))?)?)?$',
);

/// [text] read as [DateTime.parse] reads it, with the fields of text
/// without a zone taken as UTC rather than as the machine's local time.
DateTime? _readIsoDate(String text) {
  final match = _isoDate.firstMatch(text);
  if (match == null) {
    return null;
  }
  int part(int group) => switch (match[group]) {
    null => 0,
    final digits => int.parse(digits),
  };
  var microsecond = 0;
  if (match[7] case final fraction?) {
    for (var at = 0; at < 6; at++) {
      microsecond *= 10;
      if (at < fraction.length) {
        microsecond += fraction.codeUnitAt(at) - 0x30;
      }
    }
  }
  var minute = part(5);
  if (match[9] case final sign?) {
    final offset = part(10) * 60 + part(11);
    minute += sign == '-' ? offset : -offset;
  }
  return _utcOf(
    part(1),
    part(2),
    part(3),
    part(4),
    minute,
    part(6),
    microsecond,
  );
}

/// `DateTime.utc` of these fields, or null outside the range of
/// [DateTime], where `DateTime.utc` throws or, for a year far enough out,
/// wraps round. Fields out of range carry over, as `DateTime.utc` has them.
DateTime? _utcOf(
  int year,
  int month,
  int day,
  int hour,
  int minute,
  int second,
  int microsecond,
) {
  // The other fields move a date by less than nine years (two digits of
  // months, days, hours, minutes and seconds, an offset under 100 hours).
  if (year > -271800 && year < 275700) {
    return DateTime.utc(year, month, day, hour, minute, second, 0, microsecond);
  }
  if (year < -271831 || year > 275761) {
    return null;
  }
  // Near the ends: four hundred years nearer the middle, which are 146097
  // days in every case, and back.
  final shift = year < 0 ? 400 : -400;
  final micros =
      DateTime.utc(
        year + shift,
        month,
        day,
        hour,
        minute,
        second,
        0,
        microsecond,
      ).microsecondsSinceEpoch -
      shift ~/ 400 * 146097 * Duration.microsecondsPerDay;
  return micros.abs() > _maxMicrosecondsSinceEpoch
      ? null
      : DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true);
}

/// The last microsecond [DateTime] holds, on either side of the epoch.
const int _maxMicrosecondsSinceEpoch = 8640000000000000000;

/// A date, or a date and a time, as the framework writes and reads them:
/// ISO-8601 (`2024-01-03T17:15:24.000000Z`, what `Model.toJson` gives) or
/// the SQL form (`2024-01-03 17:15:24`), with a fraction of up to nine
/// digits and, after a time, `Z` or an offset (`+07:00`, `+0700`).
final RegExp _dateString = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})'
  r'(?:[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,9}))?)?'
  r'(Z|[+-]\d{2}:?\d{2})?)?$',
);

/// The instant a date string names, for a date cast that writes it: null
/// for a string that is not of the form above, names no real date
/// (`2024-02-30`, `24:00:00`, an offset past fourteen hours) or lies
/// outside the years 1 to 9999; the cast leaves those to the database.
///
/// A string without a zone is read as UTC, one with an offset is the
/// instant it names. Nothing here reads the machine's time zone.
DateTime? _dateOfString(String raw) => switch (_readDateString(raw)) {
  null => null,
  (:final wall, :final offset) => _inRange(wall.subtract(offset ?? .zero)),
};

/// [instant], or null outside the years 1 to 9999.
DateTime? _inRange(DateTime instant) =>
    instant.year < 1 || instant.year > 9999 ? null : instant;

/// A date string of the form above as the wall-clock time it writes (its
/// fields, in a UTC [DateTime]) and the offset it names: null without a
/// zone, zero for `Z`. Null for a string that is not of that form or names
/// no real date, as [_dateOfString] says.
({DateTime wall, Duration? offset})? _readDateString(String raw) {
  final match = _dateString.firstMatch(raw.trim());
  if (match == null) {
    return null;
  }
  int part(int group) => int.parse(match.group(group) ?? '0');
  // Nanoseconds past the microsecond are dropped.
  final fraction = '${match.group(7) ?? ''}000000'.substring(0, 6);
  final wall = DateTime.utc(
    part(1),
    part(2),
    part(3),
    part(4),
    part(5),
    part(6),
    0,
    int.parse(fraction),
  );
  if (wall.year != part(1) ||
      wall.month != part(2) ||
      wall.day != part(3) ||
      wall.hour != part(4) ||
      wall.minute != part(5) ||
      wall.second != part(6) ||
      wall.year < 1) {
    return null;
  }
  final zone = match.group(8);
  if (zone == null) {
    return (wall: wall, offset: null);
  }
  if (zone == 'Z') {
    return (wall: wall, offset: Duration.zero);
  }
  final hours = int.parse(zone.substring(1, 3));
  final minutes = int.parse(zone.substring(zone.length - 2));
  if (hours > 14 || minutes > 59 || (hours == 14 && minutes > 0)) {
    return null;
  }
  final offset = Duration(hours: hours, minutes: minutes);
  return (wall: wall, offset: zone.startsWith('-') ? -offset : offset);
}

/// Reads and writes [DateTime] values in UTC.
final class DateTimeCast extends Cast {
  /// The datetime cast; use [Cast.dateTime].
  const DateTimeCast();
  @override
  Object? get(Object? raw) => castDateTime(raw);
  @override
  Object? set(Object? value) => _setDateTime(value, formatDateTime);
}

/// [value] as [DateTimeCast] writes it, with [write] in place of
/// [formatDateTime].
Object? _setDateTime(Object? value, String Function(DateTime) write) =>
    switch (value) {
      null => null,
      DateTime() => write(value),
      String() => switch (_dateOfString(value)) {
        null => value,
        final date => write(date),
      },
      _ => value,
    };

/// What [cast] writes for [value] under a model's `dateFormat` (Laravel's
/// `$dateFormat`), the PHP `date()` [format] taking the place of
/// `Y-m-d H:i:s`: [Cast.dateTime], [Cast.dateTimeFormat] and
/// [Cast.dateTimeIn] write [value] in [format], in UTC or on the wall clock
/// of their zone; any other cast writes what [Cast.set] writes.
@internal
Object? setWithDateFormat(Cast cast, Object? value, String format) =>
    switch (cast) {
      DateTimeCast() || DateTimeFormatCast() => _setDateTime(
        value,
        (date) => formatPhpDate(date, format),
      ),
      // From the instant: a format can name the offset, or be `U`.
      ZonedDateTimeCast(:final _location) && final zoned => zoned._setWith(
        value,
        (_, instant) => _formatPhpDate(instant, format, _location),
      ),
      _ => cast.set(value),
    };

/// Reads and writes dates without a time.
final class DateCast extends Cast {
  /// The date cast; use [Cast.date].
  const DateCast();
  @override
  Object? get(Object? raw) {
    final parsed = castDateTime(raw);
    return parsed == null
        ? null
        : DateTime.utc(parsed.year, parsed.month, parsed.day);
  }

  @override
  Object? set(Object? value) => switch (value) {
    null => null,
    DateTime() => formatDate(value),
    String() => switch (_dateOfString(value)) {
      null => value,
      final date => formatDate(date),
    },
    _ => value,
  };
}

/// [Cast.dateTimeFormat]: a [DateTime] attribute that `Model.toJson`
/// writes with a PHP `date()` [format].
final class DateTimeFormatCast extends Cast {
  /// A datetime written by `Model.toJson` with the PHP [format].
  const DateTimeFormatCast(this.format);

  /// The PHP `date()` format (`Y-m-d H:i:s`) applied by `Model.toJson`.
  final String format;

  @override
  Object? get(Object? raw) => castDateTime(raw);

  @override
  Object? set(Object? value) => const DateTimeCast().set(value);

  /// [value] in [format], in UTC: what `toJson` writes.
  String serialize(DateTime value) => formatPhpDate(value, format);
}

/// [instant]'s wall clock in [zone], as the fields of a UTC [DateTime].
DateTime _wallClockOf(DateTime instant, tz.Location zone) {
  final utc = instant.toUtc();
  return utc.add(zone.timeZone(utc.millisecondsSinceEpoch).offset);
}

/// A time ending in an offset of whole hours: `10:00:00+00`.
final RegExp _hoursOnly = RegExp(r':\d\d(?:\.\d+)?[+-]\d\d$');

/// [raw] read as an instant, text without a zone as the wall clock of
/// [zone]: for [ZonedDateTimeCast] and [ZonedDateCast].
DateTime? _readInZone(Object? raw, tz.Location zone) {
  switch (raw) {
    case null:
      return null;
    // A driver's date carries the text the column holds.
    case DatabaseDateTime():
      return _readInZone(raw.text, zone);
    case DateTime():
      return raw.toUtc();
    case String():
      // PostgreSQL writes a `timestamptz` offset in whole hours (`+00`);
      // a string written to the cast is read the same way.
      final text = _hoursOnly.hasMatch(raw.trim())
          ? '${raw.trim()}:00'
          : raw.trim();
      return switch (_readDateString(text)) {
        null => null,
        (:final wall, offset: null) => _inRange(instantOfWallClock(wall, zone)),
        (:final wall, :final offset?) => _inRange(wall.subtract(offset)),
      };
    default:
      return parseDateTime(raw);
  }
}

/// Writes [instant], whose wall clock in a zone is [wall].
typedef _ZonedWriter = String Function(DateTime wall, DateTime instant);

String _wallDateTime(DateTime wall, DateTime _) => formatDateTime(wall);
String _wallDate(DateTime wall, DateTime _) => formatDate(wall);

/// [instant] on the wall clock of [zone], as [write] formats it; an
/// [ArgumentError] when that falls outside the years 1 to 9999.
String _writeInZone(DateTime instant, tz.Location zone, _ZonedWriter write) {
  final wall = _wallClockOf(instant, zone);
  if (wall.year < 1 || wall.year > 9999) {
    throw ArgumentError.value(
      instant.toIso8601String(),
      'value',
      'Outside the years 1 to 9999 in ${zone.name}',
    );
  }
  return write(wall, instant);
}

/// [value] for a zoned cast to write: the instant a date string names,
/// read as [_readInZone] reads it, or [value] itself, left to the
/// database, for a string it does not read or cannot write in [zone].
Object _writeStringInZone(String value, tz.Location zone, _ZonedWriter write) {
  final instant = _readInZone(value, zone);
  if (instant == null) {
    return value;
  }
  final wall = _wallClockOf(instant, zone);
  return wall.year < 1 || wall.year > 9999 ? value : write(wall, instant);
}

/// [Cast.dateTimeIn]: a [DateTime] attribute stored as the wall clock of
/// [zone].
final class ZonedDateTimeCast extends Cast {
  /// The wall clock of the IANA [zone]; prefer [Cast.dateTimeIn], which
  /// checks the name at once.
  const ZonedDateTimeCast(this.zone, {this.format});

  /// The IANA zone of the column's wall clock (`Asia/Makassar`).
  final String zone;

  /// The PHP `date()` format `Model.toJson` writes the wall clock in, or
  /// null to write the instant as ISO-8601 UTC.
  final String? format;

  tz.Location get _location => Clock.timeZone(zone);

  @override
  Object? get(Object? raw) {
    _refuseOutside(raw);
    return _readInZone(raw, _location);
  }

  @override
  Object? set(Object? value) => _setWith(value, _wallDateTime);

  Object? _setWith(Object? value, _ZonedWriter write) => switch (value) {
    null => null,
    DateTime() => _writeInZone(value, _location, write),
    String() => _writeStringInZone(value, _location, write),
    _ => value,
  };

  /// [value] in [format], on the wall clock of [zone]: what `toJson`
  /// writes. Null without a [format].
  String? serialize(DateTime value) => switch (format) {
    null => null,
    final format => _formatPhpDate(value.toUtc(), format, _location),
  };
}

/// [Cast.dateIn]: a date attribute stored as a date of [zone].
final class ZonedDateCast extends Cast {
  /// Dates of the IANA [zone]; prefer [Cast.dateIn], which checks the name
  /// at once.
  const ZonedDateCast(this.zone, {this.format});

  /// The IANA zone the column's dates belong to (`Asia/Makassar`).
  final String zone;

  /// As [ZonedDateTimeCast.format].
  final String? format;

  tz.Location get _location => Clock.timeZone(zone);

  @override
  Object? get(Object? raw) {
    _refuseOutside(raw);
    final instant = _readInZone(raw, _location);
    if (instant == null) {
      return null;
    }
    final wall = _wallClockOf(instant, _location);
    return instantOfWallClock(
      DateTime.utc(wall.year, wall.month, wall.day),
      _location,
    );
  }

  @override
  Object? set(Object? value) => switch (value) {
    null => null,
    DateTime() => _writeInZone(value, _location, _wallDate),
    String() => _writeStringInZone(value, _location, _wallDate),
    _ => value,
  };

  /// As [ZonedDateTimeCast.serialize].
  String? serialize(DateTime value) => switch (format) {
    null => null,
    final format => _formatPhpDate(value.toUtc(), format, _location),
  };
}

const List<String> _dayNames = [
  'Monday',
  'Tuesday',
  'Wednesday',
  'Thursday',
  'Friday',
  'Saturday',
  'Sunday',
];

const List<String> _monthNames = [
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];

/// Formats [value], converted to UTC, with a PHP `date()` [format]:
/// `Y-m-d H:i:s`, `D, d M Y`, `c`, `U`, ... Every PHP token is supported,
/// `\` escapes the next character and any other character is copied.
/// Zone tokens (`e`, `T`, `O`, `P`, `p`, `Z`, `I`) describe UTC.
String formatPhpDate(DateTime value, String format) =>
    _formatPhpDate(value.toUtc(), format, null);

/// [formatPhpDate] in [zone]: the fields are the wall clock there, and the
/// zone tokens describe it (`Asia/Makassar`, `WITA`, `+08:00`, ...). UTC
/// without one.
String _formatPhpDate(DateTime instant, String format, tz.Location? zone) {
  final at = zone?.timeZone(instant.millisecondsSinceEpoch);
  final offset = at?.offset ?? Duration.zero;
  final t = instant.toUtc().add(offset);
  final out = StringBuffer();
  String pad(int n, [int width = 2]) => n.toString().padLeft(width, '0');
  final hour12 = t.hour % 12 == 0 ? 12 : t.hour % 12;
  final dayOfYear =
      DateTime.utc(
        t.year,
        t.month,
        t.day,
      ).difference(DateTime.utc(t.year)).inDays +
      1;
  // ISO-8601 week: the week of the Thursday closest to this day.
  final thursday = DateTime.utc(t.year, t.month, t.day + 4 - t.weekday);
  final isoWeek =
      thursday.difference(DateTime.utc(thursday.year)).inDays ~/ 7 + 1;
  String year(int y) => y < 0 ? '-${pad(-y, 4)}' : pad(y, 4);

  for (var i = 0; i < format.length; i++) {
    final c = format[i];
    switch (c) {
      case r'\':
        if (i + 1 < format.length) {
          out.write(format[++i]);
        }
      case 'd':
        out.write(pad(t.day));
      case 'D':
        out.write(_dayNames[t.weekday - 1].substring(0, 3));
      case 'j':
        out.write(t.day);
      case 'l':
        out.write(_dayNames[t.weekday - 1]);
      case 'N':
        out.write(t.weekday);
      case 'S':
        out.write(_ordinalSuffix(t.day));
      case 'w':
        out.write(t.weekday % 7);
      case 'z':
        out.write(dayOfYear - 1);
      case 'W':
        out.write(pad(isoWeek));
      case 'F':
        out.write(_monthNames[t.month - 1]);
      case 'm':
        out.write(pad(t.month));
      case 'M':
        out.write(_monthNames[t.month - 1].substring(0, 3));
      case 'n':
        out.write(t.month);
      case 't':
        out.write(DateTime.utc(t.year, t.month + 1, 0).day);
      case 'L':
        out.write(DateTime.utc(t.year, 2, 29).month == 2 ? 1 : 0);
      case 'o':
        out.write(year(thursday.year));
      case 'Y':
        out.write(year(t.year));
      case 'y':
        out.write(pad(t.year % 100));
      case 'a':
        out.write(t.hour < 12 ? 'am' : 'pm');
      case 'A':
        out.write(t.hour < 12 ? 'AM' : 'PM');
      case 'B':
        // Swatch time is the same everywhere: from the instant, at UTC+1.
        final u = instant.toUtc();
        final beat =
            ((u.hour * 3600 + u.minute * 60 + u.second + 3600) / 86.4).floor() %
            1000;
        out.write(pad(beat, 3));
      case 'g':
        out.write(hour12);
      case 'G':
        out.write(t.hour);
      case 'h':
        out.write(pad(hour12));
      case 'H':
        out.write(pad(t.hour));
      case 'i':
        out.write(pad(t.minute));
      case 's':
        out.write(pad(t.second));
      case 'u':
        out.write(pad(t.millisecond * 1000 + t.microsecond, 6));
      case 'v':
        out.write(pad(t.millisecond, 3));
      case 'e':
        out.write(zone?.name ?? 'UTC');
      case 'T':
        out.write(at?.abbreviation ?? 'UTC');
      case 'I':
        out.write(at != null && at.isDst ? 1 : 0);
      case 'Z':
        out.write(offset.inSeconds);
      case 'O':
        out.write(_phpOffset(offset, ''));
      case 'P':
        out.write(_phpOffset(offset, ':'));
      case 'p':
        // PHP writes Z only for UTC itself, not for London in winter.
        out.write(
          offset == Duration.zero && (at == null || at.abbreviation == 'UTC')
              ? 'Z'
              : _phpOffset(offset, ':'),
        );
      case 'c':
        out.write(_formatPhpDate(instant, r'Y-m-d\TH:i:sP', zone));
      case 'r':
        out.write(_formatPhpDate(instant, 'D, d M Y H:i:s O', zone));
      case 'U':
        out.write((instant.millisecondsSinceEpoch / 1000).floor());
      default:
        out.write(c);
    }
  }
  return out.toString();
}

/// [offset] as PHP's `O` (`+0800`) or, with the [separator] `:`, `P`.
String _phpOffset(Duration offset, String separator) {
  final minutes = offset.inMinutes.abs();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${offset.isNegative ? '-' : '+'}'
      '${two(minutes ~/ 60)}$separator${two(minutes % 60)}';
}

String _ordinalSuffix(int day) {
  if (day >= 11 && day <= 13) {
    return 'th';
  }
  return switch (day % 10) {
    1 => 'st',
    2 => 'nd',
    3 => 'rd',
    _ => 'th',
  };
}

/// A list of doubles stored as a vector (`pgvector`, MariaDB `VECTOR`), or
/// as JSON text on SQLite.
final class VectorCast extends Cast {
  /// The vector cast; use [Cast.vector].
  const VectorCast();

  @override
  Object? get(Object? raw) => switch (raw) {
    null => null,
    // MariaDB answers with little-endian float32 bytes.
    final Uint8List bytes => _littleEndian(bytes),
    String() => [
      for (final value in jsonDecode(raw) as List<Object?>)
        (value! as num).toDouble(),
    ],
    final List<Object?> values => [
      for (final value in values) (value! as num).toDouble(),
    ],
    // The driver cannot name an extension's type: its OID differs per database.
    final pg.UndecodedBytes bytes when bytes.isBinary => _binary(bytes.bytes),
    final pg.UndecodedBytes text => get(text.asString),
    _ => throw ArgumentError.value(raw, 'raw', 'Not a vector'),
  };

  /// [set] for a connection. MariaDB takes the bytes it stores: that needs no
  /// `vec_fromtext`, which a bound value cannot call.
  Object? setFor(Object? value, SqlDialect dialect) {
    final stored = set(value);
    if (dialect != .mariadb || stored is! String) {
      return stored;
    }
    final numbers = (jsonDecode(stored) as List<Object?>).cast<num>();
    final bytes = ByteData(numbers.length * 4);
    for (var i = 0; i < numbers.length; i++) {
      bytes.setFloat32(i * 4, numbers[i].toDouble(), Endian.little);
    }
    return bytes.buffer.asUint8List();
  }

  static List<double> _littleEndian(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    return [
      for (var i = 0; i < data.lengthInBytes ~/ 4; i++)
        _shortest(data.getFloat32(i * 4, Endian.little)),
    ];
  }

  /// pgvector's binary form: dimensions, a reserved field, then floats.
  static List<double> _binary(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    return [
      for (var i = 0; i < data.getUint16(0); i++)
        _shortest(data.getFloat32(4 + i * 4)),
    ];
  }

  /// The shortest decimal that is this `float4`, which is what pgvector prints
  /// and Laravel reads: 0.9, not 0.8999999761581421.
  static double _shortest(double value) {
    final float = Float32List(1);
    for (var digits = 1; digits < 9; digits++) {
      final candidate = double.parse(value.toStringAsPrecision(digits));
      float[0] = candidate;
      if (float[0] == value) {
        return candidate;
      }
    }
    return value;
  }

  @override
  Object? set(Object? value) => switch (value) {
    null => null,
    final Iterable<num> values => jsonEncode([
      for (final item in values) item.toDouble(),
    ]),
    _ => throw ArgumentError.value(
      value,
      'value',
      'Expected a list of numbers',
    ),
  };
}

/// Reads JSON text into maps and lists, and writes them back as JSON.
final class JsonCast extends Cast {
  /// The JSON cast; use [Cast.json].
  const JsonCast();
  @override
  Object? get(Object? raw) => switch (raw) {
    null => null,
    String() => raw.isEmpty ? null : _decoded(raw),
    _ => raw,
  };

  /// [text] decoded. PostgreSQL gives a string held in a `json` or `jsonb`
  /// column decoded already, so what is no JSON is that string.
  static Object? _decoded(String text) {
    try {
      return jsonDecode(text);
    } on FormatException {
      return text;
    }
  }

  /// A string is kept when it is JSON text (`'[1,2]'`) and encoded as a
  /// JSON string otherwise (`'hello'` is stored as `"hello"`, as Laravel
  /// stores every string), so what is stored always reads back. The empty
  /// string stays empty, which reads as null.
  @override
  Object? set(Object? value) => switch (value) {
    null => null,
    String() => value.isEmpty || _isJson(value) ? value : jsonEncode(value),
    _ => jsonEncode(value),
  };

  static bool _isJson(String text) {
    try {
      decodeUntrustedJsonText(text);
      return true;
    } on FormatException {
      return false;
    }
  }
}

/// A text, or JSON, that is encrypted in the database.
///
/// The model holds what is stored, and decrypts it each time the attribute is
/// read: a value that cannot be decrypted throws a `DecryptException` there,
/// and in `toJson`, not when the row is loaded. Null is not encrypted. The
/// column has to be a `text`: 200 bytes and more for a short value.
///
/// The [StringEncrypter] of the container does the work: the `Encrypter` of
/// the application.
final class EncryptedCast extends Cast {
  /// The encrypted cast; use [Cast.encrypted] or [Cast.encryptedJson].
  const EncryptedCast({this.json = false});

  /// Whether the text is JSON, read and written as [Cast.json] does.
  final bool json;

  static StringEncrypter get _encrypter =>
      Container.current.make<StringEncrypter>();

  /// Whether a value set again has to be saved, for the key of now.
  @internal
  bool get writesAnew => _encrypter.hasPreviousKeys;

  @override
  Object? get(Object? raw) {
    if (raw == null) {
      return null;
    }
    final text = _encrypter.decryptStringSync('$raw');
    return json ? Cast.json.get(text) : text;
  }

  /// [raw] with [value] at [path] of the JSON it holds, encrypted again, as
  /// Laravel's `fillJsonAttribute`: `->` and `.` part the keys, and what is
  /// no map or list on the way is replaced. Null when the whole value is
  /// text or a number, which has no keys.
  @internal
  Object? setPath(Object? raw, String path, Object? value) {
    final held = raw == null
        ? null
        : Cast.json.get(_encrypter.decryptStringSync('$raw'));
    if (held is! Map && held is! List && held != null) {
      return null;
    }
    final keys = path.replaceAll('->', '.').split('.');
    return _encrypter.encryptStringSync(
      jsonEncode(_withValue(held, keys, value)),
    );
  }

  /// [held] with [value] at [keys]. A list stays one while its keys go on
  /// from 0, as PHP encodes an array.
  static Object? _withValue(Object? held, List<String> keys, Object? value) {
    if (keys.isEmpty) {
      return value;
    }
    final [key, ...rest] = keys;
    if (held is Map) {
      return {...held, key: _withValue(held[key], rest, value)};
    }
    final list = held is List ? held : const <Object?>[];
    final index = int.tryParse(key);
    if (index != null && '$index' == key && index >= 0) {
      if (index < list.length) {
        return [...list]..[index] = _withValue(list[index], rest, value);
      }
      if (index == list.length) {
        return [...list, _withValue(null, rest, value)];
      }
    }
    return {
      for (final (i, item) in list.indexed) '$i': item,
      key: _withValue(null, rest, value),
    };
  }

  @override
  Object? set(Object? value) => switch (json ? Cast.json.set(value) : value) {
    null => null,
    final String text => _encrypter.encryptStringSync(text),
    final int number => _encrypter.encryptStringSync('$number'),
    // Without the value: it is a secret.
    final other => throw ArgumentError(
      'Cast.encrypted takes a String, not a ${other.runtimeType}; a map or '
      'a list needs Cast.encryptedJson.',
    ),
  };
}

/// A Dart enum stored by its `name`: `EnumCast(Status.values)`. An unknown
/// stored name reads as null.
final class EnumCast<E extends Enum> extends Cast {
  /// Reads names from [values].
  const EnumCast(this.values);

  /// The enum's values, usually `MyEnum.values`.
  final List<E> values;
  @override
  Object? get(Object? raw) {
    if (raw == null || raw is E) {
      return raw;
    }
    // An enum of PostgreSQL's own arrives in bytes.
    final name = pgValueText(raw) ?? '$raw';
    for (final value in values) {
      if (value.name == name) {
        return value;
      }
    }
    return null;
  }

  /// The name of an enum value. A text that is no name of [values] is an
  /// [ArgumentError], as it is a `ValueError` in Laravel: it would be stored,
  /// and read as null from then on.
  @override
  Object? set(Object? value) {
    if (value is E) {
      return value.name;
    }
    final name = value is Enum ? value.name : value;
    if (name is String && !values.any((known) => known.name == name)) {
      throw ArgumentError.value(
        name,
        'value',
        'not one of $E: ${values.map((known) => known.name).join(', ')}',
      );
    }
    return name;
  }
}

/// A cast with your own conversion: [CustomCast.new] takes a function
/// reading the raw value and one writing the attribute.
final class CustomCast<T> extends Cast {
  /// Reads with the first function and writes with the second.
  const CustomCast(this._get, this._set);
  final T? Function(Object? raw) _get;
  final Object? Function(T? value) _set;
  @override
  Object? get(Object? raw) => _get(raw);
  @override
  Object? set(Object? value) => _set(value as T?);
}
