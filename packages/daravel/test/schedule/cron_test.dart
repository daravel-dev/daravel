import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  dayFieldTests();
  test('parses ranges, steps, lists, names and aliases', () {
    final every5 = CronExpression.parse('*/5 * * * *');
    expect(every5.matches(DateTime.utc(2026, 10, 24, 12, 0)), isTrue);
    expect(every5.matches(DateTime.utc(2026, 10, 24, 12, 5)), isTrue);
    expect(every5.matches(DateTime.utc(2026, 10, 24, 12, 7)), isFalse);

    final office = CronExpression.parse('30 9-17/4 * JAN,jun mon-fri');
    expect(office.matches(DateTime.utc(2026, 1, 5, 9, 30)), isTrue); // Monday
    expect(office.matches(DateTime.utc(2026, 1, 5, 13, 30)), isTrue);
    expect(office.matches(DateTime.utc(2026, 1, 5, 10, 30)), isFalse);
    expect(office.matches(DateTime.utc(2026, 1, 4, 9, 30)), isFalse); // Sunday
    expect(office.matches(DateTime.utc(2026, 2, 2, 9, 30)), isFalse); // Feb

    expect(CronExpression.parse('@hourly').expression, '0 * * * *');
    expect(
      CronExpression.parse('@daily').matches(DateTime.utc(2026, 1, 1)),
      isTrue,
    );
    // Sunday as 7 is normalised to 0.
    expect(
      CronExpression.parse('0 0 * * 7').matches(DateTime.utc(2026, 1, 4)),
      isTrue,
    );
  });

  test('L in the day-of-month field is the last day of the month', () {
    // Laravel's cron-expression knows it too; only as the whole field here.
    final cron = CronExpression.parse('0 0 L * *');
    expect(
      [
        for (var day = 1; day <= 30; day++)
          if (cron.matches(DateTime.utc(2026, 4, day))) day,
      ],
      [30],
    );
    expect(
      CronExpression.parse('0 0 L 2 *').next(DateTime.utc(2027, 3)),
      DateTime.utc(2028, 2, 29),
    );
    // Beside a restricted weekday: either of them.
    final either = CronExpression.parse('0 0 L * 1');
    expect(either.matches(DateTime.utc(2026, 4, 30)), isTrue); // Thursday
    expect(either.matches(DateTime.utc(2026, 4, 27)), isTrue); // Monday
    expect(either.matches(DateTime.utc(2026, 4, 28)), isFalse);
    for (final invalid in [
      'L * * * *',
      '* L * * *',
      '* * * L *',
      '* * * * L',
      '0 0 15,L * *',
      '0 0 L-3 * *',
      '0 0 L/2 * *',
    ]) {
      expect(
        () => CronExpression.parse(invalid),
        throwsA(isA<CronFormatException>()),
        reason: invalid,
      );
    }
  });

  test('every day and month name is its own number', () {
    const days = ['sun', 'mon', 'tue', 'wed', 'thu', 'fri', 'sat'];
    for (final (at, name) in days.indexed) {
      final cron = CronExpression.parse('0 0 * * $name');
      // 4 January 2026 is a Sunday.
      expect(
        [
          for (var day = 0; day < 7; day++)
            if (cron.matches(DateTime.utc(2026, 1, 4 + day))) day,
        ],
        [at],
        reason: name,
      );
    }
    const months = [
      'jan', 'feb', 'mar', 'apr', 'may', 'jun', //
      'jul', 'aug', 'sep', 'oct', 'nov', 'dec',
    ];
    for (final (at, name) in months.indexed) {
      final cron = CronExpression.parse('0 0 1 $name *');
      expect(
        [
          for (var month = 1; month <= 12; month++)
            if (cron.matches(DateTime.utc(2026, month))) month,
        ],
        [at + 1],
        reason: name,
      );
    }
  });

  test('rejects malformed expressions', () {
    for (final bad in [
      '* * * *',
      '60 * * * *',
      '* 24 * * *',
      'a * * * *',
      '*/0 * * * *',
      '5-1 * * * *',
    ]) {
      expect(
        () => CronExpression.parse(bad),
        throwsA(isA<CronFormatException>()),
        reason: bad,
      );
    }
  });

  test('next() finds the following match across day/month boundaries', () {
    final nightly = CronExpression.parse('0 3 * * *');
    expect(
      nightly.next(DateTime.utc(2026, 10, 24, 3, 0)),
      DateTime.utc(2026, 10, 25, 3),
    );
    expect(
      nightly.next(DateTime.utc(2026, 10, 24, 2, 59)),
      DateTime.utc(2026, 10, 24, 3),
    );
    final monthly = CronExpression.parse('0 0 1 * *');
    expect(monthly.next(DateTime.utc(2026, 10, 24)), DateTime.utc(2026, 11, 1));
    final feb29 = CronExpression.parse('0 0 29 2 *');
    expect(feb29.next(DateTime.utc(2026, 1, 1)), DateTime.utc(2028, 2, 29));
    final weekday = CronExpression.parse('0 9 * * 1-5');
    expect(
      weekday.next(DateTime.utc(2026, 10, 24, 10)),
      DateTime.utc(2026, 10, 26, 9),
    ); // Sat → Mon
  });
}

void dayFieldTests() {
  test('day-of-month and day-of-week are OR-ed when both are set', () {
    // `0 0 1 * 1`: the first of the month, and every Monday (Vixie cron,
    // Laravel's cron-expression); it used to require both at once.
    final both = CronExpression.parse('0 0 1 * 1');
    expect(
      both.matches(DateTime.utc(2026, 7, 1)),
      isTrue,
      reason: 'a Wednesday the 1st',
    );
    expect(
      both.matches(DateTime.utc(2026, 6, 8)),
      isTrue,
      reason: 'a Monday the 8th',
    );
    expect(both.matches(DateTime.utc(2026, 6, 9)), isFalse);
    expect(both.next(DateTime.utc(2026, 6, 2)), DateTime.utc(2026, 6, 8));
    // With one field unrestricted the other alone decides.
    expect(
      CronExpression.parse('0 0 * * 1').matches(DateTime.utc(2026, 7, 1)),
      isFalse,
    );
    expect(
      CronExpression.parse('0 0 1 * *').matches(DateTime.utc(2026, 6, 8)),
      isFalse,
    );
    // A step on `*` (`*/15`) is not a restriction in Vixie cron: both must
    // hold, so a Monday that is not the 1st or 16th does not match.
    expect(
      CronExpression.parse('0 0 */15 * 1').matches(DateTime.utc(2026, 6, 8)),
      isFalse,
    );
  });

  test('`?` leaves its day field unrestricted, as `*` does (Laravel 13.40, '
      'dragonmantank/cron-expression 3.6.1)', () {
    List<String> dueIn(String expression) {
      final cron = CronExpression.parse(expression);
      return [
        for (var day = 1; day <= 30; day++)
          if (cron.matches(DateTime.utc(2026, 11, day))) '$day',
      ];
    }

    // November 2026: Mondays are the 2nd, 9th, 16th, 23rd and 30th.
    expect(dueIn('0 0 ? * 1'), ['2', '9', '16', '23', '30']);
    expect(dueIn('0 0 15 * ?'), ['15']);
    expect(dueIn('0 0 15 * 1'), [
      '2',
      '9',
      '15',
      '16',
      '23',
      '30',
    ], reason: 'both restricted: either matches');
  });

  test('`?` is refused where Laravel refuses it', () {
    for (final expression in [
      '? 0 * * *',
      '0 ? * * *',
      '0 0 * ? *',
      '0 0 ? * ?',
      '0 0 ?/2 * *',
      '0 0 1,? * *',
    ]) {
      expect(
        () => CronExpression.parse(expression),
        throwsA(isA<CronFormatException>()),
        reason: expression,
      );
    }
  });

  test('next of a local time is a local time after it', () {
    final everyMinute = CronExpression.parse('* * * * *');
    final after = DateTime(2026, 1, 15, 10, 0, 20);
    expect(everyMinute.next(after), DateTime(2026, 1, 15, 10, 1));
    expect(everyMinute.next(after)!.isUtc, isFalse);
    // Every hour of a year, over the changes of the clock where there are
    // some: never back, and never the same again.
    final half = CronExpression.parse('30 * * * *');
    for (var hour = 0; hour < 366 * 24; hour++) {
      final time = DateTime(2026)
          .add(Duration(hours: hour, minutes: 30, seconds: 5));
      final next = half.next(time)!;
      expect(next.isAfter(time), isTrue, reason: '$time');
      expect(
        next.difference(time),
        lessThanOrEqualTo(const Duration(hours: 2)),
        reason: '$time',
      );
    }
  });
}
