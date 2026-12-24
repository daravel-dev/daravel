import 'dart:async';

/// Runs [body] with the timers of Windows, on every system: they fire with a
/// tick of its clock, every 15.6 ms, and mostly with the one after.
Future<void> onSlowClock(Future<void> Function() body) {
  const ticks = Duration(milliseconds: 31);
  Duration slow(Duration delay) =>
      delay > Duration.zero && delay < ticks ? ticks : delay;
  return runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, delay, run) =>
          parent.createTimer(zone, slow(delay), run),
      createPeriodicTimer: (self, parent, zone, period, run) =>
          parent.createPeriodicTimer(zone, slow(period), run),
    ),
  );
}
