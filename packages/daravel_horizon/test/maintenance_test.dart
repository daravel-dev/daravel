import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The application's directory, for every isolate of this process.
final String _base = p.join(Directory.systemTemp.path, 'horizon_down_$pid');

final class _Mark extends Job {
  const _Mark();
  @override
  String get jobName => 'mark';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async =>
      File(p.join(_base, 'ran-${ctx.queue}')).writeAsStringSync('');
}

/// Top-level, so worker isolates can build it.
Application downApp() => Application.configure(basePath: _base)
    .withEnv({
      'APP_ENV': 'testing',
      'DB_CONNECTION': 'sqlite',
      'DB_DATABASE': p.join(_base, 'app.sqlite'),
      'QUEUE_CONNECTION': 'database',
      'CACHE_STORE': 'file',
    })
    .withLogLevel(LogLevel.error)
    .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
    .withJobs([JobDefinition('mark', (_) => const _Mark())])
    .create();

/// `dartisan down` holds Horizon's workers, but for a supervisor with
/// `force` (Horizon's `SupervisorOptions::$force`).
void main() {
  late Application app;
  late Coordinator coordinator;

  setUp(() async {
    Directory(_base).createSync();
    coordinator = createStandardCoordinator()..register(HorizonService());
    app = downApp();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });
  tearDown(() async {
    await app.shutdown();
    coordinator.close();
    Directory(_base).deleteSync(recursive: true);
  });

  bool ran(String queue) => File(p.join(_base, 'ran-$queue')).existsSync();

  Future<void> until(bool Function() done, String what) async {
    final watch = Stopwatch()..start();
    while (!done()) {
      if (watch.elapsed > const Duration(seconds: 30)) {
        fail('timed out waiting for $what');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  test('while the application is down only a supervisor with force works, '
      'and the others go on once it is up', () async {
    await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
    await app.run(() async {
      await Queue.push(const _Mark(), queue: 'held');
      await Queue.push(const _Mark(), queue: 'forced');
    });
    final master = HorizonMaster(
      downApp,
      const HorizonConfig(
        heartbeat: Duration(milliseconds: 500),
        plans: [
          SupervisorPlan(
            name: SupervisorName('held'),
            queues: [QueueName('held')],
            sleep: Duration(milliseconds: 50),
          ),
          SupervisorPlan(
            name: SupervisorName('forced'),
            queues: [QueueName('forced')],
            sleep: Duration(milliseconds: 50),
            force: true,
          ),
        ],
      ),
      defaultConnection: 'main',
      driver: (connection) =>
          app.container.make<QueueManager>().connection(connection),
      logger: Logger(minimumLevel: LogLevel.error),
      coordinator: coordinator.listen(),
      store: LocalCoordinatorChannel(coordinator),
      failedJobs: app.container.make<QueueManager>().processor.failedJobs,
    );
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    await master.start();
    await until(() => ran('forced'), 'the job of the forced supervisor');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(ran('held'), isFalse, reason: 'the application is down');

    await app.maintenanceMode.deactivate();
    await until(() => ran('held'), 'the held job after `up`');
    await master.stop(timeout: const Duration(seconds: 20));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('config:show has force', () {
    const plan = SupervisorPlan(name: SupervisorName('a'), force: true);
    expect(plan.toMap()['force'], isTrue);
  });
}
