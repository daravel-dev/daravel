import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// What the driver says about a session that is not at UTC, without a
/// server: the answer of the probe, the offset as text, the warning.
void main() {
  group('the session time zone the driver asks for', () {
    MySqlDriver configured(Map<String, Object?> options) =>
        MySqlDriver.fromConfig(
          'mysql',
          ConnectionConfig(driver: 'mysql', database: 'shop', options: options),
        );

    test('is UTC when DB_TIMEZONE is not set', () {
      expect(MySqlDriver.defaultSessionTimeZone, '+00:00');
      final driver = configured(const {});
      expect(driver.timeZone, isNull);
      expect(driver.sessionTimeZone, '+00:00');
    });

    test('is UTC when DB_TIMEZONE is empty or blank, not a zone named by an '
        'empty string', () {
      for (final blank in const ['', ' ', '\t ']) {
        final driver = configured({'timezone': blank});
        expect(driver.timeZone, isNull, reason: '"$blank"');
        expect(driver.sessionTimeZone, '+00:00', reason: '"$blank"');
      }
      expect(MySqlDriver.timeZoneOption(null), isNull);
    });

    test('is DB_TIMEZONE as written, without the blanks around it', () {
      expect(
        configured(const {'timezone': '+07:00'}).sessionTimeZone,
        '+07:00',
      );
      expect(
        configured(const {'timezone': ' Asia/Jakarta '}).sessionTimeZone,
        'Asia/Jakarta',
      );
      // The way back to the session of 1.27: the server's own zone.
      final system = configured(const {'timezone': 'SYSTEM'});
      expect(system.timeZone, 'SYSTEM');
      expect(system.sessionTimeZone, 'SYSTEM');
      expect(MySqlDriver.timeZoneOption(7), '7');
    });

    test('is the same for a driver built without a configuration', () {
      expect(
        MySqlDriver(host: 'h', database: 'd').sessionTimeZone,
        MySqlDriver.defaultSessionTimeZone,
      );
      expect(
        MySqlDriver(
          host: 'h',
          database: 'd',
          timeZone: '-05:00',
        ).sessionTimeZone,
        '-05:00',
      );
    });
  });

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

    test('east of UTC, DB_TIMEZONE not set: an init command moved the session, '
        'stored before the real instant, and how to undo or keep that', () {
      final warning = MySqlDriver.sessionOffsetWarning('main', 25200)!;
      expect(warning, startsWith('MySQL connection [main]: '));
      expect(warning, contains('the session time zone is UTC+07:00, not UTC'));
      expect(
        warning,
        contains(
          '(DB_TIMEZONE is not set and the driver asked for +00:00: an init '
          'command moved the session)',
        ),
      );
      expect(
        warning,
        contains('each date it writes 07:00 (hh:mm) before the real instant'),
      );
      expect(warning, contains('DATETIME columns are kept as written.'));
      expect(
        warning,
        contains(
          'Take the statement that sets time_zone out of the init commands',
        ),
      );
      expect(
        warning,
        contains('set DB_TIMEZONE to that zone, which also ends this warning'),
      );
      expect(warning, contains('keep their shift'));
      // The session is asked for UTC already: that is not the advice.
      expect(warning, isNot(contains('DB_TIMEZONE=+00:00')));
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

  group('warnOfSessionOffset', () {
    Future<List<String>> told(
      Future<Object?> Function() ask, {
      Duration timeout = MySqlDriver.probeGrace,
    }) async {
      final warnings = <String>[];
      await MySqlDriver.warnOfSessionOffset(
        'main',
        ask,
        onWarning: warnings.add,
        timeout: timeout,
      );
      return warnings;
    }

    test('tells the warning of the answer, once', () async {
      expect(await told(() async => '25200'), [
        MySqlDriver.sessionOffsetWarning('main', 25200),
      ]);
      expect(await told(() async => -3600), [
        MySqlDriver.sessionOffsetWarning('main', -3600),
      ]);
    });

    test(
      'says nothing at UTC, or for an answer that is not a number',
      () async {
        expect(await told(() async => '0'), isEmpty);
        expect(await told(() async => 0), isEmpty);
        expect(await told(() async => null), isEmpty);
        expect(await told(() async => 'SYSTEM'), isEmpty);
      },
    );

    test('a question that fails is not an error, and says nothing', () async {
      expect(
        await told(() async => throw StateError('no such function')),
        isEmpty,
      );
      expect(await told(() => throw StateError('thrown at once')), isEmpty);
    });

    test('a question that is not answered in time says nothing', () async {
      final never = Completer<Object?>();
      final watch = Stopwatch()..start();
      expect(
        await told(
          () => never.future,
          timeout: const Duration(milliseconds: 50),
        ),
        isEmpty,
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      // Answered late: still nothing, and no error anywhere.
      never.complete('25200');
      await Future<void>.delayed(Duration.zero);
    });

    test('an ordinary exception, of the question or of onWarning, is not an '
        'error either', () async {
      expect(
        await told(() async => throw Exception('server has gone away')),
        isEmpty,
      );
      expect(
        await told(() => throw const FormatException('bad packet')),
        isEmpty,
      );
      await MySqlDriver.warnOfSessionOffset(
        'main',
        () async => '25200',
        onWarning: (message) => throw Exception('log is full'),
      );
    });

    test('without a timeout of its own it gives up after probeGrace', () async {
      final never = Completer<Object?>();
      final warnings = <String>[];
      final watch = Stopwatch()..start();
      await MySqlDriver.warnOfSessionOffset(
        'main',
        () => never.future,
        onWarning: warnings.add,
      );
      expect(warnings, isEmpty);
      expect(
        watch.elapsed,
        greaterThan(MySqlDriver.probeGrace - const Duration(seconds: 1)),
      );
      expect(
        watch.elapsed,
        lessThan(MySqlDriver.probeGrace + const Duration(seconds: 3)),
      );
    }, timeout: const Timeout(Duration(seconds: 40)));

    test('waits five seconds for the answer unless told otherwise', () {
      expect(MySqlDriver.probeGrace, const Duration(seconds: 5));
    });

    test('an onWarning that throws does not fail the caller', () async {
      await MySqlDriver.warnOfSessionOffset(
        'main',
        () async => '25200',
        onWarning: (message) => throw StateError('log is closed'),
      );
    });
  });
}
