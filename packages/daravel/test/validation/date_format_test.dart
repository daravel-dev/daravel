import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `date_format` as Laravel's `validateDateFormat` (laravel/framework
/// v12.70.1, ValidatesAttributes.php): `DateTime::createFromFormat('!' .
/// $format, $value, UTC)` and the value must format back to itself.
void main() {
  Future<Map<String, List<String>>> errors(
    Object? value,
    Object rules, {
    String locale = 'en',
  }) => Validator({'day': value}, {'day': rules}, locale: locale).run();

  group('phpDateMatchesFormat', () {
    test('exact round trips pass', () {
      expect(phpDateMatchesFormat('2026-10-30', 'Y-m-d'), isTrue);
      expect(phpDateMatchesFormat('30/10/2026', 'd/m/Y'), isTrue);
      expect(
        phpDateMatchesFormat('2026-10-30 13:05:09', 'Y-m-d H:i:s'),
        isTrue,
      );
      expect(phpDateMatchesFormat('01:05 PM', 'h:i A'), isTrue);
      expect(phpDateMatchesFormat('12:05 PM', 'h:i A'), isTrue);
      expect(phpDateMatchesFormat('12:05 AM', 'h:i A'), isTrue);
      expect(phpDateMatchesFormat('2026-1-5', 'Y-n-j'), isTrue);
      expect(phpDateMatchesFormat('Fri, 30 Oct 2026', 'D, d M Y'), isTrue);
      expect(phpDateMatchesFormat('30 October 26', 'd F y'), isTrue);
      expect(phpDateMatchesFormat('20261030', 'Ymd'), isTrue);
      expect(
        phpDateMatchesFormat('2026-10-30T13:05:09+07:00', r'Y-m-d\TH:i:sP'),
        isTrue,
      );
      expect(
        phpDateMatchesFormat('2026-10-30T13:05:09.123456Z', r'Y-m-d\TH:i:s.up'),
        isTrue,
      );
      expect(phpDateMatchesFormat('1793350800', 'U'), isTrue);
    });

    test('a Unix time with its fraction, as PHP', () {
      for (final (text, format) in [
        ('1700000000.123456', 'U.u'),
        ('123456.1700000000', 'u.U'),
        ('1700000000.123', 'U.v'),
        ('-1.500000', 'U.u'),
        ('-5 007', 'U v'),
      ]) {
        expect(phpDateMatchesFormat(text, format), isTrue, reason: text);
      }
      expect(phpDateMatchesFormat('8640000000000.500000', 'U.u'), isFalse);
      // `u` writes six digits; Laravel compares numbers as numbers.
      expect(phpDateMatchesFormat('1700000000.12', 'U.u'), isTrue);
      expect(phpDateMatchesFormat('1700000000.5', 'U.u'), isTrue);
    });

    test('what PHP reads differently fails', () {
      // Overflow: Feb 30 becomes Mar 2, which formats differently.
      expect(phpDateMatchesFormat('2026-02-30', 'Y-m-d'), isFalse);
      expect(
        phpDateMatchesFormat('2026-10-30 25:00:00', 'Y-m-d H:i:s'),
        isFalse,
      );
      // Missing leading zeros do not format back.
      expect(phpDateMatchesFormat('2026-1-5', 'Y-m-d'), isFalse);
      // Trailing data and wrong separators.
      expect(phpDateMatchesFormat('2026-10-30x', 'Y-m-d'), isFalse);
      expect(phpDateMatchesFormat('2026/10/30', 'Y-m-d'), isFalse);
      expect(phpDateMatchesFormat('', 'Y-m-d'), isFalse);
      // The wrong day name for the date.
      expect(phpDateMatchesFormat('Mon, 30 Oct 2026', 'D, d M Y'), isFalse);
      expect(phpDateMatchesFormat('13:05 PM', 'h:i A'), isFalse);
    });
  });

  test('a number of U that is no time fails, near the limits passes', () {
    for (final text in [
      '9223372036854775808', // beyond 64 bits
      '9999999999999999999',
      '-9999999999999999999',
      '9223372036854775807',
      '-9223372036854775807',
      '10000000000000', // beyond what a DateTime holds
      '-8640000000001',
      '8640000000000',
      '18446744073709552', // times 1000 it wraps round to a small number
    ]) {
      expect(phpDateMatchesFormat(text, 'U'), isFalse, reason: text);
    }
    for (final text in ['0', '-1', '8600000000000', '-8600000000000']) {
      expect(phpDateMatchesFormat(text, 'U'), isTrue, reason: text);
    }
    // The zone counts too.
    expect(phpDateMatchesFormat('8600000000000 +07:00', 'U P'), isFalse);
  });

  group('the date_format rule', () {
    test('a number that is no time is an error of the field', () async {
      for (final text in ['9999999999999999999', '10000000000000']) {
        expect(await errors(text, 'date_format:U'), contains('day'));
        expect(await errors(text, 'date_format:U,Y-m-d'), contains('day'));
      }
    });

    test('passes, fails, and reads several formats', () async {
      expect(await errors('2026-10-30', 'date_format:Y-m-d'), isEmpty);
      expect(await errors('30/10/2026', 'date_format:Y-m-d,d/m/Y'), isEmpty);
      expect(await errors(20261030, 'date_format:Ymd'), isEmpty);
      expect((await errors('2026-02-30', 'date_format:Y-m-d'))['day'], [
        'The day field must match the format Y-m-d.',
      ]);
      // Arrays and booleans are neither strings nor numbers.
      expect(await errors(['2026-10-30'], 'date_format:Y-m-d'), isNotEmpty);
      expect(await errors(true, 'date_format:Y-m-d'), isNotEmpty);
    });

    test('nullable and empty strings skip it, as other rules', () async {
      expect(await errors(null, 'nullable|date_format:Y-m-d'), isEmpty);
      expect(await errors('', 'date_format:Y-m-d'), isEmpty);
    });

    test('messages in Indonesian and in Laravel 8/9 wording', () async {
      expect((await errors('x', 'date_format:Y-m-d', locale: 'id'))['day'], [
        'Kolom day harus sesuai dengan format Y-m-d.',
      ]);
      expect(
        ValidationMessages.legacyEnglish['date_format'],
        'The :attribute does not match the format :format.',
      );
    });

    test('after, before and date_equals read the dates in its format, as '
        'Laravel', () async {
      for (final (value, rule, passes) in [
        ('31/12/2000', 'date_format:d/m/Y|before:01/02/2012', true),
        ('01/02/2012', 'date_format:d/m/Y|before:31/12/2000', false),
        ('15/01/2012', 'date_format:d/m/Y|before_or_equal:15/01/2012', true),
        ('15/01/2012', 'after_or_equal:16/01/2012|date_format:d/m/Y', false),
        // The parameter may be a date of its own kind.
        ('15/01/2012', 'date_format:d/m/Y|after:2012-01-14', true),
        ('15/01/2012', 'date_format:d/m/Y|after:2012-01-15', false),
        ('15/01/2012', 'date_format:d/m/Y|before:today', true),
        ('17:44:00', 'date_format:H:i:s|date_equals:17:44:00', true),
        ('18:00', 'date_format:H:i|before:17:44', false),
        ('1700000000', 'date_format:U|after:2023-11-14T22:13:19Z', true),
        ('1700000000', 'date_format:U|after:2023-11-14T22:13:20Z', false),
        ('2012-01-15 +02:00', 'date_format:Y-m-d P|before:2012-01-15Z', false),
      ]) {
        expect(
          (await errors(value, rule)).isEmpty,
          passes,
          reason: '$value of $rule',
        );
      }
    });

    test('another field is read in the format of its own', () async {
      Future<bool> passes(
        Map<String, Object?> data,
        Map<String, Object> rules,
      ) async => (await Validator(data, rules).run()).isEmpty;
      const rules = {
        'start': 'date_format:d/m/Y',
        'end': 'date_format:d.m.Y|after:start',
      };
      expect(
        await passes({'start': '31/01/2026', 'end': '01.02.2026'}, rules),
        isTrue,
      );
      expect(
        await passes({'start': '01/02/2026', 'end': '31.01.2026'}, rules),
        isFalse,
      );
      // Without one, in that of the field compared.
      expect(
        await passes(
          {'start': '31/01/2026', 'end': '01/02/2026'},
          {'end': 'date_format:d/m/Y|after:start'},
        ),
        isTrue,
      );
      const each = {
        'items.*.from': 'date_format:d/m/Y',
        'items.*.to': 'date_format:d/m/Y|after:items.*.from',
      };
      final errors = await Validator({
        'items': [
          {'from': '31/01/2026', 'to': '01/02/2026'},
          {'from': '01/02/2026', 'to': '31/01/2026'},
        ],
      }, each).run();
      expect(errors, {
        'items.1.to': [
          'The items.1.to field must be a date after items.1.from.',
        ],
      });
      // Below a `*` too each is read in the format of its own.
      const formats = {
        'items.*.from': 'date_format:d/m/Y',
        'items.*.to': 'date_format:d.m.Y|after:items.*.from',
      };
      expect(
        await Validator({
          'items': [
            {'from': '31/01/2026', 'to': '01.02.2026'},
            {'from': '01/02/2026', 'to': '31.01.2026'},
          ],
        }, formats).run(),
        errors,
      );
    });

    test('a format containing a comma goes through the builder', () async {
      final result = await Validator(
        {'day': 'Oct 30, 2026'},
        {
          'day': [
            Rules.dateFormat(['M d, Y']),
          ],
        },
      ).run();
      expect(result, isEmpty);
    });
  });
}
