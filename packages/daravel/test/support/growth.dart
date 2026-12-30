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

/// Starts to measure, and gives what tells the microseconds since then.
typedef SpanTimer = int Function() Function();

int Function() _ownTime() {
  final time = OwnTime();
  return () => time.elapsedMicroseconds;
}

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
/// The spans take turns, each size first in every other one. The growth is
/// that of a turn, whose two spans the machine treated about alike, and the
/// one in the middle of all turns counts: the fastest span of each size may
/// be from a quiet moment and a busy one, and once the small size has had
/// such a moment alone, linear work stays over the limit for as long as the
/// machine is busy. For the large size (`large`) the fastest counts. After
/// three turns the measure ends as soon as the growth is under [limit] and
/// the large size under [within]; while it is not, it goes on for
/// [patience].
Future<Growth> measureGrowth(
  int size,
  Work Function(int n) prepare, {
  int factor = growthFactor,
  num limit = growthLimit,
  Duration? within,
  Duration patience = const Duration(seconds: 10),
  SpanTimer timer = _ownTime,
}) async {
  final small = prepare(size ~/ factor);
  final large = prepare(size);

  Future<int> micros(Work work, int times) async {
    final elapsed = timer();
    for (var i = 0; i < times; i++) {
      final running = work();
      if (running is Future<Object?>) {
        await running;
      }
    }
    return max(elapsed(), 1);
  }

  final total = Stopwatch()..start();
  // Once each to warm the code up and to see how often the longer of the
  // two fits into a millisecond.
  final longer = max(await micros(small, factor), await micros(large, 1));
  final times = 1 + 1000 ~/ longer;

  final turns = <({int small, int large})>[];
  double growth(({int small, int large}) turn) =>
      factor * turn.large / turn.small;
  ({int small, int large}) middle() {
    turns.sort((a, b) => growth(a).compareTo(growth(b)));
    return turns[turns.length ~/ 2];
  }

  int fastest() => turns.map((turn) => turn.large).reduce(min);
  bool settled() =>
      growth(middle()) < limit &&
      (within == null || fastest() ~/ times < within.inMicroseconds);
  for (var turn = 0; ; turn++) {
    if (turn >= 3) {
      if (settled() || total.elapsed > patience) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    if (turn.isOdd) {
      final span = await micros(large, times);
      turns.add((small: await micros(small, factor * times), large: span));
    } else {
      final span = await micros(small, factor * times);
      turns.add((small: span, large: await micros(large, times)));
    }
  }
  final counted = middle();
  return (
    ratio: growth(counted),
    large: fastest() ~/ times,
    spans:
        '${factor * times} times ${size ~/ factor}: ${counted.small} µs, '
        '$times times $size: ${counted.large} µs',
  );
}
