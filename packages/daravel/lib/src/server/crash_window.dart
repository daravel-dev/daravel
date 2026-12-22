import 'dart:math';

/// The crashes of the last minute, and what a supervisor does about one:
/// `Supervisor` (isolates) and `ProcessSupervisor` (processes) both ask
/// here, so that `maxCrashesPerMinute` means the same in each (#994).
final class CrashWindow {
  /// Gives up at crash [max] within a minute. [elapsed] tells the time since
  /// some fixed moment: by default that of a stopwatch, which a change of
  /// the machine's clock does not move.
  CrashWindow(this.max, {Duration Function()? elapsed})
    : _elapsed = elapsed ?? _stopwatch();

  static Duration Function() _stopwatch() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  /// The crash within a minute at which a supervisor stops.
  final int max;

  final Duration Function() _elapsed;
  final List<Duration> _crashes = <Duration>[];

  /// How many crashes the last minute saw, as of the last [add].
  int get length => _crashes.length;

  /// Counts a crash now: how long to wait before the worker is started
  /// again (1 second, then 2, 4, 8, at most 32), or null when it is crash
  /// [max] of the minute and the supervisor stops. A crash a whole minute
  /// ago no longer counts, but a start that does not become ready can take
  /// most of one: [unready] is how many the worker had in a row, and the
  /// wait is at least that of as many crashes.
  Duration? add({int unready = 0}) {
    final now = _elapsed();
    _crashes
      ..removeWhere((at) => now - at >= const Duration(minutes: 1))
      ..add(now);
    final inARow = unready > length ? unready : length;
    return length >= max ? null : Duration(seconds: 1 << min(inARow - 1, 5));
  }

  /// Forgets them: a swap put new processes in place of those that crashed.
  void clear() => _crashes.clear();
}
