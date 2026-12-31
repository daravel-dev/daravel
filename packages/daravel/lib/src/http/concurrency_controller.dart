import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'pace.dart';

/// One database pool as the handlers of a worker use it, for
/// [ConcurrencyController].
@internal
final class PoolUse {
  PoolUse(int size) : size = math.max(1, size);

  /// How many connections the pool has: one at least, whatever its driver
  /// says.
  final int size;

  /// The handlers that wait for one of them right now.
  int waiting = 0;

  /// The connections handlers were given, since the worker first used the
  /// pool. A wait that the pool gave up on is none: a database that
  /// answers nobody must not look like a busy one.
  int handedOut = 0;

  // The window under way, and what the one before it started from.
  int _readings = 0;
  int _leastWaiting = 0;
  int _mostWaiting = 0;
  int _startCount = 0;
  int _previousStartCount = 0;
  int _startAsked = 0;
  int _previousStartAsked = 0;
  bool _busy = false;

  /// The connections asked for.
  int asked = 0;

  /// The connections the pool gave to anybody: also to work that a handler
  /// left behind, and to those that gave up their turn.
  int _given = 0;

  /// The handlers that were given the last [size] connections, by the number
  /// of their turn; -1 for one that is done.
  late final List<int> _holders = List<int>.filled(size, -1);

  /// Tells that the handler of [turn] was given a connection.
  void gave(int turn) {
    _holders[handedOut++ % size] = turn;
  }

  /// Tells that the handler of [turn], one of [users], is done. Queries it did
  /// not wait for may still hold connections, but nobody is served by them any
  /// more: whoever waits for them is refused as behind any others.
  void done(int turn) {
    users--;
    for (var n = 0; n < size; n++) {
      if (_holders[n] == turn) {
        _holders[n] = -1;
      }
    }
  }

  /// Tells that the pool gave a connection, to whomever.
  void moved() => _given++;

  /// A handler waits for a connection.
  void join() => waiting++;

  /// One less does. With the last of them all that was seen of the line is
  /// over: the next one is judged by itself.
  void leave() {
    if (--waiting == 0) {
      _pace?.clear();
      _sinceUs = null;
      _refused = 0;
    }
  }

  /// How fast handlers were given connections since the line stands, which it
  /// has [_sinceUs].
  Pace? _pace;
  int? _sinceUs;
  int _nowUs = 0;
  int _longestUs = 0;

  /// The requests refused since the line stands.
  int _refused = 0;

  /// A request was refused for [noneFreeForUs].
  void refused() => _refused++;

  /// How much longer than the limit somebody has to wait before the pool
  /// refuses, so that a burst it will have served by then is none.
  static const Duration patience = Duration(milliseconds: 200);

  /// Looks at the line at [nowUs], every few milliseconds. A wait tells how
  /// long it took only when it ends, and with a database that answers nobody
  /// none does.
  void look(int nowUs, int limitUs) {
    if (waiting == 0) {
      return;
    }
    // A look that comes late was held up by the isolate, and so were the
    // connections that came back meanwhile: the pool is not seen to stand
    // still for that long.
    final lateUs = nowUs - _nowUs - Pace.window.inMicroseconds;
    _sinceUs = switch (_sinceUs) {
      final sinceUs? => sinceUs + math.max(0, lateUs),
      null => nowUs,
    };
    _nowUs = nowUs;
    _longestUs = limitUs + patience.inMicroseconds;
    final pace = _pace ??= Pace(
      span: Duration(microseconds: math.max(1000000, _longestUs)) + Pace.window,
    );
    if (pace.isDue(nowUs)) {
      pace.read(nowUs, _given);
    }
  }

  /// For how long the pool has had no connection free, in microseconds, when
  /// a request that has had none yet is better refused than let into the line;
  /// `null` when it may ask.
  ///
  /// It is refused when it would wait for longer than the limit of [look] and
  /// [patience], by the connections given since the line stands, which it has
  /// done for that long too: none for a database that answers nobody, a few
  /// for a slow one. Not while fewer handlers wait than the pool has connections,
  /// nor when those that were given the last of them are one and the same: a
  /// report that runs its queries side by side can hold every connection
  /// there is, and is one user's.
  int? get noneFreeForUs {
    final sinceUs = _sinceUs;
    if (waiting < size || sinceUs == null || _nowUs - sinceUs < _longestUs) {
      return null;
    }
    final pace = _pace!;
    if (_given - pace.lastEnded >= waiting) {
      // It gives them again: as many as still wait, since the last reading.
      return null;
    }
    final fastest = pace.of(size) ?? pace.whole;
    final waitUs = Pace.waitUs(
      waiting,
      fastest: fastest,
      average: pace.onAverage(size) ?? fastest,
      atWork: size,
      refused: _refused,
    );
    return waitUs > _longestUs && !_heldByOne() ? _nowUs - sinceUs : null;
  }

  /// Whether one handler was given more than half of the last connections.
  bool _heldByOne() {
    final counts = <int, int>{};
    for (final turn in _holders) {
      if (turn >= 0 &&
          (counts[turn] = (counts[turn] ?? 0) + 1) * 2 > _holders.length) {
        return true;
      }
    }
    return false;
  }

  /// The handlers at work that have used the pool.
  int users = 0;

  int _askedBefore = -1;
  int _idleUs = 0;

  /// Whether no handler at work has used the pool, and none has asked it for
  /// two windows. Asked at [nowUs], every few milliseconds.
  bool isIdle(int nowUs) {
    if (users > 0 || asked != _askedBefore) {
      _askedBefore = asked;
      _idleUs = nowUs;
      return false;
    }
    return nowUs - _idleUs >= 2 * Pace.window.inMicroseconds;
  }

  /// The most of the [running] handlers that did not wait for this pool at
  /// one reading of the window.
  int _mostOthers = 0;

  void _read(int running) {
    final others = running - waiting;
    _mostOthers = _readings == 0 ? others : math.max(_mostOthers, others);
    _leastWaiting = _readings == 0 ? waiting : math.min(_leastWaiting, waiting);
    _mostWaiting = math.max(_mostWaiting, waiting);
    _readings++;
  }
}

/// The limit of `HTTP_MAX_CONCURRENCY=auto`: how many handlers one worker
/// runs at once, moved by what the worker itself measures.
///
/// It knows no socket and no clock. Whoever serves requests hands [sample]
/// its own readings every few milliseconds and applies the limit that comes
/// back, so every way of serving shares one set of rules.
///
/// What a limit is for: a handler that waits for a database connection
/// holds what it has loaded, and a worker that answers thousands of
/// queries a second pays for that with every collection of its young
/// memory. Nothing else is worth keeping a request in line for. So the
/// limit is open ([max]) until that is what happens, and opens again when
/// it no longer is.
///
/// The readings are judged over a [window]:
///
/// 1. **A busy pool has a queue**: it hands out at least [busyPool]
///    connections a second, or is asked for as many while they come back
///    quickly ([quickConnection]), and more than [reserve] handlers waited for
///    one in every reading. The limit comes down, in one step, to the most
///    handlers that did not wait, or the size of the pool when that is
///    more, and [reserve].
/// 2. **No handler waited for a busy pool for [poolMemory].** The limit
///    opens. Before that, it doubles when requests waited for a turn in
///    every reading and a moment came when no handler waited for one.
/// 3. Otherwise the limit stays.
///
/// A handler that runs query after query ([longHandler]) would keep its
/// turn for long, and holding requests back behind it gains nothing:
/// whoever serves takes its turn away, and leaves it out of the readings.
///
/// A pool that hardly hands out connections, because its queries are slow
/// or others hold them, is like any other slow service: the handlers that
/// wait for it cost the worker next to nothing, and count as at work.
@internal
final class ConcurrencyController {
  ConcurrencyController({this.min = defaultMin, this.max = defaultMax}) {
    if (min < 1) {
      throw ArgumentError.value(min, 'min', 'must be at least 1');
    }
    if (max < min) {
      throw ArgumentError.value(max, 'max', 'must not be less than min ($min)');
    }
  }

  static const int defaultMin = 4;
  static const int defaultMax = 65536;

  /// The time over which readings are judged.
  static const Duration window = Duration(milliseconds: 50);

  /// The fewest readings a window has: a late timer makes it longer.
  static const int windowSamples = 3;

  /// How many handlers may wait for a connection, so that one is there
  /// whenever a connection is given back.
  static const int reserve = 2;

  /// The connections a pool hands out a second, or is asked for (see
  /// [quickConnection]), over the last two windows, from which it is busy: its queue is worth keeping requests in line
  /// for.
  static const int busyPool = 1000;

  /// A busy pool is one until it hands out fewer than this: a load near
  /// [busyPool] would otherwise open and close the limit all the time.
  static const int quietPool = 500;

  /// How often a second each connection of a pool is handed out at least,
  /// for what is *asked* of the pool to count as well as what it gives. In
  /// the first moments of a storm the event loop is busy starting handlers,
  /// thousands of them, and hands out few connections; judged by those, the
  /// pool looks quiet. One whose queries are slow gives fewer, and is
  /// judged by what it gives alone.
  static const int quickConnection = 10;

  /// How long after a busy pool last had a queue the limit only doubles.
  static const Duration poolMemory = Duration(seconds: 1);

  /// The connections a handler is given until it is a long one, which
  /// goes on without a turn.
  static const int longHandler = 100;

  /// The limit never goes below this.
  final int min;

  /// The limit never goes above this; there, it is open.
  final int max;

  late int _limit = max;
  int _decreases = 0;

  // The window under way.
  int _samples = 0;
  int? _windowStartUs;
  int _leastInLine = 0;
  int _mostAtWork = 0;

  /// Where the window before it started; `null` without one.
  int? _previousStartUs;

  /// The end of the last window in which a handler waited for a busy pool.
  int? _queuedUs;

  /// [poolWaitUs] as the last window and the one before it had it.
  int _poolWaitUs = 0;
  int _previousPoolWaitUs = 0;

  /// The limit as of the last [sample].
  int get limit => _limit;

  /// How often rule 1 has lowered the limit.
  int get decreases => _decreases;

  /// How long a query would wait for a connection, in microseconds, if the
  /// limit held nobody back: what everybody in line (also who needs no
  /// connection, which nobody knows before the handler runs) and every
  /// handler that waits with a turn needs of the pool, at the pace it hands
  /// out connections. Of the busy pools it is the shortest, over a window
  /// the fewest in line and the fewest that wait (each on its own), and of
  /// the last two windows the shorter, so that a burst is none.
  ///
  /// Zero without a limit in effect, where the handlers measure that wait
  /// themselves, and when no pool is busy.
  int get poolWaitUs => math.min(_poolWaitUs, _previousPoolWaitUs);

  /// Forgets every reading and opens the limit: for a worker that has had
  /// nothing to do. The pools start over as well.
  int reset() {
    _windowStartUs = null;
    _previousStartUs = null;
    _poolWaitUs = 0;
    _previousPoolWaitUs = 0;
    return _limit = max;
  }

  /// Reads the worker's state at [nowUs] (any clock that only moves
  /// forward) and returns the limit to apply.
  ///
  /// [running] handlers hold a turn, [waiting] of them wait for a
  /// connection of any pool, and [line] requests wait for a turn.
  /// [pools] are those the handlers have used: the same object for the
  /// same pool, for as long as it is in use.
  int sample({
    required int nowUs,
    required int running,
    required int waiting,
    required int line,
    required Iterable<PoolUse> pools,
  }) {
    final startUs = _windowStartUs;
    if (startUs == null) {
      // The first reading opens the first window; it belongs to none.
      _open(nowUs, pools);
      return _limit;
    }
    for (final pool in pools) {
      pool._read(running);
    }
    final atWork = running - waiting;
    if (_samples == 0) {
      _leastInLine = line;
      _mostAtWork = atWork;
    } else {
      _leastInLine = math.min(_leastInLine, line);
      _mostAtWork = math.max(_mostAtWork, atWork);
    }
    _samples++;
    if (_samples < windowSamples || nowUs - startUs < window.inMicroseconds) {
      return _limit;
    }
    _judge(nowUs, startUs, pools);
    _previousStartUs = startUs;
    _open(nowUs, pools);
    return _limit;
  }

  void _judge(int nowUs, int startUs, Iterable<PoolUse> pools) {
    final previousUs = _previousStartUs;
    var atWork = _mostAtWork;
    // The largest busy pool with a queue, and whether a handler waited for
    // a busy one all the time.
    var queued = 0;
    var alwaysWaited = false;
    // Who waited for a quiet pool at one reading and worked at another is one
    // handler, and in both numbers: at no reading were there more at work than
    // did not wait for a busy pool.
    int? mostOthers;
    int? shortestWaitUs;
    final elapsedUs = nowUs - (previousUs ?? startUs);
    for (final pool in pools) {
      final given =
          pool.handedOut -
          (previousUs == null ? pool._startCount : pool._previousStartCount);
      final perSecond = pool._busy ? quietPool : busyPool;
      var demand = given;
      if (given > 0 &&
          given * Duration.microsecondsPerSecond >=
              pool.size * quickConnection * elapsedUs) {
        final asked =
            pool.asked -
            (previousUs == null ? pool._startAsked : pool._previousStartAsked);
        demand = math.max(given, asked);
      }
      pool._busy =
          demand * Duration.microsecondsPerSecond >= perSecond * elapsedUs;
      // A pool first used in this window was not read from its start.
      final least = pool._readings < _samples ? 0 : pool._leastWaiting;
      if (!pool._busy) {
        atWork += pool._mostWaiting;
        continue;
      }
      final waitUs = (_leastInLine + least) * elapsedUs ~/ given;
      shortestWaitUs = math.min(shortestWaitUs ?? waitUs, waitUs);
      if (pool._readings == _samples) {
        mostOthers = math.min(mostOthers ?? pool._mostOthers, pool._mostOthers);
      }
      if (pool._mostWaiting > 0) {
        _queuedUs = nowUs;
      }
      if (least > 0) {
        alwaysWaited = true;
      }
      if (least > reserve) {
        queued = math.max(queued, pool.size);
      }
    }
    final queuedUs = _queuedUs;
    if (queued > 0) {
      atWork = math.min(atWork, mostOthers ?? atWork);
      final next = math.min(
        max,
        math.max(min, math.max(atWork, queued) + reserve),
      );
      if (next < _limit) {
        _limit = next;
        _decreases++;
      }
    } else if (queuedUs == null ||
        nowUs - queuedUs >= poolMemory.inMicroseconds) {
      _limit = max;
    } else if (_leastInLine > 0 && !alwaysWaited) {
      _limit = math.min(max, _limit * 2);
    }
    _previousPoolWaitUs = _poolWaitUs;
    _poolWaitUs = _limit < max ? shortestWaitUs ?? 0 : 0;
  }

  void _open(int nowUs, Iterable<PoolUse> pools) {
    _windowStartUs = nowUs;
    _samples = 0;
    for (final pool in pools) {
      pool
        .._previousStartCount = pool._startCount
        .._startCount = pool.handedOut
        .._previousStartAsked = pool._startAsked
        .._startAsked = pool.asked
        .._readings = 0
        .._mostWaiting = 0;
    }
  }
}
