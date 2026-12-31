import 'package:daravel_bench/raw_clock.dart';
import 'package:test/test.dart';

void main() {
  test('runs as time does, and never backwards', () async {
    final watch = Stopwatch()..start();
    final clock = RawClock();
    var last = 0;
    for (var i = 0; i < 100000; i++) {
      final now = clock.elapsedMicroseconds;
      if (now < last) {
        fail('$now after $last');
      }
      last = now;
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // A machine whose clock is being steered may run some percent off.
    final elapsed = watch.elapsedMicroseconds;
    expect(clock.elapsedMicroseconds, closeTo(elapsed, elapsed * 0.1));
  });
}
