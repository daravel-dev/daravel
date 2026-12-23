import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'line_door.dart';
import 'serve_clock.dart';

/// [ServeOptions.maxConcurrency]: the handlers of at most [limit] requests
/// run at once, and the others wait in the order they came.
///
/// With a [LineDoor] it also says who is not to join the line, as it is at
/// that moment ([nextWaitUs]), and sends those away whose turn came too late
/// ([read]).
@internal
final class HandlerGate {
  /// [clock] tells the microseconds of a clock that only goes on.
  HandlerGate(
    this._limit, {
    this.most,
    this.onWaiting,
    this.door,
    this._clock = ServeClock.read,
  });

  /// Whom the line has no room for; `null` where nobody is refused for it.
  final LineDoor? door;

  final int Function() _clock;

  /// Told of every request that joins the line (1) or leaves it (-1).
  final void Function(int change)? onWaiting;

  int _limit;

  /// The most handlers at work, those that gave up their turn included;
  /// `null` where none ever does.
  final int? most;

  int _running = 0;
  int _aside = 0;

  /// How often a handler gave its turn back.
  int freed = 0;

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
    _limit = value;
    _letIn();
  }

  bool get _hasTurn => _running < _limit && !isAtMost;

  /// Whether as many handlers are at work as [most] allows.
  bool get isAtMost {
    final most = this.most;
    return most != null && _running + _aside >= most;
  }

  void _letIn() {
    while (_line.isNotEmpty && _hasTurn) {
      _running++;
      _line.removeFirst().turn.complete(true);
      onWaiting?.call(-1);
    }
    _ended();
  }

  /// Since when nobody is in line; `null` while somebody is.
  int? _emptyUs = 0;

  void _ended() {
    if (_line.isEmpty) {
      _emptyUs ??= _clock();
    }
  }

  /// Tells the [door] for how long nobody has been in line.
  void _tellEmpty(int nowUs) {
    if (_emptyUs case final since?) {
      _emptyUs = nowUs;
      door?.wasEmpty(forUs: nowUs - since, nowUs: nowUs);
    }
  }

  /// Sends those away who have waited longer than [longestUs]: their turn is
  /// not one.
  void _turnAway(int longestUs) {
    while (waitedUs > longestUs) {
      _line.removeFirst().turn.complete(false);
      onWaiting?.call(-1);
    }
    _ended();
  }

  final ListQueue<_InLine> _line = ListQueue<_InLine>();

  /// Requests in line.
  int get waiting => _line.length;

  /// How long the first in line has waited, in microseconds: zero with no
  /// line.
  int get waitedUs => _line.isEmpty ? 0 : _clock() - _line.first.since;

  /// How long the next request would wait for a turn, in microseconds, as far
  /// as that is known: by the line there is and the pace at which handlers
  /// make room. While the door is open, and where nobody knows the pace, no
  /// longer than the first in line has waited, or [heldUs] where the caller
  /// knows better.
  ///
  /// Zero while nobody is in line, whatever was before: the request gets a
  /// free turn, or is the next to get one.
  int nextWaitUs({int? heldUs}) {
    if (_line.isEmpty) {
      return 0;
    }
    final door = this.door;
    final first = heldUs ?? waitedUs;
    if (door == null || !door.knowsPace) {
      return first;
    }
    final next = door.waitUs(before);
    return door.isClosed ? next : math.min(first, next);
  }

  /// Whether the door says who joins the line: it is closed, and handlers
  /// make room. A line that does not move tells its wait only by the first in
  /// it.
  bool get doorDecides {
    final door = this.door;
    return door != null && door.isClosed && door.knowsPace;
  }

  /// A request was refused or sent away, for whatever reason: a closed [door]
  /// stays closed for it if it was for the line.
  void refused() {
    if (door case final door?) {
      door.refused(forLine: doorDecides && nextWaitUs() > door.limitUs);
    }
  }

  /// Reads the line for the [door], every few milliseconds, at [nowUs]:
  /// [refused] requests were refused so far, and [heldUs] is as for
  /// [nextWaitUs]. In a storm it then sends those away who have waited one
  /// and a half times the limit: those the door let in before it closed, and
  /// for a pace that did not last. Half the limit is the room for a pace that
  /// wavers.
  void read({required int nowUs, required int refused, int? heldUs}) {
    final door = this.door!;
    _tellEmpty(nowUs);
    door.sample(
      nowUs: nowUs,
      line: before,
      freed: freed,
      refused: refused,
      atWork: math.min(_running, _limit),
    );
    if (!door.isClosed && nextWaitUs(heldUs: heldUs) > door.limitUs) {
      door.close();
    }
    if (door.isStorm) {
      _turnAway(door.limitUs * 3 ~/ 2);
    }
  }

  /// Takes a handler for the caller: `null` when one was free, otherwise
  /// the caller's turn, which completes with `true` when a handler is its
  /// own, and the caller calls [leave] once, after either; or with `false`
  /// when it was sent away ([read]).
  Future<bool>? enter() {
    if (_hasTurn) {
      _running++;
      return null;
    }
    final now = _clock();
    _tellEmpty(now);
    _emptyUs = null;
    final waiting = _InLine(now);
    _line.add(waiting);
    onWaiting?.call(1);
    return waiting.turn.future;
  }

  /// The caller goes on without its turn, which the first in line gets.
  void stepAside() {
    freed++;
    _running--;
    _aside++;
    _letIn();
  }

  /// The caller is done. The first in line gets its turn at once, unless
  /// the limit has come down below what runs. [aside] says that the caller
  /// had given it up before.
  void leave({bool aside = false}) {
    if (aside) {
      _aside--;
    } else {
      freed++;
      _running--;
    }
    _letIn();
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
