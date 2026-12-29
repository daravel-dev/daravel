import 'package:meta/meta.dart';

/// The time by which the HTTP server of this isolate measures lags,
/// deadlines and answers: microseconds of a clock that only goes on. One
/// clock for all of them, so a reading can be used for more than one.
@internal
abstract final class ServeClock {
  static final Stopwatch _watch = Stopwatch()..start();

  /// The time now.
  static int read() => _watch.elapsedMicroseconds;

  static int? _lent;

  /// [now] is what [recent] gives until [takeBack]: for work that begins as
  /// that was read, and only until it first waits or returns.
  static void lend(int now) => _lent = now;

  static void takeBack() => _lent = null;

  /// The time as the work that runs began, if it was read then, and else the
  /// time now.
  static int recent() => _lent ?? read();
}
