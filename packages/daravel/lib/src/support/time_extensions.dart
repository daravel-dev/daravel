import 'package:timezone/timezone.dart' as tz;

import '../foundation/clock.dart';
import '../foundation/wall_clock.dart';

/// `10.minutes`, `7.days` for `Cache.remember`, token expiry, `travel()`.
extension DaravelDurationInt on int {
  /// This many milliseconds: `500.milliseconds`.
  Duration get milliseconds => Duration(milliseconds: this);

  /// This many seconds: `30.seconds`.
  Duration get seconds => Duration(seconds: this);

  /// This many minutes: `10.minutes`.
  Duration get minutes => Duration(minutes: this);

  /// This many hours.
  Duration get hours => Duration(hours: this);

  /// This many days.
  Duration get days => Duration(days: this);

  /// This many weeks.
  Duration get weeks => Duration(days: this * 7);
}

/// `15.minutes.fromNow`, `7.days.ago`, on the testable [Clock].
extension DaravelDuration on Duration {
  /// This long after now (`Clock.now()`): `2.hours.fromNow`.
  DateTime get fromNow => Clock.now().add(this);

  /// This long before now: `3.days.ago`.
  DateTime get ago => Clock.now().subtract(this);
}

/// Carbon-style helpers, relative to [Clock.now] (so `freezeTime()` and
/// `travel()` apply).
extension DaravelDateTime on DateTime {
  /// Whether this is before now (`Clock.now()`).
  bool get isPast => isBefore(Clock.now());

  /// Whether this is after now.
  bool get isFuture => isAfter(Clock.now());

  /// Whether this falls on today's date, as Carbon's `isToday()`: today
  /// in this date's own zone. A UTC date is compared with today in UTC, a
  /// `TZDateTime` (`Clock.nowIn`) with today in its zone, and a local
  /// date with today in the process's zone. A frozen [Clock] counts by its
  /// instant, whatever zone it was frozen in.
  bool get isToday {
    final now = _inSameZone(Clock.now());
    return year == now.year && month == now.month && day == now.day;
  }

  /// [instant] in this date's zone, as Carbon's `nowWithSameTz()`: UTC for
  /// a UTC date, the location of a `TZDateTime`, the process's zone for a
  /// local date. By the instant, so the zone [instant] is in plays no part.
  DateTime _inSameZone(DateTime instant) => switch (this) {
    _ when isUtc => instant.toUtc(),
    final tz.TZDateTime zoned => tz.TZDateTime.from(instant, zoned.location),
    // `toLocal()` of a `TZDateTime` would answer package:timezone's local
    // zone (UTC unless set), not the process's.
    _ => DateTime.fromMicrosecondsSinceEpoch(instant.microsecondsSinceEpoch),
  };

  // The answers below are in this date's zone, as Carbon's: UTC for a UTC
  // date, the location of a `TZDateTime` (`Clock.nowIn`), the process's zone
  // for a local date.

  /// Midnight at the start of this day, in this date's zone. On a day whose
  /// midnight the clocks skip it is the first moment after, 01:00, as
  /// Carbon's.
  DateTime get startOfDay => _at(year, month, day);

  /// The last microsecond of this day, in this date's zone.
  DateTime get endOfDay => _at(year, month, day, 23, 59, 59, 999, 999);

  DateTime _at(
    int year,
    int month,
    int day, [
    int hour = 0,
    int minute = 0,
    int second = 0,
    int millisecond = 0,
    int microsecond = 0,
  ]) {
    final wall = DateTime.utc(
      year,
      month,
      day,
      hour,
      minute,
      second,
      millisecond,
      microsecond,
    );
    return switch (this) {
      _ when isUtc => wall,
      // By `instantOfWallClock`, because `TZDateTime`'s constructor reads a
      // time the clocks show twice, or skip, otherwise than PHP does.
      final tz.TZDateTime zoned => tz.TZDateTime.from(
        instantOfWallClock(wall, zoned.location, keep: zoned.timeZone.offset),
        zoned.location,
      ),
      _ => DateTime(
        year,
        month,
        day,
        hour,
        minute,
        second,
        millisecond,
        microsecond,
      ),
    };
  }

  DateTime _withDate(int year, int month, int day) =>
      _at(year, month, day, hour, minute, second, millisecond, microsecond);

  // Calendar math, as Carbon: `addMonths` overflows into the next month
  // (Jan 31 + 1 month = Mar 3), `addMonthsNoOverflow` stays in the target
  // month (Feb 28).

  /// [months] months later; Jan 31 plus a month overflows into March, as
  /// Carbon's `addMonths`.
  DateTime addMonths(int months) => _withDate(year, month + months, day);

  /// [months] months earlier, overflowing as [addMonths].
  DateTime subMonths(int months) => addMonths(-months);

  /// [years] years later.
  DateTime addYears(int years) => _withDate(year + years, month, day);

  /// [years] years earlier.
  DateTime subYears(int years) => addYears(-years);

  /// [months] months later, clamped to the month's last day (Jan 31 plus a
  /// month is Feb 28 or 29).
  DateTime addMonthsNoOverflow(int months) {
    final first = DateTime.utc(year, month + months);
    final last = DateTime.utc(first.year, first.month + 1, 0).day;
    return _withDate(first.year, first.month, day > last ? last : day);
  }

  /// [months] months earlier, clamped to the month's last day.
  DateTime subMonthsNoOverflow(int months) => addMonthsNoOverflow(-months);

  /// [years] years later, clamped (Feb 29 to Feb 28).
  DateTime addYearsNoOverflow(int years) => addMonthsNoOverflow(years * 12);

  /// [years] years earlier, clamped.
  DateTime subYearsNoOverflow(int years) => addMonthsNoOverflow(-years * 12);

  /// The number of days in this month.
  int get daysInMonth => DateTime.utc(year, month + 1, 0).day;

  /// Midnight of the first day of this month.
  DateTime get startOfMonth => _at(year, month, 1);

  /// The last microsecond of this month.
  DateTime get endOfMonth =>
      _at(year, month, daysInMonth, 23, 59, 59, 999, 999);

  /// Midnight of January 1st of this year.
  DateTime get startOfYear => _at(year, 1, 1);

  /// The last microsecond of this year.
  DateTime get endOfYear => _at(year, 12, 31, 23, 59, 59, 999, 999);

  /// Monday 00:00 of this week (Carbon's default for `en` and `id`).
  DateTime get startOfWeek => _at(year, month, day - (weekday - 1));

  /// Sunday 23:59:59.999999 of this week.
  DateTime get endOfWeek =>
      _at(year, month, day + (7 - weekday), 23, 59, 59, 999, 999);

  /// Whether this is a Saturday or Sunday.
  bool get isWeekend =>
      weekday == DateTime.saturday || weekday == DateTime.sunday;

  /// Whether this is Monday to Friday.
  bool get isWeekday => !isWeekend;

  /// Whether [other] falls on the same date.
  bool isSameDay(DateTime other) =>
      year == other.year && month == other.month && day == other.day;

  /// Whether [other] falls in the same month of the same year.
  bool isSameMonth(DateTime other) =>
      year == other.year && month == other.month;

  /// Whether [other] falls in the same year.
  bool isSameYear(DateTime other) => year == other.year;

  /// Carbon's `between()`: [start] and [end] included unless
  /// [inclusive] is false.
  bool isBetween(DateTime start, DateTime end, {bool inclusive = true}) =>
      inclusive
      ? !isBefore(start) && !isAfter(end)
      : isAfter(start) && isBefore(end);

  /// Carbon's `diffForHumans()`: the largest whole calendar unit, so
  /// `5 minutes ago`, `2 hours from now`, `4 weeks ago`, `1 month ago`
  /// (`en`), or `5 menit yang lalu`, `2 jam dari sekarang` (`id`). With
  /// [other], relative to it: `1 day before` / `1 hari sebelumnya`. Now
  /// (or [other]) is read in this date's zone, by its instant, as
  /// Carbon's `nowWithSameTz()`: a frozen [Clock] counts the same whatever
  /// zone it was frozen in.
  String diffForHumans({DateTime? other, String locale = 'en'}) {
    final base = _inSameZone(other ?? Clock.now());
    final past = !isAfter(base);
    final (count, unit) = _largestUnit(past ? this : base, past ? base : this);
    final indonesian = locale.toLowerCase().startsWith('id');
    final time = indonesian
        ? '$count ${_idUnits[unit]}'
        : '$count $unit${count == 1 ? '' : 's'}';
    if (indonesian) {
      return other == null
          ? (past ? '$time yang lalu' : '$time dari sekarang')
          : (past ? '$time sebelumnya' : '$time setelahnya');
    }
    return other == null
        ? (past ? '$time ago' : '$time from now')
        : (past ? '$time before' : '$time after');
  }

  static const Map<String, String> _idUnits = {
    'year': 'tahun',
    'month': 'bulan',
    'week': 'minggu',
    'day': 'hari',
    'hour': 'jam',
    'minute': 'menit',
    'second': 'detik',
  };

  /// Calendar difference as PHP's `DateTime::diff` computes it (borrowing
  /// from the month before [later]'s), then its largest non-zero unit.
  static (int, String) _largestUnit(DateTime earlier, DateTime later) {
    var seconds = later.second - earlier.second;
    var minutes = later.minute - earlier.minute;
    var hours = later.hour - earlier.hour;
    var days = later.day - earlier.day;
    var months = later.month - earlier.month;
    var years = later.year - earlier.year;
    if (seconds < 0) {
      seconds += 60;
      minutes--;
    }
    if (minutes < 0) {
      minutes += 60;
      hours--;
    }
    if (hours < 0) {
      hours += 24;
      days--;
    }
    if (days < 0) {
      // Days in the month before `later`'s month.
      days += DateTime.utc(later.year, later.month, 0).day;
      months--;
    }
    if (months < 0) {
      months += 12;
      years--;
    }
    return switch ((years, months, days, hours, minutes)) {
      (> 0, _, _, _, _) => (years, 'year'),
      (_, > 0, _, _, _) => (months, 'month'),
      (_, _, >= 7, _, _) => (days ~/ 7, 'week'),
      (_, _, > 0, _, _) => (days, 'day'),
      (_, _, _, > 0, _) => (hours, 'hour'),
      (_, _, _, _, > 0) => (minutes, 'minute'),
      _ => (seconds, 'second'),
    };
  }
}
