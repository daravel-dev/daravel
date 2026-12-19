import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `jsonDate` writes its text into a buffer. These tests pin it to the text
/// it wrote before, built with `padLeft` and interpolation ([_reference]).
String _reference(DateTime time) {
  if (time is DatabaseDateTime) {
    return time.text;
  }
  final utc = time.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  final year = utc.year.toString().padLeft(4, '0');
  final micros = (utc.millisecond * 1000 + utc.microsecond).toString().padLeft(
    6,
    '0',
  );
  return '$year-${two(utc.month)}-${two(utc.day)}T${two(utc.hour)}:'
      '${two(utc.minute)}:${two(utc.second)}.${micros}Z';
}

/// The range of a [DateTime]: 100,000,000 days either side of 1970.
const int _maxMicros = 8640000000000000000;

/// A random integer in `[0, bound)` for a bound past 2^32.
int _below(Random random, int bound) {
  final wide = (random.nextInt(1 << 32) << 31) ^ random.nextInt(1 << 31);
  return wide % bound;
}

void main() {
  group('jsonDate', () {
    test('edge years, fractions and the zone of the input', () {
      final cases = <DateTime, String?>{
        DateTime.utc(1): '0001-01-01T00:00:00.000000Z',
        DateTime.utc(9999, 12, 31, 23, 59, 59, 999, 999):
            '9999-12-31T23:59:59.999999Z',
        DateTime.utc(0): '0000-01-01T00:00:00.000000Z',
        DateTime.utc(10000): '10000-01-01T00:00:00.000000Z',
        DateTime.utc(275760, 9, 13): '275760-09-13T00:00:00.000000Z',
        DateTime.utc(-1): null,
        DateTime.utc(-1, 12, 31, 23, 59, 59, 999, 999): null,
        DateTime.utc(-999): null,
        DateTime.utc(-10000): null,
        DateTime.utc(-271821, 4, 20): null,
        DateTime.utc(2026, 1, 2, 3, 4, 5): '2026-01-02T03:04:05.000000Z',
        DateTime.utc(2026, 1, 2, 3, 4, 5, 0, 1): '2026-01-02T03:04:05.000001Z',
        DateTime.utc(2026, 1, 2, 3, 4, 5, 1): '2026-01-02T03:04:05.001000Z',
        DateTime.utc(2026, 1, 2, 3, 4, 5, 123, 456):
            '2026-01-02T03:04:05.123456Z',
        DateTime.utc(2026, 1, 2, 3, 4, 5, 999, 999):
            '2026-01-02T03:04:05.999999Z',
        DateTime.utc(2026, 12, 31, 23, 59, 59): '2026-12-31T23:59:59.000000Z',
        DateTime.fromMicrosecondsSinceEpoch(_maxMicros, isUtc: true):
            '275760-09-13T00:00:00.000000Z',
        DateTime.fromMicrosecondsSinceEpoch(-_maxMicros, isUtc: true): null,
        DateTime.fromMicrosecondsSinceEpoch(0, isUtc: true):
            '1970-01-01T00:00:00.000000Z',
        DateTime.fromMicrosecondsSinceEpoch(-1, isUtc: true):
            '1969-12-31T23:59:59.999999Z',
        // Local inputs are written as the same instant in UTC.
        DateTime.utc(2026, 6, 7, 8, 9, 10, 11, 12).toLocal():
            '2026-06-07T08:09:10.011012Z',
        DateTime(2026, 6, 7, 8, 9, 10, 11, 12): null,
        DateTime(1, 1, 1, 12): null,
        DateTime(9999, 12, 31, 12): null,
        DateTime(-1, 6): null,
      };
      for (final MapEntry(key: time, value: text) in cases.entries) {
        expect(jsonDate(time), _reference(time), reason: '$time');
        if (text != null) {
          expect(jsonDate(time), text, reason: '$time');
        }
      }
    });

    test('a DatabaseDateTime is its text', () {
      final date = DatabaseDateTime(DateTime.utc(2024), '2024-01-01 00:00:00');
      expect(jsonDate(date), '2024-01-01 00:00:00');
    });

    test('one call does not change the text of another', () {
      final first = jsonDate(DateTime.utc(2001, 2, 3, 4, 5, 6, 7, 8));
      final second = jsonDate(DateTime.utc(2009, 8, 7, 6, 5, 4, 3, 2));
      expect(first, '2001-02-03T04:05:06.007008Z');
      expect(second, '2009-08-07T06:05:04.003002Z');
    });

    test('the same text for 200,000 random dates (seed 4)', () {
      final random = Random(4);
      for (var i = 0; i < 200000; i++) {
        final micros = switch (i % 4) {
          // Anywhere in the range: mostly years of five or six digits,
          // half of them negative.
          0 => _below(random, _maxMicros + 1) * (random.nextBool() ? 1 : -1),
          // Years 0001 to 9999.
          1 => _below(random, 315537897600000000) - 62135596800000000,
          // 1900 to 2100.
          _ => _below(random, 6311433600000000) - 2208988800000000,
        };
        // A local date near either end of the range may fall outside it.
        final local =
            random.nextBool() && micros.abs() < _maxMicros - 100000000000;
        final time = DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: !local);
        expect(jsonDate(time), _reference(time), reason: '$micros $local');
      }
    });
  });
}
