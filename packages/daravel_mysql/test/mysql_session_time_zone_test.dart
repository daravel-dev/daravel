@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// The warning for a session that is not at UTC, against a real server:
/// runs only with `DARAVEL_TEST_MYSQL`, on MySQL or MariaDB, e.g.
/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test(
      'session time zone warning (skipped: DARAVEL_TEST_MYSQL not set)',
      () {},
      skip: true,
    );
    return;
  }
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');

  late List<String> warnings;
  final drivers = <MySqlDriver>[];

  /// A driver for the server with `DB_TIMEZONE` [timeZone] (not set: null)
  /// and the init commands [init].
  MySqlDriver driver({String? timeZone, List<String> init = const []}) {
    final driver = MySqlDriver(
      name: 'mysql',
      host: uri.host,
      port: uri.hasPort ? uri.port : 3306,
      database: uri.path.replaceFirst('/', ''),
      username: user.first,
      password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
      maxConnections: 2,
      timeZone: timeZone,
      initCommands: init,
      onWarning: warnings.add,
    );
    drivers.add(driver);
    return driver;
  }

  setUp(() => warnings = <String>[]);

  tearDown(() async {
    for (final driver in drivers) {
      await driver.close();
    }
    drivers.clear();
  });

  test('a session at UTC is not warned about', () async {
    final at = driver(timeZone: '+00:00');
    await at.connect();
    expect(warnings, isEmpty);
    final rows = await at.select(MySqlDriver.sessionOffsetQuery);
    expect(MySqlDriver.sessionOffsetOf(rows.single['session_offset']), 0);
  });

  test('DB_TIMEZONE=+07:00 is the choice of the application: the session is '
      'there, and nothing is said', () async {
    final east = driver(timeZone: '+07:00');
    await east.connect();
    final rows = await east.select(MySqlDriver.sessionOffsetQuery);
    expect(MySqlDriver.sessionOffsetOf(rows.single['session_offset']), 25200);
    expect(warnings, isEmpty);
  });

  test('an init command that moves the session is warned about, once, '
      'when the pool opens', () async {
    final west = driver(init: ["SET time_zone = '-05:30'"]);
    await west.connect();
    expect(warnings, hasLength(1));
    expect(warnings.single, contains('UTC-05:30, not UTC'));
    expect(warnings.single, contains('DB_TIMEZONE is not set'));
    expect(warnings.single, contains('after the real instant'));
    // An open pool is not asked again, and its queries do not warn.
    await west.connect();
    await west.select('SELECT 1 AS one');
    expect(warnings, hasLength(1));
  });

  test('without DB_TIMEZONE the warning follows the server', () async {
    final plain = driver();
    await plain.connect();
    final rows = await plain.select(MySqlDriver.sessionOffsetQuery);
    final offset = MySqlDriver.sessionOffsetOf(rows.single['session_offset']);
    expect(offset, isNotNull);
    if (offset == 0) {
      expect(warnings, isEmpty);
    } else {
      expect(warnings, [MySqlDriver.sessionOffsetWarning('mysql', offset!)]);
    }
  });
}
