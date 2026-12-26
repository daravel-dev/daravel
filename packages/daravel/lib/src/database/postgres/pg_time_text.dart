import 'package:postgres/postgres.dart' as pg;

/// The text PostgreSQL shows for a `time` (`03:04:05.12`) or an `interval`
/// (`1 day 02:03:04`), which the driver reads as a [pg.Time] and a
/// [pg.Interval]; null for any other [value].
String? pgTimeText(Object? value) => switch (value) {
  pg.Time(:final microseconds) => _clock(microseconds),
  pg.Interval() => _interval(value),
  _ => null,
};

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
