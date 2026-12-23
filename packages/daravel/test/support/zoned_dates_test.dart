import 'package:daravel/daravel.dart';
import 'package:test/test.dart';
import 'package:timezone/timezone.dart' as tz;

// The calendar helpers of a date in a zone (`Clock.nowIn`): the answer is in
// that zone, as Carbon's. The expected values are PHP 8.3's (`setTime()` and
// `modify()`, which Carbon calls), the days of a clock change included.
void main() {
  setUp(() => Clock.travelTo(DateTime.utc(2026, 1, 30, 18, 15, 30, 123, 456)));
  tearDown(Clock.restore);

  tz.TZDateTime at(
    String zone,
    int year,
    int month,
    int day, [
    int hour = 0,
    int minute = 0,
  ]) => tz.TZDateTime(Clock.timeZone(zone), year, month, day, hour, minute);

  test('every helper stays in the zone and names the instant there', () {
    // 01:15:30 on Saturday, 31 January in Jakarta, still the 30th in UTC.
    final date = Clock.nowIn('Asia/Jakarta');
    final answers = <String, (DateTime, DateTime)>{
      'startOfDay': (date.startOfDay, DateTime.utc(2026, 1, 30, 17)),
      'endOfDay': (
        date.endOfDay,
        DateTime.utc(2026, 1, 31, 16, 59, 59, 999, 999),
      ),
      'startOfWeek': (date.startOfWeek, DateTime.utc(2026, 1, 25, 17)),
      'endOfWeek': (
        date.endOfWeek,
        DateTime.utc(2026, 2, 1, 16, 59, 59, 999, 999),
      ),
      'startOfMonth': (date.startOfMonth, DateTime.utc(2025, 12, 31, 17)),
      'endOfMonth': (
        date.endOfMonth,
        DateTime.utc(2026, 1, 31, 16, 59, 59, 999, 999),
      ),
      'startOfYear': (date.startOfYear, DateTime.utc(2025, 12, 31, 17)),
      'endOfYear': (
        date.endOfYear,
        DateTime.utc(2026, 12, 31, 16, 59, 59, 999, 999),
      ),
      'addMonths': (
        date.addMonths(1),
        DateTime.utc(2026, 3, 2, 18, 15, 30, 123, 456),
      ),
      'subMonthsNoOverflow': (
        date.subMonthsNoOverflow(2),
        DateTime.utc(2025, 11, 29, 18, 15, 30, 123, 456),
      ),
      'addYears': (
        date.addYears(1),
        DateTime.utc(2027, 1, 30, 18, 15, 30, 123, 456),
      ),
    };
    for (final MapEntry(:key, value: (answer, instant)) in answers.entries) {
      expect(answer.toUtc(), tz.TZDateTime.from(instant, tz.UTC), reason: key);
      expect(
        answer,
        isA<tz.TZDateTime>().having(
          (date) => date.location.name,
          'zone',
          'Asia/Jakarta',
        ),
        reason: key,
      );
    }
  });

  test('the zone UTC asked for by name', () {
    expect(
      Clock.nowIn('UTC').startOfDay.isAtSameMomentAs(DateTime.utc(2026, 1, 30)),
      isTrue,
    );
  });

  test('a midnight the clocks skip is 01:00, as in Carbon', () {
    for (final (zone, date, start) in [
      (
        'America/Sao_Paulo',
        at('America/Sao_Paulo', 2018, 11, 4, 12).startOfDay,
        '2018-11-04 01:00:00.000-0200',
      ),
      (
        'Africa/Cairo',
        at('Africa/Cairo', 2023, 4, 28, 12).startOfDay,
        '2023-04-28 01:00:00.000+0300',
      ),
      (
        'Africa/Cairo, half past midnight a month later',
        at('Africa/Cairo', 2024, 3, 26, 0, 30).addMonths(1),
        '2024-04-26 01:30:00.000+0300',
      ),
      (
        'Europe/Berlin, 02:30 two months later',
        at('Europe/Berlin', 2024, 1, 31, 2, 30).addMonths(2),
        '2024-03-31 03:30:00.000+0200',
      ),
    ]) {
      expect('$date', start, reason: zone);
    }
  });

  test('the other side of a clock change has its own offset', () {
    expect(
      '${at('America/Sao_Paulo', 2018, 11, 20, 12).startOfMonth}',
      '2018-11-01 00:00:00.000-0300',
    );
    expect(
      '${at('Africa/Cairo', 2023, 4, 30, 12).startOfWeek}',
      '2023-04-24 00:00:00.000+0200',
    );
  });

  test('a time shown twice stays on the side the date was on', () {
    expect(
      '${at('Africa/Cairo', 2024, 10, 31, 12).endOfDay}',
      '2024-10-31 23:59:59.999999+0300',
    );
    expect(
      '${at('America/New_York', 2024, 10, 3, 1, 30).addMonths(1)}',
      '2024-11-03 01:30:00.000-0400',
    );
    expect(
      '${at('America/New_York', 2024, 12, 3, 1, 30).subMonths(1)}',
      '2024-11-03 01:30:00.000-0500',
    );
    // Havana shows midnight twice on this day.
    final havana = Clock.timeZone('America/Havana');
    expect(
      '${at('America/Havana', 2024, 11, 3, 12).startOfDay}',
      '2024-11-03 00:00:00.000-0500',
    );
    expect(
      '${tz.TZDateTime.from(DateTime.utc(2024, 11, 3, 4, 30), havana).startOfDay}',
      '2024-11-03 00:00:00.000-0400',
    );
  });

  test('a change of the standard offset has no side to stay on', () {
    expect(
      '${at('Asia/Almaty', 2024, 2, 15, 12).endOfMonth}',
      '2024-02-29 23:59:59.999999+0500',
    );
    expect(
      '${at('Europe/Volgograd', 2020, 11, 27, 1, 30).addMonths(1)}',
      '2020-12-27 01:30:00.000+0300',
    );
  });

  test('UTC and local dates answer as before', () {
    final utc = DateTime.utc(2026, 1, 31, 1, 15);
    expect(utc.startOfDay, DateTime.utc(2026, 1, 31));
    expect(utc.addMonths(1), DateTime.utc(2026, 3, 3, 1, 15));
    final local = DateTime(2026, 1, 31, 1, 15);
    expect(local.startOfDay, DateTime(2026, 1, 31));
    expect(local.addMonths(1), DateTime(2026, 3, 3, 1, 15));
  });
}
