import 'dart:ffi';

import 'package:meta/meta.dart';

/// The time by which the HTTP server of this isolate measures lags,
/// deadlines and answers: microseconds of a clock that only goes on. One
/// clock for all of them, so a reading can be used for more than one.
@internal
abstract final class ServeClock {
  static final int Function() _micros = ofVm() ?? ofStopwatch();
  static final int _start = _micros();

  /// The clock of the VM that `Timeline.now` tells too, asked without leaving
  /// the program's own code: a [Stopwatch], which reads the same one, costs
  /// five times as much, and every request asks three times. Null where the
  /// program that runs this has no function of that [name] to give out.
  @visibleForTesting
  static int Function()? ofVm([String name = 'Dart_TimelineGetMicros']) {
    try {
      return DynamicLibrary.process()
          .lookupFunction<Int64 Function(), int Function()>(name, isLeaf: true);
    } on ArgumentError {
      return null;
    }
  }

  /// The clock where there is no [ofVm].
  @visibleForTesting
  static int Function() ofStopwatch() {
    final watch = Stopwatch()..start();
    return () => watch.elapsedMicroseconds;
  }

  /// The time a test says it is, until it says another; null for the clock.
  @visibleForTesting
  static int? heldAt;

  /// The time now.
  static int read() {
    // The start first: the first reading makes it.
    final start = _start;
    return heldAt ?? _micros() - start;
  }
}

/// How long it is since [start], by [ServeClock].
@internal
final class ServeWatch {
  int? _since;

  void start() => _since ??= ServeClock.read();

  Duration get elapsed => switch (_since) {
    final since? => Duration(microseconds: ServeClock.read() - since),
    null => Duration.zero,
  };
}
