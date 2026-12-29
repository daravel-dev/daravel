// Run by `horizon_command_exit_test.dart` as a process of its own: the
// `horizon` command runs until `horizon:terminate`, and `main` then returns
// without calling `exit`, as `bin/dartisan.dart` does. The process must end
// by itself; what would keep it is a port the command left open.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/commands.dart';
import 'package:daravel_horizon/daravel_horizon.dart';

/// Whether the store of the signals stops answering while Horizon runs.
bool get hangs => Platform.environment['HORIZON_TEST_HANGS'] == '1';

/// A store of this process that answers one status, and none of the writes
/// of the status after it.
final class HangingStore implements CacheStore {
  static final MemoryStore _kept = MemoryStore();
  static int _statuses = 0;

  @override
  StateScope get scope => StateScope.process;

  @override
  Future<Object?> get(String key) => _kept.get(key);

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      _kept.put(key, value, ttl: ttl);

  @override
  Future<void> forever(String key, Object? value) =>
      key == HorizonSignals.statusKey('horizon') && ++_statuses > 1
      ? Completer<void>().future
      : _kept.forever(key, value);

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) =>
      _kept.acquireLock(name, owner, ttl);

  @override
  Future<bool> releaseLock(String name, String owner) =>
      _kept.releaseLock(name, owner);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The application (top-level, as `withHorizon(createApp:)` needs); its
/// directory comes from `HORIZON_TEST_DIR`.
Application exitApp() {
  final dir = Platform.environment['HORIZON_TEST_DIR']!;
  return Application.configure(basePath: dir)
      .withEnv({
        'APP_ENV': 'testing',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': '$dir${Platform.pathSeparator}db.sqlite',
        'QUEUE_CONNECTION': 'database',
        'CACHE_STORE': 'file',
        'QUEUE_SIGNAL_STORE': hangs ? 'hanging' : 'database',
        'HORIZON_HEARTBEAT_MS': '100',
        'HORIZON_KILL_GRACE': '1',
      })
      .withLogLevel(LogLevel.error)
      .withCacheStore('hanging', (_) => HangingStore())
      .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
      .withHorizon(
        createApp: exitApp,
        plans: const [
          SupervisorPlan(
            name: SupervisorName('supervisor-1'),
            queues: [QueueName('a')],
            balance: BalanceStrategy.off,
            maxProcesses: 1,
            sleep: Duration(milliseconds: 50),
          ),
        ],
      )
      .create();
}

Future<int?> dartisan(List<String> args) {
  final runner = CommandRunner<int>('dartisan', 'test');
  for (final factory in horizonCommands) {
    runner.addCommand(factory(exitApp));
  }
  return runner.run(args);
}

/// Ends a process whose main isolate is still there [seconds] after `main`
/// returned, with a code of its own. An isolate, not a timer: a pending
/// timer would itself keep the main isolate alive. The VM waits for this
/// isolate's sleep once it has begun, so a run whose main isolate has ended
/// can take up to [seconds] longer; its exit code is then `main`'s.
void watchdog(int seconds) {
  sleep(Duration(seconds: seconds));
  stderr.writeln('still running $seconds s after main returned');
  exit(3);
}

Future<void> main() async {
  final app = exitApp();
  await app.boot();
  await app.run(() => App.make<Migrator>().run());
  await app.shutdown();

  if (Platform.environment['HORIZON_TEST_TAKEN'] == '1') {
    // The dashboard's port belongs to somebody else.
    final taken = await ServerSocket.bind('127.0.0.1', 0);
    try {
      await dartisan(['horizon', '--dashboard=127.0.0.1:${taken.port}']);
    } on SocketException {
      stdout.writeln('horizon failed');
    }
    await taken.close();
    await stdout.flush();
    await Isolate.spawn(watchdog, 10);
    return;
  }

  final running = dartisan(['horizon']);
  final deadline = DateTime.now().add(const Duration(seconds: 60));
  while (await dartisan(['horizon:status']) != 0) {
    if (DateTime.now().isAfter(deadline)) {
      stderr.writeln('horizon did not start');
      exit(4);
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  // Bounded: this process is not one the test can stop.
  const limit = Duration(seconds: 60);
  final int? code;
  try {
    // Not waited for when nothing tells the end.
    await dartisan(['horizon:terminate', if (!hangs) '--wait']).timeout(limit);
    code = await running.timeout(limit);
  } on TimeoutException {
    stderr.writeln('horizon did not stop within ${limit.inSeconds} s');
    exit(5);
  }
  stdout.writeln('horizon returned $code');
  await stdout.flush();
  // Less than a write of the status is waited for.
  await Isolate.spawn(watchdog, hangs ? 2 : 10);
  exitCode = code ?? 0;
}
