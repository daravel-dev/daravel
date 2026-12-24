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
        if (job == 'queries') 'SHUTDOWN_TIMEOUT': '10m',
      })
      .withDatabaseDriver('fake', (name, _) => _Connection(name))
      .withDatabaseConnection(
        'quick',
        (_) => const ConnectionConfig(driver: 'fake', database: 'x'),
      )
      .withDatabaseConnection(
        'stuck-1',
        (_) => const ConnectionConfig(driver: 'fake', database: 'x'),
      )
      .withDatabaseConnection(
        'stuck-2',
        (_) => const ConnectionConfig(driver: 'fake', database: 'x'),
      )
      .withDatabaseConnection(
        'stuck-3',
        (_) => const ConnectionConfig(driver: 'fake', database: 'x'),
      )
      .withQueueDriver(
        'shared',
        (_) => switch (job) {
          'unreleased' => _Unreleased(_shared),
          'queries' => _Told(_shared),
          _ => _shared,
        },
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
          'queries',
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
        _closed = true;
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

/// Whether the shutdown has come as far as its hooks.
bool _closed = false;

/// A connection that never closes when its [name] says so.
final class _Connection implements DatabaseDriver {
  _Connection(this.name);

  @override
  final String name;

  @override
  bool get isConnected => false;

  @override
  Future<void> connect() async {}

  @override
  Future<void> close() =>
      name.startsWith('stuck') ? Completer<void>().future : Future.value();

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A log that opens connections when it closes: the last step of the
/// shutdown closes them.
final class _OpensAtTheEnd implements LogHandler {
  _OpensAtTheEnd(this.database);

  final DatabaseManager database;

  @override
  void handle(LogRecord record) {}

  @override
  Future<void> close() async {
    for (var i = 1; i <= 3; i++) {
      await database.connection('stuck-$i');
    }
    stdout.writeln('the last step begins');
  }
}

/// A queue that tells what becomes of a job.
final class _Told extends _Unreleased {
  _Told(super.jobs);

  @override
  Future<void> release(QueuedJob job, Duration delay) {
    stdout.writeln('job released');
    return jobs.release(job, delay);
  }

  @override
  Future<void> delete(QueuedJob job) {
    stdout.writeln('job deleted');
    return jobs.delete(job);
  }
}

/// [_shared] when its store is down: a release fails.
class _Unreleased implements QueueDriver {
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
    if (job == 'queries') {
      if (!_pushed) {
        // The scheduler's application, not that of its worker, which is one
        // of the tasks the scheduler gives until the minute is over.
        container.make<Logger>().addHandler(
          _OpensAtTheEnd(container.make<DatabaseManager>()),
        );
      }
      container.make<EventDispatcher>()
        ..listen<JobExceptionOccurred>((_) => stdout.writeln('attempt failed'))
        ..listen<JobFailed>((_) => stdout.writeln('job failed'));
    }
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
    if (jobName == 'queries') {
      final database = App.make<DatabaseManager>();
      try {
        while (true) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          if (_closed) {
            await database.connection('quick');
          }
        }
      } on Object catch (error) {
        stdout.writeln('the handler got $error');
        rethrow;
      }
    }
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
