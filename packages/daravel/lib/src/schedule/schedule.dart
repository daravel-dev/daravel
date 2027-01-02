import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:timezone/timezone.dart' as tz;

import '../foundation/clock.dart';
import '../foundation/container.dart';

import '../cache/cache.dart';
import '../events/events.dart';
import '../foundation/exceptions.dart';
import '../logging/context.dart';
import '../logging/logger.dart';
import '../queue/job.dart';
import '../queue/queue_manager.dart';
import 'cron.dart';

/// Runs a console command by name (wired by the CLI runner).
typedef ScheduleCommandRunner = Future<int> Function(
  String command,
  List<String> args,
);

/// What a scheduled task does.
sealed class ScheduledAction {
  /// Actions are usually const.
  const ScheduledAction();
}

/// Runs a Dart callback.
final class CallbackAction extends ScheduledAction {
  /// Runs [callback].
  const CallbackAction(this.callback);

  /// The callback run.
  final FutureOr<void> Function() callback;
}

/// Pushes a job onto the queue.
final class JobAction extends ScheduledAction {
  /// Pushes [job] onto [queue] of [connection].
  const JobAction(this.job, {this.queue, this.connection});

  /// The job pushed.
  final Job job;

  /// The queue; the job's own when null.
  final String? queue;

  /// The connection; the job's own when null.
  final String? connection;
}

/// Runs a `dartisan` command.
final class CommandAction extends ScheduledAction {
  /// Runs [command] with [args].
  const CommandAction(this.command, this.args);

  /// The command name.
  final String command;

  /// Its arguments.
  final List<String> args;
}

/// Runs a program.
final class ExecAction extends ScheduledAction {
  /// Runs [executable] with [args].
  const ExecAction(this.executable, this.args);

  /// The program.
  final String executable;

  /// Its arguments.
  final List<String> args;
}

/// A task with its cron expression, filters and hooks (Laravel `Event`).
final class ScheduledTask {
  /// A task running [action]; `named()` sets its name.
  ScheduledTask(this.action, {this._name});

  /// What the task does.
  final ScheduledAction action;
  String? _name;
  CronExpression _cron = CronExpression.parse('* * * * *');
  Duration _offset = Duration.zero;
  tz.Location? _location;
  // Each is given the time the run is for.
  final List<FutureOr<bool> Function(DateTime at)> _filters = [];
  final List<FutureOr<bool> Function(DateTime at)> _rejects = [];
  final List<FutureOr<void> Function()> _before = [];
  final List<FutureOr<void> Function()> _after = [];
  final List<FutureOr<void> Function()> _onSuccess = [];
  final List<FutureOr<void> Function(Object error)> _onFailure = [];
  int? _repeatSeconds;
  Duration? _withoutOverlapping;
  bool _onOneServer = false;
  List<String>? _environments;
  bool _background = false;
  bool _evenInMaintenanceMode = false;

  /// Display name (defaults to a description of the action).
  String get name => _name ?? _describe();

  /// When the task is due.
  CronExpression get cron => _cron;

  /// The UTC offset in force now (a fixed offset, or the IANA zone's).
  Duration get timezoneOffset => _offsetAt(Clock.now().toUtc());

  /// The IANA zone name, or the fixed offset (`+07:00`).
  String get timezoneName => _location?.name ?? _formatOffset(_offset);

  Duration _offsetAt(DateTime utc) => switch (_location) {
    final tz.Location location =>
      location.timeZone(utc.millisecondsSinceEpoch).offset,
    null => _offset,
  };

  /// [utc] as wall-clock time in the task's zone (fields only).
  DateTime _wall(DateTime utc) => utc.toUtc().add(_offsetAt(utc.toUtc()));

  static String _formatOffset(Duration offset) {
    final sign = offset.isNegative ? '-' : '+';
    final minutes = offset.inMinutes.abs();
    String two(int n) => n.toString().padLeft(2, '0');
    return '$sign${two(minutes ~/ 60)}:${two(minutes % 60)}';
  }

  /// [utc] as wall-clock time in [zone] (an IANA name or a `Duration`), for
  /// display (`schedule:list --timezone`).
  static DateTime wallTime(DateTime utc, Object zone) =>
      ScheduledTask(CallbackAction(() {})).timezone(zone)._wall(utc);

  /// How many seconds apart a sub-minute task runs within each minute it is
  /// due (`everyTenSeconds()`: 10); null for a task that runs once a
  /// minute.
  int? get repeatSeconds => _repeatSeconds;

  /// Whether the task runs more than once a minute (Laravel's
  /// `isRepeatable()`).
  bool get isRepeatable => _repeatSeconds != null;

  /// Whether the task skips a run while the previous one is running.
  bool get overlapProtected => _withoutOverlapping != null;

  /// Whether the task runs while the application is down.
  bool get runsInMaintenanceMode => _evenInMaintenanceMode;

  /// Whether only one server runs it.
  bool get singleServer => _onOneServer;

  /// Whether it runs without delaying the other due tasks.
  bool get runsInBackground => _background;

  String _describe() => switch (action) {
    CallbackAction() => 'Closure',
    JobAction(:final job) => job.displayName,
    CommandAction(:final command, :final args) => [command, ...args].join(' '),
    ExecAction(:final executable, :final args) => [
      executable,
      ...args,
    ].join(' '),
  };

  // ---------------------------------------------------------------------------
  // Frequency
  // ---------------------------------------------------------------------------

  /// Sets the display name (`->name()` in Laravel).
  ScheduledTask named(String value) => this.._name = value;

  /// Alias of [named].
  ScheduledTask description(String value) => named(value);

  /// Runs on the cron [expression].
  ScheduledTask cronExpression(String expression) =>
      this.._cron = CronExpression.parse(expression);

  /// Runs every second.
  ScheduledTask everySecond() => everySeconds(1);

  /// Runs every two seconds.
  ScheduledTask everyTwoSeconds() => everySeconds(2);

  /// Runs every five seconds.
  ScheduledTask everyFiveSeconds() => everySeconds(5);

  /// Runs every ten seconds.
  ScheduledTask everyTenSeconds() => everySeconds(10);

  /// Runs every fifteen seconds.
  ScheduledTask everyFifteenSeconds() => everySeconds(15);

  /// Runs every twenty seconds.
  ScheduledTask everyTwentySeconds() => everySeconds(20);

  /// Runs every thirty seconds.
  ScheduledTask everyThirtySeconds() => everySeconds(30);

  /// Runs every [seconds] seconds, on the seconds of the minute that are
  /// multiples of it; [seconds] must be a positive divisor of 60 below 60
  /// (1, 2, 3, 4, 5, 6, 10, 12, 15, 20 or 30), or an [ArgumentError] is
  /// thrown. Laravel's
  /// `repeatEvery()`: the task is due every minute (a cron expression or a
  /// constraint set afterwards narrows the minutes, and keeps the repeat),
  /// and the minute's run repeats it until the minute ends.
  ScheduledTask everySeconds(int seconds) {
    if (seconds < 1 || seconds >= 60 || 60 % seconds != 0) {
      throw ArgumentError.value(
        seconds,
        'seconds',
        'Must be a positive divisor of 60 below 60 (1, 2, 3, 4, 5, 6, 10, '
            '12, 15, 20 or 30)',
      );
    }
    everyMinute();
    return this.._repeatSeconds = seconds;
  }

  /// Runs every minute.
  ScheduledTask everyMinute() => _set(minute: '*');

  /// Runs every two minutes.
  ScheduledTask everyTwoMinutes() => _set(minute: '*/2');

  /// Runs every three minutes.
  ScheduledTask everyThreeMinutes() => _set(minute: '*/3');

  /// Runs every four minutes.
  ScheduledTask everyFourMinutes() => _set(minute: '*/4');

  /// Runs every five minutes.
  ScheduledTask everyFiveMinutes() => _set(minute: '*/5');

  /// Runs every ten minutes.
  ScheduledTask everyTenMinutes() => _set(minute: '*/10');

  /// Runs every fifteen minutes.
  ScheduledTask everyFifteenMinutes() => _set(minute: '*/15');

  /// Runs every thirty minutes.
  ScheduledTask everyThirtyMinutes() => _set(minute: '0,30');

  /// Runs at the start of every hour.
  ScheduledTask hourly() => _set(minute: '0');

  /// Runs every hour at [minute].
  ScheduledTask hourlyAt(int minute) => _set(minute: '$minute', hour: '*');

  /// Runs every odd hour (01:00, 03:00, ...) at [minute].
  ScheduledTask everyOddHour([int minute = 0]) =>
      _set(minute: '$minute', hour: '1-23/2');

  /// Runs every two hours at [minute].
  ScheduledTask everyTwoHours([int minute = 0]) =>
      _set(minute: '$minute', hour: '*/2');

  /// Runs every three hours at [minute].
  ScheduledTask everyThreeHours([int minute = 0]) =>
      _set(minute: '$minute', hour: '*/3');

  /// Runs every four hours at [minute].
  ScheduledTask everyFourHours([int minute = 0]) =>
      _set(minute: '$minute', hour: '*/4');

  /// Runs every six hours at [minute].
  ScheduledTask everySixHours([int minute = 0]) =>
      _set(minute: '$minute', hour: '*/6');

  /// Runs every day at midnight.
  ScheduledTask daily() => _set(minute: '0', hour: '0');

  /// `at('13:30')` — daily at a time (`HH:mm`).
  ScheduledTask at(String time) => dailyAt(time);

  /// Runs every day at [time] (`'13:00'`).
  ScheduledTask dailyAt(String time) {
    final (hour, minute) = _parseTime(time);
    return _set(minute: '$minute', hour: '$hour');
  }

  /// Runs every day at the hours [first] and [second].
  ScheduledTask twiceDaily([int first = 1, int second = 13]) =>
      twiceDailyAt(first, second);

  /// Runs every day at the hours [first] and [second], at [minute].
  ScheduledTask twiceDailyAt([
    int first = 1,
    int second = 13,
    int minute = 0,
  ]) => _set(minute: '$minute', hour: '$first,$second');

  /// Runs every Sunday at midnight.
  ScheduledTask weekly() => _set(minute: '0', hour: '0', weekday: '0');

  /// [day] uses `DateTime.monday`..`DateTime.sunday`.
  ScheduledTask weeklyOn(int day, [String time = '0:00']) {
    final (hour, minute) = _parseTime(time);
    return _set(minute: '$minute', hour: '$hour', weekday: '${day % 7}');
  }

  /// Runs on the first day of every month.
  ScheduledTask monthly() => _set(minute: '0', hour: '0', day: '1');

  /// Runs every month on [day] at [time].
  ScheduledTask monthlyOn([int day = 1, String time = '0:00']) {
    final (hour, minute) = _parseTime(time);
    return _set(minute: '$minute', hour: '$hour', day: '$day');
  }

  /// Runs every month on the days [first] and [second] at [time].
  ScheduledTask twiceMonthly([
    int first = 1,
    int second = 16,
    String time = '0:00',
  ]) {
    final (hour, minute) = _parseTime(time);
    return _set(minute: '$minute', hour: '$hour', day: '$first,$second');
  }

  /// Runs on the last day of every month at [time]: the cron day `L`, which
  /// is looked up in each month, so that a scheduler that runs for months
  /// stays right.
  ScheduledTask lastDayOfMonth([String time = '0:00']) {
    final (hour, minute) = _parseTime(time);
    return _set(minute: '$minute', hour: '$hour', day: 'L');
  }

  /// Runs every month at midnight on [days] (1 to 31).
  ScheduledTask daysOfMonth(List<int> days) =>
      _set(minute: '0', hour: '0', day: days.join(','));

  /// Runs on the first day of every quarter.
  ScheduledTask quarterly() =>
      _set(minute: '0', hour: '0', day: '1', month: '1-12/3');

  /// Runs every quarter on [dayOfQuarter], a day of its first month, at
  /// [time].
  ScheduledTask quarterlyOn([int dayOfQuarter = 1, String time = '0:00']) {
    final (hour, minute) = _parseTime(time);
    return _set(
      minute: '$minute',
      hour: '$hour',
      day: '$dayOfQuarter',
      month: '1-12/3',
    );
  }

  /// Runs on January 1st.
  ScheduledTask yearly() => _set(minute: '0', hour: '0', day: '1', month: '1');

  /// Runs every year on [dayOfMonth] of [month] at [time].
  ScheduledTask yearlyOn([
    int month = 1,
    int dayOfMonth = 1,
    String time = '0:00',
  ]) {
    final (hour, minute) = _parseTime(time);
    return _set(
      minute: '$minute',
      hour: '$hour',
      day: '$dayOfMonth',
      month: '$month',
    );
  }

  /// Only on [days] of the week: `DateTime.monday`..`DateTime.sunday`, or 0
  /// for Sunday as in cron.
  ScheduledTask days(List<int> days) => _set(weekday: days.join(','));

  /// Only on Monday to Friday.
  ScheduledTask weekdays() => _set(weekday: '1-5');

  /// Only on Saturday and Sunday.
  ScheduledTask weekends() => _set(weekday: '0,6');

  /// Only on Sundays.
  ScheduledTask sundays() => _set(weekday: '0');

  /// Only on Mondays.
  ScheduledTask mondays() => _set(weekday: '1');

  /// Only on Tuesdays.
  ScheduledTask tuesdays() => _set(weekday: '2');

  /// Only on Wednesdays.
  ScheduledTask wednesdays() => _set(weekday: '3');

  /// Only on Thursdays.
  ScheduledTask thursdays() => _set(weekday: '4');

  /// Only on Fridays.
  ScheduledTask fridays() => _set(weekday: '5');

  /// Only on Saturdays.
  ScheduledTask saturdays() => _set(weekday: '6');

  /// Sets these fields of the expression and leaves the others, as Laravel's
  /// `spliceIntoPosition`: `weekdays().hourly()` is hourly on weekdays.
  ScheduledTask _set({
    String? minute,
    String? hour,
    String? day,
    String? month,
    String? weekday,
  }) {
    final fields = _cron.expression.split(RegExp(r'\s+'));
    final set = [minute, hour, day, month, weekday];
    return cronExpression(
      [for (final (i, field) in fields.indexed) set[i] ?? field].join(' '),
    );
  }

  /// The zone the cron expression is read in: an IANA name
  /// (`'Asia/Jakarta'`, `'America/New_York'`, daylight saving time
  /// included), as Laravel's `->timezone()`, or a fixed offset
  /// (`Duration(hours: 7)`).
  ScheduledTask timezone(Object zone) {
    switch (zone) {
      case final Duration offset:
        _offset = offset;
        _location = null;
      case final String name:
        _location = Clock.timeZone(name);
      default:
        throw ArgumentError.value(zone, 'zone', 'A zone name or a Duration');
    }
    return this;
  }

  // ---------------------------------------------------------------------------
  // Constraints
  // ---------------------------------------------------------------------------

  /// Runs only when [filter] returns true.
  ScheduledTask when(FutureOr<bool> Function() filter) =>
      this.._filters.add((_) => filter());

  /// Skips the run when [filter] returns true.
  ScheduledTask skip(FutureOr<bool> Function() filter) =>
      this.._rejects.add((_) => filter());

  /// Runs only between [start] and [end] (`HH:mm`, inclusive), by the time
  /// the run is for, also when a slow task before it held it up.
  ScheduledTask between(String start, String end) =>
      this.._filters.add((at) => _inWindow(start, end, _wall(at)));

  /// Skips the run between [start] and [end] (`'22:00'`, `'06:00'`).
  ScheduledTask unlessBetween(String start, String end) =>
      this.._rejects.add((at) => _inWindow(start, end, _wall(at)));

  /// Runs only in the environments [names].
  ScheduledTask environments(List<String> names) => this.._environments = names;

  /// Skips a run while the previous one still holds the lock.
  ScheduledTask withoutOverlapping({
    Duration expiresAfter = const Duration(hours: 24),
  }) => this.._withoutOverlapping = expiresAfter;

  /// Runs on one server only; requires a `cluster`-scope lock store.
  ScheduledTask onOneServer() => this.._onOneServer = true;

  /// Does not await the task (the scheduler loop moves on).
  ScheduledTask runInBackground() => this.._background = true;

  /// Runs in maintenance mode too (`dartisan down`), when every other task
  /// is skipped.
  ScheduledTask evenInMaintenanceMode() => this.._evenInMaintenanceMode = true;

  /// Calls [hook] before every run.
  ScheduledTask before(FutureOr<void> Function() hook) =>
      this.._before.add(hook);

  /// Calls [hook] after every run.
  ScheduledTask after(FutureOr<void> Function() hook) => this.._after.add(hook);

  /// Calls [hook] after a successful run.
  ScheduledTask onSuccess(FutureOr<void> Function() hook) =>
      this.._onSuccess.add(hook);

  /// Calls [hook] with the error after a failed run.
  ScheduledTask onFailure(FutureOr<void> Function(Object error) hook) =>
      this.._onFailure.add(hook);

  /// Whether the task is due at [utcNow] (minute precision; the run of a
  /// due minute repeats a sub-minute task, [repeatSeconds]).
  ///
  /// Daylight saving time works as in Laravel (PHP `DateTime`): a time
  /// skipped when the clocks go forward runs that much later (02:30 runs at
  /// 03:30), and a time repeated when they go back runs twice.
  bool isDue(DateTime utcNow) {
    final utc = utcNow.toUtc();
    if (_cron.matches(_wall(utc))) {
      return true;
    }
    if (_location == null) {
      return false;
    }
    // Shortly after a forward jump: was the local time `jump` earlier one
    // that did not exist? This (and nextRun's look-ahead) assumes zone
    // transitions are more than 3 hours apart and jumps at most 3 hours.
    // Current DST rules all fit (1 hour, 30 minutes on Lord Howe); a one-off
    // change such as Samoa's 24-hour jump in 2011 could misfire once.
    final now = _offsetAt(utc);
    final before = _offsetAt(utc.subtract(const Duration(hours: 3)));
    final jump = now - before;
    return jump > Duration.zero &&
        _offsetAt(utc.subtract(jump)) != now &&
        _cron.matches(utc.add(before));
  }

  /// Next run after [utcNow], in UTC (the earliest moment [isDue] holds;
  /// for a sub-minute task, its next tick in a minute that is due).
  DateTime? nextRun(DateTime utcNow) {
    final utc = utcNow.toUtc();
    if (_repeatSeconds case final int repeat when isDue(utc)) {
      final minute = DateTime.utc(
        utc.year,
        utc.month,
        utc.day,
        utc.hour,
        utc.minute,
      );
      final tick = minute.add(
        Duration(seconds: (utc.second ~/ repeat + 1) * repeat),
      );
      if (tick.minute == minute.minute) {
        return tick;
      }
    }
    if (_location == null) {
      // A fixed offset: one wall-clock time, one instant.
      return _cron.next(utc.add(_offset))?.subtract(_offset);
    }
    DateTime? best;
    // The offset now and the one just ahead cover a repeated hour (the
    // second 01:30 after the clocks go back); the one before covers a time
    // skipped by a forward jump that is still to run (02:30 at 03:30).
    // From each, the wall-clock times through the transition window: a
    // skipped time runs late, so a later one can come first (on Lord Howe
    // 02:20 runs at 02:50, after 02:35). The earliest valid one wins.
    const window = Duration(hours: 3);
    for (final offset in {
      _offsetAt(utc),
      _offsetAt(utc.add(window)),
      _offsetAt(utc.subtract(window)),
    }) {
      final first = _cron.next(utc.add(offset));
      for (
        var wall = first;
        wall != null && !wall.isAfter(first!.add(window));
        wall = _cron.next(wall)
      ) {
        // A later wall time is never more than the window earlier in UTC.
        if (best != null && wall.subtract(offset + window).isAfter(best)) {
          break;
        }
        // Months ahead, today's offset may already be the one after a
        // fall back. Try the offset before the candidate's transition too.
        final instant = wall.subtract(offset);
        for (final guess in {
          offset,
          _offsetAt(instant),
          _offsetAt(instant.subtract(window)),
        }) {
          final candidate = wall.subtract(guess);
          if (candidate.isAfter(utc) &&
              isDue(candidate) &&
              (best == null || candidate.isBefore(best))) {
            best = candidate;
          }
        }
      }
    }
    return best;
  }

  /// Whether the task's environment and filters let the run for [at] (now by
  /// default) go ahead.
  Future<bool> passesFilters(String environment, {DateTime? at}) async {
    final time = at ?? Clock.now();
    final envs = _environments;
    if (envs != null && !envs.contains(environment)) {
      return false;
    }
    for (final filter in _filters) {
      if (!await filter(time)) {
        return false;
      }
    }
    for (final reject in _rejects) {
      if (await reject(time)) {
        return false;
      }
    }
    return true;
  }

  static (int, int) _parseTime(String time) {
    final match = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(time.trim());
    if (match == null) {
      throw ConfigException('Invalid time [$time]; expected HH:mm.');
    }
    return (int.parse(match[1]!), int.parse(match[2]!));
  }

  static bool _inWindow(String start, String end, DateTime now) {
    final (sh, sm) = _parseTime(start);
    final (eh, em) = _parseTime(end);
    final minutes = now.hour * 60 + now.minute;
    final s = sh * 60 + sm;
    final e = eh * 60 + em;
    return s <= e ? minutes >= s && minutes <= e : minutes >= s || minutes <= e;
  }
}

/// Declares scheduled tasks (`routes/console.dart`, Laravel 11 style).
final class Schedule {
  /// [timezone] (an IANA name or a `Duration`) is the zone of every task that
  /// does not name its own: `SCHEDULE_TIMEZONE`, Laravel's
  /// `app.schedule_timezone`. Without it, tasks run in UTC.
  Schedule({this.timezone});

  /// The time zone of the schedule's times; the app's by default.
  final Object? timezone;
  final List<ScheduledTask> _tasks = <ScheduledTask>[];

  /// The scheduled tasks.
  List<ScheduledTask> get tasks => List<ScheduledTask>.unmodifiable(_tasks);

  ScheduledTask _add(ScheduledAction action) {
    final task = ScheduledTask(action);
    if (timezone case final Object zone) {
      task.timezone(zone);
    }
    _tasks.add(task);
    return task;
  }

  /// Schedules [callback].
  ScheduledTask call(FutureOr<void> Function() callback) =>
      _add(CallbackAction(callback));

  /// Schedules pushing [job].
  ScheduledTask job(Job job, {String? queue, String? connection}) =>
      _add(JobAction(job, queue: queue, connection: connection));

  /// Schedules a `dartisan` command.
  ScheduledTask command(
    String command, [
    List<String> args = const <String>[],
  ]) => _add(CommandAction(command, args));

  /// Schedules running a program.
  ScheduledTask exec(
    String executable, [
    List<String> args = const <String>[],
  ]) => _add(ExecAction(executable, args));
}

/// Result of one task execution.
final class TaskRunResult {
  /// Whether [task] [ran], failed with [error], or was skipped.
  const TaskRunResult(
    this.task, {
    required this.ran,
    this.error,
    this.skipped,
    this.background = false,
  });

  /// Whether the task was handed to the background (`runInBackground()`):
  /// it started, and how it ends is not known yet.
  final bool background;

  /// The task.
  final ScheduledTask task;

  /// Whether it ran.
  final bool ran;

  /// The error it failed with, or null.
  final Object? error;

  /// Reason when not run.
  final String? skipped;
}

/// Executes due tasks (`schedule:run`) or loops every minute
/// (`schedule:work`).
final class Scheduler {
  /// A scheduler running [schedule]'s due tasks in [environment].
  Scheduler(
    this.schedule, {
    required this.environment,
    this.events,
    this.queue,
    this.lockStore,
    this.commandRunner,
    this.logger,
    this.container,
    this.signalStore,
    this.onResult,
    this.isDownForMaintenance,
    DateTime Function()? clock,
  }) : _clock = clock ?? _utcNow,
       _readsClock = clock == null;

  /// The tasks.
  final Schedule schedule;

  /// The environment, for `environments(...)`.
  final String environment;

  /// Receives the scheduled task events.
  final EventDispatcher? events;

  /// Pushes the scheduled jobs.
  final QueueManager? queue;

  /// Lock store for `withoutOverlapping`/`onOneServer`.
  final CacheRepository? lockStore;

  /// Runs the scheduled commands.
  final ScheduleCommandRunner? commandRunner;

  /// Logs task failures.
  final Logger? logger;

  /// Each task execution runs in its own scope of this container, as a
  /// request or a queued job does; without one, tasks run in the caller's
  /// scope.
  final Container? container;

  /// Where [interrupt] (`schedule:interrupt`) leaves its signal and the
  /// runs read it: the default cache store, as in Laravel. Without one,
  /// runs cannot be interrupted.
  final CacheRepository? signalStore;

  /// Receives each result as soon as it is known (`schedule:run` prints
  /// them): a task's when it ends or is skipped, a background one's when it
  /// is dispatched ([TaskRunResult.background]). [run] still returns them
  /// all. A callback that throws is logged.
  final void Function(TaskRunResult result)? onResult;

  /// Whether the application is in maintenance mode (`dartisan down`): a
  /// task that is due then is skipped (`ScheduledTaskSkipped` with reason
  /// `maintenance`) unless it has [ScheduledTask.evenInMaintenanceMode].
  /// Every due task runs when null, and [runTask] never asks. While this fails,
  /// or has no answer within ten seconds, what it said last holds; the
  /// application counts as down before its first answer.
  final Future<bool> Function()? isDownForMaintenance;

  /// What the last drain gave up on ([work] once stopped, [finish]): the
  /// task executions still running when it ended, with their overlap locks
  /// released; when there is none, the runs still under way (a filter, a
  /// lock, an event listener or a cache read that never answers). The
  /// process should end them rather than let them run on unprotected.
  int get abandonedTasks => _abandoned;
  int _abandoned = 0;

  static final Object _currentKey = Object();

  /// The scheduler whose scheduled command this code is part of, when it can
  /// be started again ([afterRestart]).
  @internal
  static Scheduler? get current => Zone.current[_currentKey] as Scheduler?;

  /// What becomes of the scheduler after a [restart], for its log line: set
  /// by a caller that then ends the process, or the isolate, once [work] or
  /// [finish] returns, within [cleanupTimeout].
  @internal
  String? afterRestart;

  /// How long the application's shutdown may take after [work] or [finish],
  /// when the process or the isolate has to end.
  @internal
  static const Duration cleanupTimeout = Duration(seconds: 10);

  /// How long this process or isolate goes on after a [restart], at most: the
  /// rest of the minute, [defaultDrain], [releaseTimeout] and
  /// [cleanupTimeout], with some to spare.
  @internal
  static const Duration restartWithin = Duration(minutes: 2);

  /// Whether [restart] was called: a scheduled worker takes no job then.
  @internal
  bool get restarting => _restarting;
  bool _restarting = false;

  /// Ends the wait for the tasks after a [restart], whatever drain [stop] was
  /// given: a job waits for the end of this process.
  Timer? _restartTimer;
  final Completer<void> _cutOff = Completer<void>();

  /// The minute [work] began last.
  DateTime? _begun;
  final Set<void Function()> _onRestart = {};

  /// Calls [listener] at [restart], until the function it returns is called:
  /// for a scheduled worker, to take no more jobs.
  @internal
  void Function() onRestart(void Function() listener) {
    _onRestart.add(listener);
    return () => _onRestart.remove(listener);
  }

  /// Asked for by a scheduled worker about to release a job whose handler
  /// still runs. Only the end of this process, or isolate, ends that handler:
  /// answers how long the job has to wait for it.
  ///
  /// The tasks of the minute under way still run, also those that have not
  /// begun, and no other minute begins. [work] ends once the minute is over
  /// and they are done, [finish] once they are done, and both
  /// [defaultDrain] after the minute at the latest, so that the scheduler
  /// started next is there for the minute after. Not within the minute:
  /// the scheduler started next could run its tasks a second time, when it
  /// cannot read which have begun.
  @internal
  Duration restart() {
    if (_restarting) {
      return restartWithin;
    }
    _restarting = true;
    final now = _clock().toUtc();
    final end = (_begun ?? _minuteStart(now)).add(_minute + defaultDrain);
    // A Timer takes a time that has passed as zero.
    _restartTimer = Timer(end.difference(now), _endForRestart);
    for (final listener in _onRestart.toList()) {
      listener();
    }
    logger?.warning(
      'A job of a scheduled queue:work ran past its timeout, and its handler '
      'still runs. Its next try waits ${restartWithin.inMinutes} minutes, '
      'until that handler has ended with the scheduler: once the other tasks '
      'of this minute are done, $afterRestart. Run queue:work in a process of '
      'its own when its jobs can time out.',
    );
    return restartWithin;
  }

  /// After a [restart] whose job could not be released or failed: it is
  /// reserved for a while only, so the tasks under way are not waited for.
  @internal
  void restartNow() {
    logger?.warning(
      'That job could not be released or failed, and another worker takes it '
      'once its reservation ends: the scheduler ends now, with the tasks '
      'under way.',
    );
    _endForRestart();
  }

  void _endForRestart() {
    stop(drain: Duration.zero);
    if (!_cutOff.isCompleted) {
      _cutOff.complete();
    }
  }

  /// Waits for the runs ([run]) and task executions under way, background
  /// ones included, before a one-shot run (`schedule:run`) lets the
  /// application shut down: until they end or, once [stop] is called, for
  /// the drain it was given, counted from the stop. Called beside [run]
  /// rather than after it, a stop bounds the run itself, a foreground
  /// task, a filter or a cache read that never answers included. Answers
  /// how much was abandoned ([abandonedTasks]).
  Future<int> finish() async {
    while (!_stop && (_ticks.isNotEmpty || _running.isNotEmpty)) {
      await _sleepUntil(Future.wait(_pending()));
    }
    return _drainRunning();
  }

  /// The runs and executions under way, as futures that do not fail.
  List<Future<void>> _pending() => [
    ..._ticks,
    for (final execution in _running.keys)
      execution.then<void>((_) {}, onError: (Object _) {}),
  ];

  /// The cache key of the [interrupt] signal.
  static const String interruptKey = 'daravel:schedule:interrupt';

  final DateTime Function() _clock;

  /// Whether [_clock] reads [Clock] (no clock given): while [Clock] is
  /// frozen, the sub-minute repeats travel it instead of sleeping.
  final bool _readsClock;
  bool _stop = false;

  /// How long [work] waits for running tasks once stopped ([stop]).
  Duration _drain = defaultDrain;

  /// What [stop] gives running tasks to finish by default.
  static const Duration defaultDrain = Duration(seconds: 30);

  /// How long the release of a task's lock may take before the next task goes
  /// on, and how long a drain that gave up waits for the overlap locks of the
  /// executions it abandoned, all at once.
  static const Duration releaseTimeout = Duration(seconds: 5);

  /// The runs under way ([run], each minute's of [work]), as futures that
  /// do not fail, and the task executions under way, each with the overlap
  /// lock it holds.
  final Set<Future<void>> _ticks = <Future<void>>{};
  final Map<Future<TaskRunResult>, Lock?> _running = {};

  /// The sub-minute tasks with a tick under way (its filters, locks and
  /// execution, a background one included); a task found here skips its
  /// next tick ([_busyAt]).
  final Map<ScheduledTask, _Tick> _busy = {};

  /// When each sub-minute task's last tick ended.
  final Map<ScheduledTask, DateTime> _ended = {};

  /// The sleeps under way, which [stop] ends.
  final Set<Completer<void>> _sleepers = <Completer<void>>{};

  /// How many task executions are under way (background ones included).
  int get runningTasks => _running.length;

  /// Runs every task due at [now] (default: current minute). A task whose
  /// filter, lock or listener throws is reported (`ScheduledTaskSkipped`
  /// with reason `error`, a [TaskRunResult] with the error) and the other
  /// tasks of the minute still run.
  ///
  /// When sub-minute tasks are due ([ScheduledTask.repeatSeconds]), the run
  /// stays in the minute, as Laravel's `schedule:run` does, and repeats
  /// them on the seconds that are multiples of their interval, then waits
  /// for their ticks under way. Ticks follow the scheduler's clock: one is
  /// taken only while the clock reads a time in the run's minute, the first
  /// one included, so a run held up past its minute, or a [now] in another
  /// minute than the clock's, takes none (its minute tasks still run). A run
  /// that starts late takes the current tick at once. The repeats end with
  /// the minute, at [stop], or at an [interrupt] raised after the run
  /// started.
  ///
  /// Each sub-minute task keeps its own cadence beside the minute's other
  /// tasks. A tick that finds the task's previous one still running in this
  /// scheduler is skipped (`ScheduledTaskSkipped` with reason `overlap`),
  /// never queued; when the clock passed several ticks at once (a long
  /// pause, a frozen clock that jumped), each of the earlier ones is
  /// skipped once (`overlap` if the task was running then, `missed`
  /// otherwise) and only the latest can run.
  ///
  /// While [Clock] is frozen and the scheduler reads it (no clock given),
  /// the run travels the frozen time from tick to tick instead of sleeping:
  /// a test runs the whole minute at once. A foreground tick takes no frozen
  /// time (the run waits for it) unless its task travels the clock itself;
  /// a background tick runs beside the frozen clock and skips the ticks
  /// that come while it is still running.
  Future<List<TaskRunResult>> run([DateTime? now]) =>
      _track(_run(now, simulated: _isSimulated(now)));

  /// [results] of a run under way, which a drain waits for.
  Future<List<TaskRunResult>> _track(Future<List<TaskRunResult>> results) {
    final tracked = results.then<void>((_) {}, onError: (Object _) {});
    _ticks.add(tracked);
    unawaited(tracked.whenComplete(() => _ticks.remove(tracked)));
    return results;
  }

  /// [run]. With [notes], each minute task is noted there as it begins, and
  /// one that is noted already is skipped. [simulated]: [_isSimulated].
  Future<List<TaskRunResult>> _run(
    DateTime? now, {
    _MinuteNotes? notes,
    bool simulated = false,
  }) async {
    final look = _MaintenanceLook();
    final at = (now ?? _clock()).toUtc();
    final serverUntil = _serverLockEnd(at, simulated: simulated);
    final repeating = [
      for (final task in schedule.tasks)
        if (task.isRepeatable && task.isDue(at)) task,
    ];
    final repeats = repeating.isEmpty || _stop
        ? null
        : _repeat(repeating, at, look);
    final results = <TaskRunResult>[];
    for (final task in schedule.tasks) {
      if (task.isRepeatable || !task.isDue(at)) {
        continue;
      }
      if (_stop) {
        break;
      }
      if (notes != null && await notes.hasBegun(task)) {
        results.add(_reported(await _skipped(task, _another)));
        continue;
      }
      TaskRunResult result;
      try {
        result = await _isHeld(task, look)
            ? await _skipped(task, 'maintenance')
            : await _runTask(
                task,
                at,
                serverUntil: serverUntil,
                hasBegun: () async => await notes?.hasBegun(task) ?? false,
                starting: () => notes?.begin(task),
              );
      } on Object catch (error, stackTrace) {
        result = await _couldNotStart(task, error, stackTrace);
      }
      results.add(_reported(result));
    }
    // Before the process ends; each gives up after a while.
    await notes?.written();
    if (repeats != null) {
      results.addAll(await repeats);
    }
    return results;
  }

  /// Why a task is skipped that another scheduler has begun in this minute.
  static const String _another = 'another scheduler';

  /// [result], once given to [onResult].
  TaskRunResult _reported(TaskRunResult result) {
    final callback = onResult;
    if (callback != null) {
      try {
        callback(result);
      } on Object catch (error, stackTrace) {
        logger?.error(
          'A scheduler result callback threw',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    return result;
  }

  Future<TaskRunResult> _couldNotStart(
    ScheduledTask task,
    Object error,
    StackTrace stackTrace,
  ) async {
    logger?.error(
      'Scheduled task [${task.name}] could not start',
      error: error,
      stackTrace: stackTrace,
    );
    await _announce(ScheduledTaskSkipped(task.name, 'error'));
    return TaskRunResult(task, ran: false, error: error, skipped: 'error');
  }

  /// The ticks of the sub-minute [tasks] in the minute of [at].
  Future<List<TaskRunResult>> _repeat(
    List<ScheduledTask> tasks,
    DateTime at,
    _MaintenanceLook look,
  ) async {
    final start = _minuteStart(at);
    final end = start.add(_minute);
    final outcomes = <Future<TaskRunResult>>[];
    // The last tick each task took (ran or skipped), as its index in the
    // minute; whether this server has the minute of an onOneServer task
    // (Laravel's mutex cache: the server that takes the minute runs its
    // ticks, the others stop trying until the next one).
    final taken = <ScheduledTask, int>{};
    final servers = <ScheduledTask, bool>{};
    final frozen = _readsClock && Clock.isFaked;
    // The interrupt count when the run started, read beside the first tick.
    var generation = _baseline();
    var interrupted = false;
    // Skips once each tick of [task] after the last one it took and before
    // [index]: `overlap` if the task was running then, `missed` otherwise.
    void skipPassed(ScheduledTask task, int index) {
      final repeat = task.repeatSeconds!;
      for (var passed = (taken[task] ?? index) + 1; passed < index; passed++) {
        final tick = start.add(Duration(seconds: passed * repeat));
        outcomes.add(
          _skipped(
            task,
            _busyAt(task, tick) ? 'overlap' : 'missed',
          ).then(_reported),
        );
      }
    }

    var now = _clock().toUtc();
    while (!_stop && !now.isBefore(start) && now.isBefore(end)) {
      for (final task in tasks) {
        if (_stop) {
          break;
        }
        if (servers[task] == false) {
          continue;
        }
        final repeat = task.repeatSeconds!;
        final index = now.difference(start).inSeconds ~/ repeat;
        if (taken[task] == index) {
          continue;
        }
        skipPassed(task, index);
        taken[task] = index;
        if (_busyAt(task, start.add(Duration(seconds: index * repeat)))) {
          outcomes.add(_skipped(task, 'overlap').then(_reported));
          continue;
        }
        outcomes.add(_tick(task, at, start, servers, look));
      }
      DateTime? wake;
      for (final task in tasks) {
        if (servers[task] == false) {
          continue;
        }
        final repeat = task.repeatSeconds!;
        final next = start.add(
          Duration(
            seconds: (now.difference(start).inSeconds ~/ repeat + 1) * repeat,
          ),
        );
        if (wake == null || next.isBefore(wake)) {
          wake = next;
        }
      }
      if (_stop || wake == null || !wake.isBefore(end)) {
        break;
      }
      if (frozen) {
        await _sleepUntil(
          Future.wait([
            for (final task in tasks)
              if (!task.runsInBackground) ?_busy[task]?.done.future,
          ]),
        );
        // One turn of the event loop: a background tick that needs no more
        // ends before the next one.
        await _sleep(Duration.zero);
        if (_stop || tasks.every((task) => servers[task] == false)) {
          break;
        }
        final current = _clock();
        if (current.isBefore(wake)) {
          Clock.travel(wake.difference(current));
        }
      } else {
        await _sleep(wake.difference(_clock()));
      }
      if (!_stop) {
        final check = await _interrupted(await generation);
        generation = Future<int?>.value(check.baseline);
        interrupted = check.interrupted;
      }
      if (_stop || interrupted) {
        interrupted = true;
        break;
      }
      now = _clock().toUtc();
    }
    if (!_stop && !interrupted && !now.isBefore(end)) {
      // The clock went past the minute between two ticks (a long pause, a
      // frozen clock that jumped): the ticks it passed are skipped too.
      for (final task in tasks) {
        if (servers[task] != false && taken.containsKey(task)) {
          skipPassed(task, 60 ~/ task.repeatSeconds!);
        }
      }
    }
    return Future.wait(outcomes);
  }

  /// Whether the sub-minute [task] was running at [tick]: a tick of it is
  /// under way, or the last one ended after [tick]. A tick of an earlier
  /// minute that has not started yet does not count: it will not start
  /// (its minute is over, [_begin]).
  bool _busyAt(ScheduledTask task, DateTime tick) {
    final busy = _busy[task];
    if (busy != null && (busy.started || busy.minute == _minuteStart(tick))) {
      return true;
    }
    return _ended[task]?.isAfter(tick) ?? false;
  }

  /// One tick of the sub-minute [task] in the run started at [at], whose
  /// minute starts at [minute]; the task stays busy until its execution
  /// ends, in the background too.
  Future<TaskRunResult> _tick(
    ScheduledTask task,
    DateTime at,
    DateTime minute,
    Map<ScheduledTask, bool> servers,
    _MaintenanceLook look,
  ) {
    final busy = _Tick(minute);
    _busy[task] = busy;
    void release() {
      if (busy.done.isCompleted) {
        return;
      }
      if (identical(_busy[task], busy)) {
        _ended[task] = _clock().toUtc();
        _busy.remove(task);
      }
      busy.done.complete();
    }

    Future<TaskRunResult> body() async {
      try {
        if (await _isHeld(task, look)) {
          release();
          return await _skipped(task, 'maintenance');
        }
        final begun = await _begin(
          task,
          at,
          servers: servers,
          deadline: minute.add(_minute),
          starting: () => busy.started = true,
        );
        final execution = begun.execution;
        if (execution == null) {
          release();
          return begun.skipped!;
        }
        if (task.runsInBackground) {
          unawaited(execution.whenComplete(release));
          return TaskRunResult(task, ran: true, background: true);
        }
        try {
          return await execution;
        } finally {
          release();
        }
      } on Object catch (error, stackTrace) {
        release();
        return _couldNotStart(task, error, stackTrace);
      }
    }

    return body().then(_reported);
  }

  /// Whether maintenance mode holds [task]: asked before its filters, which
  /// may read what is being migrated, and before its locks.
  Future<bool> _isHeld(ScheduledTask task, _MaintenanceLook look) async {
    final isDown = isDownForMaintenance;
    if (isDown == null || task.runsInMaintenanceMode) {
      return false;
    }
    if (!look.isUnanswered) {
      try {
        return _down = await isDown().timeout(_maintenancePatience);
      } on Object catch (error, stackTrace) {
        look.isUnanswered = error is TimeoutException;
        logger?.error(
          'Could not read whether the application is in maintenance mode; the '
          'scheduled tasks ${_down ? 'wait' : 'go on'}',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    return _down;
  }

  /// As long as the look of a queue worker.
  static const Duration _maintenancePatience = Duration(seconds: 10);

  /// What the look at the maintenance mode said last: an outage must not send a
  /// task into a migration.
  bool _down = true;

  Future<TaskRunResult> _skipped(ScheduledTask task, String reason) async {
    await _announce(ScheduledTaskSkipped(task.name, reason));
    return TaskRunResult(task, ran: false, skipped: reason);
  }

  /// Waits [duration], or less when [stop] is called; the timer is
  /// cancelled either way, so a stopped scheduler keeps no process alive.
  Future<void> _sleep(Duration duration) async {
    final done = Completer<void>();
    final timer = Timer(
      duration.isNegative ? Duration.zero : duration,
      done.complete,
    );
    try {
      await _sleepUntil(done.future);
    } finally {
      timer.cancel();
    }
  }

  /// Waits for [done], or less when [stop] is called.
  Future<void> _sleepUntil(Future<void> done) async {
    if (_stop) {
      return;
    }
    final wake = Completer<void>();
    _sleepers.add(wake);
    try {
      await Future.any([done, wake.future]);
    } finally {
      _sleepers.remove(wake);
    }
  }

  /// Whether an [interrupt] was counted since [baseline], the count the
  /// run started from, and the baseline for the next check. While the
  /// baseline is unknown (null: its read failed), the next count read
  /// becomes it instead: a count already above zero is not an interrupt.
  Future<({bool interrupted, int? baseline})> _interrupted(
    int? baseline,
  ) async {
    if (signalStore == null) {
      return (interrupted: false, baseline: null);
    }
    final now = await _generation();
    if (now == null || baseline == null) {
      return (interrupted: false, baseline: baseline ?? now);
    }
    return (interrupted: now > baseline, baseline: baseline);
  }

  /// The interrupt count a run starts from: the count read, or zero once
  /// written when none was there; null without a store or when it cannot
  /// be read. A store may answer a failure as a miss (the Redis store does
  /// while its connection is down): writing zero only where there is no
  /// count tells the two apart, as that write fails too. All of it has the
  /// time of one read.
  Future<int?> _baseline() async {
    final store = signalStore;
    if (store == null) {
      return null;
    }
    return _startCount(store).timeout(
      _MinuteNotes._patience,
      onTimeout: () {
        logger?.error('No answer about the schedule interrupt signal');
        return null;
      },
    );
  }

  Future<int?> _startCount(CacheRepository store) async {
    final count = await _count(store.get<int>(interruptKey));
    if (count != null) {
      return count;
    }
    try {
      // Zero only where there is still no count.
      if (!await store.add(interruptKey, 0)) {
        try {
          await store.getStrict<int>(interruptKey);
        } on DamagedCacheEntryException {
          // The count is lost. The next interrupt counts from zero again;
          // a zero written here could hide one that has just been counted.
          return 0;
        }
      }
    } on Object catch (error, stackTrace) {
      logger?.error(
        'Could not write the schedule interrupt signal',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
    return _count(store.get<int>(interruptKey));
  }

  /// How many interrupts [signalStore] counted; null without a store, for
  /// a miss, or when it fails, which is logged: delivery is best effort.
  Future<int?> _generation() async {
    final store = signalStore;
    return store == null
        ? null
        : _count(store.get<int>(interruptKey).timeout(_MinuteNotes._patience));
  }

  Future<int?> _count(Future<int?> reading) async {
    try {
      return await reading;
    } on Object catch (error, stackTrace) {
      logger?.error(
        'Could not read the schedule interrupt signal',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  /// Releases [lock] of [task], logging an error rather than throwing it:
  /// a stopped run has nothing left to report it to.
  Future<void> _releaseLogged(ScheduledTask task, Lock? lock) async {
    if (lock == null) {
      return;
    }
    try {
      await lock.release().timeout(releaseTimeout);
    } on Object catch (error, stackTrace) {
      logger?.error(
        'Could not release a lock of [${task.name}]',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Runs one task regardless of its schedule (`schedule:test`), as part of
  /// the run started at [at] (default: now), which names the minute of an
  /// `onOneServer` lock.
  Future<TaskRunResult> runTask(ScheduledTask task, {DateTime? at}) => _runTask(
    task,
    at ?? _clock(),
    serverUntil: _serverLockEnd(at ?? _clock(), simulated: _isSimulated(at)),
  );

  /// [runTask]; [starting] is called right before the execution starts.
  Future<TaskRunResult> _runTask(
    ScheduledTask task,
    DateTime at, {
    required DateTime serverUntil,
    Future<bool> Function()? hasBegun,
    void Function()? starting,
  }) async {
    final begun = await _begin(
      task,
      at,
      serverUntil: serverUntil,
      hasBegun: hasBegun,
      starting: starting,
    );
    final execution = begun.execution;
    if (execution == null) {
      return begun.skipped!;
    }
    return task.runsInBackground
        ? TaskRunResult(task, ran: true, background: true)
        : execution;
  }

  /// The filters and locks of one run of [task] (the run started at [at]),
  /// then its execution; or why it was skipped. [servers] keeps, for the
  /// ticks of one minute, whether this server took the `onOneServer` lock.
  /// A sub-minute tick passes its minute's end as [deadline]: one whose
  /// filters or locks answer after it does not start (`late`), as one whose
  /// scheduler was stopped meanwhile does not (`stopping`). [serverUntil] is
  /// when the `onOneServer` lock ends ([_serverLockEnd]). [hasBegun] tells, once
  /// nothing else is awaited, whether another scheduler of this machine has run
  /// it meanwhile, and [starting] is called right before the execution starts.
  ///
  /// A minute that it claimed for `onOneServer` is given back whenever nothing
  /// starts, for another server, or the next tick here.
  Future<({TaskRunResult? skipped, Future<TaskRunResult>? execution})> _begin(
    ScheduledTask task,
    DateTime at, {
    Map<ScheduledTask, bool>? servers,
    DateTime? deadline,
    DateTime? serverUntil,
    Future<bool> Function()? hasBegun,
    void Function()? starting,
  }) async {
    Lock? claimed;
    final String skip;
    var started = false;
    try {
      final begun = await _tryBegin(
        task,
        at,
        servers: servers,
        deadline: deadline,
        serverUntil: serverUntil ?? _serverLockEnd(at),
        hasBegun: hasBegun,
        starting: starting,
        onClaimed: (lock) => claimed = lock,
      );
      if (begun.execution case final execution?) {
        started = true;
        return (skipped: null, execution: execution);
      }
      skip = begun.skip!;
    } finally {
      if (!started && claimed != null) {
        if (_stop) {
          servers?[task] = false;
        } else {
          servers?.remove(task);
        }
        await _releaseLogged(task, claimed);
      }
    }
    return (skipped: await _skipped(task, skip), execution: null);
  }

  Future<({String? skip, Future<TaskRunResult>? execution})> _tryBegin(
    ScheduledTask task,
    DateTime at, {
    required Map<ScheduledTask, bool>? servers,
    required DateTime? deadline,
    required DateTime serverUntil,
    required Future<bool> Function()? hasBegun,
    required void Function()? starting,
    required void Function(Lock server) onClaimed,
  }) async {
    if (!await task.passesFilters(environment, at: at)) {
      return (skip: 'filter', execution: null);
    }
    // Before any lock: a stopped scheduler claims no minute that another
    // server would then leave to it, and a tick whose minute is over
    // contests nothing.
    if (_stop) {
      return (skip: 'stopping', execution: null);
    }
    if (_past(deadline)) {
      return (skip: 'late', execution: null);
    }
    Lock? lock;
    DateTime? lockUntil;
    if (task.overlapProtected || task.singleServer) {
      final store = lockStore;
      if (store == null) {
        throw const ConfigException(
          'withoutOverlapping/onOneServer need a cache lock store.',
        );
      }
      if (task.singleServer && store.scope != .cluster) {
        throw ConfigException(
          'onOneServer requires a cluster-scope lock store (database/redis); '
          '[${store.scope.name}] is not shared between servers.',
        );
      }
      if (task.action is CallbackAction && task._name == null) {
        // Every unnamed closure is called `Closure`: they would all share
        // one lock, and the second one due in a minute would always be
        // skipped. Laravel's CallbackEvent refuses both too.
        throw StateError(
          'A scheduled closure with withoutOverlapping() or onOneServer() '
          'needs a name (named(...)), or every closure shares one lock.',
        );
      }
      // Two locks, as Laravel's SchedulingMutex and EventMutex. The
      // single-server lock names the minute and expires on its own; it is
      // taken first, as Laravel's runSingleServerEvent does, so a server
      // that does not have the minute never contests the overlap lock (the
      // owner would skip a tick that nobody runs). The overlap lock names
      // the task and its expression (two tasks sharing a name on different
      // schedules do not block each other) and is released when the run
      // ends.
      if (task.singleServer && servers?[task] != true) {
        final left = serverUntil.difference(_clock());
        if (left < const Duration(seconds: 1)) {
          return _tooLate(task);
        }
        final server = store.lock(serverLockName(task, at), ttl: left);
        final owned = servers?[task] != false && await _acquire(task, server);
        servers?[task] = owned;
        if (!owned) {
          return (skip: 'another server', execution: null);
        }
        onClaimed(server);
      }
      if (task.overlapProtected) {
        final ttl = task._withoutOverlapping ?? const Duration(hours: 24);
        lock = store.lock(overlapLockName(task), ttl: ttl);
        if (ttl > Duration.zero) {
          lockUntil = _clock().add(ttl);
        }
        if (!await _acquire(task, lock)) {
          return (skip: _stop ? 'stopping' : 'overlap', execution: null);
        }
      }
    }
    if (await hasBegun?.call() ?? false) {
      await _releaseLogged(task, lock);
      return (skip: _another, execution: null);
    }
    if (_stop) {
      // Stopped while its locks were awaited: start nothing new.
      await _releaseLogged(task, lock);
      return (skip: 'stopping', execution: null);
    }
    if (_past(deadline)) {
      // Its minute ended while its locks were awaited: the next minute's
      // run takes over.
      await _releaseLogged(task, lock);
      return (skip: 'late', execution: null);
    }
    if (task.singleServer && _past(serverUntil)) {
      // So did the time of the lock that another server may have had.
      await _releaseLogged(task, lock);
      return _tooLate(task);
    }
    if (_past(lockUntil)) {
      // Or that of a short overlap lock, which another run may have by now.
      await _releaseLogged(task, lock);
      return (skip: 'overlap', execution: null);
    }
    starting?.call();
    final execution = _execute(task, releaseLock: lock);
    _running[execution] = lock;
    unawaited(execution.whenComplete(() => _running.remove(execution)));
    return (skip: null, execution: execution);
  }

  /// The `onOneServer` lock that another server may have had is gone, and one
  /// taken now would be in the way of the next day's run.
  ({String? skip, Future<TaskRunResult>? execution}) _tooLate(
    ScheduledTask task,
  ) {
    logger?.warning(
      'Scheduled task [${task.name}] came more than '
      '${_serverLockTime.inHours} hours after its minute, held up by the '
      'tasks before it or its locks, and does not run: another server may '
      'have run it.',
    );
    return (skip: 'late', execution: null);
  }

  /// How long the lock store has to answer whether a task has its lock. After
  /// that the task is one that could not start.
  static const Duration _lockTimeout = Duration(seconds: 30);

  /// Acquires [lock], or fails after [_lockTimeout] instead of holding up the
  /// tasks after this one, minute after minute. A lock that comes later is
  /// given back.
  Future<bool> _acquire(ScheduledTask task, Lock lock) {
    final acquiring = lock.acquire();
    return acquiring.timeout(
      _lockTimeout,
      onTimeout: () {
        acquiring
            .then((owned) => owned ? _releaseLogged(task, lock) : null)
            .ignore();
        throw TimeoutException(
          'The lock store did not answer for [${lock.name}]',
          _lockTimeout,
        );
      },
    );
  }

  /// Whether [deadline] has passed on the scheduler's clock.
  bool _past(DateTime? deadline) =>
      deadline != null && !_clock().isBefore(deadline);

  /// The overlap lock of [task] (`withoutOverlapping`): its name and cron
  /// expression, held while it runs.
  static String overlapLockName(ScheduledTask task) =>
      'schedule:${task.name}:${task.cron.expression}';

  /// The single-server lock of [task] (`onOneServer`) for the run started
  /// at [at], Laravel's `SchedulingMutex`: the task's expression and
  /// identity (its name; for an unnamed job, the job's name and data, so
  /// two jobs of one class do not share it), hashed, and the run's hour and
  /// minute. Keyed on the run's start, so a slow task before it cannot move
  /// it into the next minute on one server; without the date, so a day
  /// reuses the same 1 440 keys at most.
  static String serverLockName(ScheduledTask task, DateTime at) {
    final identity = switch (task.action) {
      JobAction(:final job) when task._name == null =>
        '${job.jobName}:${jsonEncode(job.toJson())}',
      _ => task.name,
    };
    final digest = sha1.convert(
      utf8.encode('${task.cron.expression}$identity'),
    );
    final t = at.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return 'schedule:$digest:${two(t.hour)}${two(t.minute)}';
  }

  /// How long after the minute of a run that lock ends, however late it is
  /// taken: another server may come to the task hours later, held up by a slow
  /// one before it (Laravel keeps it an hour, and runs the task again). Not in
  /// the same minute of the next day, which has the same name; a run that is
  /// later than this claims nothing.
  static const Duration _serverLockTime = Duration(hours: 23);

  /// Whether a run is asked for the time [now] of another minute than the
  /// clock's.
  bool _isSimulated(DateTime? now) =>
      now != null &&
      !_minuteStart(now.toUtc())
          .isAtSameMomentAs(_minuteStart(_clock().toUtc()));

  /// When the lock of the run for [at] ends: [_serverLockTime] after the start
  /// of its minute, on every server alike. A [simulated] run has its time from
  /// now on, but no longer than to the next minute of that name, which is not
  /// its own. When it is, less than an hour ahead, the caller's clock is ahead
  /// of this one: another server asks for the same run.
  DateTime _serverLockEnd(DateTime at, {bool simulated = false}) {
    final minute = _minuteStart(at.toUtc());
    if (!simulated) {
      return minute.add(_serverLockTime);
    }
    final now = _clock().toUtc();
    var next = DateTime.utc(
      now.year,
      now.month,
      now.day,
      minute.hour,
      minute.minute,
    );
    if (!next.isAfter(now)) {
      next = next.add(const Duration(days: 1));
    }
    if (next.isAtSameMomentAs(minute) &&
        next.difference(now) < const Duration(hours: 1)) {
      return minute.add(_serverLockTime);
    }
    final end = now.add(_serverLockTime);
    return next.isBefore(end) ? next : end;
  }

  /// Dispatches a scheduler event; a listener that throws is logged and
  /// cannot keep a lock held or a task from running.
  Future<void> _announce<E extends Object>(E event) async {
    try {
      await events?.dispatch(event);
    } on Object catch (error, stackTrace) {
      logger?.error(
        'A $E listener threw',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<TaskRunResult> _execute(
    ScheduledTask task, {
    Lock? releaseLock,
  }) async {
    Object? error;
    try {
      final container = this.container;
      if (container == null) {
        error = await _executeInScope(task);
      } else {
        // A stray asynchronous error goes where it went before the task had
        // its own scope: to the zone the scheduler runs in. A disposer of
        // the task's scope that throws is the task's failure, not the
        // run's: in that zone it ended `schedule:run` and `schedule:work`
        // with the other tasks still under way.
        final outer = Zone.current;
        Object? disposeError;
        final taskError = await container.runScoped<Object?>(
          'schedule',
          (scope) {
            scope.work = task.name;
            return _executeInScope(task);
          },
          onUncaughtError: (uncaught, stackTrace) {
            if (uncaught is! ScopeDisposeException) {
              outer.handleUncaughtError(uncaught, stackTrace);
              return;
            }
            disposeError ??= uncaught;
            final logger = this.logger;
            if (logger == null) {
              outer.print(
                'Scheduled task [${task.name}]: $uncaught\n$stackTrace',
              );
            } else {
              logger.error(
                'Scheduled task [${task.name}] left a scope disposer that '
                'failed',
                error: uncaught,
                stackTrace: stackTrace,
              );
            }
          },
        );
        error = taskError ?? disposeError;
      }
    } finally {
      try {
        await releaseLock?.release().timeout(releaseTimeout);
      } on Object catch (releaseError, stackTrace) {
        logger?.error(
          'Could not release the overlap lock of [${task.name}]',
          error: releaseError,
          stackTrace: stackTrace,
        );
      }
    }
    return TaskRunResult(task, ran: true, error: error);
  }

  /// One execution of [task]: its events, hooks and action. Returns the
  /// error the task failed with, or null.
  Future<Object?> _executeInScope(ScheduledTask task) async {
    final stopwatch = Stopwatch()..start();
    Object? error;
    await _announce(ScheduledTaskStarting(task.name));
    try {
      for (final hook in task._before) {
        await hook();
      }
      await _perform(task.action);
      for (final hook in task._onSuccess) {
        await hook();
      }
    } catch (e, stackTrace) {
      error = e;
      logger?.error(
        'Scheduled task [${task.name}] failed',
        error: e,
        stackTrace: stackTrace,
      );
      for (final hook in task._onFailure) {
        try {
          await hook(e);
        } catch (_) {
          // Hooks must not mask the original failure.
        }
      }
    } finally {
      for (final hook in task._after) {
        try {
          await hook();
        } catch (_) {
          // ignore
        }
      }
    }
    await _announce(
      ScheduledTaskFinished(task.name, stopwatch.elapsed, error: error),
    );
    return error;
  }

  Future<void> _perform(ScheduledAction action) async {
    switch (action) {
      case CallbackAction(:final callback):
        await callback();
      case JobAction(:final job, :final queue, :final connection):
        final manager = this.queue;
        if (manager == null) {
          throw const ConfigException('Scheduling jobs needs a queue manager.');
        }
        await manager.push(job, queue: queue, connection: connection);
      case CommandAction(:final command, :final args):
        final runner = commandRunner;
        if (runner == null) {
          throw const ConfigException(
            'Scheduling commands needs a command runner (run via dartisan).',
          );
        }
        final code = await (afterRestart == null
            ? runner(command, args)
            : runZoned(
                () => runner(command, args),
                zoneValues: {_currentKey: this},
              ));
        if (code != 0) {
          throw StateError('Command [$command] exited with code $code.');
        }
      case ExecAction(:final executable, :final args):
        final result = await Process.run(executable, args);
        if (result.exitCode != 0) {
          throw StateError(
            'Process [$executable] exited with code ${result.exitCode}: ${result.stderr}',
          );
        }
    }
  }

  /// Runs due tasks every minute until [stop]. A minute's run is not
  /// awaited before the next tick, so a task that takes minutes, or never
  /// completes, neither stops the scheduler nor skips the minutes in
  /// between (as Laravel's `schedule:work` starts a fresh `schedule:run`
  /// each minute); `withoutOverlapping` keeps such a task from running
  /// beside itself. Within a minute the minute tasks run one after the
  /// other, in the order they were scheduled; the sub-minute tasks run
  /// beside them, each on its own cadence, repeated until the minute ends
  /// ([run]), and a tick that finds the task's previous one still running,
  /// in this minute's run or the one before, is skipped.
  ///
  /// It starts at once, in the minute under way, so a restart that takes
  /// longer than the rest of a minute loses none (Laravel's `schedule:work`
  /// waits for the next second 0). Each minute task is noted in
  /// [signalStore] as it begins; a scheduler started on the same machine
  /// within the minute, after this one or beside it, leaves out those that
  /// are noted and runs the others, without waiting for one that still runs
  /// in the other scheduler; and so does this one with what that one began. When in doubt it runs a task again
  /// rather than losing it: without a store the new one can read (one in the
  /// process's memory, one that is down, a machine with another host name),
  /// and for tasks that cannot be told apart (closures without a name).
  /// `onOneServer` tasks run once either way. Sub-minute tasks go on with
  /// the current tick.
  ///
  /// Once stopped it waits for the tasks under way, background ones
  /// included, for the drain [stop] was given; tasks still running then
  /// have their overlap locks released (the process is about to end them)
  /// rather than holding them until they expire.
  Future<void> work({Duration? tick}) => Scope.loop(() => _work(tick));

  Future<void> _work(Duration? tick) async {
    _stop = false;
    // A frozen clock starts many schedulers in one minute: a test, not a
    // restart.
    final store = _readsClock && Clock.isFaked ? null : signalStore;
    // Said once, not each minute that the store is down.
    var saidUnnoted = false;
    void unnoted(Object error) {
      if (!saidUnnoted) {
        saidUnnoted = true;
        logger?.warning(
          'Could not note which scheduled tasks have begun; a scheduler '
          'started again within a minute runs them again: $error',
        );
      }
    }

    var saidUnread = false;
    void unread(Object error) {
      if (!saidUnread) {
        saidUnread = true;
        logger?.warning(
          'Could not read which tasks of this minute have begun; they all '
          'run: $error',
        );
      }
    }

    String? lastMinute;
    final forgetContext = Context.keep();
    while (!_stop) {
      final now = _clock();
      final minute = _minuteKey(now);
      if (minute != lastMinute) {
        if (_restarting) {
          break;
        }
        forgetContext(); // what conditions and listeners added
        _begun = _minuteStart(now.toUtc());
        final notes = store == null
            ? null
            : _MinuteNotes(
                store,
                schedule.tasks,
                now,
                minute,
                onUnnoted: unnoted,
                onUnread: unread,
              );
        lastMinute = minute;
        unawaited(
          _track(_run(now, notes: notes)).then<void>(
            (_) {},
            onError: (Object error, StackTrace stackTrace) => logger?.error(
              'Scheduler tick failed',
              error: error,
              stackTrace: stackTrace,
            ),
          ),
        );
      }
      final wait =
          tick ??
          Duration(seconds: 60 - now.second, milliseconds: -now.millisecond);
      await _sleep(wait.isNegative ? const Duration(seconds: 1) : wait);
    }
    // Stopped, or a restart: that one waits for the minute's tasks first.
    await finish();
  }

  /// Waits for the minute runs and executions under way, for the drain of
  /// [stop]; answers how many executions were abandoned, with their overlap
  /// locks released ([abandonedTasks]).
  Future<int> _drainRunning() async {
    _abandoned = 0;
    // The runs in progress first: they may still start tasks (they check
    // [_stop] before each), then whatever runs.
    final pending = _pending();
    if (pending.isEmpty) {
      _restartTimer?.cancel();
      return 0;
    }
    await _sleepUntilOrTimeout(
      Future.any([Future.wait(pending), _cutOff.future]),
      _drain,
    );
    _restartTimer?.cancel();
    final abandoned = _running.entries.toList();
    _abandoned = abandoned.isNotEmpty ? abandoned.length : _ticks.length;
    final releases = <Future<void>>[];
    for (final MapEntry(key: execution, value: lock) in abandoned) {
      _running.remove(execution);
      if (lock == null) {
        continue;
      }
      logger?.warning(
        'A scheduled task still runs '
        '${_restarting ? 'when the scheduler has to end' : 'after the '
                  '${_drain.inSeconds}s drain'}; '
        'its overlap lock is released.',
      );
      releases.add(
        lock.release().then<void>(
          (_) {},
          onError: (Object error, StackTrace stackTrace) => logger?.error(
            'Could not release an overlap lock',
            error: error,
            stackTrace: stackTrace,
          ),
        ),
      );
    }
    if (releases.isNotEmpty) {
      // Bounded too: a store that does not answer cannot keep the process
      // from ending the tasks.
      await _sleepUntilOrTimeout(Future.wait(releases), releaseTimeout);
    }
    return _abandoned;
  }

  /// Waits for [done], at most [timeout] (a cancelled timer either way).
  static Future<void> _sleepUntilOrTimeout(
    Future<void> done,
    Duration timeout,
  ) async {
    final expired = Completer<void>();
    final timer = Timer(timeout, expired.complete);
    try {
      await Future.any([
        done.then<void>((_) {}, onError: (Object _) {}),
        expired.future,
      ]);
    } finally {
      timer.cancel();
    }
  }

  /// Stops [work] after the running tick, without waiting for the next
  /// minute, and ends the sub-minute repeats of the runs under way before
  /// their next tick. [work] then waits up to [drain] for the tasks under
  /// way.
  void stop({Duration drain = defaultDrain}) {
    _stop = true;
    _drain = drain;
    for (final wake in _sleepers.toList()) {
      if (!wake.isCompleted) {
        wake.complete();
      }
    }
  }

  /// Laravel's `schedule:interrupt`: the runs under way that repeat
  /// sub-minute tasks, in this process and in every other one reading
  /// [signalStore], start no further tick.
  ///
  /// The signal is a count of interrupts, raised with the store's atomic
  /// increment, so two at once both count and none ever moves it back;
  /// it uses no clock, so servers need not agree on the time. A run reads
  /// the count beside its first tick and stops at its next tick once the
  /// count grew: an interrupt counted before that first read does not stop
  /// it. A run on a store with no count yet writes a count of zero, so the
  /// first interrupt grows it. Delivery is best effort: a run that cannot
  /// read the store (the error is logged; the Redis store answers a lost
  /// connection as a miss, and fails the write) goes on, taking the next
  /// count it reads as the one it started from, so an interrupt counted
  /// while it could not read is missed; clearing the store while runs are
  /// under way loses the interrupts they would have seen until the count
  /// grows past theirs.
  Future<void> interrupt() async {
    final store = signalStore;
    if (store == null) {
      throw const ConfigException(
        'Interrupting the schedule needs a cache store (signalStore).',
      );
    }
    await store.increment(interruptKey);
  }

  /// Laravel's `schedule:clear-cache`: releases the overlap lock of every
  /// `withoutOverlapping` task, for one left behind by a scheduler that was
  /// killed while the task ran. Answers the names of the tasks.
  Future<List<String>> clearCache() async {
    final store = lockStore;
    if (store == null) {
      return const [];
    }
    final cleared = <String>[];
    for (final task in schedule.tasks) {
      if (!task.overlapProtected) {
        continue;
      }
      await store.lock(overlapLockName(task)).forceRelease();
      cleared.add(task.name);
    }
    return cleared;
  }

  static const Duration _minute = Duration(minutes: 1);

  static DateTime _minuteStart(DateTime utc) =>
      DateTime.utc(utc.year, utc.month, utc.day, utc.hour, utc.minute);

  static String _minuteKey(DateTime time) {
    final t = time.toUtc();
    return '${t.year}-${t.month}-${t.day}T${t.hour}:${t.minute}';
  }

  static DateTime _utcNow() => Clock.now().toUtc();
}

/// Which tasks of one minute have begun on this machine, kept in a cache
/// store for another scheduler that works in the same minute ([Scheduler.work]):
/// one that starts within it, and the one it replaces.
///
/// Every doubt is answered with "not begun": a task that runs twice is
/// better than one that does not run.
final class _MinuteNotes {
  _MinuteNotes(
    this._store,
    Iterable<ScheduledTask> tasks,
    DateTime at,
    this._minute, {
    required this._onUnnoted,
    required this._onUnread,
  }) {
    final shared = <String>{};
    for (final task in tasks) {
      if (task.isRepeatable || !task.isDue(at)) {
        continue;
      }
      final String name;
      try {
        name = Scheduler.serverLockName(task, at);
      } on Object {
        // Its job's data cannot be written: nothing to call it by.
        continue;
      }
      final unnamedClosure =
          task.action is CallbackAction && task._name == null;
      if (unnamedClosure || _names.containsValue(name)) {
        shared.add(name);
      }
      _names[task] = name;
    }
    // One of them having begun says nothing about the others.
    _names.removeWhere((_, name) => shared.contains(name));
  }

  /// How long the store has to answer: a slow one does not hold up the
  /// tasks of the first minute, nor a stop.
  static const Duration _patience = Duration(seconds: 2);

  final CacheRepository _store;
  final String _minute;
  final void Function(Object error) _onUnnoted;
  final void Function(Object error) _onUnread;
  final Map<ScheduledTask, String> _names = {};
  final List<Future<void>> _writes = [];

  /// Whether the store is asked: until it fails once.
  bool _reads = true;

  String _key(String name) =>
      'daravel:schedule:begun:${Platform.localHostname}:$name';

  Future<bool> hasBegun(ScheduledTask task) async {
    final name = _names[task];
    if (!_reads || name == null) {
      return false;
    }
    try {
      return await _store.get<Object>(_key(name)).timeout(_patience) == _minute;
    } on Object catch (error) {
      _reads = false;
      _onUnread(error);
      return false;
    }
  }

  /// Notes that [task] begins, beside its execution.
  void begin(ScheduledTask task) {
    if (_names[task] case final name?) {
      _writes.add(_write(name));
    }
  }

  /// For a day: a scheduler that is held up on one task comes to the others of
  /// its minute much later. The next day has the same names, with another minute.
  ///
  /// In a store that ends with this process no other scheduler finds them: a
  /// day of them there would only push out what the application keeps in it.
  Future<void> _write(String name) async {
    try {
      await _store
          .put(
            _key(name),
            _minute,
            ttl: _store.isShared(instances: false)
                ? const Duration(days: 1)
                : const Duration(minutes: 2),
          )
          .timeout(_patience);
    } on Object catch (error) {
      _onUnnoted(error);
    }
  }

  /// Waits for the notes under way.
  Future<void> written() => Future.wait(_writes);
}

/// The looks of one run at the maintenance mode. The next may begin while this
/// one still waits for an answer.
final class _MaintenanceLook {
  /// Whether one had no answer: the next tasks of the run do not wait as long
  /// again.
  bool isUnanswered = false;
}

/// A tick of a sub-minute task under way ([Scheduler._busy]).
final class _Tick {
  _Tick(this.minute);

  /// The start of the minute of the run that took it.
  final DateTime minute;

  /// Whether its execution started (its filters and locks passed).
  bool started = false;

  /// Completes when it ends.
  final Completer<void> done = Completer<void>();
}
