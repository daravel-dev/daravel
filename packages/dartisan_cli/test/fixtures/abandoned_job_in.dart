import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

/// A project's CLI whose queue holds one job that runs past its timeout,
/// for abandoned_job_process_test.dart:
///
///     abandoned_job_in <folder> <job> <command> [arguments]
///
/// The handler of the job goes on for an hour, whatever its timeout. `hang`
/// has one try and `again` two. `none` pushes no job. The schedule runs
/// `queue:work --stop-when-empty` twice a minute, one after the other, and
/// then a task that takes a second and prints `other done`. `limit`
/// is `again` under a schedule whose workers pass their `--memory`, and
/// `throws` is `again` in an application whose shutdown fails; `locked` is
/// `again` under a schedule without overlapping; `background` is `again` with
/// its workers in the background, and `unreleased` on a queue that cannot
/// release a job. The jobs with
/// two tries are pushed once, on a queue the applications of the process
/// share.
///
/// With `isolate` before the command, `DartisanRunner.execute` runs in an
/// isolate of a program that goes on and ends with 7.
///
/// Beside the built-in commands: `hang-inline` runs `hang` on the `sync`
/// queue and returns 5; `outer` runs `queue:work --stop-when-empty` by
/// `DartisanRunner.execute` and returns 3. The process ends as a project's
/// `bin/dartisan.dart` leaves it.
Future<void> main(List<String> args) async {
  final [folder, job, ...command] = args;
  if (command.first == 'isolate') {
    final code = await Isolate.run(
      () => _execute(folder, job, command.sublist(1)),
    );
    stdout.writeln('the isolate returned $code');
    exitCode = 7;
    return;
  }
  exitCode = await _execute(folder, job, command);
}

final MemoryQueue _shared = MemoryQueue();

Future<int> _execute(String folder, String job, List<String> command) {
  Application create() => Application.configure(basePath: folder)
      .withEnv({
        'APP_ENV': 'testing',
        'DB_DATABASE': ':memory:',
        'CACHE_STORE': 'array',
        'QUEUE_UNIQUE_LOCK_STORE': 'file',
        'QUEUE_CONNECTION': _once(job) ? 'shared' : 'memory',
      })
      .withQueueDriver(
        'shared',
        (_) => job == 'unreleased' ? _Unreleased(_shared) : _shared,
      )
      .withLogLevel(LogLevel.warning)
      .withJobs([
        for (final name in const [
          'hang',
          'again',
          'limit',
          'throws',
          'locked',
          'background',
          'unreleased',
        ])
          JobDefinition(name, (_) => _Job(name)),
      ])
      .withProviders([_Pushes(job)])
      .withSchedule((schedule) {
        for (var i = 0; i < 2; i++) {
          final task = schedule.command('queue:work', [
            '--stop-when-empty',
            if (job == 'limit') '--memory=1',
          ]).everyMinute();
          if (job == 'locked') {
            task.withoutOverlapping();
          }
          if (job == 'background') {
            task.runInBackground();
          }
        }
        schedule
            .call(() async {
              await Future<void>.delayed(const Duration(seconds: 1));
              stdout.writeln('other done');
            })
            .everyMinute()
            .named('other');
      })
      .withShutdown((_) async {
        stdout.writeln('closed');
        if (job == 'throws') {
          throw StateError('no shutdown');
        }
      })
      .create();
  stdout.writeln('started');
  return DartisanRunner(
    create,
    commands: [_HangInline.new, _Outer.new],
  ).execute(command);
}

/// [_shared] when its store is down: a release fails.
final class _Unreleased implements QueueDriver {
  _Unreleased(this.jobs);

  final MemoryQueue jobs;

  @override
  String get name => jobs.name;

  @override
  StateScope get scope => jobs.scope;

  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) => jobs.push(payload, queue: queue, delay: delay);

  @override
  Future<QueuedJob?> pop(String queue) => jobs.pop(queue);

  @override
  Future<void> release(QueuedJob job, Duration delay) async =>
      throw StateError('no store');

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Whether [job] has two tries.
bool _once(String job) => !const ['hang', 'none'].contains(job);

/// Pushes the job once an application has booted.
final class _Pushes extends ServiceProvider {
  _Pushes(this.job);

  final String job;
  static bool _pushed = false;

  @override
  Future<void> boot(Container container) async {
    if (job != 'none' && !(_once(job) && _pushed)) {
      _pushed = true;
      await Queue.dispatch(_Job(job));
    }
  }
}

final class _Job extends Job {
  const _Job(this.jobName);

  @override
  final String jobName;

  @override
  int get tries => _once(jobName) ? 2 : 1;

  @override
  Duration get timeout => const Duration(milliseconds: 200);

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    stdout.writeln('handling');
    await Future<void>.delayed(const Duration(hours: 1));
  }
}

final class _HangInline extends DaravelCommand {
  _HangInline(super.createApp);

  @override
  String get name => 'hang-inline';

  @override
  String get description => 'Run a job that hangs on the sync queue.';

  @override
  Future<int> run() => withApp((app) async {
    await Queue.dispatch(const _Job('hang')).onConnection('sync');
    stdout.writeln('gave up');
    return 5;
  });
}

final class _Outer extends DaravelCommand {
  _Outer(super.createApp);

  @override
  String get name => 'outer';

  @override
  String get description => 'Run a worker from a command.';

  @override
  Future<int> run() async {
    final code = await DartisanRunner(createApp)
        .execute(['queue:work', '--stop-when-empty']);
    stdout.writeln('the worker returned $code');
    return 3;
  }
}
