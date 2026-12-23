import 'dart:async';
import 'dart:math';

import 'package:test/test.dart';

import 'own_time.dart';

/// How much larger the large size is than the small one, unless a test says
/// otherwise: linear work takes 16 times as long, quadratic work 256 times.
const int growthFactor = 16;

/// The most linear work may grow.
///
/// Work that is linear with a quadratic part passes only while that part is
/// under twice the linear one at the large size.
const int growthLimit = 40;

/// The work of one size, prepared: building the input is not measured.
typedef Work = FutureOr<Object?> Function();

/// How many times as long the large size took as the small one (`ratio`),
/// the microseconds of the large size (`large`), and the spans both were
/// measured from.
typedef Growth = ({double ratio, int large, String spans});

/// Fails unless the work that [prepare] gives for a size grows in
/// proportion to that size, up to [size], and takes less than [within] at
/// [size].
///
/// Choose [size] as large as linear work allows: a quadratic part that is
/// cheap for each item shows only there. Show once, with the defect put
/// back, that the test fails.
Future<void> expectLinear(
  int size,
  Work Function(int n) prepare, {
  Duration? within,
}) async {
  final (:ratio, :large, :spans) = await measureGrowth(
    size,
    prepare,
    within: within,
  );
  expect(ratio, lessThan(growthLimit), reason: spans);
  if (within != null) {
    expect(large, lessThan(within.inMicroseconds), reason: spans);
  }
}

/// Measures how the work of [prepare] grows from a [factor]th of [size] to
/// [size], with the same answer on a busy machine as on an idle one.
///
/// The time is that of the isolate's own work ([OwnTime]), so it does not
/// count what else the machine does. Where only the clock is known, the
/// rest has to do: the small size runs [factor] times in one timed
/// span and the large one once, so the spans of linear work are about as
/// long and a busy machine takes about as much from each (a small size
/// timed on its own fits between two interruptions, and the large one does
/// not: #583, #1018). Both repeat until the longer span is at least about a
/// millisecond.
///
/// The spans take turns, each size first in every other one, and the
/// fastest of each counts. After three turns the measure ends as soon as
/// the growth is under [limit] and the large size under [within]; while it
/// is not, it goes on for [patience].
Future<Growth> measureGrowth(
  int size,
  Work Function(int n) prepare, {
  int factor = growthFactor,
  num limit = growthLimit,
  Duration? within,
  Duration patience = const Duration(seconds: 10),
}) async {
  final small = prepare(size ~/ factor);
  final large = prepare(size);

  Future<int> micros(Work work, int times) async {
    final time = OwnTime();
    for (var i = 0; i < times; i++) {
      final running = work();
      if (running is Future<Object?>) {
        await running;
      }
    }
    return max(time.elapsedMicroseconds, 1);
  }

  final total = Stopwatch()..start();
  // Once each to warm the code up and to see how often the longer of the
  // two fits into a millisecond.
  final longer = max(await micros(small, factor), await micros(large, 1));
  final times = 1 + 1000 ~/ longer;

  var fewest = 1 << 62;
  var most = 1 << 62;
  double ratio() => factor * most / fewest;
  bool settled() =>
      ratio() < limit &&
      (within == null || most ~/ times < within.inMicroseconds);
  for (var turn = 0; ; turn++) {
    if (turn >= 3) {
      if (settled() || total.elapsed > patience) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    if (turn.isOdd) {
      most = min(most, await micros(large, times));
    }
    fewest = min(fewest, await micros(small, factor * times));
    if (turn.isEven) {
      most = min(most, await micros(large, times));
    }
  }
  return (
    ratio: ratio(),
    large: most ~/ times,
    spans:
        '${factor * times} times ${size ~/ factor}: $fewest µs, '
        '$times times $size: $most µs',
  );
}
