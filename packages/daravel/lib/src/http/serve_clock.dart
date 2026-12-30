import 'package:meta/meta.dart';

/// The time by which the HTTP server of this isolate measures lags,
/// deadlines and answers: microseconds of a clock that only goes on. One
/// clock for all of them, so a reading can be used for more than one.
@internal
abstract final class ServeClock {
  static final Stopwatch _watch = Stopwatch()..start();

  /// The time a test says it is, until it says another; null for the clock.
  @visibleForTesting
  static int? heldAt;

  /// The time now.
  static int read() => heldAt ?? _watch.elapsedMicroseconds;
}
