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
/// [patience], and at least until the reference below had three turns.
///
/// A machine may be slower for each item of the large size, which does not
/// fit into its caches: rules that match a long text were each 2.4 times as
/// slow for a character on one of CI's, all of them, for a minute. Work
/// [linear], known to be that, goes through its memory in the same way; once
/// the growth is over [limit], it takes its turns too, and what it grows by
/// beyond [factor] is the machine's and does not count. That is known once
/// it had three turns. Quadratic work is as
/// far over the limit there as anywhere.
Future<Growth> measureGrowth(
  int size,
  Work Function(int n) prepare, {
  int factor = growthFactor,
  num limit = growthLimit,
  Duration? within,
  Duration patience = const Duration(seconds: 10),
  Work Function(int n)? linear,
  SpanTimer timer = _ownTime,
}) async {
  final work = _Pair(prepare(size ~/ factor), prepare(size));
  final known = linear == null
      ? null
      : _Pair(linear(size ~/ factor), linear(size));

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

  /// Warms [pair] up, and sees how often the longer of the two fits into a
  /// millisecond.
  Future<void> begin(_Pair pair) async => pair.times =
      1 +
      1000 ~/
          max(await micros(pair.small, factor), await micros(pair.large, 1));

  Future<void> measure(_Pair pair) async {
    final times = pair.times;
    if (pair.turns.length.isOdd) {
      final span = await micros(pair.large, times);
      pair.turns.add((
        small: await micros(pair.small, factor * times),
        large: span,
      ));
    } else {
      final span = await micros(pair.small, factor * times);
      pair.turns.add((small: span, large: await micros(pair.large, times)));
    }
  }

  double growthOf(_Pair pair) => factor * pair.middle.large / pair.middle.small;
  // Not before three turns: one is as good or bad as the moment it had.
  bool isKnown() => known == null || known.turns.length >= 3;
  double machine() =>
      known == null || !isKnown() ? 1 : max(1, growthOf(known) / factor);
  double growth() => growthOf(work) / machine();
  int fastest() =>
      work.turns.map((turn) => turn.large).reduce(min) ~/ work.times;
  bool settled() =>
      growth() < limit && (within == null || fastest() < within.inMicroseconds);
  String spansOf(_Pair pair) =>
      '${factor * pair.times} times ${size ~/ factor}: '
      '${pair.middle.small} µs, '
      '${pair.times} times $size: ${pair.middle.large} µs';

  final total = Stopwatch()..start();
  await begin(work);
  for (var turn = 0; ; turn++) {
    if (turn >= 3) {
      if (settled() || total.elapsed > patience && isKnown()) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (known != null) {
        if (known.turns.isEmpty) {
          await begin(known);
        }
        await measure(known);
      }
    }
    await measure(work);
  }
  return (
    ratio: growth(),
    large: fastest(),
    spans: known == null || known.turns.isEmpty
        ? spansOf(work)
        : '${spansOf(work)}, and of work known to be linear '
              '${spansOf(known)}',
  );
}

/// Work of the small and of the large size.
final class _Pair {
  _Pair(this.small, this.large);

  final Work small;
  final Work large;

  /// How often the large size runs in one span.
  late int times;

  /// The two spans of each turn.
  final List<({int small, int large})> turns = [];

  /// The turn in the middle of all, by its growth.
  ({int small, int large}) get middle {
    turns.sort((a, b) => (a.large * b.small).compareTo(b.large * a.small));
    return turns[turns.length ~/ 2];
  }
}
