import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The text by the book, which costs a string for each part of the date.
String _spelled(DateTime value) {
  final utc = value.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-${two(utc.day)} '
      '${two(utc.hour)}:${two(utc.minute)}:${two(utc.second)}';
}

void main() {
  test('a date is written digit by digit, and reads the same', () {
    expect(
      formatDateTime(DateTime.utc(2026, 1, 2, 3, 4, 5, 678)),
      '2026-01-02 03:04:05',
    );
    final dates = [
      for (final year in const [
        -271820, -10000, -9999, -1, 0, 1, 9, 10, 99, 100, 999, 1000, //
        1969, 1970, 2024, 9999, 10000, 275759,
      ])
        for (final (month, day) in const [(1, 1), (2, 28), (10, 10), (12, 31)])
          for (final (hour, minute, second) in const [
            (0, 0, 0), (9, 10, 11), (23, 59, 59), //
          ])
            DateTime.utc(year, month, day, hour, minute, second, 999),
    ];
    for (final date in dates) {
      expect(formatDateTime(date), _spelled(date), reason: '$date');
      // Of a local time it is the same moment.
      expect(formatDateTime(date.toLocal()), _spelled(date), reason: '$date');
    }
  });

  test('two seconds asked for in turn do not take the text of the other', () {
    final then = DateTime.utc(2020, 5, 6, 7, 8, 9);
    final now = DateTime.utc(2026, 12, 29, 21, 30);
    for (var i = 0; i < 3; i++) {
      expect(formatDateTime(then), '2020-05-06 07:08:09');
      expect(formatDateTime(now), '2026-12-29 21:30:00');
    }
  });
}
