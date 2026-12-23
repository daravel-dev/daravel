import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

const _date = 1082, _timestamp = 1114, _timestamptz = 1184;

/// The text as it was made before the digits were written into a template
/// (#750): what [PostgresDriver.dateText] must give for every date. Before the
/// year 1 it is the text of PostgreSQL, which has no year 0 but 1 BC.
String _reference(DateTime date, int oid) {
  String two(int value) => value.toString().padLeft(2, '0');
  final utc = date.toUtc();
  final era = utc.year < 1 ? ' BC' : '';
  final year = utc.year < 1 ? 1 - utc.year : utc.year;
  final day =
      '${year.toString().padLeft(4, '0')}-${two(utc.month)}-${two(utc.day)}';
  if (oid == _date) {
    return '$day$era';
  }
  final micros = utc.millisecond * 1000 + utc.microsecond;
  final fraction = micros == 0
      ? ''
      : '.${micros.toString().padLeft(6, '0').replaceFirst(RegExp(r'0+$'), '')}';
  return '$day ${two(utc.hour)}:${two(utc.minute)}:${two(utc.second)}'
      '$fraction${oid == _timestamptz ? '+00' : ''}$era';
}

/// Dates around every edge of the text, then [count] random ones.
Iterable<DateTime> _dates(int count) sync* {
  const micros = [0, 1, 10, 500000, 500, 120000, 100001, 999999, 999000];
  const years = [-271820, -4713, -44, -1, 0, 1, 9, 99, 999, 1000, 1582];
  for (final year in [...years, 1969, 1970, 2024, 9999, 10000, 275759]) {
    for (final micro in micros) {
      yield DateTime.utc(year, 1, 1, 0, 0, 0, 0, micro);
      yield DateTime.utc(year, 12, 31, 23, 59, 59, 0, micro);
      yield DateTime.utc(year, 2, 29, 1, 2, 3, 0, micro);
    }
  }
  final random = Random(750);
  // The whole range of a DateTime, and the years a database holds.
  const day = 24 * 3600 * 1000000;
  for (var i = 0; i < count; i++) {
    final days = i.isEven
        ? random.nextInt(200000000) - 100000000
        : random.nextInt(60000) - 20000;
    var time = random.nextInt(86400) * 1000000;
    if (i % 3 != 0) {
      time += random.nextInt(1000000) ~/ pow(10, i % 6) * pow(10, i % 6) as int;
    }
    yield DateTime.fromMicrosecondsSinceEpoch(
      days * day + time,
      // A local date too: the machine's zone, daylight saving included.
      isUtc: i % 5 != 0,
    );
  }
}

void main() {
  test('the text of a date is what it was, for every kind of date', () {
    var compared = 0;
    for (final date in _dates(200000)) {
      for (final oid in const [_date, _timestamp, _timestamptz]) {
        final text = PostgresDriver.dateText(date, oid);
        if (text != _reference(date, oid)) {
          fail('$date ($oid): $text, was ${_reference(date, oid)}');
        }
        compared++;
      }
    }
    expect(compared, greaterThan(600000));
  });

  test('a DatabaseDateTime and its plain date are what they were', () {
    final edges = [
      // The first and the last moment a DateTime holds.
      for (final micros in const [-8640000000000000000, 8640000000000000000])
        DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true),
    ];
    for (final date in edges.followedBy(_dates(50000))) {
      final value = DatabaseDateTime(date, 'text');
      // The fields of the date given, in UTC.
      final was = DateTime.utc(
        date.year,
        date.month,
        date.day,
        date.hour,
        date.minute,
        date.second,
        date.millisecond,
        date.microsecond,
      );
      expect(value.microsecondsSinceEpoch, was.microsecondsSinceEpoch);
      expect(value.isUtc, isTrue);
      expect(value, was);
      expect(value.hashCode, was.hashCode);
      expect('$value', '$was');
      expect(value.plain, was);
      expect(value.plain.isUtc, isTrue);
      expect(value.plain.runtimeType, DateTime);
      expect(jsonDate(value.plain), jsonDate(was));
      expect(jsonDate(value), 'text');
    }
    final nested = DatabaseDateTime(
      DatabaseDateTime(DateTime.utc(2024), 'inner'),
      'outer',
    );
    expect(jsonDate(nested.plain), '2024-01-01T00:00:00.000000Z');
  });
}
