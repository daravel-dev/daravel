import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'serve_clock.dart';

/// What came of one whose turn it was: it was refused, or nobody waits for it
/// any more; or it was let in, and has ended already or is at work now.
@internal
enum LoopTurn { refused, done, atWork }

/// How much a worker begins in one turn of the event loop, before it sees to
/// what has come meanwhile: the reply of a database, a timer, others who
/// connect. That is [most] at the most, and no more after [us] microseconds.
/// Who is done at once, without waiting for anything, does not count for
/// [most]: only the time ends a turn of those.
@internal
enum TurnSize {
  /// For `dart:io`. A client that connects takes several turns there, to be
  /// accepted, read and answered, so it waits for each of them: with turns as
  /// long as the [large] ones, the slowest of a hundred waited twice as long in
  /// a storm, and more of them ran into their timeout.
  small(most: 64, us: 5000),

  /// For a [ServerTransport], which reads from all connections in one turn. It
  /// has to go round all of them however little is done in between, so where
  /// thousands of them are busy, the native engine answered up to 13 % less with
  /// [small] turns.
  large(most: 256, us: 10000);

  const TurnSize({required this.most, required this.us});

  final int most;
  final int us;
}

/// The line for the event loop: of those that come together, more than a
/// handful, each handful is begun in a turn of its own, in the order they came.
///
/// A transport hands over all it has read in one turn. If all were begun as
/// they come, that turn would last until the last of them had done what it can
/// without waiting: no timer, no answer of a database and no health probe
/// would have one of its own before that, and nobody knew how long it takes
/// until it was over. `dart:io` takes a turn for each request, but they lie one
/// behind the other in the queue of the event loop, and whatever comes later
/// lies behind them all: while the loop is behind, they are to stand here
/// ([add]), and what is left in that queue takes no time.
///
/// When the next turn comes, all of the last handful have ended or wait for
/// something. The time until then says how large the next one may be, so that
/// a turn lasts as long as its [size] says, or a little longer: longer once, by
/// those that were begun by then, when what comes takes more than what came
/// before. They are not begun one by one: a turn costs something, the
/// processor does the same step for many of them faster than all the steps for
/// each, and what they ask of a database in one turn is sent together.
@internal
final class LoopLine<T> {
  /// [begin] begins an item, or refuses it: [isLost] tells whether it does if
  /// the item has its turn at a time. Nobody is begun while [isFull]; if it
  /// still is in the next turn, those in line are given to [begin] to be
  /// refused. A turn runs in the zone that [zone] gives, and [clock] tells the
  /// microseconds of a clock that only goes on.
  LoopLine({
    required this._begin,
    required this._isFull,
    required this._zone,
    this._isLost = _isNever,
    this._clock = ServeClock.read,
  });

  static bool _isNever(Object? item, int atUs) => false;

  final LoopTurn Function(T item, int nowUs) _begin;
  final bool Function(T item, int atUs) _isLost;
  final bool Function() _isFull;
  final Zone Function() _zone;
  final int Function() _clock;

  /// The first handful: so many are begun before it is known what they take.
  static const int atOnce = 8;

  /// The largest handful, and how long a turn should last at most.
  TurnSize size = .small;

  /// For how long the last turn says what the next ones may begin.
  static const int _knownUs = 1000000;

  final ListQueue<T> _line = ListQueue<T>();
  bool _isPlanned = false;

  /// How many are in line, whether anybody is, and who will be the next.
  int get length => _line.length;
  bool get isNotEmpty => _line.isNotEmpty;
  T get first => _line.first;

  /// How long after [nowUs] those in line will have had their turn: each takes
  /// as long as those before it did, whether it will be let in, or has waited
  /// for too long by then and is refused. Zero while nobody knows, before the
  /// second turn of the first line.
  ///
  /// Each of them is asked for once in a turn at most. Who only wants to know
  /// whether it [takesLonger] than something asks for fewer.
  int aheadUs(int nowUs) {
    _count(nowUs, double.infinity);
    return math.max(0, _throughUs.toInt() - nowUs);
  }

  /// Whether [aheadUs] is more than [thanUs].
  bool takesLonger(int nowUs, {required int thanUs}) {
    _count(nowUs, nowUs + thanUs.toDouble());
    return _throughUs > nowUs + thanUs;
  }

  /// Goes on through the line, from where it was left in this turn, until it is
  /// known when all are through, or that it is later than [enoughUs].
  void _count(int nowUs, double enoughUs) {
    final letInUs = _letIn.eachUs;
    final refusedUs = _refused.eachUs;
    if (_counted == 0) {
      _throughUs = nowUs.toDouble();
    }
    if (letInUs + refusedUs == 0) {
      return;
    }
    while (_counted < _line.length && _throughUs <= enoughUs) {
      _throughUs += _isLost(_line.elementAt(_counted++), _throughUs.toInt())
          ? refusedUs
          : letInUs;
    }
  }

  /// How many of those in line have been counted since the last turn, from the
  /// first on, and when they will have had theirs.
  int _counted = 0;
  double _throughUs = 0;

  /// What each took that was let in, with all that the event loop had to do
  /// meanwhile, and what each did that was refused.
  final _Pace _letIn = _Pace();
  final _Pace _refused = _Pace();

  /// Whether others were left in line after the last turn, how many were let in
  /// or refused in it, and how long the latter took.
  bool _goesOn = false;
  int _letInLast = 0;
  int _refusedLast = 0;
  int _refusingUs = 0;

  /// How many are begun in a turn, and when one last said that.
  int _handful = atOnce;
  int _learnedUs = 0;

  /// How many of those at work were begun in the last turn in which any was, or
  /// in this one, and when it began.
  int _begun = 0;
  int _sinceUs = 0;

  /// Whether some have come in this turn: the first of them at [_cameUs], with
  /// [_before] at work, and whether it was full by then.
  bool _isTurn = false;
  int _cameUs = 0;
  int _before = 0;
  bool _wasFull = false;
  late final void Function() _endTurn = _end; // One for all turns.
  void _end() => _isTurn = false;

  /// Whether one that comes at [nowUs], while [atWork] are at work, has to
  /// wait in line ([add]). Who does not is begun in this turn, or refused:
  /// those that wait for nothing are done with it, and never seen at work.
  ///
  /// Where it was full before anybody came in this turn, nobody waits. Those it
  /// is full of have had a turn, and wait for something. Of the ones that came
  /// with them that is not known yet.
  bool holds(int atWork, int nowUs) {
    arrives(atWork, nowUs);
    if (_wasFull) {
      return false;
    }
    if (_line.isNotEmpty) {
      return true;
    }
    final begun = atWork - _before;
    final isHeld = begun >= _handful || nowUs - _cameUs >= size.us || _isFull();
    _begun = isHeld ? begun : begun + 1;
    _sinceUs = _cameUs;
    if (_begun >= atOnce) {
      _plan(); // To see how long they take, also if nobody is held.
    }
    return isHeld;
  }

  /// Somebody comes at [nowUs], while [atWork] are at work. That is for those
  /// whom nobody asks whether they wait ([holds]): what follows in this turn
  /// has come with them, and it is not full by them.
  void arrives(int atWork, int nowUs) {
    if (!_isTurn) {
      _isTurn = true;
      _cameUs = nowUs;
      _before = atWork;
      _wasFull = _isFull();
      _forget(nowUs);
      Zone.root.scheduleMicrotask(_endTurn);
    }
  }

  /// Puts [item] in line: [holds] has told to, or it comes while the event
  /// loop is behind.
  void add(T item) {
    _line.add(item);
    _plan();
  }

  void _plan() {
    if (!_isPlanned) {
      _isPlanned = true;
      // Behind whatever has come by now: a reply that ends one of those at
      // work may be in it.
      _zone().run(() => Timer.run(_take));
    }
  }

  /// What the last turn says about the next handful. Nothing, if none of
  /// those at work was begun in it: they may wait for a database, and nobody
  /// knows what the next ones do.
  void _learn(int nowUs) {
    if (_begun <= 0) {
      return;
    }
    final fit = _begun * size.us ~/ math.max(1, nowUs - _sinceUs);
    if (fit < _begun) {
      _handful = math.max(1, fit);
    } else if (_begun == _handful && fit >= 2 * _handful) {
      _handful = math.min(size.most, 2 * _handful);
    }
    _learnedUs = nowUs;
  }

  void _forget(int nowUs) {
    if (nowUs - _learnedUs > _knownUs) {
      _handful = atOnce;
    }
  }

  void _take() {
    _isPlanned = false;
    var now = _clock();
    if (_goesOn) {
      _letIn.add(now - _sinceUs - _refusingUs, _letInLast);
      _refused.add(_refusingUs, _refusedLast);
    }
    _letInLast = _refusedLast = _refusingUs = 0;
    _counted = 0;
    _learn(now);
    _forget(now);
    _begun = 0;
    _sinceUs = now;
    final refuses = _isFull();
    try {
      while (_line.isNotEmpty &&
          now - _sinceUs < size.us &&
          (refuses || _begun < _handful && !_isFull())) {
        final turn = _begin(_line.removeFirst(), now);
        final beganUs = now;
        now = _clock();
        switch (turn) {
          case .atWork:
            _begun++;
            _letInLast++;
          case .done:
            _letInLast++;
          case .refused:
            _refusedLast++;
            _refusingUs += now - beganUs;
        }
      }
    } finally {
      _goesOn = _line.isNotEmpty;
      if (_goesOn || _begun >= atOnce) {
        _plan();
      }
    }
  }
}

/// What each of those takes that had their turn last. Of what was known before,
/// each new time leaves three quarters.
final class _Pace {
  double _tookUs = 0;
  double _count = 0;

  double get eachUs => _count == 0 ? 0 : _tookUs / _count;

  /// [count] took [tookUs].
  void add(int tookUs, int count) {
    if (count > 0) {
      _tookUs = _tookUs * .75 + tookUs;
      _count = _count * .75 + count;
    }
  }
}
