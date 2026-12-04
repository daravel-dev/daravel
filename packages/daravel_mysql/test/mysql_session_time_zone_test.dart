@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// The session time zone against a real server, MySQL or MariaDB: UTC
/// unless `DB_TIMEZONE` says otherwise, and the warning for a session an
/// init command moved. Runs against `DARAVEL_TEST_MYSQL`, e.g.
/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`,
/// and again against `DARAVEL_TEST_MYSQL_TZ`, a server whose own zone is
/// not UTC (started with `--default-time-zone=+07:00`), where the default
/// has something to prove.
void main() {
  const servers = ['DARAVEL_TEST_MYSQL', 'DARAVEL_TEST_MYSQL_TZ'];
  for (final variable in servers) {
    final url = Platform.environment[variable];
    if (url == null || url.isEmpty) {
      test('session time zone (skipped: $variable not set)', () {}, skip: true);
      continue;
    }
    group(variable, () {
      _sessionTimeZone(Uri.parse(url), awayFromUtc: variable.endsWith('_TZ'));
    });
  }
}

/// The tests against the server at [uri]. [awayFromUtc]: its own zone is
/// expected not to be UTC.
void _sessionTimeZone(Uri uri, {required bool awayFromUtc}) {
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

  /// The seconds the session of [driver] is east of UTC.
  Future<int?> offsetOf(MySqlDriver driver) async {
    final rows = await driver.select(MySqlDriver.sessionOffsetQuery);
    return MySqlDriver.sessionOffsetOf(rows.single['session_offset']);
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
    expect(await offsetOf(at), 0);
  });

  test('DB_TIMEZONE=+07:00 is the choice of the application: the session is '
      'there, and nothing is said', () async {
    final east = driver(timeZone: '+07:00');
    await east.connect();
    expect(await offsetOf(east), 25200);
    expect(warnings, isEmpty);
  });

  test('an init command that moves the session is warned about, once, '
      'when the pool opens', () async {
    final west = driver(init: ["SET time_zone = '-05:30'"]);
    await west.connect();
    expect(warnings, hasLength(1));
    expect(warnings.single, contains('UTC-05:30, not UTC'));
    expect(warnings.single, contains('DB_TIMEZONE is not set'));
    expect(warnings.single, contains('an init command moved the session'));
    expect(warnings.single, contains('after the real instant'));
    expect(warnings.single, MySqlDriver.sessionOffsetWarning('mysql', -19800));
    // An open pool is not asked again, and its queries do not warn.
    await west.connect();
    await west.select('SELECT 1 AS one');
    expect(warnings, hasLength(1));
  });

  test('without DB_TIMEZONE the session is at UTC whatever the zone of the '
      'server, on every connection, and nothing is said', () async {
    final plain = driver();
    await plain.connect();
    expect(await offsetOf(plain), 0);
    // More queries at once than the pool has connections: each of its
    // connections answers.
    final zones = await Future.wait([
      for (var i = 0; i < 6; i++)
        plain.select('SELECT @@session.time_zone AS zone, SLEEP(0.05) AS nap'),
    ]);
    expect({for (final rows in zones) rows.single['zone']}, {'+00:00'});
    expect(warnings, isEmpty);
  });

  test('without DB_TIMEZONE a TIMESTAMP holds the instant that was written, '
      'whatever the zone of the server', () async {
    final plain = driver();
    await plain.connect();
    final table = 'session_tz_${pid}_${DateTime.now().microsecondsSinceEpoch}';
    await plain.unprepared(
      'CREATE TABLE $table (id INT PRIMARY KEY, seen_at TIMESTAMP NULL)',
    );
    try {
      // A date as Daravel writes it: the UTC wall time, without a zone.
      await plain.execute('INSERT INTO $table (id, seen_at) VALUES (?, ?)', [
        1,
        '2026-01-15 03:04:05',
      ]);
      final rows = await plain.select(
        'SELECT UNIX_TIMESTAMP(seen_at) AS epoch FROM $table',
      );
      expect(
        int.parse('${rows.single['epoch']}'),
        DateTime.utc(2026, 1, 15, 3, 4, 5).millisecondsSinceEpoch ~/ 1000,
      );
    } finally {
      await plain.unprepared('DROP TABLE IF EXISTS $table');
    }
    expect(warnings, isEmpty);
  });

  test('DB_TIMEZONE=SYSTEM is the zone of the host of the server, and '
      'nothing is said', () async {
    final system = driver(timeZone: 'SYSTEM');
    await system.connect();
    final rows = await system.select('SELECT @@session.time_zone AS zone');
    expect(rows.single['zone'], 'SYSTEM');
    expect(await offsetOf(system), isNotNull);
    expect(warnings, isEmpty);
  });

  test('DB_TIMEZONE set to the zone the server gives a session keeps that '
      'session, as every session was before 1.28.0', () async {
    // What a session that sets no zone starts with: any session can read it.
    final asked = driver(timeZone: '+00:00');
    await asked.connect();
    final global = await asked.select('SELECT @@global.time_zone AS zone');
    final zone = '${global.single['zone']}';
    if (awayFromUtc) {
      expect(
        zone,
        '+07:00',
        reason:
            'This server is started with a zone of its own that is not UTC: '
            'without one the tests of the default prove nothing here.',
      );
    }
    final kept = driver(timeZone: zone);
    await kept.connect();
    final session = await kept.select('SELECT @@session.time_zone AS zone');
    expect('${session.single['zone']}', zone);
    if (awayFromUtc) {
      expect(await offsetOf(kept), 25200);
    }
    expect(warnings, isEmpty);
  });
}
