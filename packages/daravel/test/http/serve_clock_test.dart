import 'dart:io';
import 'dart:isolate';

import 'package:daravel/src/http/serve_clock.dart';
import 'package:test/test.dart';

/// By how much [clock] is ahead of [watch], in microseconds: of a hundred
/// looks the one that took the least time, for a machine may halt in any.
int _ahead(int Function() clock, Stopwatch watch) {
  int? least;
  var ahead = 0;
  for (var look = 0; look < 100; look++) {
    final before = watch.elapsedMicroseconds;
    final now = clock();
    final took = watch.elapsedMicroseconds - before;
    if (least == null || took < least) {
      least = took;
      ahead = now - before;
    }
  }
  return ahead;
}

void main() {
  test('it goes as fast as a stopwatch, and so does each it may ask', () {
    final watch = Stopwatch()..start();
    final clocks = [
      ServeClock.read,
      ServeClock.ofVm()!,
      ServeClock.ofStopwatch(),
    ];
    final before = [for (final clock in clocks) _ahead(clock, watch)];
    sleep(const Duration(milliseconds: 200));
    for (final (i, clock) in clocks.indexed) {
      final now = _ahead(clock, watch);
      expect(now, closeTo(before[i], 1000), reason: 'clock $i');
    }
  });

  test('it never goes back', () {
    final watch = Stopwatch()..start();
    var last = ServeClock.read();
    while (watch.elapsedMilliseconds < 50) {
      final now = ServeClock.read();
      expect(now, greaterThanOrEqualTo(last));
      last = now;
    }
  });

  test('it starts with the isolate, near nothing', () async {
    final first = await Isolate.run(ServeClock.read);
    expect(first, inInclusiveRange(0, 1000000));
  });

  test('it is that of the VM, where there is one to ask', () {
    expect(ServeClock.ofVm(), isNotNull);
    expect(ServeClock.ofVm('a function that no program has'), isNull);
  });

  test('it stands where a test holds it', () {
    addTearDown(() => ServeClock.heldAt = null);
    ServeClock.heldAt = 7;
    expect(ServeClock.read(), 7);
  });
}
