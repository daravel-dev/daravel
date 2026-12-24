import 'dart:collection';
import 'dart:math' as math;

import 'package:meta/meta.dart';

/// How fast a line moves, told by how many of those before it have ended:
/// handlers that made room, connections that were given.
///
/// Only for as long as that line stands. Before, they ended as they came,
/// which says nothing of how fast they could; so whoever keeps the line
/// calls [clear] once nobody is in it, and all that was read is over.
@internal
final class Pace {
  /// One that looks back over [span] at most.
  Pace({Duration span = const Duration(seconds: 1)})
    : _most = span.inMicroseconds ~/ window.inMicroseconds + 1;

  /// The time between two readings.
  static const Duration window = Duration(milliseconds: 50);

  final int _most;
  final ListQueue<({int us, int ended})> _marks = ListQueue();

  /// Whether a window has passed since the last reading, or there is none.
  bool isDue(int nowUs) =>
      _marks.isEmpty || nowUs - _marks.last.us >= window.inMicroseconds;

  /// Reads that [ended] have ended by [nowUs].
  void read(int nowUs, int ended) {
    _marks.addLast((us: nowUs, ended: ended));
    if (_marks.length > _most) {
      _marks.removeFirst();
    }
  }

  void clear() => _marks.clear();

  /// How many had ended at the last reading.
  int get lastEnded => _marks.isEmpty ? 0 : _marks.last.ended;

  /// How many ended lately, and in how long. It is known once more have ended
  /// than are at work ([atWork]): a few that ended after a while of nothing
  /// say little. The last ones count, over as many windows as that takes, and
  /// of the last two readings the faster: a slow one among them does not make
  /// the next ones slow.
  ({int ended, int us})? of(int atWork) {
    ({int ended, int us})? fastest;
    for (var last = _marks.length - 1; last >= _marks.length - 2; last--) {
      for (var first = last - 1; first >= 0; first--) {
        final pace = _between(first, last);
        if (pace.ended > atWork) {
          if (fastest == null ||
              pace.ended * fastest.us >= fastest.ended * pace.us) {
            fastest = pace;
          }
          break;
        }
      }
    }
    return fastest;
  }

  /// The same as it was on the whole: of the last reading, and over two
  /// windows at least. A line told by the faster of two gets too long after a
  /// quick moment, and too short once that is noticed.
  ({int ended, int us})? onAverage(int atWork) {
    for (var first = _marks.length - 3; first >= 0; first--) {
      final pace = _between(first, _marks.length - 1);
      if (pace.ended > atWork) {
        return pace;
      }
    }
    return null;
  }

  /// The same over all that was read, however few ended, or none.
  ({int ended, int us}) get whole =>
      _marks.isEmpty ? (ended: 0, us: 0) : _between(0, _marks.length - 1);

  ({int ended, int us}) _between(int first, int last) {
    final (us: from, ended: before) = _marks.elementAt(first);
    final (us: to, :ended) = _marks.elementAt(last);
    return (ended: ended - before, us: to - from);
  }

  /// How long somebody waits who finds [line] others before, in microseconds,
  /// when [refused] others were sent away since that line stands.
  ///
  /// By the [average] pace, and no longer than it would be at least, by the
  /// [fastest], if nobody had been refused: of each of those at work, one end
  /// more may fall in the same time, so the pace may be too slow by that; but
  /// all who were refused would be in line as well. So the first are refused only when it is sure, and
  /// once some are, the line is as long as it may be, and not up to twice
  /// that.
  static int waitUs(
    int line, {
    required ({int ended, int us}) fastest,
    required ({int ended, int us}) average,
    required int atWork,
    int refused = 0,
  }) {
    final atLeast =
        (line + refused + 1) *
        fastest.us ~/
        math.max(1, fastest.ended + atWork);
    return average.ended == 0
        ? atLeast
        : math.min(atLeast, (line + 1) * average.us ~/ average.ended);
  }
}
