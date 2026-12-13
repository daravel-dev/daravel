import 'package:daravel/daravel.dart';
import 'package:test/test.dart';
import 'package:timezone/timezone.dart' as tz;

/// `after:today`, `before:tomorrow`, `after:+1 week` (#706): a parameter
/// that is not a date `DateTime.tryParse` reads is read as Laravel's
/// `strtotime` reads the common relative dates, against [Clock.now], before
/// it is read as a field (Laravel 12.x `compareDates`). Times are local, as
/// `DateTime.tryParse` reads a date without an offset.
void main() {
  Future<Map<String, List<String>>> errors(
    Map<String, Object?> data,
    Map<String, Object> rules,
  ) => Validator(data, rules).run();

  Future<bool> ok(Object? value, Object rule) async =>
      (await errors({'a': value}, {'a': rule})).isEmpty;

  String day(DateTime date) =>
      '${date.year}-${'${date.month}'.padLeft(2, '0')}-'
      '${'${date.day}'.padLeft(2, '0')}';

  tearDown(Clock.restore);

  group('keywords, frozen at 2026-03-10 14:30', () {
    setUp(() => Clock.travelTo(DateTime(2026, 3, 10, 14, 30)));

    test('today is midnight', () async {
      expect(await ok('2026-03-10', 'after_or_equal:today'), isTrue);
      expect(await ok('2026-03-11', 'after_or_equal:today'), isTrue);
      expect(await ok('2026-03-09T23:59:59', 'after_or_equal:today'), isFalse);
      expect(await ok('2026-03-10', 'after:today'), isFalse);
      expect(await ok('2026-03-10T00:00:01', 'after:today'), isTrue);
      expect(await ok('2026-03-09T23:59:59', 'before:today'), isTrue);
      expect(await ok('2026-03-10', 'before:today'), isFalse);
      expect(await ok('2026-03-10', 'before_or_equal:today'), isTrue);
      expect(await ok('2026-03-10T00:00:01', 'before_or_equal:today'), isFalse);
      expect(await ok('2026-03-10', 'date_equals:today'), isTrue);
      expect(await ok('2026-03-10T14:30:00', 'date_equals:today'), isFalse);
    });

    test('tomorrow is midnight of the next day', () async {
      expect(await ok('2026-03-10', 'before:tomorrow'), isTrue);
      expect(await ok('2026-03-10T23:59:59', 'before:tomorrow'), isTrue);
      expect(await ok('2026-03-11', 'before:tomorrow'), isFalse);
      expect(await ok('2026-03-11', 'before_or_equal:tomorrow'), isTrue);
      expect(
        await ok('2026-03-11T00:00:01', 'before_or_equal:tomorrow'),
        isFalse,
      );
      expect(await ok('2026-03-11', 'after:tomorrow'), isFalse);
      expect(await ok('2026-03-12', 'after:tomorrow'), isTrue);
      expect(await ok('2026-03-11', 'after_or_equal:tomorrow'), isTrue);
      expect(await ok('2026-03-11', 'date_equals:tomorrow'), isTrue);
      expect(await ok('2026-03-10', 'date_equals:tomorrow'), isFalse);
    });

    test('yesterday is midnight of the day before', () async {
      expect(await ok('2026-03-09', 'after:yesterday'), isFalse);
      expect(await ok('2026-03-09T00:00:01', 'after:yesterday'), isTrue);
      expect(await ok('2026-03-09', 'after_or_equal:yesterday'), isTrue);
      expect(
        await ok('2026-03-08T23:59:59', 'after_or_equal:yesterday'),
        isFalse,
      );
      expect(await ok('2026-03-08', 'before:yesterday'), isTrue);
      expect(await ok('2026-03-09', 'before:yesterday'), isFalse);
      expect(await ok('2026-03-09', 'before_or_equal:yesterday'), isTrue);
      expect(await ok('2026-03-09', 'date_equals:yesterday'), isTrue);
    });

    test('now keeps the time of day', () async {
      expect(await ok('2026-03-10T14:30:01', 'after:now'), isTrue);
      expect(await ok('2026-03-10T14:30:00', 'after:now'), isFalse);
      expect(await ok('2026-03-10T14:30:00', 'after_or_equal:now'), isTrue);
      expect(await ok('2026-03-10T14:29:59', 'after_or_equal:now'), isFalse);
      expect(await ok('2026-03-10T14:29:59', 'before:now'), isTrue);
      expect(await ok('2026-03-10T14:30:00', 'before:now'), isFalse);
      expect(await ok('2026-03-10T14:30:00', 'before_or_equal:now'), isTrue);
      expect(await ok('2026-03-10T14:30:00', 'date_equals:now'), isTrue);
      expect(await ok('2026-03-10', 'date_equals:now'), isFalse);
    });

    test('keywords ignore case and outer spaces', () async {
      expect(await ok('2026-03-10', 'after_or_equal:Today'), isTrue);
      expect(await ok('2026-03-10', 'before:TOMORROW'), isTrue);
      expect(await ok('2026-03-10', Rules.afterOrEqual(' today ')), isTrue);
    });
  });

  group('offsets, frozen at 2026-03-10 14:30', () {
    setUp(() => Clock.travelTo(DateTime(2026, 3, 10, 14, 30)));

    test('days and weeks keep the time of day', () async {
      expect(await ok('2026-03-11T14:30:01', 'after:+1 day'), isTrue);
      expect(await ok('2026-03-11T14:30:00', 'after:+1 day'), isFalse);
      expect(await ok('2026-02-24T14:29:59', 'before:-2 weeks'), isTrue);
      expect(await ok('2026-02-24T14:30:00', 'before:-2 weeks'), isFalse);
      expect(await ok('2026-03-17T14:30:00', 'date_equals:+1 week'), isTrue);
      expect(
        await ok('2026-03-24T14:30:00', 'date_equals:+1 fortnight'),
        isTrue,
      );
      expect(await ok('2026-03-13T14:30:00', 'date_equals:3 days'), isTrue);
      expect(await ok('2026-03-13T14:30:00', 'date_equals:+3days'), isTrue);
    });

    test('hours, minutes and seconds', () async {
      expect(
        await ok('2026-03-10T17:30:00', 'after_or_equal:+3 hours'),
        isTrue,
      );
      expect(
        await ok('2026-03-10T17:29:59', 'after_or_equal:+3 hours'),
        isFalse,
      );
      expect(
        await ok('2026-03-10T14:00:00', 'date_equals:-30 minutes'),
        isTrue,
      );
      expect(await ok('2026-03-10T14:00:00', 'date_equals:-30 mins'), isTrue);
      expect(
        await ok('2026-03-10T14:30:10', 'date_equals:+10 seconds'),
        isTrue,
      );
      expect(await ok('2026-03-10T14:30:10', 'date_equals:+10 secs'), isTrue);
      expect(await ok('2026-03-10T14:30:01', 'date_equals:+1 sec'), isTrue);
      expect(await ok('2026-03-10T14:31:00', 'date_equals:+1 min'), isTrue);
    });

    test('months and years', () async {
      expect(await ok('2026-04-10T14:30:00', 'date_equals:+1 month'), isTrue);
      expect(await ok('2027-03-10T14:30:00', 'date_equals:+1 year'), isTrue);
      expect(await ok('2024-03-10T14:30:00', 'date_equals:-2 years'), isTrue);
    });

    test('ago negates the offsets before it, as strtotime', () async {
      expect(await ok('2025-03-10T14:30:00', 'date_equals:1 year ago'), isTrue);
      expect(await ok('2026-03-03T14:30:00', 'date_equals:1 week ago'), isTrue);
      expect(await ok('2026-03-10T14:29:00', 'date_equals:1 min ago'), isTrue);
      expect(
        await ok('2026-02-10T14:30:00', 'before_or_equal:1 month ago'),
        isTrue,
      );
      expect(
        await ok('2026-02-10T14:30:01', 'before_or_equal:1 month ago'),
        isFalse,
      );
      expect(
        await ok('2026-03-09T12:30:00', 'date_equals:1 day 2 hours ago'),
        isTrue,
      );
    });

    test('a keyword with offsets', () async {
      expect(await ok('2026-03-11', 'date_equals:today +1 day'), isTrue);
      expect(
        await ok('2026-03-11T01:00:00', 'date_equals:tomorrow +1 hour'),
        isTrue,
      );
      expect(
        await ok('2026-03-12T14:30:00', 'date_equals:now +2 days'),
        isTrue,
      );
      expect(await ok('2026-03-17', 'date_equals:+1 week today'), isTrue);
    });
  });

  group('midnight and noon, frozen at 2026-03-10 14:30', () {
    setUp(() => Clock.travelTo(DateTime(2026, 3, 10, 14, 30)));

    // Each expected date is what PHP 8.3 strtotime gives from
    // 2026-03-10 14:30:00.
    test('alone and with offsets', () async {
      expect(await ok('2026-03-10', 'date_equals:midnight'), isTrue);
      expect(await ok('2026-03-10T00:00:01', 'after:midnight'), isTrue);
      expect(await ok('2026-03-10', 'after:midnight'), isFalse);
      expect(await ok('2026-03-10T12:00', 'date_equals:noon'), isTrue);
      expect(await ok('2026-03-10T12:00', 'date_equals:Noon'), isTrue);
      expect(await ok('2026-03-10T11:59:59', 'before:noon'), isTrue);
      expect(await ok('2026-03-10T12:00', 'before:noon'), isFalse);
      expect(await ok('2026-03-11T12:00', 'date_equals:noon +1 day'), isTrue);
      expect(await ok('2026-03-11', 'date_equals:midnight +1 day'), isTrue);
      expect(await ok('2026-03-10T15:00', 'date_equals:noon +3 hours'), isTrue);
      expect(await ok('2026-03-10T15:00', 'date_equals:+3 hours noon'), isTrue);
      expect(await ok('2026-03-10T11:00', 'date_equals:noon -1 hour'), isTrue);
      expect(
        await ok('2026-03-09T12:00', 'date_equals:noon 1 day ago'),
        isTrue,
      );
    });

    test('with another keyword, the last time set wins', () async {
      expect(await ok('2026-03-11T12:00', 'date_equals:tomorrow noon'), isTrue);
      expect(await ok('2026-03-11', 'date_equals:noon tomorrow'), isTrue);
      expect(await ok('2026-03-10T12:00', 'date_equals:today noon'), isTrue);
      expect(await ok('2026-03-10', 'date_equals:noon today'), isTrue);
      expect(
        await ok('2026-03-09T12:00', 'date_equals:yesterday noon'),
        isTrue,
      );
      expect(await ok('2026-03-10T12:00', 'date_equals:midnight noon'), isTrue);
      expect(await ok('2026-03-10', 'date_equals:noon midnight'), isTrue);
      expect(await ok('2026-03-10T12:00', 'date_equals:now noon'), isTrue);
      expect(await ok('2026-03-10T12:00', 'date_equals:noon now'), isTrue);
      expect(await ok('2026-03-11', 'date_equals:tomorrow midnight'), isTrue);
      expect(await ok('2026-03-11', 'date_equals:today tomorrow'), isTrue);
      // tomorrow and yesterday set the days, as PHP: they do not add up.
      expect(await ok('2026-03-11', 'date_equals:tomorrow tomorrow'), isTrue);
      expect(await ok('2026-03-11', 'date_equals:yesterday tomorrow'), isTrue);
      expect(await ok('2026-03-11', 'date_equals:+1 day tomorrow'), isTrue);
      expect(await ok('2026-03-09', 'date_equals:-2 weeks yesterday'), isTrue);
      expect(await ok('2026-03-02', 'date_equals:tomorrow 1 week ago'), isTrue);
      expect(await ok('2026-03-12', 'date_equals:tomorrow +1 day'), isTrue);
    });
  });

  // Offsets move the wall clock, as PHP 8.3 strtotime does: on the days
  // America/New_York changes its clocks (2026-03-08, 2026-11-01), PHP
  // gives each of these with TZ=America/New_York. In a zone without a
  // change on those days the wall clock and elapsed time agree.
  group('offsets on a day the clocks change', () {
    test('spring forward', () async {
      Clock.travelTo(DateTime(2026, 3, 8, 0, 30));
      expect(await ok('2026-03-08T03:30', 'date_equals:+3 hours'), isTrue);
      expect(await ok('2026-03-08T03:30', 'date_equals:+180 minutes'), isTrue);
      expect(
        await ok('2026-03-08T03:30', 'date_equals:+10800 seconds'),
        isTrue,
      );
      expect(await ok('2026-03-08T03:00', 'date_equals:+150 minutes'), isTrue);
      expect(await ok('2026-03-08T03:00', 'date_equals:+9000 secs'), isTrue);
      expect(await ok('2026-03-08T01:30', 'date_equals:+1 hour'), isTrue);
      expect(
        await ok('2026-03-09T03:00', 'date_equals:tomorrow +3 hours'),
        isTrue,
      );
      expect(
        await ok('2026-03-09T13:00', 'date_equals:noon +25 hours'),
        isTrue,
      );
    });

    test('from the day before', () async {
      Clock.travelTo(DateTime(2026, 3, 7, 14, 30));
      expect(
        await ok('2026-03-08T03:00', 'date_equals:tomorrow +3 hours'),
        isTrue,
      );
      expect(
        await ok('2026-03-08T13:00', 'date_equals:noon +25 hours'),
        isTrue,
      );
      expect(await ok('2026-03-09T02:30', 'date_equals:+36 hours'), isTrue);
    });

    test('fall back', () async {
      Clock.travelTo(DateTime(2026, 11, 1, 0, 30));
      expect(await ok('2026-11-01T02:30', 'date_equals:+2 hours'), isTrue);
      expect(await ok('2026-11-01T02:30', 'date_equals:+7200 seconds'), isTrue);
      expect(await ok('2026-11-01T02:00', 'date_equals:+90 minutes'), isTrue);
    });
  });

  test('months overflow as strtotime (Jan 31 + 1 month is Mar 3)', () async {
    Clock.travelTo(DateTime(2026, 1, 31));
    expect(await ok('2026-03-03', 'date_equals:+1 month'), isTrue);
  });

  group('midnight', () {
    test('frozen at midnight, today and now are the same instant', () async {
      Clock.travelTo(DateTime(2026, 3, 10));
      expect(await ok('2026-03-10', 'date_equals:today'), isTrue);
      expect(await ok('2026-03-10', 'date_equals:now'), isTrue);
      expect(await ok('2026-03-10', 'after_or_equal:now'), isTrue);
      expect(await ok('2026-03-09T23:59:59', 'after_or_equal:today'), isFalse);
    });

    test('frozen at the last microsecond, today is still the day', () async {
      Clock.travelTo(DateTime(2026, 3, 10, 23, 59, 59, 999, 999));
      expect(await ok('2026-03-10', 'after_or_equal:today'), isTrue);
      expect(await ok('2026-03-10T23:59:59.999999', 'before:tomorrow'), isTrue);
      expect(await ok('2026-03-11', 'before:tomorrow'), isFalse);
      expect(await ok('2026-03-11', 'date_equals:tomorrow'), isTrue);
    });

    test('a frozen UTC time is read in local time', () async {
      final local = DateTime(2026, 3, 10, 6);
      Clock.travelTo(local.toUtc());
      expect(await ok('2026-03-10', 'date_equals:today'), isTrue);
    });

    // A TZDateTime answers toLocal() in package:timezone's local zone
    // (UTC unless set), not the process's. The first test shows it with
    // TZ=America/New_York (today is 2026-03-10 there); the second in any
    // zone, by setting package:timezone's local zone to one whose date
    // differs from the process's.
    test('a frozen Clock.nowIn time is read in the process zone', () async {
      final instant = DateTime.utc(2026, 3, 11, 2);
      Clock.travelTo(instant);
      Clock.travelTo(Clock.nowIn('America/Los_Angeles'));
      expect(await ok(day(instant.toLocal()), 'date_equals:today'), isTrue);
    });

    test('package:timezone\'s local zone does not count', () async {
      final instant = DateTime.utc(2026, 3, 11, 2);
      Clock.timeZone('UTC'); // loads the zones
      final saved = tz.local;
      addTearDown(() => tz.setLocalLocation(saved));
      tz.setLocalLocation(
        tz.getLocation(
          instant.toLocal().day == 11
              ? 'Pacific/Pago_Pago'
              : 'Pacific/Kiritimati',
        ),
      );
      Clock.travelTo(tz.TZDateTime.from(instant, tz.getLocation('Asia/Tokyo')));
      expect(await ok(day(instant.toLocal()), 'date_equals:today'), isTrue);
    });
  });

  test(
    'the parameter is read when the rule runs, not when it is built',
    () async {
      Clock.travelTo(DateTime(2026, 3, 10, 9));
      final validator = {'a': Rules.required().date().afterOrEqual('today')};
      expect(await ok('2026-03-10', validator['a']!), isTrue);
      Clock.travel(const Duration(days: 1));
      expect(await ok('2026-03-10', validator['a']!), isFalse);
      expect(await ok('2026-03-11', validator['a']!), isTrue);
    },
  );

  test(
    'the issue: required|date|after_or_equal:today and the builder',
    () async {
      Clock.travelTo(DateTime(2026, 3, 10, 9));
      expect(
        await errors(
          {'published_at': '2099-01-01'},
          {'published_at': 'required|date|after_or_equal:today'},
        ),
        isEmpty,
      );
      expect(
        await errors(
          {'published_at': '2099-01-01'},
          {'published_at': Rules.required().date().afterOrEqual('today')},
        ),
        isEmpty,
      );
      expect(await ok('2026-03-10', [Rules.afterOrEqual('today')]), isTrue);
      expect(await ok('2026-03-09', Rules.after('yesterday')), isFalse);
      expect(await ok('2026-03-10', Rules.before('tomorrow')), isTrue);
      expect(await ok('2026-03-10', Rules.beforeOrEqual('today')), isTrue);
      expect(await ok('2026-03-10', Rules.dateEquals('today')), isTrue);
      expect(await ok('2026-03-17T09:00', Rules.after('+1 week')), isFalse);
      expect(await ok('2026-03-17T09:01', Rules.after('+1 week')), isTrue);
    },
  );

  group('fields', () {
    setUp(() => Clock.travelTo(DateTime(2026, 3, 10, 14, 30)));

    test('another field is still compared', () async {
      expect(
        await errors(
          {'a': '2026-03-12', 'start': '2026-03-11'},
          {'a': 'after:start'},
        ),
        isEmpty,
      );
      expect(
        await errors(
          {'a': '2026-03-12', 'start': '2026-03-13'},
          {'a': 'after:start'},
        ),
        isNotEmpty,
      );
      expect(
        await errors(
          {'a': '2026-03-12', 'start': '2026-03-13'},
          {'a': Rules.before('start')},
        ),
        isEmpty,
      );
    });

    test('a field absent from the input still fails', () async {
      expect(await ok('2026-03-12', 'after:start'), isFalse);
    });

    test('a keyword wins over a field of the same name, as Laravel', () async {
      // Laravel's compareDates reads the parameter as a date first
      // (Date::parse('today')) and the field only when that fails.
      expect(
        await errors(
          {'a': '2026-03-10T12:00', 'today': '2030-01-01'},
          {'a': 'after:today'},
        ),
        isEmpty,
      );
      expect(
        await errors(
          {'a': '2026-03-10T15:00', 'now': '2020-01-01'},
          {'a': 'before:now'},
        ),
        isNotEmpty,
      );
    });

    test('a field holding a relative word is not a date', () async {
      // Unchanged: input is read by DateTime.tryParse only.
      expect(
        await errors(
          {'a': '2026-03-12', 'start': 'today'},
          {'a': 'after:start'},
        ),
        isNotEmpty,
      );
      expect(await ok('today', 'after:2020-01-01'), isFalse);
      expect(await ok('today', 'date'), isFalse);
    });
  });

  group('messages', () {
    setUp(() => Clock.travelTo(DateTime(2026, 3, 10, 14, 30)));

    test('a relative date is shown as written', () async {
      expect(await errors({'a': '2026-03-01'}, {'a': 'after:today'}), {
        'a': ['The a field must be a date after today.'],
      });
      expect(
        await errors({'a': '2026-03-01'}, {'a': 'after_or_equal:+1 week'}),
        {
          'a': ['The a field must be a date after or equal to +1 week.'],
        },
      );
      expect(await errors({'a': '2026-03-11'}, {'a': 'before:tomorrow'}), {
        'a': ['The a field must be a date before tomorrow.'],
      });
      expect(await errors({'a': '2026-03-11'}, {'a': 'date_equals:today'}), {
        'a': ['The a field must be a date equal to today.'],
      });
      expect(
        await errors({'a': '2026-03-11'}, {'a': 'before_or_equal:1 day ago'}),
        {
          'a': ['The a field must be a date before or equal to 1 day ago.'],
        },
      );
    });

    test('a relative date is not given a display name', () async {
      // Laravel's replaceBefore: a parameter strtotime reads stays as it
      // is; only a field gets getDisplayableAttribute.
      for (final rule in ['after', 'date_equals']) {
        expect(
          await Validator(
            {'a': '2026-03-01'},
            {'a': '$rule:today'},
            attributes: {'today': 'the publish day'},
          ).run(),
          {
            'a': [contains(' today.')],
          },
          reason: rule,
        );
      }
      expect(
        await Validator(
          {'a': '2026-03-01'},
          {'a': 'after:1_day_ago'},
          attributes: {'1_day_ago': 'x'},
        ).run(),
        {
          'a': ['The a field must be a date after x.'],
        },
      );
    });

    test('a field is still shown by its name', () async {
      expect(
        await errors(
          {'a': '2026-03-01', 'start_date': '2026-03-05'},
          {'a': 'after:start_date'},
        ),
        {
          'a': ['The a field must be a date after start date.'],
        },
      );
    });
  });

  group('a parameter that is neither a date nor a field', () {
    Future<(Map<String, List<String>>, List<String>)> logged(
      Map<String, Object?> data,
      Map<String, Object> rules,
    ) async {
      final log = MemoryHandler();
      final container = Container()..instance<Logger>(Logger(handlers: [log]));
      final result = await Validator(data, rules, container: container).run();
      return (
        result,
        [for (final record in log.matching(LogLevel.warning)) record.message],
      );
    }

    setUp(() => Clock.travelTo(DateTime(2026, 3, 10, 14, 30)));

    test('never throws, whatever it is', () {
      for (final parameter in [
        'next monday',
        '+1 fortnite',
        '1 day later',
        'first day of next month',
        'Friday 25 December 2026',
        '+999999999 years',
        'start_date',
        'items.*.start',
        'tomorow',
        'monday',
        '+1',
        '-1',
        '-1.x',
        'b.A. 1',
        'start day',
        '- 2',
        '2026-01-01',
        '2026-01-01 10:00:00',
        '2026-01-01T10:00:00+07:00',
        'today',
        '+1 week',
        '3 days ago',
      ]) {
        expect(Rules.after(parameter), isA<Rule>(), reason: parameter);
        expect(Rules.required().afterOrEqual(parameter), isA<RuleBuilder>());
        expect(RuleParser.parse('after:$parameter'), hasLength(1));
        expect(
          () => Validator({}, {'a': 'before:$parameter'}),
          returnsNormally,
        );
      }
    });

    test('a field whose name has spaces or date words is read', () async {
      expect(
        await errors(
          {'a': '2026-03-12', 'start day': '2026-03-11'},
          {'a': 'after:start day'},
        ),
        isEmpty,
      );
      expect(
        await errors(
          {'a': '2026-03-12', 'pay month': '2026-03-13'},
          {'a': 'before:pay month'},
        ),
        isEmpty,
      );
      expect(
        await errors(
          {
            'a': '2026-03-12',
            'meta': {'start day': '2026-03-13'},
          },
          {'a': 'after:meta.start day'},
        ),
        isNotEmpty,
      );
    });

    test('fails the rule and logs a warning naming it, once', () async {
      final (first, warnings) = await logged(
        {'a': '2099-01-01'},
        {'a': 'after:next monday'},
      );
      expect(first, {
        'a': ['The a field must be a date after next monday.'],
      });
      expect(warnings, [
        allOf(
          contains(
            'date rule parameter "next monday" is neither a date '
            'Daravel reads nor a field in the input',
          ),
          contains('now, today, tomorrow, yesterday, midnight, noon'),
          contains('+1 day'),
        ),
      ]);
      final (again, more) = await logged(
        {'a': '2099-01-01'},
        {'a': 'before_or_equal:next monday'},
      );
      expect(again, isNotEmpty);
      expect(more, isEmpty);
    });

    test('a parameter of each kind that looks like a date is logged', () async {
      for (final parameter in [
        'friday',
        'Friday 25 December 2026',
        '+1 weak',
        'last friday',
        'next week x',
        '3 weekdays',
      ]) {
        final (result, warnings) = await logged(
          {'a': '2026-03-12'},
          {'a': 'date_equals:$parameter'},
        );
        expect(result, isNotEmpty, reason: parameter);
        expect(warnings, [contains('"$parameter"')], reason: parameter);
      }
    });

    test('the warning holds no value of the input', () async {
      final (_, warnings) = await logged(
        {'a': 'SECRET-a', 'b': 'SECRET-b'},
        {'a': 'after:thursday', 'b': 'date_equals:a'},
      );
      expect(warnings, hasLength(1));
      expect(warnings.single, isNot(contains('SECRET')));
    });

    test('a line break in the parameter cannot start a log line', () async {
      final (_, warnings) = await logged(
        {'a': '2026-03-12'},
        {'a': Rules.after('next monday\n[2026-03-10] production.ERROR: x')},
      );
      expect(warnings, hasLength(1));
      expect(warnings.single, isNot(contains('\n')));
      expect(warnings.single, contains(r'"next monday\n[2026-03-10]'));
      final (_, more) = await logged(
        {'a': '2026-03-12'},
        {'a': Rules.after('next tuesday\r\u2028\u0085')},
      );
      expect(more.single, contains(r'"next tuesday\r\u2028\u0085"'));
    });

    test('a long parameter is cut to 100 characters', () async {
      final parameter = 'next wednesday ${'x' * 1000}';
      final (_, warnings) = await logged(
        {'a': '2026-03-12'},
        {'a': Rules.after(parameter)},
      );
      expect(
        warnings.single,
        contains('"${parameter.substring(0, 100)}…" is neither'),
      );
      expect(warnings.single.length, lessThan(500));
    });

    test('two long parameters alike in their first 100 characters share '
        'one warning', () async {
      final prefix = 'next thursday ${'y' * 100}';
      final (_, warnings) = await logged(
        {'a': '2026-03-12'},
        {
          'a': [Rules.after('${prefix}A'), Rules.before('${prefix}B')],
        },
      );
      expect(warnings, hasLength(1));
    });

    test(
      'nothing is logged for a field, a date or a field-like name',
      () async {
        final (result, warnings) = await logged(
          {
            'a': '2026-03-12',
            'b': '2026-03-12',
            'c': '2026-03-12',
            'next week': 'not a date',
          },
          {
            'a': [
              'after:start_date',
              'after:items.*.start',
              'after:tomorow',
              'after:-1',
              'after:+1',
              'after:b.A. 1',
              'after:next week',
            ],
            'b': ['after:today', 'before:+1 week', 'after:2026-01-01'],
            'c': ['after_or_equal:b'],
          },
        );
        expect(result.keys, ['a']);
        expect(warnings, isEmpty);
      },
    );
  });
}
