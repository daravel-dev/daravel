import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A date rule takes a day that exists and a time a clock shows, as Laravel's
/// `checkdate` does; `DateTime.tryParse` reads the 29th of February of any
/// year as a day in March.
void main() {
  // What Laravel 13.42 answers.
  const dates = {
    '2025-02-29': false,
    '2024-02-29': true,
    '1900-02-29': false,
    '2000-02-29': true,
    '2025-02-30': false,
    '2025-04-31': false,
    '2025-13-01': false,
    '2025-00-10': false,
    '2025-01-00': false,
    '2025-01-32': false,
    '2025-01-01 24:00:00': true,
    '2025-01-01 24:30': true,
    '2025-01-01 25:00': false,
    '2025-01-01 10:60': false,
    '2025-01-01 10:59:60': true,
    '2025-01-01 10:59:61': false,
    '20250229': false,
    '20250228': true,
    '2025-12-31T23:59:59Z': true,
    '2025-02-29T10:00:00Z': false,
    '2025-01-01T10:00:00+07:00': true,
  };

  for (final MapEntry(key: text, value: exists) in dates.entries) {
    test('$text is ${exists ? 'a' : 'no'} date', () async {
      Future<bool> passes(String rule) async =>
          (await Validator({'day': text}, {'day': rule}).run()).isEmpty;
      expect(await passes('date'), exists);
      expect(await passes('after:1800-01-01'), exists);
      expect(await passes('before:2999-01-01'), exists);
    });
  }

  test('there is no year 0, but a date of it can be compared, as in '
      'Laravel', () async {
    Future<bool> passes(String day, String rule) async =>
        (await Validator({'day': day}, {'day': rule}).run()).isEmpty;
    for (final day in ['0000-01-01', '0000-06-15 10:00', '-000001-01-01']) {
      expect(await passes(day, 'date'), isFalse, reason: day);
      expect(await passes(day, 'before:2025-01-01'), isTrue, reason: day);
    }
    for (final day in ['0001-01-01', '00010101', '+002026-01-01']) {
      expect(await passes(day, 'date'), isTrue, reason: day);
    }
  });

  test('a typed read of the validated data does not turn it into another '
      'day', () async {
    final validator = Validator({'day': '2025-02-29'}, {'day': 'string'});
    await validator.run();
    final data = validator.validated();
    expect(data.maybeDateTime('day'), isNull);
    expect(() => data.dateTime('day'), throwsA(anything));
  });

  test('a rule written with a day that does not exist never passes', () async {
    final errors = await Validator(
      {'day': '2025-06-01'},
      {'day': 'after:2025-02-29'},
    ).run();
    expect(errors.keys, ['day']);
  });
}
