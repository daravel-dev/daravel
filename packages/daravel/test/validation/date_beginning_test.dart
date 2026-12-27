import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The first character of a text settles for most texts that they are no
/// date, without a pattern being tried. Every text that is one still is.
void main() {
  setUp(() => Clock.travelTo(DateTime(2026, 3, 10, 14, 30)));
  tearDown(Clock.restore);

  Future<bool> ok(Object? value, String rule) async =>
      (await Validator({'a': value}, {'a': rule}).run()).isEmpty;

  test('a date begins with a digit or a sign, space aside', () async {
    for (final text in [
      for (var digit = 0; digit < 10; digit++) '${digit}026-01-02',
      '+2026-01-02',
      '  2026-01-02 ',
      '\u00A02026-01-02',
      '\uFEFF2026-01-02',
    ]) {
      expect(await ok(text, 'date'), isTrue, reason: text);
    }
    expect(parseDate('-2026-01-02'), DateTime(-2026, 1, 2));
    for (final text in ['', ' ', 'x2026-01-02', '/2026-01-02', ':026-01-02']) {
      expect(parseDate(text), isNull, reason: text);
      expect(await ok('x$text', 'date'), isFalse, reason: text);
    }
  });

  test(
    'a relative date begins with a number or with one of its words',
    () async {
      for (final text in [
        'now', 'today', 'tomorrow', 'yesterday', 'midnight', 'noon', //
        '1 day', '9 hours', '+1 day', '-1 day', '- 1 day', 'ago', 'ago 1 day',
      ]) {
        for (final written in [text, text.toUpperCase(), '  $text']) {
          expect(
            await ok('2027-01-01', 'after:$written'),
            isTrue,
            reason: text,
          );
          expect(
            await ok('2025-01-01', 'after:$written'),
            isFalse,
            reason: text,
          );
        }
      }
    },
  );

  test('any other text names a field', () async {
    for (final name in ['other', 'start', 'until', '_a', 'é', 'Ñ']) {
      final data = {'a': '2026-01-02', name: '2026-01-01'};
      expect(await Validator(data, {'a': 'after:$name'}).run(), isEmpty);
      expect(await Validator(data, {'a': 'before:$name'}).run(), isNotEmpty);
    }
  });
}
