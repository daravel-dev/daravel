import 'dart:io';
import 'dart:isolate';

import 'package:daravel/src/http/serve_clock.dart';
import 'package:test/test.dart';

void main() {
  test('it goes on as a stopwatch does, in microseconds', () {
    final watch = Stopwatch()..start();
    final before = ServeClock.read();
    var last = before;
    while (watch.elapsedMilliseconds < 50) {
      final now = ServeClock.read();
      expect(now, greaterThanOrEqualTo(last));
      last = now;
    }
    sleep(const Duration(milliseconds: 150));
    final passed = ServeClock.read() - before;
    expect(passed, closeTo(watch.elapsedMicroseconds, 20000));
  });

  test('it starts with the isolate, near nothing', () async {
    final first = await Isolate.run(ServeClock.read);
    expect(first, inInclusiveRange(0, 1000000));
  });

  test('it is that of the VM, where there is one to ask', () {
    expect(ServeClock.ofVm(), isNotNull);
  });

  test('where there is none, a stopwatch goes as fast', () {
    final vm = ServeClock.ofVm()!;
    final stopwatch = ServeClock.ofStopwatch();
    final apart = vm() - stopwatch();
    sleep(const Duration(milliseconds: 50));
    expect(vm() - stopwatch(), closeTo(apart, 5000));
  });

  test('it stands where a test holds it', () {
    addTearDown(() => ServeClock.heldAt = null);
    ServeClock.heldAt = 7;
    expect(ServeClock.read(), 7);
  });
}
