import 'dart:math';

/// The crashes of the last minute, and what a supervisor does about one:
/// `Supervisor` (isolates) and `ProcessSupervisor` (processes) both ask
/// here, so that `maxCrashesPerMinute` means the same in each (#994).
final class CrashWindow {
  /// Gives up at crash [max] within a minute.
  CrashWindow(this.max);

  /// The crash within a minute at which a supervisor stops.
  final int max;

  final List<DateTime> _crashes = <DateTime>[];

  /// How many crashes the last minute saw, as of the last [add].
  int get length => _crashes.length;

  /// Counts a crash at [now]: how long to wait before the worker is started
  /// again (1 second, then 2, 4, 8, at most 32), or null when it is crash
  /// [max] of the minute and the supervisor stops.
  Duration? add(DateTime now) {
    _crashes
      ..removeWhere((t) => now.difference(t) > const Duration(minutes: 1))
      ..add(now);
    return length >= max ? null : Duration(seconds: 1 << min(length - 1, 5));
  }

  /// Forgets them: a swap put new processes in place of those that crashed.
  void clear() => _crashes.clear();
}
