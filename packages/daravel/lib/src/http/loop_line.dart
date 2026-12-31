import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'serve_clock.dart';

/// The line for the event loop: those that come while others are at work are
/// begun a handful at a time, in the order they came, each handful in a turn
/// of its own.
///
/// A transport hands over all it has read in one turn, where `dart:io` takes
/// a turn for each request. If all were begun as they come, that turn would
/// last until the last of them had done what it can without waiting: no
/// timer, no answer of a database and no health probe would have one of its
/// own before that, and nobody knew how long it takes until it was over.
///
/// When the next turn comes, all of the last handful have ended or wait for
/// something. The time until then says how large the next one may be, so that
/// a turn lasts for [turnUs] or a little longer. They are not begun one by
/// one: a turn costs something, and the processor does the same step for many
/// of them faster than all the steps for each.
@internal
final class LoopLine<T> {
  /// [begin] begins an item, and says whether it is at work now: neither
  /// refused nor done. Nobody is begun while [isFull]; if it is still so in
  /// the next turn, those in line are given to [begin] to be refused. A turn
  /// runs in the zone that [zone] gives, and [clock] tells the microseconds
  /// of a clock that only goes on.
  LoopLine({
    required this._begin,
    required this._isFull,
    required this._zone,
    this._clock = ServeClock.read,
    this._comes,
  });

  final int Function()? _comes;
  static final int _zzDoor = int.parse(Platform.environment['ZZ_DOOR'] ?? '0');
  int _cameBefore = 0;
  bool _hasPaused = false;
  int _handfulEndUs = 0;

  bool get isEmpty => _line.isEmpty;
  bool get isNotEmpty => _line.isNotEmpty;

  /// Whether the door goes first.
  bool _isDoorFirst(int now) {
    final comes = _comes;
    if (comes == null || _zzDoor == 0) {
      return false;
    }
    final accepted = comes();
    final came = accepted - _cameBefore;
    _cameBefore = accepted;
    if (_zzDoor == 1) {
      if (!_hasPaused && came >= 4) {
        _hasPaused = _isPlanned = true;
        _zone().run(() => Timer(const Duration(milliseconds: 1), _take));
        return true;
      }
      _hasPaused = false;
      return false;
    }
    if (came > 0 && now - _handfulEndUs < turnUs) {
      _plan();
      return true;
    }
    return false;
  }

  final bool Function(T item, int nowUs) _begin;
  final bool Function() _isFull;
  final Zone Function() _zone;
  final int Function() _clock;

  /// How many may be at work before anybody has to wait in line, and the
  /// first handful: so many are begun before it is known what they take.
  static const int atOnce = 8;

  /// The largest handful.
  static const int most = 64;

  /// How long a turn should last at most.
  static const int turnUs = 5000;

  final Queue<T> _line = Queue<T>();
  bool _isPlanned = false;

  /// No more than [atOnce] while nobody is in line.
  int _handful = atOnce;

  /// How many of those at work have been begun in the last turn before the
  /// next handful, and when that turn began.
  int _begun = 0;
  int _sinceUs = 0;

  /// Whether some have come in this turn: the first of them at [_cameUs],
  /// with [_before] at work.
  bool _isTurn = false;
  int _cameUs = 0;
  int _before = 0;
  late final void Function() _endTurn = _end; // One for all turns.
  void _end() => _isTurn = false;

  /// Whether one that comes at [nowUs], while [atWork] are at work, has to
  /// wait in line ([add]). Who does not is begun in this turn: those that
  /// wait for nothing are done with it, and never seen at work.
  bool holds(int atWork, int nowUs) {
    if (_line.isNotEmpty) {
      return true;
    }
    if (!_isTurn) {
      _isTurn = true;
      _cameUs = nowUs;
      _before = atWork;
      Zone.root.scheduleMicrotask(_endTurn);
    }
    if (atWork < _handful && nowUs - _cameUs < turnUs && !_isFull()) {
      return false;
    }
    _begun = atWork - _before;
    _sinceUs = _cameUs;
    return true;
  }

  /// Puts [item] in line, which [holds] has told to.
  void add(T item) {
    if (_line.isEmpty && !_isPlanned) {
      _handfulEndUs = _clock();
    }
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
    final fit = _begun * turnUs ~/ math.max(1, nowUs - _sinceUs);
    if (fit < _begun) {
      _handful = math.max(1, fit);
    } else if (_begun == _handful && fit >= 2 * _handful) {
      _handful = math.min(most, 2 * _handful);
    }
  }

  void _take() {
    _isPlanned = false;
    var now = _clock();
    if (_isDoorFirst(now)) {
      return;
    }
    _learn(now);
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
      _handfulEndUs = now;
      if (_line.isNotEmpty) {
        _plan();
      } else if (_handful > atOnce) {
        _handful = atOnce;
      }
    }
  }
}
