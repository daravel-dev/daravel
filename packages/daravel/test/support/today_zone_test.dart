@TestOn('vm')
library;

import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';
import 'package:timezone/timezone.dart' as tz;

import 'temp_directory.dart';

// `isToday`, `today()` and `diffForHumans` as Carbon reads them:
// `isToday()` and `diffForHumans()` take "now" in the receiver's own zone
// (`nowWithSameTz()`), and
// `today()` is the date of "now" in the default zone. A frozen time counts
// by its instant, whatever zone it was frozen in (Carbon moves the test
// "now" to the zone asked for). Daravel's default zone is the process's.
//
// The instant 2026-03-11T02:00Z is 2026-03-10 in New York and Los Angeles
// and 2026-03-11 in UTC, Tokyo and Kiritimati (UTC+14).
const _probe = r'''
import 'package:daravel/daravel.dart';
import 'package:timezone/timezone.dart' as tz;

void main() {
  final instant = DateTime.utc(2026, 3, 11, 2);
  print(DateTime.fromMicrosecondsSinceEpoch(instant.microsecondsSinceEpoch)
      .toIso8601String());
  final la = Clock.timeZone('America/Los_Angeles');
  final kiritimati = Clock.timeZone('Pacific/Kiritimati');
  final frozen = <String, DateTime Function()>{
    'utc': () => instant,
    'local': () => instant.toLocal(),
    'tokyo': () => Clock.nowIn('Asia/Tokyo'),
    'la': () => Clock.nowIn('America/Los_Angeles'),
    'kiritimati': () => Clock.nowIn('Pacific/Kiritimati'),
  };
  for (final MapEntry(:key, :value) in frozen.entries) {
    Clock.travelTo(instant);
    Clock.travelTo(value());
    print([
      key,
      today().toIso8601String(),
      DateTime(2026, 3, 10, 12).isToday,
      DateTime(2026, 3, 11, 12).isToday,
      DateTime.utc(2026, 3, 10, 12).isToday,
      DateTime.utc(2026, 3, 11, 12).isToday,
      Clock.nowIn('Asia/Tokyo').isToday,
      Clock.nowIn('America/Los_Angeles').isToday,
      Clock.nowIn('Pacific/Kiritimati').isToday,
      tz.TZDateTime(la, 2026, 3, 10, 23, 59).isToday,
      tz.TZDateTime(la, 2026, 3, 11).isToday,
      tz.TZDateTime(kiritimati, 2026, 3, 11).isToday,
      tz.TZDateTime(kiritimati, 2026, 3, 10, 23, 59).isToday,
      2.hours.ago.diffForHumans(),
      instant.toLocal().subtract(const Duration(hours: 2)).diffForHumans(),
      instant.subtract(const Duration(hours: 2)).diffForHumans(),
      tz.TZDateTime.from(instant, la)
          .subtract(const Duration(hours: 2))
          .diffForHumans(),
      tz.TZDateTime.from(instant, kiritimati)
          .add(const Duration(days: 3))
          .diffForHumans(),
      tz.TZDateTime.from(instant, la)
          .diffForHumans(other: instant.add(const Duration(days: 1))),
      instant.toLocal().diffForHumans(
        other: Clock.nowIn('Asia/Tokyo').add(const Duration(hours: 5)),
      ),
    ].join(' | '));
  }
}
''';

void main() {
  group('isToday, today() and diffForHumans in the process zone', () {
    late Directory dir;
    late String kernel;

    setUpAll(() async {
      dir = await Directory.systemTemp.createTemp('today_zone_');
      final script = File('${dir.path}/probe.dart')..writeAsStringSync(_probe);
      kernel = '${dir.path}/probe.dill';
      final compiled = await Process.run(Platform.resolvedExecutable, [
        'compile',
        'kernel',
        '--packages=${Isolate.packageConfigSync!.toFilePath()}',
        '-o',
        kernel,
        script.path,
      ]);
      expect(compiled.exitCode, 0, reason: '${compiled.stderr}');
    });

    tearDownAll(() => deleteTempDirectory(dir));

    // The local wall clock of the instant, and the local date's day.
    const zones = {
      'UTC': ('2026-03-11T02:00:00.000', 11),
      'America/New_York': ('2026-03-10T22:00:00.000', 10),
      'America/Los_Angeles': ('2026-03-10T19:00:00.000', 10),
      'Asia/Tokyo': ('2026-03-11T11:00:00.000', 11),
      'Pacific/Kiritimati': ('2026-03-11T16:00:00.000', 11),
    };

    for (final MapEntry(key: zone, value: (wall, day)) in zones.entries) {
      test(
        'TZ=$zone',
        () async {
          final result = await Process.run(
            Platform.resolvedExecutable,
            [kernel],
            environment: {'TZ': zone},
          );
          expect(result.exitCode, 0, reason: '${result.stderr}');
          final lines = (result.stdout as String).trim().split('\n');
          if (lines.first != wall) {
            markTestSkipped('this platform does not read TZ=$zone');
            return;
          }
          // The same answers whatever zone the clock was frozen in.
          final answers = [
            '2026-03-${day}T00:00:00.000', // today(): local midnight
            day == 10, // DateTime(2026, 3, 10, 12).isToday
            day == 11, // DateTime(2026, 3, 11, 12).isToday
            false, // DateTime.utc(2026, 3, 10, 12): today in UTC is the 11th
            true, // DateTime.utc(2026, 3, 11, 12)
            true, // Clock.nowIn(...) is always today
            true,
            true,
            true, // 23:59 on the 10th in Los Angeles
            false, // midnight on the 11th in Los Angeles
            true, // midnight on the 11th in Kiritimati
            false, // 23:59 on the 10th in Kiritimati
            // diffForHumans counts from the instant, in the receiver's zone:
            '2 hours ago', // 2.hours.ago (of the frozen kind)
            '2 hours ago', // a local date
            '2 hours ago', // a UTC date
            '2 hours ago', // a Los Angeles time
            '3 days from now', // a Kiritimati time
            '1 day before', // a Los Angeles time, other: a UTC date
            '5 hours before', // a local date, other: a Tokyo time
          ].join(' | ');
          expect(lines.skip(1), [
            for (final frozen in ['utc', 'local', 'tokyo', 'la', 'kiritimati'])
              '$frozen | $answers',
          ]);
        },
        testOn: '!windows',
        timeout: const Timeout(Duration(minutes: 2)),
      );
    }
  });

  group('package:timezone\'s local zone does not count', () {
    // A TZDateTime answers toLocal() in package:timezone's local zone (UTC
    // unless set), not the process's. Here that zone, and the zone the
    // clock is frozen in, has a date other than the process's, so this
    // shows it in any process zone.
    final instant = DateTime.utc(2026, 3, 11, 2);
    final local = instant.toLocal();

    setUp(() {
      Clock.timeZone('UTC'); // loads the zones
      final saved = tz.local;
      addTearDown(() => tz.setLocalLocation(saved));
      addTearDown(Clock.restore);
      // 2026-03-10 in Pago Pago (UTC-11), 2026-03-11 in Kiritimati.
      final other = tz.getLocation(
        local.day == 11 ? 'Pacific/Pago_Pago' : 'Pacific/Kiritimati',
      );
      tz.setLocalLocation(other);
      Clock.travelTo(tz.TZDateTime.from(instant, other));
    });

    test('today() is the process-local date of the frozen instant', () {
      expect(today(), DateTime(local.year, local.month, local.day));
    });

    test('a local date is today by the process-local date', () {
      expect(DateTime(local.year, local.month, local.day, 12).isToday, isTrue);
      expect(DateTime(local.year, local.month, local.day + 1).isToday, isFalse);
      expect(
        DateTime(local.year, local.month, local.day - 1, 23, 59).isToday,
        isFalse,
      );
    });
  });
}
