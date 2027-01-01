import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';

import 'package:daravel/daravel.dart';
import 'package:meta/meta.dart';

import '../dartisan_cli.dart';
import 'command_run.dart';

/// `queue:work` — processes jobs until stopped.
final class QueueWorkCommand extends DaravelCommand {
  /// The `dartisan queue:work` command.
  QueueWorkCommand(super.createApp) {
    argParser
      ..addOption('queue', help: 'Comma separated queues in priority order.')
      ..addOption('tries', help: 'Attempts before failing (0 = job default).')
      ..addOption('backoff', help: 'Comma separated retry delays in seconds.')
      ..addOption('timeout', help: 'Per-job timeout in seconds.')
      ..addOption(
        'sleep',
        defaultsTo: '3',
        help: 'Seconds to sleep when empty.',
      )
      ..addOption('max-jobs', help: 'Stop after this many jobs.')
      ..addOption('max-time', help: 'Stop after this many seconds.')
      ..addOption(
        'memory',
        help: 'Stop (exit code 12) once memory use reaches this many MB.',
      )
      ..addFlag(
        'once',
        negatable: false,
        help: 'Process a single job and exit.',
      )
      ..addFlag(
        'stop-when-empty',
        negatable: false,
        help: 'Exit once the queue is empty.',
      )
      ..addFlag(
        'force',
        negatable: false,
        help: 'Take jobs even in maintenance mode.',
      );
  }

  @override
  String get name => 'queue:work';

  @override
  String get description => 'Start processing jobs on the queue.';

  @override
  Future<int> run() async {
    final code = await _work();
    if (code == 1) {
      // A restart: the process manager must not wait for what the jobs left
      // running before it starts a fresh worker.
      CommandRun.leaveBehind();
    }
    return code;
  }

  Future<int> _work() => withApp((app) async {
    // ignore: invalid_use_of_internal_member (as the server does)
    app.giveBackMemory();
    final r = argResults!;
    final connection = r.rest.isEmpty ? null : r.rest.first;
    int whole(String option, String value) =>
        int.tryParse(value.trim()) ??
        usageException('--$option must be an integer, got "$value".');
    // An empty one is as none: a script whose variable is not set.
    int? number(String option) {
      final value = r[option] as String? ?? '';
      return value.trim().isEmpty ? null : whole(option, value);
    }

    final tries = number('tries');
    final timeout = number('timeout');
    final maxTime = number('max-time');
    final backoff = r['backoff'] as String?;
    final options = WorkerOptions(
      connection: connection,
      queues: (r['queue'] as String? ?? 'default')
          .split(',')
          .map((q) => q.trim())
          .where((q) => q.isNotEmpty)
          .toList(),
      tries: tries == null || tries == 0 ? null : tries,
      backoff: backoff == null
          ? null
          : [
              if (backoff.trim().isNotEmpty)
                for (final delay in backoff.split(','))
                  Duration(seconds: whole('backoff', delay)),
            ],
      timeout: timeout == null ? null : Duration(seconds: timeout),
      sleep: Duration(seconds: number('sleep') ?? 3),
      maxJobs: r['once'] as bool ? 1 : number('max-jobs'),
      maxTime: maxTime == null ? null : Duration(seconds: maxTime),
      stopWhenEmpty: r['stop-when-empty'] as bool || r['once'] as bool,
      force: r['force'] as bool,
      memory: number('memory'),
    );
    // ignore: invalid_use_of_internal_member (a scheduled worker)
    final scheduler = Scheduler.current;
    // ignore: invalid_use_of_internal_member (a scheduled worker)
    if (scheduler?.restarting ?? false) {
      stdout.writeln('The scheduler ends for a restart; no job is taken.');
      return 0;
    }
    final manager = App.make<QueueManager>();
    final processor = manager.processor;
    final worker = QueueWorker(manager, logger: app.logger);
    void Function()? forget;
    if (scheduler != null) {
      processor
        // ignore: invalid_use_of_internal_member (a scheduled worker)
        ..onHandlerLeft = scheduler.restart
        // ignore: invalid_use_of_internal_member (a scheduled worker)
        ..onStillReserved = scheduler.restartNow;
      // ignore: invalid_use_of_internal_member (a scheduled worker)
      forget = scheduler.onRestart(worker.stop);
    }
    final before = processor.timedOutAndReleased;
    final stopWatching = watchStopSignals(worker.stop);
    final int code;
    try {
      code = await worker.run(options).whenComplete(stopWatching);
    } finally {
      forget?.call();
    }
    if (processor.timedOutAndReleased > before &&
        scheduler == null &&
        !CommandRun.endsProcess) {
      app.logger.warning(
        'A job of queue:work timed out and can run again, but its handler '
        'still runs in this process, which goes on: the retry may run beside '
        'it. Run queue:work in a process of its own when its jobs can time '
        'out.',
      );
    }
    stdout.writeln('Processed ${worker.processed} job(s).');
    return code;
  });
}

/// `queue:failed` — lists failed jobs.
final class QueueFailedCommand extends DaravelCommand {
  /// The `dartisan queue:failed` command.
  QueueFailedCommand(super.createApp);

  @override
  String get name => 'queue:failed';

  @override
  String get description => 'List all of the failed queue jobs.';

  @override
  Future<int> run() => withApp((app) async {
    final failed = await App.make<QueueManager>().processor.failedJobs.all();
    if (failed.isEmpty) {
      stdout.writeln('No failed jobs found.');
      return 0;
    }
    stdout.write(
      renderTable(<List<String>>[
        <String>['ID', 'UUID', 'Connection', 'Queue', 'Failed At', 'Exception'],
        for (final job in failed)
          <String>[
            '${job.id}',
            job.uuid,
            job.connection,
            job.queue,
            job.failedAt.toIso8601String(),
            job.exception.split('\n').first,
          ],
      ]),
    );
    return 0;
  });
}

/// `queue:retry <id|uuid|all> [--queue=name]` — pushes failed jobs back
/// onto the queue.
///
/// `all` (or `--queue`, all of that queue, as in Laravel) reads the failed
/// jobs a page at a time and goes past one whose payload cannot be read, or
/// that is in its queue still ([JobStillQueuedException]): it stays in
/// `failed_jobs`, is printed, and the command ends with 1.
/// `all --queue=name` retries that queue only; Laravel's `all` takes every
/// queue whatever `--queue` says.
final class QueueRetryCommand extends DaravelCommand {
  /// The `dartisan queue:retry` command.
  QueueRetryCommand(super.createApp) {
    argParser.addOption('queue', help: 'Retry every failed job of this queue.');
  }

  @override
  String get name => 'queue:retry';

  @override
  String get description => 'Retry a failed queue job (or `all`).';

  /// How long one locked pass of `all` runs before it lets go of the lock
  /// and goes on from where it stopped.
  static const Duration passBudget = Duration(seconds: 30);

  @override
  Future<int> run() => withApp((app) async {
    final ids = argResults!.rest;
    final queue = argResults!['queue'] as String?;
    if (ids.isEmpty && queue == null) {
      usageException('Provide a failed job id/uuid, `all` or --queue.');
    }
    final manager = App.make<QueueManager>();
    void pushed(FailedJob failed) => stdout.writeln(
      'The failed job [${failed.uuid}] has been pushed back onto the queue.',
    );
    if ((ids.length == 1 && ids.first == 'all') || queue != null) {
      final RetryAllTotals totals;
      try {
        totals = await retryAll(
          manager,
          queue: queue,
          onRetried: pushed,
          onSkipped: (failed, error) => stderr.writeln(
            error is DaravelException
                ? _leftBehind(failed.uuid, error)
                : 'The failed job [${failed.uuid}] (id ${failed.id}) cannot be '
                      'read and stays in failed_jobs: $error',
          ),
        );
      } on RetryAllRunningException catch (error) {
        stderr.writeln(error.message);
        return 1;
      }
      if (totals.retried == 0 && totals.skipped == 0) {
        stdout.writeln('No failed jobs matched.');
      }
      return totals.skipped == 0 ? 0 : 1;
    }
    var found = false;
    var code = 0;
    for (final id in ids) {
      try {
        final failed = await manager.retryFailed(id);
        if (failed != null) {
          found = true;
          pushed(failed);
        }
      } on DaravelException catch (error) {
        // Still queued, or Laravel's.
        found = true;
        code = 1;
        stderr.writeln(_leftBehind(id, error));
      }
    }
    if (!found) {
      stdout.writeln('No failed jobs matched.');
    }
    return code;
  });

  /// Why the job [id] was not pushed back. That its queue connection is not
  /// defined here does not say which job it is; the other reasons do.
  static String _leftBehind(String id, DaravelException error) =>
      error is ConfigException
      ? 'The failed job [$id] cannot be pushed back and stays in '
            'failed_jobs: ${error.message}'
      : error.message;

  /// Retries every failed job of [manager] (of [queue] when given), in
  /// locked passes of [passBudget] that go on from where the last one
  /// stopped, up to the last failed job there was at the start. A failed
  /// job provider without pages ([FailedJobPages]) is read once, in a single
  /// pass without a budget: each pass would read all of it again, and on
  /// `sync` a job failing again at once would keep a pass busy for ever.
  static Future<RetryAllTotals> retryAll(
    QueueManager manager, {
    String? queue,
    Duration passBudget = QueueRetryCommand.passBudget,
    void Function(FailedJob failed)? onRetried,
    void Function(FailedJob failed, Object error)? onSkipped,
  }) async {
    final paged = manager.processor.failedJobs is FailedJobPages;
    var retried = 0;
    var skipped = 0;
    var after = 0;
    int? upTo;
    while (true) {
      final result = await manager.retryAllFailed(
        queue: queue,
        budget: paged ? passBudget : null,
        after: after,
        upTo: upTo,
        onRetried: onRetried,
        onSkipped: onSkipped,
      );
      retried += result.retried.length;
      skipped += result.skippedCount;
      if (!paged || result.remaining == 0) {
        break;
      }
      after = result.after;
      upTo = result.upTo;
    }
    return (retried: retried, skipped: skipped);
  }
}

/// How many failed jobs [QueueRetryCommand.retryAll] pushed back and how
/// many it left behind (unreadable, or in their queue still).
typedef RetryAllTotals = ({int retried, int skipped});

/// `queue:forget <id>` — deletes a failed job.
final class QueueForgetCommand extends DaravelCommand {
  /// The `dartisan queue:forget` command.
  QueueForgetCommand(super.createApp);

  @override
  String get name => 'queue:forget';

  @override
  String get description => 'Delete a failed queue job.';

  @override
  Future<int> run() => withApp((app) async {
    if (argResults!.rest.isEmpty) {
      usageException('Provide a failed job id/uuid.');
    }
    final removed = await App.make<QueueManager>().processor.failedJobs.forget(
      argResults!.rest.first,
    );
    stdout.writeln(
      removed
          ? 'Failed job deleted successfully.'
          : 'No failed job matches the given ID.',
    );
    return removed ? 0 : 1;
  });
}

/// `queue:flush [--hours=N]` — deletes failed jobs.
final class QueueFlushCommand extends DaravelCommand {
  /// The `dartisan queue:flush` command.
  QueueFlushCommand(super.createApp) {
    argParser.addOption(
      'hours',
      help: 'Only delete entries older than N hours.',
    );
  }

  @override
  String get name => 'queue:flush';

  @override
  String get description => 'Flush all of the failed queue jobs.';

  // A given --hours that is not a whole number of hours from 1 to 876000
  // deletes nothing: a typo must never widen the flush to every failed job.
  @override
  Future<int> run() => _flush(_hoursOption(this, argResults!, 'hours', min: 1));

  Future<int> _flush(int? hours) => withApp((app) async {
    final provider = App.make<QueueManager>().processor.failedJobs;
    final count = hours == null
        ? await provider.flush()
        : await provider.prune(Duration(hours: hours));
    stdout.writeln('$count failed job(s) deleted.');
    return 0;
  });
}

/// The most hours an option of `queue:prune-batches`, `queue:prune-failed`
/// and `queue:flush` takes: 100 years. A larger count would overflow
/// `Duration` and wrap round to a cutoff in the future, which deletes
/// every row.
const int _maxHours = 876000;

/// The hours that the option [name] of [results] gives, digits only (no
/// sign, no `0x`) from [min] to [_maxHours], or null when it is absent; a
/// usage error for any other value, before anything is deleted.
int? _hoursOption(
  DaravelCommand command,
  ArgResults results,
  String name, {
  int min = 0,
}) {
  final given = results[name] as String?;
  if (given == null) {
    return null;
  }
  final digits = given.trim();
  final hours = RegExp(r'^[0-9]+$').hasMatch(digits)
      ? int.tryParse(digits)
      : null;
  if (hours == null || hours < min || hours > _maxHours) {
    command.usageException(
      '--$name takes a whole number of hours from $min to $_maxHours.',
    );
  }
  return hours;
}

/// `queue:prune-batches [--hours=24] [--unfinished=N] [--cancelled=N]`:
/// deletes old rows of Laravel's `job_batches` (Laravel's
/// `PruneBatchesCommand`). The batches that finished more than `--hours`
/// ago; with `--unfinished`, the batches without `finished_at` created more
/// than that many hours ago; with `--cancelled`, the cancelled batches
/// created more than that many hours ago. One line for each, with its
/// count. The cutoffs are `Clock.now()` less the hours, and the rows go
/// [DatabaseBatchRepository.pruneChunkSize] at a time. Each option takes a
/// whole number of hours from 0 to 876000, in digits only.
final class QueuePruneBatchesCommand extends DaravelCommand {
  /// The `dartisan queue:prune-batches` command.
  QueuePruneBatchesCommand(super.createApp) {
    argParser
      ..addOption(
        'hours',
        defaultsTo: '24',
        help: 'The number of hours to retain batch data.',
      )
      ..addOption(
        'unfinished',
        help: 'The number of hours to retain unfinished batch data.',
      )
      ..addOption(
        'cancelled',
        help: 'The number of hours to retain cancelled batch data.',
      );
  }

  @override
  String get name => 'queue:prune-batches';

  @override
  String get description => 'Prune stale entries from the batches database.';

  @override
  Future<int> run() async {
    final r = argResults!;
    final hours = _hoursOption(this, r, 'hours')!;
    final unfinished = _hoursOption(this, r, 'unfinished');
    final cancelled = _hoursOption(this, r, 'cancelled');
    return withApp((app) async {
      final repository = App.make<DatabaseBatchRepository>();
      DateTime before(int hours) =>
          Clock.now().subtract(Duration(hours: hours));
      final count = await repository.prune(before(hours));
      stdout.writeln('$count entries deleted.');
      if (unfinished != null) {
        final count = await repository.pruneUnfinished(before(unfinished));
        stdout.writeln('$count unfinished entries deleted.');
      }
      if (cancelled != null) {
        final count = await repository.pruneCancelled(before(cancelled));
        stdout.writeln('$count cancelled entries deleted.');
      }
      return 0;
    });
  }
}

/// `queue:prune-failed [--hours=24]`: deletes the failed jobs that failed
/// more than `--hours` ago (a whole number of hours from 0 to 876000, in
/// digits only; Laravel's `PruneFailedJobsCommand`), through
/// [FailedJobProvider.prune], and prints how many. Every Daravel failed job
/// store can prune, so Laravel's "does not support pruning" error has no
/// counterpart; the in-memory store of the `sync` and `memory` connections
/// holds the failed jobs of its own process only, and a new dartisan
/// process finds none.
final class QueuePruneFailedCommand extends DaravelCommand {
  /// The `dartisan queue:prune-failed` command.
  QueuePruneFailedCommand(super.createApp) {
    argParser.addOption(
      'hours',
      defaultsTo: '24',
      help: 'The number of hours to retain failed jobs data.',
    );
  }

  @override
  String get name => 'queue:prune-failed';

  @override
  String get description => 'Prune stale entries from the failed jobs table.';

  @override
  Future<int> run() async {
    final hours = _hoursOption(this, argResults!, 'hours')!;
    return withApp((app) async {
      final count = await App.make<QueueManager>().processor.failedJobs.prune(
        Duration(hours: hours),
      );
      stdout.writeln('$count entries deleted.');
      return 0;
    });
  }
}

/// `queue:clear [connection] [--queue=]` — deletes pending jobs.
final class QueueClearCommand extends DaravelCommand {
  /// The `dartisan queue:clear` command.
  QueueClearCommand(super.createApp) {
    argParser.addOption(
      'queue',
      defaultsTo: 'default',
      help: 'Queue to clear.',
    );
    addForceFlag(argParser);
  }

  @override
  String get name => 'queue:clear';

  @override
  String get description => 'Delete all of the jobs from the specified queue.';

  @override
  Future<int> run() => withApp((app) async {
    // As artisan's queue:clear (ConfirmableTrait): --force in production.
    if (refuseInProduction(app, argResults!, 'queue:clear')) {
      return 1;
    }
    final connection = argResults!.rest.isEmpty ? null : argResults!.rest.first;
    final count = await App.make<QueueManager>()
        .connection(connection)
        .clear(argResults!['queue'] as String);
    stdout.writeln('Cleared $count job(s).');
    return 0;
  });
}

/// `queue:restart` — asks running workers to stop after their current job.
/// `[connection:]queue` argument of `queue:pause` / `queue:continue`
/// (Laravel 11 syntax): `default`, `database:emails`.
(String?, String) parseQueueTarget(String? argument) {
  final value = (argument == null || argument.isEmpty) ? 'default' : argument;
  final colon = value.indexOf(':');
  return colon == -1
      ? (null, value)
      : (value.substring(0, colon), value.substring(colon + 1));
}

/// `queue:pause [connection:]queue` — workers stop taking jobs from the
/// queue (running jobs finish) until `queue:continue`.
final class QueuePauseCommand extends DaravelCommand {
  /// The `dartisan queue:pause` command.
  QueuePauseCommand(super.createApp);

  @override
  String get name => 'queue:pause';

  @override
  String get description => 'Pause job processing for a queue.';

  @override
  String get invocation => 'dartisan queue:pause [connection:]queue';

  @override
  Future<int> run() => withApp((app) async {
    final (connection, queue) = parseQueueTarget(argResults!.rest.firstOrNull);
    await App.make<QueueManager>().pause(queue, connection: connection);
    stdout.writeln('Job processing on queue [$queue] has been paused.');
    return 0;
  });
}

/// `queue:continue [connection:]queue` — resumes a paused queue.
final class QueueContinueCommand extends DaravelCommand {
  /// The `dartisan queue:continue` command.
  QueueContinueCommand(super.createApp);

  @override
  String get name => 'queue:continue';

  @override
  String get description => 'Resume job processing for a paused queue.';

  @override
  String get invocation => 'dartisan queue:continue [connection:]queue';

  @override
  Future<int> run() => withApp((app) async {
    final (connection, queue) = parseQueueTarget(argResults!.rest.firstOrNull);
    await App.make<QueueManager>().resume(queue, connection: connection);
    stdout.writeln('Job processing on queue [$queue] has been resumed.');
    return 0;
  });
}

/// Tells the workers to stop after their current job (`queue:restart`).
final class QueueRestartCommand extends DaravelCommand {
  /// The `dartisan queue:restart` command.
  QueueRestartCommand(super.createApp);

  @override
  String get name => 'queue:restart';

  @override
  String get description =>
      'Restart queue worker daemons after their current job.';

  @override
  Future<int> run() => withApp((app) async {
    await App.make<QueueManager>().restart();
    stdout.writeln('Broadcasting queue restart signal.');
    return 0;
  });
}

/// `schedule:run` — runs the tasks due this minute, and repeats the
/// sub-minute ones until the minute ends.
final class ScheduleRunCommand extends DaravelCommand {
  /// The `dartisan schedule:run` command.
  ScheduleRunCommand(AppFactory createApp, DartisanRunner dartisan)
    : this.withHooks(createApp, dartisan);

  /// A test seam: the named parameters replace how it stops.
  /// [watchSignals] the signal handlers, [drain] what running tasks get
  /// once stopped, [cleanup] what the shutdown after a drain that gave up
  /// gets, and [exitProcess] the forced exit.
  @visibleForTesting
  ScheduleRunCommand.withHooks(
    super.createApp,
    this.dartisan, {
    this._watchSignals = watchStopSignals,
    this._drain = Scheduler.defaultDrain,
    this._cleanup = scheduleCleanup,
    this._exitProcess = CommandRun.endProcess,
  });

  /// Runs the scheduled commands.
  final DartisanRunner dartisan;

  /// Calls its argument on a stop signal; answers the function that stops
  /// watching ([watchStopSignals]).
  final Future<void> Function() Function(void Function() stop) _watchSignals;

  /// How long tasks under way get once a stop signal arrives.
  final Duration _drain;

  /// How long the shutdown after a drain that gave up gets before the
  /// process ends anyway.
  final Duration _cleanup;

  /// Ends the process ([exit]).
  final void Function(int code) _exitProcess;

  @override
  String get name => 'schedule:run';

  @override
  String get description => 'Run the scheduled commands that are due.';

  @override
  Future<int> run() async {
    Timer? deadline;
    final code = await withApp((app) async {
      // Each result as it comes: with sub-minute tasks the run lasts until
      // their last tick of the minute.
      final scheduler = app.scheduler(
        commandRunner: dartisan.runNamed,
        onResult: (result) => stdout.writeln(
          '${_timestamp(Clock.now())} Running [${result.task.name}] ... '
          '${_status(result)}',
        ),
      );
      _mayRestart(
        scheduler,
        'schedule:run ends with exit code 1, and the next one runs as usual',
      );
      // SIGTERM (and SIGINT) start nothing new and drain what runs, as
      // schedule:work does.
      final stopWatching = _watchSignals(() => scheduler.stop(drain: _drain));
      try {
        final running = scheduler.run();
        List<TaskRunResult>? results;
        running.then((done) => results = done).ignore();
        // Beside the run, not after it: from a stop signal the drain bounds
        // the run itself (a foreground task, a filter or a cache read that
        // never answers), and the background tasks before the application
        // shuts down.
        final abandoned = await scheduler.finish();
        // ignore: invalid_use_of_internal_member (schedule:run ends)
        final restarting = scheduler.restarting;
        if (abandoned > 0 || restarting) {
          // Tasks still running after the drain had their locks released:
          // end them with the process rather than let them run on
          // unprotected, once the shutdown is done or [_cleanup] passed. So
          // does the handler of a job that waits for its end.
          final failed = results?.any((r) => r.error != null) ?? true;
          // A worker in the background has no result to tell it.
          final code = failed || restarting ? 1 : 0;
          deadline = Timer(_cleanup, () => _exitProcess(code));
          return code;
        }
        final done = await running;
        if (done.isEmpty) {
          stdout.writeln('No scheduled commands are ready to run.');
        }
        return done.any((r) => r.error != null) ? 1 : 0;
      } finally {
        await stopWatching();
      }
    });
    if (deadline case final Timer timer) {
      await stdout.flush();
      timer.cancel();
      _exitProcess(code);
    }
    return code;
  }

  static String _status(TaskRunResult result) => !result.ran
      ? 'SKIPPED (${result.skipped})'
      : result.error != null
      ? 'FAILED: ${result.error}'
      : result.background
      ? 'RUNNING IN BACKGROUND'
      : 'DONE';

  static String _timestamp(DateTime time) {
    final t = time.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} '
        '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }
}

/// What the shutdown of `schedule:run` and `schedule:work` gets after a
/// drain that gave up (overlap locks, the application's shutdown, the last
/// output) before the process ends anyway.
// ignore: invalid_use_of_internal_member (the scheduler's bound counts on it)
const Duration scheduleCleanup = Scheduler.cleanupTimeout;

/// Lets a worker of [scheduler] ask for a restart, which ends this process as
/// [after] tells, when it was started for that scheduler; the command returns
/// where a program or a test runs it.
void _mayRestart(Scheduler scheduler, String after) {
  if (CommandRun.endsProcess) {
    // ignore: invalid_use_of_internal_member (this command ends the process)
    scheduler.afterRestart = after;
  }
}

/// `schedule:work` — runs the scheduler loop in the foreground.
final class ScheduleWorkCommand extends DaravelCommand {
  /// The `dartisan schedule:work` command.
  ScheduleWorkCommand(AppFactory createApp, DartisanRunner dartisan)
    : this.withHooks(createApp, dartisan);

  /// A test seam: the named parameters replace how it stops, as those of
  /// [ScheduleRunCommand.withHooks] do.
  @visibleForTesting
  ScheduleWorkCommand.withHooks(
    super.createApp,
    this.dartisan, {
    this._watchSignals = watchStopSignals,
    this._drain = Scheduler.defaultDrain,
    this._cleanup = scheduleCleanup,
    this._exitProcess = CommandRun.endProcess,
  });

  /// Runs the scheduled commands.
  final DartisanRunner dartisan;

  /// Calls its argument on a stop signal; answers the function that stops
  /// watching ([watchStopSignals]).
  final Future<void> Function() Function(void Function() stop) _watchSignals;

  /// How long tasks under way get once a stop signal arrives.
  final Duration _drain;

  /// How long the shutdown after a drain that gave up gets before the
  /// process ends anyway.
  final Duration _cleanup;

  /// Ends the process ([exit]).
  final void Function(int code) _exitProcess;

  @override
  String get name => 'schedule:work';

  @override
  String get description => 'Start the schedule worker (runs every minute).';

  @override
  Future<int> run() async {
    Timer? deadline;
    final code = await withApp((app) async {
      // ignore: invalid_use_of_internal_member (as the server does)
      app.giveBackMemory();
      final scheduler = app.scheduler(commandRunner: dartisan.runNamed);
      _mayRestart(
        scheduler,
        'schedule:work ends with exit code 1, for its process manager to start '
        'it again',
      );
      var signalled = false;
      final stopWatching = _watchSignals(() {
        signalled = true;
        scheduler.stop(drain: _drain);
      });
      stdout.writeln(
        'Schedule worker started (${app.config.section<AppConfig>().env}).',
      );
      await scheduler.work().whenComplete(stopWatching);
      // ignore: invalid_use_of_internal_member (schedule:work ends)
      final restarting = scheduler.restarting;
      final code = restarting && !signalled ? 1 : 0;
      if (scheduler.abandonedTasks > 0 || restarting) {
        // Tasks still running after the drain had their locks released:
        // end them with the process rather than let them run on
        // unprotected, once the shutdown is done or [_cleanup] passed. So
        // does the handler of a job that waits for its end.
        deadline = Timer(_cleanup, () => _exitProcess(code));
      }
      return code;
    });
    if (deadline case final Timer timer) {
      await stdout.flush();
      timer.cancel();
      _exitProcess(code);
    }
    return code;
  }
}

/// `schedule:interrupt` — ends the sub-minute repeats of the runs under
/// way (Laravel's, for a deploy).
final class ScheduleInterruptCommand extends DaravelCommand {
  /// The `dartisan schedule:interrupt` command.
  ScheduleInterruptCommand(super.createApp);

  @override
  String get name => 'schedule:interrupt';

  @override
  String get description => 'Interrupt the current schedule run.';

  @override
  Future<int> run() => withApp((app) async {
    // The signal goes through the default cache store, which the scheduler
    // must read from another process. A store in a process's memory never
    // reaches the scheduler.
    final cache = App.make<CacheManager>();
    final store = cache.store();
    // ignore: invalid_use_of_internal_member (the rule of the server)
    if (!store.isShared(instances: false)) {
      stderr.writeln(
        'schedule:interrupt needs a cache store the scheduler shares: the '
        '[${cache.config.defaultStore}] store lives in each process. Set '
        'CACHE_STORE to file, database or redis.',
      );
      return 1;
    }
    await app.scheduler().interrupt();
    stdout.writeln('Broadcasting schedule interrupt signal.');
    return 0;
  });
}

/// `schedule:clear-cache` — releases the overlap locks left behind.
final class ScheduleClearCacheCommand extends DaravelCommand {
  /// The `dartisan schedule:clear-cache` command.
  ScheduleClearCacheCommand(super.createApp);

  @override
  String get name => 'schedule:clear-cache';

  @override
  String get description =>
      'Delete the cached mutex files created by scheduler (the overlap '
      'locks of withoutOverlapping tasks).';

  @override
  Future<int> run() => withApp((app) async {
    final cleared = await app.scheduler().clearCache();
    if (cleared.isEmpty) {
      stdout.writeln('No mutex files were found.');
    }
    for (final task in cleared) {
      stdout.writeln('Deleting mutex for [$task]');
    }
    return 0;
  });
}

/// `schedule:list` — prints the schedule.
final class ScheduleListCommand extends DaravelCommand {
  /// The `dartisan schedule:list` command.
  ScheduleListCommand(super.createApp) {
    argParser.addOption(
      'timezone',
      help: 'Show the next due times in this zone (default UTC).',
    );
  }

  @override
  String get name => 'schedule:list';

  @override
  String get description => 'List all scheduled tasks.';

  @override
  Future<int> run() => withApp((app) async {
    final tasks = App.make<Schedule>().tasks;
    if (tasks.isEmpty) {
      stdout.writeln('No scheduled tasks have been defined.');
      return 0;
    }
    final now = DateTime.now().toUtc();
    final zone = argResults!['timezone'] as String?;
    String due(DateTime? utc) => switch (utc) {
      null => '-',
      final at when zone == null => at.toIso8601String(),
      final at => ScheduledTask.wallTime(
        at,
        zone,
      ).toIso8601String().replaceFirst('Z', ''),
    };
    stdout.write(
      renderTable(<List<String>>[
        <String>[
          'Expression',
          'Zone',
          'Task',
          'Next Due (${zone ?? 'UTC'})',
          'Options',
        ],
        for (final task in tasks)
          <String>[
            // A sub-minute task as Laravel lists it: `* * * * * 10s`.
            [
              task.cron.expression,
              if (task.repeatSeconds case final int seconds) '${seconds}s',
            ].join(' '),
            task.timezoneName,
            task.name,
            due(task.nextRun(now)),
            [
              if (task.overlapProtected) 'withoutOverlapping',
              if (task.singleServer) 'onOneServer',
              if (task.runsInBackground) 'background',
            ].join(', '),
          ],
      ]),
    );
    return 0;
  });
}

/// Calls [stop] on `SIGINT` and, outside Windows, `SIGTERM` (sent by
/// systemd, Docker, Kubernetes and Cloud Run), so long-running workers
/// finish the current job before exiting. Returns a function that removes
/// the handlers.
Future<void> Function() watchStopSignals(void Function() stop) {
  final subscriptions = <StreamSubscription<ProcessSignal>>[
    ProcessSignal.sigint.watch().listen((_) => stop()),
    if (!Platform.isWindows)
      ProcessSignal.sigterm.watch().listen((_) => stop()),
  ];
  return () => Future.wait([for (final s in subscriptions) s.cancel()]);
}
