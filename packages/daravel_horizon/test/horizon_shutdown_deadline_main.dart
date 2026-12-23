// Run by `horizon_command_exit_test.dart` as a process of its own: the
// `horizon` command runs a job that blocks its worker for 40 s, this
// process sends itself SIGTERM (or, with HORIZON_TEST_STOP=terminate, runs
// `horizon:terminate`), and the command must stop within
// HORIZON_SHUTDOWN_TIMEOUT (2 s here, 30 s by default), leaving the job
// available again rather than reserved until retry_after.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/commands.dart';
import 'package:daravel_horizon/daravel_horizon.dart';

String get _dir => Platform.environment['HORIZON_TEST_DIR']!;

String get _startedPath => '$_dir${Platform.pathSeparator}started';

/// Blocks its isolate for 40 s, after saying it started.
final class Block extends Job {
  const Block();
  @override
  String get jobName => 'block';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async {
    File(_startedPath).writeAsStringSync('${ctx.attempt}');
    final watch = Stopwatch()..start();
    while (watch.elapsed < const Duration(seconds: 40)) {}
  }
}

/// The application (top-level, as `withHorizon(createApp:)` needs).
Application deadlineApp() => Application.configure(basePath: _dir)
    .withEnv({
      'APP_ENV': 'testing',
      'DB_CONNECTION': 'sqlite',
      'DB_DATABASE': '$_dir${Platform.pathSeparator}db.sqlite',
      'QUEUE_CONNECTION': 'database',
      'QUEUE_RETRY_AFTER': '300',
      'CACHE_STORE': 'file',
      'QUEUE_SIGNAL_STORE': 'database',
      'HORIZON_HEARTBEAT_MS': '100',
      'HORIZON_SHUTDOWN_TIMEOUT': '2',
    })
    .withLogLevel(LogLevel.critical)
    .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
    .withJobs([JobDefinition('block', (_) => const Block())])
    .withHorizon(
      createApp: deadlineApp,
      plans: const [
        SupervisorPlan(
          name: SupervisorName('supervisor-1'),
          queues: [QueueName('a')],
          balance: BalanceStrategy.off,
          maxProcesses: 1,
          // Only the shutdown deadline ends the 40 s attempt.
          timeout: Duration(seconds: 120),
          sleep: Duration(milliseconds: 50),
        ),
      ],
    )
    .create();

Future<int?> dartisan(List<String> args) {
  final runner = CommandRunner<int>('dartisan', 'test');
  for (final factory in horizonCommands) {
    runner.addCommand(factory(deadlineApp));
  }
  return runner.run(args);
}

/// As in `horizon_command_exit_main.dart`: ends a process that stays.
void watchdog(int seconds) {
  sleep(Duration(seconds: seconds));
  stderr.writeln('still running $seconds s after main returned');
  exit(3);
}

Future<void> main() async {
  final app = deadlineApp();
  await app.boot();
  await app.run(() async {
    await App.make<Migrator>().run();
    await Queue.push(const Block(), queue: 'a');
  });

  final running = dartisan(['horizon']);
  final deadline = DateTime.now().add(const Duration(seconds: 60));
  while (!File(_startedPath).existsSync()) {
    if (DateTime.now().isAfter(deadline)) {
      stderr.writeln('the job did not start');
      exit(4);
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  final watch = Stopwatch()..start();
  if (Platform.environment['HORIZON_TEST_STOP'] == 'terminate') {
    await dartisan(['horizon:terminate']);
  } else {
    Process.killPid(pid, ProcessSignal.sigterm);
  }
  final int? code;
  try {
    code = await running.timeout(const Duration(seconds: 60));
  } on TimeoutException {
    stderr.writeln('horizon did not stop within 60 s');
    exit(5);
  }
  final stoppedMs = watch.elapsedMilliseconds;
  final rows = await app.run(() => DB.table('jobs').get());
  await app.shutdown();
  stdout
    ..writeln('horizon returned $code after $stoppedMs ms')
    ..writeln(
      'jobs ${rows.length}: '
      '${[for (final r in rows) 'reserved_at=${r['reserved_at']} attempts=${r['attempts']}'].join(', ')}',
    );
  await stdout.flush();
  await Isolate.spawn(watchdog, 10);
  exitCode = code ?? 0;
}
