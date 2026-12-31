import 'dart:developer' show Timeline;
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/src/database/postgres/pg_alarm.dart';
import 'package:daravel/src/foundation/process_clock.dart';
import 'package:test/test.dart';

void main() {
  test('it is the clock of Timeline.now, in every isolate', () async {
    for (var look = 0; look < 100; look++) {
      final before = Timeline.now;
      final now = ProcessClock.now;
      expect(now, inInclusiveRange(before, Timeline.now));
    }
    final before = Timeline.now;
    final there = await Isolate.run(() => ProcessClock.now);
    expect(there, inInclusiveRange(before, Timeline.now));
  });

  test('that of the queries counts its microseconds from nothing', () async {
    expect(await Isolate.run(pgNow), inInclusiveRange(0, 1000000));
    // Between two looks at the other one, however long a machine halts.
    final began = Timeline.now;
    final from = pgNow();
    final begun = Timeline.now;
    sleep(const Duration(milliseconds: 200));
    final ends = Timeline.now;
    final to = pgNow();
    final ended = Timeline.now;
    expect(to - from, inInclusiveRange(ends - begun, ended - began));
    expect(to - from, greaterThanOrEqualTo(190000));
  });
}
