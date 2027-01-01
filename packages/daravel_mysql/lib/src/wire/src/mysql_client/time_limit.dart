// Daravel's own (not part of mysql_dart): the time limit of the command that
// runs on a connection. See packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:async';

import 'package:daravel/database_driver.dart' show pgNow;

/// The time limit of the command that runs on a connection, and the one timer
/// all of them share.
///
/// A timer started and stopped for each statement costs more than the rest of
/// the client does for a small one: each wakes the event thread twice. This one is
/// set for the first limit, and looked at again only when it fires, so a
/// statement answered in time leaves it alone.
final class TimeLimit {
  /// [decrypting] is how long the socket may take to hand over what has
  /// arrived, asked when the timer fires late: TLS decrypts on another thread
  /// and tells of it some turns of the event loop later.
  ///
  /// [settling] is how much longer a command has when its time is up, asked
  /// before anybody is told: not nothing once its answer is there, and the
  /// server is asked about it.
  TimeLimit({required this.decrypting, this.settling});

  final Duration Function() decrypting;
  final Duration Function()? settling;

  /// A timer that fires so many microseconds late found the isolate busy.
  static const int _late = 5000;

  Timer? _timer;

  /// When [_timer] fires, by [pgNow].
  int _wakeAt = 0;

  /// When the time of the running command is up; its action is [_passed].
  int _deadline = 0;
  void Function()? _passed;
  Duration Function()? _more;
  Zone _zone = Zone.root;
  bool _looked = false;

  /// Whether a command runs with a limit.
  bool get isRunning => _passed != null;

  /// Calls [passed] once, in this zone, when [limit] has passed, unless
  /// [end] is called with it before. One limit at a time, the last: a command
  /// has the connection to itself, so one that begins has seen the one before
  /// answered.
  ///
  /// [more] is asked first when the time is up, and gives the command that
  /// much longer; nothing, or less, ends it.
  void begin(
    Duration limit,
    void Function() passed, [
    Duration Function()? more,
  ]) {
    final now = pgNow();
    _deadline = now + limit.inMicroseconds;
    _passed = passed;
    _more = more;
    _zone = Zone.current;
    _looked = false;
    if (_timer == null || _deadline < _wakeAt) {
      _wake(now);
    }
  }

  /// The command that began with [passed] has ended.
  void end(void Function() passed) {
    // Mostly the same object, which costs nothing to see.
    if (identical(_passed, passed) || _passed == passed) {
      _passed = null;
      _more = null;
      // A connection that rests would keep the request it ran for.
      _zone = Zone.root;
    }
  }

  /// Stops the timer: the connection is closed. A limit that runs keeps its
  /// command's end, which is an error then.
  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  void _wake(int now) {
    _timer?.cancel();
    _wakeAt = _deadline;
    // Timers count in whole milliseconds, and may fire within the last one.
    // Not in the zone of the command, which may be a request's.
    final wait = _deadline - now + 999;
    _timer = Zone.root.createTimer(
      Duration(microseconds: wait < 0 ? 0 : wait),
      _rang,
    );
  }

  void _rang() {
    _timer = null;
    final passed = _passed;
    if (passed == null) {
      // Nothing runs: the next command sets it again.
      return;
    }
    final now = pgNow();
    if (_deadline > now) {
      _wake(now);
      return;
    }
    if (now - _wakeAt > _late && !_looked) {
      // This isolate was busy, and the answer may wait to be read: that
      // comes first.
      _looked = true;
      _wakeAt = now;
      _timer = Zone.root.createTimer(decrypting(), _rang);
      return;
    }
    var longer = settling?.call() ?? Duration.zero;
    if (longer <= Duration.zero) {
      longer = _more?.call() ?? Duration.zero;
    }
    if (longer > Duration.zero) {
      _deadline = now + longer.inMicroseconds;
      _looked = false;
      _wake(now);
      return;
    }
    final zone = _zone;
    _passed = null;
    _more = null;
    _zone = Zone.root;
    zone.runGuarded(passed);
  }
}
