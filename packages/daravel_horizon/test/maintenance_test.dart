import 'dart:io';
import 'dart:math';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/commands.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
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
  Future<void> handle(JobContext ctx) async {
    // The jobs of these queues stay until the test has seen its workers.
    while (ctx.queue.startsWith('scaled') &&
        !File(p.join(_base, 'enough')).existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    File(p.join(_base, 'ran-${ctx.queue}')).writeAsStringSync('');
  }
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

/// The same with `withHorizon()`, which logs each evaluation of its plan.
Application wiredApp() => Application.configure(basePath: _base)
    .withEnv({
      'APP_ENV': 'testing',
      'DB_CONNECTION': 'sqlite',
      'DB_DATABASE': p.join(_base, 'app.sqlite'),
      'QUEUE_CONNECTION': 'database',
      'CACHE_STORE': 'file',
      'LOG_CHANNEL': 'single',
      'LOG_LEVEL': 'debug',
      'HORIZON_ALLOW_SQLITE': '1',
      'HORIZON_HEARTBEAT_MS': '500',
      'HORIZON_JOBS_PER_PROCESS': '1',
    })
    .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
    .withJobs([JobDefinition('mark', (_) => const _Mark())])
    .withHorizon(
      createApp: wiredApp,
      plans: const [
        SupervisorPlan(
          name: SupervisorName('scaled'),
          queues: [QueueName('scaled')],
          autoScalingStrategy: AutoScalingStrategy.size,
          maxProcesses: 3,
          balanceMaxShift: 3,
          balanceCooldown: Duration(milliseconds: 200),
          sleep: Duration(milliseconds: 50),
        ),
      ],
    )
    .create();

/// `dartisan <args>` of [wiredApp].
Future<int?> _dartisan(List<String> args) {
  final runner = CommandRunner<int>('dartisan', 'test')
    ..addCommand(DownCommand(createApp: wiredApp))
    ..addCommand(UpCommand(createApp: wiredApp));
  for (final factory in horizonCommands) {
    runner.addCommand(factory(wiredApp));
  }
  return runner.run(args);
}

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

  HorizonMaster masterOf(
    List<SupervisorPlan> plans, {
    required void Function(String name, Map<String, Object?> data) onEvent,
    Future<bool> Function()? isDown,
  }) {
    final queues = app.container.make<QueueManager>();
    final master = HorizonMaster(
      downApp,
      HorizonConfig(
        heartbeat: const Duration(milliseconds: 500),
        jobsPerProcess: 1,
        plans: plans,
      ),
      defaultConnection: 'main',
      driver: queues.connection,
      logger: Logger(minimumLevel: LogLevel.error),
      coordinator: coordinator.listen(),
      store: LocalCoordinatorChannel(coordinator),
      failedJobs: queues.processor.failedJobs,
      isDownForMaintenance: isDown ?? queues.isDownForMaintenance,
      onEvent: onEvent,
    );
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    return master;
  }

  SupervisorPlan scaled(String queue, {bool force = false}) => SupervisorPlan(
    name: SupervisorName(queue),
    queues: [QueueName(queue)],
    autoScalingStrategy: AutoScalingStrategy.size,
    maxProcesses: 3,
    balanceMaxShift: 3,
    balanceCooldown: const Duration(milliseconds: 200),
    sleep: const Duration(milliseconds: 50),
    force: force,
  );

  test('while the application is down only a supervisor with force works, '
      'and the others go on once it is up', () async {
    await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
    await app.run(() async {
      await Queue.push(const _Mark(), queue: 'held');
      for (var i = 0; i < 40; i++) {
        await Queue.push(const _Mark(), queue: 'scaled');
      }
      await Queue.push(const _Mark(), queue: 'forced');
    });
    var evaluated = 0;
    final master = masterOf(
      [
        const SupervisorPlan(
          name: SupervisorName('held'),
          queues: [QueueName('held')],
          balance: BalanceStrategy.off,
          sleep: Duration(milliseconds: 50),
        ),
        scaled('scaled'),
        const SupervisorPlan(
          name: SupervisorName('forced'),
          queues: [QueueName('forced')],
          sleep: Duration(milliseconds: 50),
          force: true,
        ),
      ],
      onEvent: (name, data) {
        if (name == 'SupervisorLooped' && data['plan'] == 'scaled') {
          evaluated++;
        }
      },
    );
    await master.start();
    await until(() => ran('forced'), 'the job of the forced supervisor');
    final before = evaluated;
    await until(() => evaluated >= before + 2, 'an evaluation from its start');
    expect(ran('held'), isFalse, reason: 'the application is down');
    int workers(String plan) =>
        ((master.status()['supervisors']! as Map)[plan] as List).length;
    expect(workers('scaled'), 1, reason: 'more would only wait');

    await app.maintenanceMode.deactivate();
    await until(() => ran('held'), 'the held job after `up`');
    await until(() => workers('scaled') > 1, 'more workers after `up`');
    File(p.join(_base, 'enough')).writeAsStringSync('');
    await until(() => ran('scaled'), 'a job of theirs');
    await master.stop(timeout: const Duration(seconds: 20));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a supervisor with force gets more workers while the application is '
      'down and the others do not', () async {
    await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
    var isKnown = false;
    final given = <Object?>[];
    final master = masterOf(
      [scaled('scaled'), scaled('scaled-forced', force: true)],
      onEvent: (name, data) {
        if (name != 'SupervisorLooped') {
          return;
        }
        isKnown |= data['plan'] == 'scaled' && data['reason'] == 'down';
        if (data['plan'] == 'scaled-forced') {
          given.add(data['after']);
        }
      },
    );
    await master.start();
    await until(() => isKnown, 'an evaluation that finds it down');
    await app.run(() async {
      for (var i = 0; i < 40; i++) {
        await Queue.push(const _Mark(), queue: 'scaled-forced');
      }
    });
    final before = given.length;
    // The first of them may have counted the jobs before they were there.
    await until(() => given.length >= before + 4, 'four evaluations');
    expect(given.last, 3);
    File(p.join(_base, 'enough')).writeAsStringSync('');
    await master.stop(timeout: const Duration(seconds: 20));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a look that fails does not bring it up: no more workers', () async {
    await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
    await app.run(() async {
      for (var i = 0; i < 40; i++) {
        await Queue.push(const _Mark(), queue: 'scaled');
      }
    });
    var looks = 0;
    final given = <Object?>[];
    final master = masterOf(
      [scaled('scaled')],
      isDown: () async =>
          looks++ == 0 || (throw const SocketException('no store')),
      onEvent: (name, data) {
        if (name == 'SupervisorLooped') {
          given.add(data['after']);
        }
      },
    );
    await master.start();
    await until(() => given.length >= 4, 'four evaluations');
    expect(looks, greaterThan(1));
    expect(given, everyElement(1));
    File(p.join(_base, 'enough')).writeAsStringSync('');
    await master.stop(timeout: const Duration(seconds: 20));
  }, timeout: const Timeout(Duration(minutes: 2)));

  /// How often the plan was looked at, and how many workers it got at most.
  (int, int) evaluations() {
    final logs = Directory(p.join(_base, 'storage', 'logs'));
    final text = !logs.existsSync()
        ? ''
        : [
            for (final file in logs.listSync().whereType<File>())
              file.readAsStringSync(),
          ].join();
    final given = [
      for (final match in RegExp(
        r'SupervisorLooped \{plan: scaled,.*? after: (\d+)',
      ).allMatches(text))
        int.parse(match[1]!),
    ];
    return (given.length, given.fold(0, max));
  }

  Future<Future<void> Function()> command() async {
    final running = _dartisan(['horizon']);
    return () async {
      expect(await _dartisan(['horizon:terminate']), 0);
      expect(await running, 0);
    };
  }

  Future<Future<void> Function()> embedded() async {
    final workers = EmbeddedWorkers(
      wiredApp,
      roles: const [],
      custom: const ['horizon'],
      logger: Logger(minimumLevel: LogLevel.error),
      coordinator: coordinator.listen(),
    );
    await workers.start();
    return () => workers.stop(timeout: const Duration(seconds: 20));
  }

  for (final (name, start) in [
    ('dartisan horizon', command),
    ('the embedded worker horizon', embedded),
  ]) {
    test('$name starts no more workers after `dartisan down`, until '
        '`dartisan up`', () async {
      expect(await _dartisan(['down']), 0);
      await app.run(() async {
        for (var i = 0; i < 40; i++) {
          await Queue.push(const _Mark(), queue: 'scaled');
        }
      });
      final stop = await start();
      try {
        await until(() => evaluations().$1 >= 3, 'three evaluations');
        expect(evaluations().$2, 1, reason: 'more would only wait');
        expect(ran('scaled'), isFalse);

        expect(await _dartisan(['up']), 0);
        await until(() => evaluations().$2 == 3, 'three workers after `up`');
      } finally {
        File(p.join(_base, 'enough')).writeAsStringSync('');
        await stop();
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }

  test('config:show has force', () {
    const plan = SupervisorPlan(name: SupervisorName('a'), force: true);
    expect(plan.toMap()['force'], isTrue);
  });
}
