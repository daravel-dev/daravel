import 'dart:async';
import 'dart:collection';

import 'package:meta/meta.dart';

import 'line_door.dart';
import 'serve_clock.dart';

/// [ServeOptions.maxConcurrency]: the handlers of at most [limit] requests
/// run at once, and the others wait in the order they came.
///
/// With a [LineDoor] it also says who is not to join the line, as it is at
/// that moment ([nextWaitUs]), and sends those away whose turn comes too
/// late.
@internal
final class HandlerGate {
  /// [clock] tells the microseconds of a clock that only goes on.
  HandlerGate(
    this._limit, {
    this.most,
    this.onWaiting,
    this.door,
    this.stillToCome,
    this._clock = ServeClock.read,
  });

  /// Whom the line has no room for; `null` where nobody is refused for it.
  final LineDoor? door;

  /// How many requests have been read, and wait for their turn of the event
  /// loop before they come here.
  final int Function()? stillToCome;

  final int Function() _clock;

  /// Told of every request that joins the line (1) or leaves it (-1).
  final void Function(int change)? onWaiting;

  int _limit;

  /// The most handlers at work, those that gave up their turn included;
  /// `null` where none ever does.
  final int? most;

  int _running = 0;
  int _aside = 0;

  /// The requests that have to give their turn back before the next one that
  /// arrives gets one: those in line, and what runs above the limit.
  int get before => _line.length + (_running > _limit ? _running - _limit : 0);

  /// The handlers that hold a turn. More than [limit] right after it came
  /// down: nothing is cut off, the gate only lets fewer in until they are
  /// done.
  int get running => _running;

  /// The handlers at work that gave up their turn.
  int get aside => _aside;

  /// The most handlers that hold a turn at once.
  int get limit => _limit;

  /// A higher limit starts the first in line at once, in their order.
  set limit(int value) {
    final hadTurn = _hasTurn;
    _limit = value;
    if (hadTurn && !_hasTurn) {
      door?.restart(_clock());
    }
    _letIn();
  }

  bool get _hasTurn => _running < _limit && !isAtMost;

  /// Whether only the limit that [HandlerConcurrency.auto] chose keeps the
  /// line waiting. A handler of 60 queries waits 60 times for a connection; in
  /// line, its request waits for all of them at once, and a worker that
  /// refused requests for that would refuse what it answers without a limit.
  /// At the upper bound the line is the application's own choice, as with a
  /// number.
  bool get isOurs => most != null && !isAtMost;

  /// Whether as many handlers are at work as [most] allows.
  bool get isAtMost {
    final most = this.most;
    return most != null && _running + _aside >= most;
  }

  void _letIn() {
    if (!_hasTurn) {
      return;
    }
    if (_line.isNotEmpty) {
      // Also here: a handler that held the event loop held the timer too.
      sendAway();
      while (_line.isNotEmpty && _hasTurn) {
        _running++;
        _leaveLine(hasTurn: true);
      }
    }
    if (_hasTurn) {
      door?.restart(0);
    }
  }

  void _leaveLine({required bool hasTurn}) {
    _line.removeFirst().turn.complete(hasTurn);
    if (_line.isEmpty) {
      door?.emptied();
    }
    _tell(-1);
  }

  /// What [onWaiting] throws is nobody's error here: a request in line would
  /// never get its turn, and the turn nobody back.
  void _tell(int change) {
    try {
      onWaiting?.call(change);
    } on Object catch (error, stackTrace) {
      final zone = Zone.current;
      zone.scheduleMicrotask(() => zone.handleUncaughtError(error, stackTrace));
    }
  }

  /// Sends those away who have waited for too long ([LineDoor.longestUs]):
  /// their turn is not one. The engine asks every few milliseconds.
  void sendAway() {
    while (_line.isNotEmpty) {
      final longest = door?.longestUs;
      if (longest == null || waitedUs <= longest) {
        return;
      }
      _leaveLine(hasTurn: false);
    }
  }

  /// Sends all of them away: the server has ended, and with it every turn.
  void sendAllAway() {
    while (_line.isNotEmpty) {
      _leaveLine(hasTurn: false);
    }
  }

  final ListQueue<_InLine> _line = ListQueue<_InLine>();

  /// Requests in line.
  int get waiting => _line.length;

  /// How long the first in line has waited, in microseconds: zero with no
  /// line.
  int get waitedUs => _line.isEmpty ? 0 : _clock() - _line.first.since;

  /// How long the next request would wait for a turn, in microseconds, as far
  /// as that is known ([LineDoor.waitUs]); without a [door], and while nobody
  /// knows the pace, as long as the first in line has waited, or [heldUs]
  /// where the caller knows better.
  ///
  /// Zero while nobody is in line, whatever was before: the request gets a
  /// free turn, or is the next to get one.
  ///
  /// [nowUs] is what the clock has just told, if the caller asked it.
  int nextWaitUs({int? heldUs, int? nowUs}) {
    if (_line.isEmpty) {
      return 0;
    }
    final now = nowUs ?? _clock();
    final first = heldUs ?? now - _line.first.since;
    return door?.waitUs(now, before: before, firstUs: first, isOurs: isOurs) ??
        first;
  }

  /// A request was refused or sent away, for whatever reason: the [door] is
  /// told when the line was one.
  void refused() {
    if (door case final door? when nextWaitUs() > door.limitUs) {
      door.refused(before: _known);
    }
  }

  /// [before], and those that are [stillToCome]: a burst is as large as both,
  /// however few of it have come this far.
  int get _known => before + (stillToCome?.call() ?? 0);

  /// Takes a handler for the caller: `null` when one was free, otherwise
  /// the caller's turn, which completes with `true` when a handler is its
  /// own, and the caller calls [leave] once, after either; or with `false`
  /// when it was sent away ([sendAway]).
  ///
  /// [nowUs] is what the clock told within this turn of the event loop, if
  /// the caller asked it.
  Future<bool>? enter({int? nowUs}) {
    if (_hasTurn) {
      _running++;
      if (!_hasTurn) {
        door?.restart(nowUs ?? _clock());
      }
      return null;
    }
    final waiting = _InLine(nowUs ?? _clock());
    _line.add(waiting);
    _tell(1);
    return waiting.turn.future;
  }

  /// The caller goes on without its turn, which the first in line gets.
  void stepAside() {
    if (!isAtMost) {
      _end();
    }
    _running--;
    _aside++;
    _letIn();
  }

  /// The caller is done. The first in line gets its turn at once, unless
  /// the limit has come down below what runs. [aside] says that the caller
  /// had given it up before.
  void leave({bool aside = false}) {
    if (!aside || isAtMost) {
      _end();
    }
    if (aside) {
      _aside--;
    } else {
      _running--;
    }
    _letIn();
  }

  /// Tells the [door] that a turn comes back, if all are taken.
  void _end() {
    if (!_hasTurn) {
      door?.ended(_clock(), before: _known, turns: _limit);
    }
  }
}

/// A request that waits in line at a [HandlerGate]. Not a record: a queue
/// checks the type of what is added, and with a record that goes to the
/// runtime each time, for thousands of instructions.
final class _InLine {
  _InLine(this.since);

  /// When it joined the line, by the clock of the gate.
  final int since;

  /// Whether it gets a handler, once that is known.
  final Completer<bool> turn = Completer<bool>();
}
