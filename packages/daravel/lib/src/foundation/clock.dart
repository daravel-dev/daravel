import 'dart:typed_data';

import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

/// The framework's source of "now" (BLUEPRINT_V2 §7.11).
///
/// Domain time — model timestamps, token and JWT expiry, cache TTLs, rate
/// limit windows, delayed jobs, schedules, signed URLs — reads [Clock.now],
/// so tests can freeze or travel through time (Laravel `travel()` /
/// `Carbon::setTestNow()`). Wall-clock concerns (timeouts, polling
/// deadlines, log timestamps) keep using `DateTime.now()`.
abstract final class Clock {
  static DateTime? _frozen;

  /// The current time (frozen when faked).
  static DateTime now() => _frozen ?? DateTime.now();

  /// The current time in UTC.
  static DateTime nowUtc() => now().toUtc();

  /// Laravel's `now('Asia/Makassar')`: the current time in the IANA
  /// [zone], frozen with [now] in tests. Its `hour` and friends read the
  /// wall clock there; it compares and serializes as the same instant.
  static DateTime nowIn(String zone) =>
      tz.TZDateTime.from(now(), timeZone(zone));

  /// Whether [zone] is an IANA name.
  static bool isTimeZone(String zone) {
    try {
      timeZone(zone);
      return true;
    } on ArgumentError {
      return false;
    }
  }

  /// The IANA [zone]; an [ArgumentError] for an unknown name.
  static tz.Location timeZone(String zone) {
    if (!_zonesLoaded) {
      tzdata.initializeTimeZones();
      _zonesLoaded = true;
    }
    try {
      return tz.getLocation(zone);
    } on tz.LocationNotFoundException {
      throw ArgumentError.value(zone, 'zone', 'Unknown time zone');
    }
  }

  static bool _zonesLoaded = false;

  /// Whether time is currently faked.
  static bool get isFaked => _frozen != null;

  /// Freezes time at [time] (default: now).
  static DateTime fake([DateTime? time]) => _frozen = time ?? DateTime.now();

  /// Freezes time at the current instant (`$this->freezeTime()`).
  static DateTime freeze() => fake(now());

  /// Moves (frozen) time forward by [duration]; negative values go back.
  static DateTime travel(Duration duration) => _frozen = now().add(duration);

  /// Jumps to [time] and freezes there (`$this->travelTo()`).
  static DateTime travelTo(DateTime time) => _frozen = time;

  /// Returns to real time (`$this->travelBack()`).
  static void restore() => _frozen = null;

  /// Runs [body] with time frozen at [time], restoring afterwards.
  static Future<T> at<T>(DateTime time, Future<T> Function() body) async {
    final previous = _frozen;
    _frozen = time;
    try {
      return await body();
    } finally {
      _frozen = previous;
    }
  }
}

/// A date read from a driver that returns [DateTime]s, with the [text] PDO
/// would have returned. An uncast column reaches Laravel's JSON as that
/// text (`2024-01-01 10:00:00`), not as an ISO-8601 date.
final class DatabaseDateTime extends DateTime {
  /// [value] as the driver returned it, with the [text] PDO would give.
  DatabaseDateTime(DateTime value, this.text)
    : _value = value.isUtc && value.runtimeType == DateTime ? value : null,
      super.fromMicrosecondsSinceEpoch(_utcMicros(value), isUtc: true);

  /// The moment at which UTC shows the calendar fields of [value]: its own
  /// when it is a plain one in UTC, without working the fields out.
  static int _utcMicros(DateTime value) =>
      value.isUtc && value.runtimeType == DateTime
      ? value.microsecondsSinceEpoch
      : DateTime.utc(
          value.year,
          value.month,
          value.day,
          value.hour,
          value.minute,
          value.second,
          value.millisecond,
          value.microsecond,
        ).microsecondsSinceEpoch;

  /// The date as PDO writes it (`2024-01-01 10:00:00`).
  final String text;

  /// The driver's own [DateTime] when it is a plain one in UTC, whose
  /// calendar fields were worked out for [text] and need not be again.
  final DateTime? _value;

  /// This date without its text, for a cast or timestamp attribute.
  DateTime get plain =>
      _value ??
      DateTime.fromMicrosecondsSinceEpoch(microsecondsSinceEpoch, isUtc: true);
}

/// Serializes [time] the way Laravel serializes dates to JSON
/// (`Carbon::toJSON()`): UTC ISO-8601 with microseconds,
/// `2026-01-02T03:04:05.000000Z`; a [DatabaseDateTime] as its text.
String jsonDate(DateTime time) {
  if (time is DatabaseDateTime) {
    return time.text;
  }
  final utc = time.toUtc();
  final year = utc.year;
  if (year < 0 || year > 9999) {
    // A year of five or six digits, or a negative one, as `padLeft` wrote it.
    String two(int v) => v.toString().padLeft(2, '0');
    final micros = (utc.millisecond * 1000 + utc.microsecond)
        .toString()
        .padLeft(6, '0');
    return '${year.toString().padLeft(4, '0')}-${two(utc.month)}-'
        '${two(utc.day)}T${two(utc.hour)}:${two(utc.minute)}:'
        '${two(utc.second)}.${micros}Z';
  }
  // The usual four-digit year: the digits written into a template, without
  // the strings of padLeft and interpolation.
  final out = _jsonDateUnits;
  _writeDigits(out, 0, 4, year);
  _writeDigits(out, 5, 2, utc.month);
  _writeDigits(out, 8, 2, utc.day);
  _writeDigits(out, 11, 2, utc.hour);
  _writeDigits(out, 14, 2, utc.minute);
  _writeDigits(out, 17, 2, utc.second);
  _writeDigits(out, 20, 6, utc.millisecond * 1000 + utc.microsecond);
  return String.fromCharCodes(out);
}

/// `0000-00-00T00:00:00.000000Z`, whose digits [jsonDate] overwrites.
final Uint8List _jsonDateUnits = Uint8List.fromList(
  '0000-00-00T00:00:00.000000Z'.codeUnits,
);

/// Writes [value] as [width] decimal digits into [out] at [at].
void _writeDigits(Uint8List out, int at, int width, int value) {
  for (var i = at + width - 1; i >= at; i--) {
    out[i] = 0x30 + value % 10;
    value ~/= 10;
  }
}
