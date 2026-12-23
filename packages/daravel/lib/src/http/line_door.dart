import 'dart:collection';
import 'dart:math' as math;

import 'package:meta/meta.dart';

/// Decides, for each request, whether the line for a handler is too long
/// to join: by the line the request finds, not by that of a moment ago.
///
/// A worker that is given five times what it can do gets thousands of
/// requests within the tenth of a second in which a reading is taken.
/// Judged by the reading, all of them are let in or all are refused; they
/// then wait for seconds, or the worker runs dry.
///
/// But a line that is long is not a storm yet. Two hundred requests that
/// arrive at once are answered one after the other, and so are the
/// requests of a fixed number of clients, however long their line is. What
/// tells a storm apart is that its line keeps growing. So the door has two
/// states:
///
/// 1. **Open.** Nobody is refused here. It closes when the line was longer
///    in each of [growing] windows than in the one before, and the next
///    request would wait longer than [limitUs].
/// 2. **Closed**, until nobody is in line or nobody was refused for [memory].
///    A request is let in when it would wait for [limitUs] at most, and
///    refused otherwise: the line stays as long as it may be, and the worker
///    busy.
///
/// How long a request would wait is the requests before it over the pace at
/// which handlers made room while this line stood. Before, they made room as
/// requests came, which says nothing of what they can do; so with an empty
/// line all that was read is over, and the next line is judged by itself.
///
/// It knows no socket and no clock.
@internal
final class LineDoor {
  /// A door behind which nobody is to wait longer than [limitUs]
  /// microseconds.
  LineDoor(this.limitUs);

  /// The longest wait a request is let in for, once the door is closed.
  final int limitUs;

  /// The time over which the line and the pace are read.
  static const Duration window = Duration(milliseconds: 50);

  /// In how many windows in a row the line has to grow: a burst that arrives
  /// within one is let in. With a third, half as many requests again got in
  /// before the door closed, and waited for seconds.
  static const int growing = 2;

  /// How long after its last refusal the door opens again.
  static const Duration memory = Duration(seconds: 1);

  bool _closed = false;
  int _nowUs = 0;
  int _refusedUs = 0;

  int? _startUs;
  int _startCame = 0;
  int _least = 0;
  int _previousLeast = 0;
  int _grew = 0;

  // The pace: [_freed] handlers made room within [_elapsedUs], and [_atWork]
  // are at work.
  int _freed = 0;
  int _elapsedUs = 0;
  int _atWork = 0;

  /// Where the windows of the line that stands now began and ended.
  final ListQueue<({int us, int freed})> _marks = ListQueue();
  static const int _mostMarks = 21;

  /// The pace is known once more requests have ended than are at work: a few
  /// that ended after a while of nothing say little. It is that of the last
  /// ones, over as many windows as that takes, and of the last two readings
  /// the faster: a slow request among them does not make the next ones slow.
  void _readPace(int atWork) {
    _freed = 0;
    _elapsedUs = 0;
    for (var last = _marks.length - 1; last >= _marks.length - 2; last--) {
      for (var first = last - 1; first >= 0; first--) {
        final ended =
            _marks.elementAt(last).freed - _marks.elementAt(first).freed;
        if (ended > atWork) {
          final us = _marks.elementAt(last).us - _marks.elementAt(first).us;
          if (ended * _elapsedUs >= _freed * us) {
            _freed = ended;
            _elapsedUs = us;
          }
          break;
        }
      }
    }
  }

  /// Whether requests are judged one by one.
  bool get isClosed => _closed;

  /// Whether the door is closed and the line kept growing until the last
  /// window, with the refused counted: more comes than the worker can do. A
  /// door that [close] closed may stand behind a burst, which is to be
  /// answered whole.
  bool get isStorm => _closed && _grew >= growing;

  /// Whether handlers made room lately, so that a wait can be told.
  bool get knowsPace => _freed > 0;

  /// How long a request that finds [line] others before it would wait, in
  /// microseconds; zero while the pace is not known.
  ///
  /// It may be more, but hardly less: of each handler at work, one end more may
  /// fall in the same time.
  int waitUs(int line) =>
      _freed == 0 ? 0 : (line + 1) * _elapsedUs ~/ (_freed + _atWork);

  /// A request was refused for the line it found.
  void refused() => _refusedUs = _nowUs;

  /// Closes the door: something else found that requests wait too long.
  void close() {
    _closed = true;
    _refusedUs = _nowUs;
  }

  /// Reads the line at [nowUs] (any clock that only moves forward), every
  /// few milliseconds: [line] requests are before the next one, and
  /// handlers have made room [freed] times since the worker started, which
  /// has [refused] so many. A line that no longer grows because the others
  /// are refused is one that would: they count for its growth.
  ///
  /// [wasEmpty] tells that nobody was in line at some moment since the last
  /// reading, and [atWork] how many handlers are at work.
  void sample({
    required int nowUs,
    required int line,
    required int freed,
    required int refused,
    required bool wasEmpty,
    required int atWork,
  }) {
    final came = line + refused;
    _atWork = atWork;
    _nowUs = nowUs;
    if (wasEmpty) {
      reset();
    }
    final startUs = _startUs;
    if (startUs == null) {
      _previousLeast = refused; // a line of nobody
      _open(nowUs, came, freed);
      return;
    }
    _least = math.min(_least, came);
    if (nowUs - startUs >= window.inMicroseconds) {
      _marks.addLast((us: nowUs, freed: freed));
      if (_marks.length > _mostMarks) {
        _marks.removeFirst();
      }
      _readPace(atWork);
      // Longer than ever in the window before, and still getting longer:
      // the window after a burst is the first, and not the second.
      _grew = _least > _previousLeast && came > _startCame ? _grew + 1 : 0;
      _previousLeast = _least;
      _open(nowUs, came, freed);
    }
    if (_closed) {
      if (nowUs - _refusedUs >= memory.inMicroseconds) {
        _closed = false;
      }
    }
    if (!_closed && _grew >= growing && waitUs(line) > limitUs) {
      close();
    }
  }

  void _open(int nowUs, int came, int freed) {
    _startUs = nowUs;
    if (_marks.isEmpty) {
      _marks.add((us: nowUs, freed: freed));
    }
    _startCame = came;
    _least = came;
  }

  /// Forgets every reading and opens the door: for a worker that has had
  /// nothing to do.
  void reset() {
    _closed = false;
    _startUs = null;
    _previousLeast = 0;
    _grew = 0;
    _freed = 0;
    _elapsedUs = 0;
    _marks.clear();
  }
}
