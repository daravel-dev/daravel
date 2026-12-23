import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'pace.dart';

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
/// 2. **Closed**, until the line has ended or nobody was refused for [memory].
///    A request is let in when it would wait for [limitUs] at most, and
///    refused otherwise: the line stays as long as it may be, and the worker
///    busy.
///
/// How long a request would wait is the requests before it over the pace at
/// which handlers made room while this line stood. Before, they made room as
/// requests came, which says nothing of what they can do; so with an empty
/// line all that was read is over, and the next line is judged by itself.
///
/// But a line can be empty for a moment only because the others were just
/// refused. Without a door they would be in it, and the next ones would wait
/// behind them: it has not ended while somebody was refused in the last
/// two windows, the pace is hardly older than that, and the worker has not had
/// the time for all of them since ([wasEmpty]).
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
  static const Duration window = Pace.window;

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

  /// The pace at which handlers make room, and as it was read last.
  final Pace _pace = Pace();
  ({int ended, int us})? _last;
  ({int ended, int us})? _average;
  int _atWork = 0;

  /// Whether requests are judged one by one.
  bool get isClosed => _closed;

  /// Whether the door is closed and the line kept growing until the last
  /// window, with the refused counted: more comes than the worker can do. A
  /// door that [close] closed may stand behind a burst, which is to be
  /// answered whole.
  bool get isStorm => _closed && _grew >= growing;

  /// Whether handlers made room lately, so that a wait can be told.
  bool get knowsPace => _last != null;

  /// How long a request that finds [line] others before it would wait, in
  /// microseconds ([Pace.waitUs]); zero while the pace is not known.
  int waitUs(int line) => switch (_last) {
    final pace? => Pace.waitUs(
      line,
      fastest: pace,
      average: _average ?? pace,
      atWork: _atWork,
      refused: _owed,
    ),
    null => 0,
  };

  /// The requests refused since the line stands, less those a worker without
  /// a door would have come to while nobody was in it.
  int _owed = 0;

  /// For how long after it was read the pace of before a moment without a line
  /// is that of the line after it, which has none yet. Nothing makes it last
  /// longer: in a worker that has recovered no line may ever stand for long
  /// enough to tell the new one.
  static const Duration _keeps = Duration(milliseconds: 150);

  int _paceUs = 0;
  bool _isKept = false;

  /// A request was refused or sent away, for the line it found ([forLine]) or
  /// for something else.
  void refused({required bool forLine}) {
    _owed++;
    if (forLine) {
      _refusedUs = _nowUs;
    }
  }

  /// Nobody was in line for the last [forUs] microseconds, until [nowUs].
  void wasEmpty({required int forUs, required int nowUs}) {
    final pace = _last;
    if (_closed &&
        pace != null &&
        nowUs - _paceUs <= _keeps.inMicroseconds &&
        nowUs - _refusedUs <= 2 * window.inMicroseconds) {
      _owed -= (pace.ended + _atWork) * forUs ~/ pace.us + 1;
      if (_owed > 0) {
        // What ends without a line tells no pace.
        _pace.clear();
        _isKept = true;
        return;
      }
    }
    reset();
  }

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
  /// [atWork] is how many handlers are at work.
  void sample({
    required int nowUs,
    required int line,
    required int freed,
    required int refused,
    required int atWork,
  }) {
    final came = line + refused;
    _atWork = atWork;
    _nowUs = nowUs;
    final startUs = _startUs;
    if (startUs == null) {
      _previousLeast = refused; // a line of nobody
      _pace.read(nowUs, freed);
      _open(nowUs, came);
      return;
    }
    _least = math.min(_least, came);
    if (nowUs - startUs >= window.inMicroseconds) {
      _pace.read(nowUs, freed);
      final last = _pace.of(atWork);
      if (last != null) {
        _paceUs = nowUs;
        _isKept = false;
      }
      if (!_isKept || nowUs - _paceUs > _keeps.inMicroseconds) {
        _last = last;
        _average = _pace.onAverage(atWork);
      }
      // Longer than ever in the window before, and still getting longer:
      // the window after a burst is the first, and not the second.
      _grew = _least > _previousLeast && came > _startCame ? _grew + 1 : 0;
      _previousLeast = _least;
      _open(nowUs, came);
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

  void _open(int nowUs, int came) {
    _startUs = nowUs;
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
    _last = null;
    _average = null;
    _owed = 0;
    _isKept = false;
    _pace.clear();
  }
}
