import 'dart:io';
import 'dart:math';

import 'package:test/test.dart';

import 'own_time.dart';

/// The clock behind every limit on a time: what a busy machine does meanwhile
/// must not count, or a test is red there that found nothing.
void main() {
  test('time in which this thread does not run is not its own', () {
    expect(OwnTime.isProcessorTime, isTrue);
    final time = OwnTime();
    sleep(const Duration(milliseconds: 300));
    expect(time.elapsedMicroseconds, lessThan(100000));
  });

  test('work counts for as long as it takes', () async {
    // Until one span is left alone: a busy machine takes time from the others.
    var most = 0.0;
    while (most < 0.9) {
      final clock = Stopwatch()..start();
      final time = OwnTime();
      while (clock.elapsedMicroseconds < 2000) {}
      final own = time.elapsedMicroseconds;
      most = max(most, own / clock.elapsedMicroseconds);
      // Where none is, the test ends by its limit.
      await Future<void>.delayed(Duration.zero);
    }
    expect(most, lessThan(1.01));
  });
}
