import 'package:timezone/timezone.dart' as tz;

/// The instant the wall-clock time [wall] (its fields, in a UTC
/// [DateTime]) names in [zone], as PHP's `new DateTime($wall, $zone)`
/// reads it. A time the zone shows once is that instant. A time it shows
/// twice takes the offset in effect at [wall] read as UTC: the first
/// occurrence west of UTC, the second at or east of it. A time it skips
/// takes the offset before the gap, so it moves forward by the gap.
/// Checked against PHP 8.3 and 8.5 for every quarter hour around the
/// transitions of fifteen zones in 2025 to 2027.
///
/// A date that is changed (`setTime()`, `modify()`) stays on its side of
/// the clock change in PHP: with [keep], its offset, a time shown twice
/// takes the occurrence at that offset.
DateTime instantOfWallClock(DateTime wall, tz.Location zone, {Duration? keep}) {
  final ms = wall.millisecondsSinceEpoch;
  Duration offsetAt(int instant) => zone.timeZone(instant).offset;
  const day = Duration.millisecondsPerDay;
  final before = offsetAt(ms - day);
  final after = offsetAt(ms + day);
  bool shows(Duration offset) =>
      offsetAt(wall.subtract(offset).millisecondsSinceEpoch) == offset;
  final Duration offset;
  if (shows(before) && shows(after)) {
    offset = keep == before || keep == after
        ? keep!
        : offsetAt(ms) == after
        ? after
        : before;
  } else if (shows(before) || shows(after)) {
    offset = shows(before) ? before : after;
  } else {
    offset = before;
  }
  return wall.subtract(offset);
}
