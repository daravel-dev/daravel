import 'dart:async';
import 'dart:collection';
import 'dart:math';

import 'package:daravel/src/http/serve_clock.dart';

/// An event loop whose time stands still but for the work done on it, and
/// [hop] for each step after an `await`.
///
/// As in an isolate, one event runs at a time, all microtasks right after it,
/// and what came due meanwhile follows in the order it did.
final class SimulatedLoop {
  /// The time now: [ServeClock] is held at it, and a handler's work moves it.
  int get now => ServeClock.heldAt!;

  final SplayTreeSet<_Event> _events = SplayTreeSet();
  int _posted = 0;
  bool _isRunning = false;

  /// Has [run] run once it is [due], behind what is due by then.
  void at(int due, void Function() run) => _post(due, run);

  _Event _post(int due, void Function() run) {
    final event = _Event(due, _posted++, run);
    _events.add(event);
    return event;
  }

  /// What a step after an `await` takes.
  static const int hop = 2;

  /// Timers that are events of this loop.
  late final ZoneSpecification zone = ZoneSpecification(
    createTimer: (_, _, _, duration, run) =>
        _SimulatedTimer(this, duration, (_) => run(), isPeriodic: false),
    createPeriodicTimer: (_, _, _, duration, run) =>
        _SimulatedTimer(this, duration, run, isPeriodic: true),
    runUnary: <R, T>(_, parent, zone, run, value) {
      // What comes from outside, as from a file, is no work of this loop.
      if (_isRunning) {
        ServeClock.heldAt = now + hop;
      }
      return parent.runUnary(zone, run, value);
    },
  );

  /// Runs what is due by [until], and what comes due by then: [afterTurn] is
  /// called after each.
  Future<void> run(int until, {void Function()? afterTurn}) async {
    _isRunning = true;
    try {
      while (_events.isNotEmpty && _events.first.due <= until) {
        final event = _events.first;
        _events.remove(event);
        ServeClock.heldAt = max(now, event.due);
        event.run();
        // A turn of the real event loop: every microtask has run after it.
        await Zone.root.run(() => Future<void>.delayed(Duration.zero));
        afterTurn?.call();
      }
    } finally {
      _isRunning = false;
    }
  }
}

final class _Event implements Comparable<_Event> {
  _Event(this.due, this._number, this.run);

  final int due;
  final int _number;
  final void Function() run;

  @override
  int compareTo(_Event other) =>
      due == other.due ? _number - other._number : due - other.due;
}

final class _SimulatedTimer implements Timer {
  _SimulatedTimer(
    this._loop,
    Duration duration,
    this._run, {
    required bool isPeriodic,
  }) : _everyUs = isPeriodic ? max(1, duration.inMicroseconds) : null {
    _post(_loop.now + max(0, duration.inMicroseconds));
  }

  final SimulatedLoop _loop;
  final void Function(Timer timer) _run;
  final int? _everyUs;
  _Event? _event;

  void _post(int due) => _event = _loop._post(due, () {
    _event = null;
    tick++;
    if (_everyUs case final every?) {
      _post(max(due + every, _loop.now));
    }
    _run(this);
  });

  @override
  int tick = 0;

  @override
  bool get isActive => _event != null;

  @override
  void cancel() {
    if (_event case final event?) {
      _loop._events.remove(event);
      _event = null;
    }
  }
}
