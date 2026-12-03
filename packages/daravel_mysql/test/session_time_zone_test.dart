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
      expect(MySqlDriver.sessionOffsetOf(BigInt.from(-12600)), -12600);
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

    test('is not warned about at UTC, and is for any other offset', () {
      expect(MySqlDriver.sessionOffsetWarning('mysql', 0), isNull);
      expect(
        MySqlDriver.sessionOffsetWarning('mysql', 0, timeZone: '+00:00'),
        isNull,
      );
      for (final offset in [1, -1, 60, 1800, -1800, 3599, 3600, 50400]) {
        expect(
          MySqlDriver.sessionOffsetWarning('mysql', offset),
          isNotNull,
          reason: '$offset',
        );
      }
    });

    test('east of UTC, DB_TIMEZONE not set: stored before the real instant, '
        'and how to keep or change the session', () {
      final warning = MySqlDriver.sessionOffsetWarning('main', 25200)!;
      expect(warning, startsWith('MySQL connection [main]: '));
      expect(warning, contains('the session time zone is UTC+07:00, not UTC'));
      expect(warning, contains('(DB_TIMEZONE is not set: '));
      expect(
        warning,
        contains('each date it writes 07:00 (hh:mm) before the real instant'),
      );
      expect(warning, contains('DATETIME columns are kept as written.'));
      expect(warning, contains('A new database: set DB_TIMEZONE=+00:00.'));
      expect(warning, contains('keep their shift'));
      expect(warning, contains('SELECT @@global.time_zone'));
      expect(warning, contains('which also ends this warning'));
    });

    test('west of UTC, DB_TIMEZONE set: after it, the setting as written, '
        'and no word about ending the warning', () {
      final warning = MySqlDriver.sessionOffsetWarning(
        'reports',
        -12600,
        timeZone: 'America/St_Johns',
      )!;
      expect(warning, startsWith('MySQL connection [reports]: '));
      expect(warning, contains('the session time zone is UTC-03:30, not UTC'));
      expect(warning, contains('(DB_TIMEZONE=America/St_Johns)'));
      expect(warning, isNot(contains('is not set')));
      expect(
        warning,
        contains('each date it writes 03:30 (hh:mm) after the real instant'),
      );
      expect(warning, contains('DATETIME columns are kept as written.'));
      expect(warning, isNot(contains('ends this warning')));
      expect(warning, isNot(contains('DB_TIMEZONE=+00:00')));
      expect(warning, contains('keep their shift'));
    });
  });
}
