import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'serve_clock.dart';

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
/// a turn lasts for [turnUs] or a little longer: longer once, by those that
/// were begun by then, when what comes takes more than what came before. They
/// are not begun one by one: a turn costs something, the processor does the
/// same step for many of them faster than all the steps for each, and what they
/// ask of a database in one turn is sent together.
@internal
final class LoopLine<T> {
  /// [begin] begins an item, and says whether it is at work now: neither
  /// refused nor done. Nobody is begun while [isFull]; if it still is in the
  /// next turn, those in line are given to [begin] to be refused. A turn runs
  /// in the zone that [zone] gives, and [clock] tells the microseconds of a
  /// clock that only goes on.
  LoopLine({
    required this._begin,
    required this._isFull,
    required this._zone,
    this._clock = ServeClock.read,
  });

  final bool Function(T item, int nowUs) _begin;
  final bool Function() _isFull;
  final Zone Function() _zone;
  final int Function() _clock;

  /// The first handful: so many are begun before it is known what they take.
  static const int atOnce = 8;

  /// The largest handful.
  static const int most = 64;

  /// How long a turn should last at most.
  static const int turnUs = 5000;

  /// For how long the last turn says what the next ones may begin.
  static const int _knownUs = 1000000;

  final Queue<T> _line = Queue<T>();
  bool _isPlanned = false;

  /// How many are in line, whether anybody is, and who will be the next.
  int get length => _line.length;
  bool get isNotEmpty => _line.isNotEmpty;
  T get first => _line.first;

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
    if (!_isTurn) {
      _isTurn = true;
      _cameUs = nowUs;
      _before = atWork;
      _wasFull = _isFull();
      _forget(nowUs);
      Zone.root.scheduleMicrotask(_endTurn);
    }
    if (_wasFull) {
      return false;
    }
    if (_line.isNotEmpty) {
      return true;
    }
    final begun = atWork - _before;
    final isHeld = begun >= _handful || nowUs - _cameUs >= turnUs || _isFull();
    _begun = isHeld ? begun : begun + 1;
    _sinceUs = _cameUs;
    if (_begun >= atOnce) {
      _plan(); // To see how long they take, also if nobody is held.
    }
    return isHeld;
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
    final fit = _begun * turnUs ~/ math.max(1, nowUs - _sinceUs);
    if (fit < _begun) {
      _handful = math.max(1, fit);
    } else if (_begun == _handful && fit >= 2 * _handful) {
      _handful = math.min(most, 2 * _handful);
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
    _learn(now);
    _forget(now);
    _begun = 0;
    _sinceUs = now;
    final refuses = _isFull();
    try {
      while (_line.isNotEmpty &&
          now - _sinceUs < turnUs &&
          (refuses || _begun < _handful && !_isFull())) {
        if (_begin(_line.removeFirst(), now)) {
          _begun++;
        }
        now = _clock();
      }
    } finally {
      if (_line.isNotEmpty || _begun >= atOnce) {
        _plan();
      }
    }
  }
}
