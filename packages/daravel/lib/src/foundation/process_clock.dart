import 'dart:developer' show Timeline;
import 'dart:ffi';

import 'package:meta/meta.dart';

/// A clock that only goes forward, which every isolate of the process reads
/// alike: a moment that one isolate took from it can be compared in another
/// one. A change of the system's time does not move it.
///
/// For deadlines that cross isolates (a lease of a rate limit, a call to
/// the coordinator), and for what every query asks, since a [Stopwatch] costs
/// four times as much. It counts from no particular date, so it is never
/// shown, stored or sent to another process. Domain time stays `Clock`; any
/// other span within one isolate is a [Stopwatch].
///
/// Not exported.
abstract final class ProcessClock {
  /// Microseconds now: the operating system's monotonic clock, which
  /// [Timeline.now] reads whether or not a timeline is recorded.
  static int get now => _micros();

  // Without leaving the program's own code, where the program that runs this
  // gives the function out: the one behind [Timeline.now].
  static final int Function() _micros = readerOf('Dart_TimelineGetMicros');

  /// What [now] asks.
  @visibleForTesting
  static int Function() get reader => _micros;

  /// The function that the program gives out as [name], else [timeline].
  @visibleForTesting
  static int Function() readerOf(String name) {
    try {
      return DynamicLibrary.process()
          .lookupFunction<Int64 Function(), int Function()>(name, isLeaf: true);
    } on ArgumentError {
      return timeline;
    }
  }

  /// The longer way, through the runtime.
  @visibleForTesting
  static int timeline() => Timeline.now;

  static final int _epoch = DateTime.now().microsecondsSinceEpoch - now;

  /// [at], a moment of this clock, as microseconds since the epoch: what
  /// the system's time was when this isolate first asked, and the time that
  /// has passed since. For a state that a test may also give a date to.
  static int sinceEpoch(int at) => _epoch + at;

  /// The moment of this clock that [sinceEpoch] gave [micros] for, in this
  /// isolate.
  static int fromEpoch(int micros) => micros - _epoch;
}
