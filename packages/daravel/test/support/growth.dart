import 'dart:async';
import 'dart:math';

import 'package:test/test.dart';

/// How much larger the large size is than the small one: linear work takes
/// [growthFactor] times as long, quadratic work its square, 256.
const int growthFactor = 16;

/// The most linear work may grow: four times away from linear and from
/// quadratic.
const int growthLimit = 64;

/// The work of one size, prepared: building the input is not measured.
typedef Work = FutureOr<Object?> Function();

/// How many times as long the work took with [growthFactor] times the size
/// ([ratio]), and the spans it was measured from.
typedef Growth = ({double ratio, String spans});

/// Fails unless the work that [prepare] gives for a size grows in
/// proportion to that size, from [n] to [growthFactor] times [n].
///
/// Choose [n] so that the work that could be quadratic outweighs what every
/// run costs whatever its size, and show once, with the defect put back,
/// that the test fails.
Future<void> expectLinear(int n, Work Function(int n) prepare) async {
  final (:ratio, :spans) = await measureGrowth(n, prepare);
  expect(ratio, lessThan(growthLimit), reason: spans);
}

/// Measures how the work of [prepare] grows from [n] to [growthFactor]
/// times [n], with the same answer on a busy machine as on an idle one.
///
/// The small size runs [growthFactor] times as often in one timed span as
/// the large one, so the two spans of linear work are about as long and a
/// busy machine takes about as much from each. A small size timed on its
/// own fits between two interruptions, and the large one does not: that
/// made linear work look quadratic (#583, #1018). Both repeat until the
/// longer span is at least about a millisecond, so no ratio near the limit
/// is timer noise.
///
/// The spans take turns and the fastest of each size counts: interruptions
/// only ever add time. While the ratio is over the limit after five turns,
/// it pauses and goes on, up to 25 turns; quadratic work stays over it, and
/// after about ten seconds three turns are enough. Never fewer: the one
/// small span of a single turn, interrupted, hid quadratic work once.
Future<Growth> measureGrowth(int n, Work Function(int n) prepare) async {
  final small = prepare(n);
  final large = prepare(growthFactor * n);

  Future<int> micros(Work work, int times) async {
    final watch = Stopwatch()..start();
    for (var i = 0; i < times; i++) {
      final running = work();
      if (running is Future<Object?>) {
        await running;
      }
    }
    return max(watch.elapsedMicroseconds, 1);
  }

  final total = Stopwatch()..start();
  // Once each to warm the code up, once more to see how often the longer
  // of the two fits into a millisecond.
  await micros(small, growthFactor);
  await micros(large, 1);
  final longer = max(await micros(small, growthFactor), await micros(large, 1));
  final times = 1 + 1000 ~/ longer;

  var fewest = 1 << 62;
  var most = 1 << 62;
  double ratio() => growthFactor * most / fewest;
  for (var turn = 0; turn < 25; turn++) {
    if (turn > 0 && turn % 5 == 0) {
      if (ratio() < growthLimit) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    fewest = min(fewest, await micros(small, growthFactor * times));
    most = min(most, await micros(large, times));
    if (turn >= 2 && total.elapsed > const Duration(seconds: 10)) {
      break;
    }
  }
  return (
    ratio: ratio(),
    spans:
        '${growthFactor * times} times $n: $fewest µs, '
        '$times times ${growthFactor * n}: $most µs',
  );
}
