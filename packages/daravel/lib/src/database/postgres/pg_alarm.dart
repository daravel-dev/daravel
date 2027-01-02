import 'dart:async';

import '../../foundation/process_clock.dart';

/// Time that only goes forward, in microseconds.
int pgNow() {
  // The start first: the first reading makes it.
  final start = _start;
  return ProcessClock.now - start;
}

final int _start = ProcessClock.now;

/// The moment [timeout] from now, as [pgNow] counts; [never] without one.
int pgDeadline(Duration? timeout) =>
    timeout == null ? never : pgNow() + timeout.inMicroseconds;

/// A deadline that does not come.
const int never = 0x7fffffffffffffff;

/// One timer for the deadlines of many statements, one after the other. A
/// statement that ends in time leaves it alone, so most start and stop none.
final class PgAlarm {
  /// Calls [_ring] at each deadline or after it, with the time; it gives the
  /// next one, or [never].
  PgAlarm(this._ring);

  final int Function(int now) _ring;
  Timer? _timer;
  int _due = never;

  /// Rings at [deadline], or before it.
  void by(int deadline) {
    if (deadline >= _due) {
      return;
    }
    _timer?.cancel();
    _due = deadline;
    // A millisecond more: a timer counts in them, and may be early by one.
    final wait = Duration(microseconds: deadline - pgNow() + 1000);
    // Not in the zone of the statement that happens to set it: that may be a
    // request's.
    _timer = Zone.root.createTimer(wait, _rang);
  }

  void _rang() {
    _timer = null;
    _due = never;
    by(_ring(pgNow()));
  }

  /// Stops it for good or until the next [by].
  void stop() {
    _timer?.cancel();
    _timer = null;
    _due = never;
  }
}
