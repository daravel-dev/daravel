import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// What the driver says about a session that is not at UTC, without a
/// server: the answer of the probe, the offset as text, the warning.
void main() {
  group('the session offset', () {
    test('is read from the probe answer, as a number or its text', () {
      expect(MySqlDriver.sessionOffsetOf(25200), 25200);
      expect(MySqlDriver.sessionOffsetOf('25200'), 25200);
      expect(MySqlDriver.sessionOffsetOf(' -3600 '), -3600);
      expect(MySqlDriver.sessionOffsetOf(BigInt.zero), 0);
      expect(MySqlDriver.sessionOffsetOf('0'), 0);
      expect(MySqlDriver.sessionOffsetOf(null), isNull);
      expect(MySqlDriver.sessionOffsetOf('SYSTEM'), isNull);
      expect(MySqlDriver.sessionOffsetOf(1.5), isNull);
      expect(MySqlDriver.sessionOffsetOf(BigInt.two.pow(80)), isNull);
    });

    test('is written as a UTC offset', () {
      expect(MySqlDriver.offsetText(0), '+00:00');
      expect(MySqlDriver.offsetText(25200), '+07:00');
      expect(MySqlDriver.offsetText(-18000), '-05:00');
      expect(MySqlDriver.offsetText(19800), '+05:30');
      expect(MySqlDriver.offsetText(20700), '+05:45');
      expect(MySqlDriver.offsetText(-1800), '-00:30');
      expect(MySqlDriver.offsetText(50400), '+14:00');
      expect(MySqlDriver.offsetText(1), '+00:00:01');
      expect(MySqlDriver.offsetText(-3661), '-01:01:01');
    });

    test('is not warned about at UTC', () {
      expect(MySqlDriver.sessionOffsetWarning('mysql', 0), isNull);
      expect(
        MySqlDriver.sessionOffsetWarning('mysql', 0, timeZone: '+00:00'),
        isNull,
      );
    });

    test('east of UTC: each TIMESTAMP is stored before the real instant', () {
      final warning = MySqlDriver.sessionOffsetWarning('main', 25200)!;
      expect(warning, startsWith('MySQL connection [main]: '));
      expect(warning, contains('the session time zone is UTC+07:00, not UTC'));
      expect(warning, contains('DB_TIMEZONE is not set'));
      expect(warning, contains('07:00 (hh:mm) before the real instant'));
      expect(warning, contains('DB_TIMEZONE=+00:00'));
      expect(warning, contains('keep their shift'));
    });

    test('west of UTC: after it, and DB_TIMEZONE is named when set', () {
      final warning = MySqlDriver.sessionOffsetWarning(
        'mysql',
        -19800,
        timeZone: '-05:30',
      )!;
      expect(warning, contains('the session time zone is UTC-05:30, not UTC'));
      expect(warning, contains('(DB_TIMEZONE=-05:30)'));
      expect(warning, isNot(contains('is not set')));
      expect(warning, contains('05:30 (hh:mm) after the real instant'));
    });
  });
}
