import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _Ping extends Job {
  const _Ping();
  static int handled = 0;

  @override
  String get jobName => 'ping';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async => handled++;
}

/// A store whose reads can fail.
final class _Shared implements CacheStore {
  final MemoryStore _inner = MemoryStore();
  bool broken = false;
  int looks = 0;

  /// Its server is not there, and it cannot be made without it.
  bool unmade = false;
  int tries = 0;

  _Shared make() {
    tries++;
    return unmade ? throw const SocketException('no connection') : this;
  }

  /// The next read has its value at once and tells it only after this.
  Completer<void>? late;

  @override
  StateScope get scope => StateScope.cluster;
  @override
  Future<Object?> get(String key) async {
    looks++;
    if (broken) {
      throw const SocketException('the store is gone');
    }
    final value = await _inner.get(key);
    final late = this.late;
    this.late = null;
    await late?.future;
    return value;
  }

  @override
  Future<void> forever(String key, Object? value) => _inner.forever(key, value);
  @override
  Future<bool> forget(String key) => _inner.forget(key);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A queue server that takes [high] to say that this queue is empty.
final class _Slow implements QueueDriver {
  _Slow(this._inner, this.high);

  final QueueDriver _inner;
  final Future<void> Function() high;

  @override
  Future<QueuedJob?> pop(String queue) async {
    if (queue == 'high') {
      await high();
    }
    return _inner.pop(queue);
  }

  @override
  String get name => _inner.name;
  @override
  StateScope get scope => _inner.scope;
  @override
  Future<void> delete(QueuedJob job) => _inner.delete(job);
  @override
  Future<void> release(QueuedJob job, Duration delay) =>
      _inner.release(job, delay);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// `dartisan down` holds the workers, as Laravel's `Worker::daemonShouldRun`
/// does: they went on working on the tables that the application was taken
/// down for.
void main() {
  late Directory base;
  late _Shared shared;
  final apps = <Application>[];

  setUp(() {
    _Ping.handled = 0;
    shared = _Shared();
    base = Directory.systemTemp.createTempSync('daravel_down_worker');
  });
  tearDown(() async {
    for (final app in apps) {
      await app.shutdown();
    }
    apps.clear();
    base.deleteSync(recursive: true);
  });

  Future<Application> boot([Map<String, String> env = const {}]) async {
    final app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'QUEUE_CONNECTION': 'memory',
          'CACHE_STORE': 'memory',
          'QUEUE_SIGNAL_STORE': 'memory',
          'QUEUE_UNIQUE_LOCK_STORE': 'memory',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': ':memory:',
          ...env,
        })
        .withCacheStore('shared', (_) => shared.make())
        .withJobs([JobDefinition('ping', (_) => const _Ping())])
        .create();
    apps.add(app);
    await app.boot();
    return app;
  }

  const cacheDriver = {
    'APP_MAINTENANCE_DRIVER': 'cache',
    'APP_MAINTENANCE_STORE': 'shared',
  };
  const quick = WorkerOptions(sleep: Duration(milliseconds: 20));

  /// Until [done], for at most ten seconds.
  Future<void> until(bool Function() done, String what) async {
    final watch = Stopwatch()..start();
    while (!done()) {
      if (watch.elapsed > const Duration(seconds: 10)) {
        fail('$what did not happen');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  for (final (driver, env) in [
    ('file', const <String, String>{}),
    ('cache', cacheDriver),
  ]) {
    test('a worker waits while the application is down ($driver), and goes '
        'on once it is up', () async {
      final app = await boot(env);
      await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
      final manager = app.container.make<QueueManager>();
      await manager.push(const _Ping());

      final worker = QueueWorker(manager);
      var ended = false;
      final run = worker.run(quick).whenComplete(() => ended = true);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(_Ping.handled, 0, reason: 'the application is down');
      expect(ended, isFalse, reason: 'it waits, it does not end');

      await app.maintenanceMode.deactivate();
      await until(() => _Ping.handled == 1, 'the job after `up`');
      worker.stop();
      expect(await run, 0);
    });

    test('a running worker notices `down` ($driver)', () async {
      final app = await boot(env);
      final manager = app.container.make<QueueManager>();
      final worker = QueueWorker(manager);
      final run = worker.run(quick);
      await manager.push(const _Ping());
      await until(() => _Ping.handled == 1, 'the first job');

      await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
      // The state of a store is read once a second at most.
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      await manager.push(const _Ping());
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(_Ping.handled, 1);
      worker.stop();
      await run;
    });
  }

  test('a worker that waited long for one queue asks again before the '
      'next', () async {
    final app = await boot();
    final manager = app.container.make<QueueManager>();
    await manager.push(const _Ping());
    final driver = _Slow(manager.connection(), () async {
      await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
      await Future<void>.delayed(const Duration(milliseconds: 1100));
    });
    final found = await QueueWorker(manager)
        .runNextJob(driver, const WorkerOptions(queues: ['high', 'default']));
    expect(_Ping.handled, 0);
    expect(found, isFalse);
  });

  test('a worker told to stop while it asks takes no job', () async {
    final app = await boot(cacheDriver);
    final manager = app.container.make<QueueManager>();
    await manager.push(const _Ping());
    final late = Completer<void>();
    manager.extend(
      'slow',
      () => _Slow(manager.connection('memory'), () async {
        shared.late = late;
        await Future<void>.delayed(const Duration(milliseconds: 1100));
      }),
    );
    final worker = QueueWorker(manager);
    final run = worker.run(
      const WorkerOptions(connection: 'slow', queues: ['high', 'default']),
    );
    await until(() => shared.looks == 2, 'the look before the second queue');
    worker.stop();
    late.complete();
    expect(await run, 0);
    expect(_Ping.handled, 0);
    expect(await manager.connection('memory').size('default'), 1);
  });

  test('a worker paused while it asks takes no job', () async {
    final app = await boot(cacheDriver);
    final manager = app.container.make<QueueManager>();
    await manager.push(const _Ping());
    final late = shared.late = Completer<void>();
    final worker = QueueWorker(manager);
    final found = worker.runNextJob(
      manager.connection(),
      const WorkerOptions(),
    );
    await until(() => shared.looks == 1, 'the look');
    worker.pause();
    late.complete();
    expect(await found, isFalse);
    expect(_Ping.handled, 0);

    worker.resume();
    expect(
      await worker.runNextJob(manager.connection(), const WorkerOptions()),
      isTrue,
    );
  });

  test('a worker told to stop while a queue answers asks nothing '
      'more', () async {
    final app = await boot(cacheDriver);
    final manager = app.container.make<QueueManager>();
    final worker = QueueWorker(manager);
    manager.extend(
      'slow',
      () => _Slow(manager.connection('memory'), () async {
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        worker.stop();
      }),
    );
    await worker.run(
      const WorkerOptions(connection: 'slow', queues: ['high', 'default']),
    );
    expect(shared.looks, 1);
  });

  test('--stop-when-empty ends while the application is down, and leaves the '
      'job', () async {
    final app = await boot();
    await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
    final manager = app.container.make<QueueManager>();
    await manager.push(const _Ping());
    await QueueWorker(manager).run(
      const WorkerOptions(
        sleep: Duration(milliseconds: 20),
        stopWhenEmpty: true,
      ),
    );
    expect(_Ping.handled, 0);
    expect(await manager.connection().size('default'), 1);
  });

  test('force takes jobs while the application is down', () async {
    final app = await boot();
    await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
    final manager = app.container.make<QueueManager>();
    await manager.push(const _Ping());
    await QueueWorker(manager).run(
      const WorkerOptions(
        sleep: Duration(milliseconds: 20),
        stopWhenEmpty: true,
        force: true,
      ),
    );
    expect(_Ping.handled, 1);
  });

  group("an application's own isDownForMaintenance that", () {
    late Application app;
    late MemoryHandler log;
    late FutureOr<bool> Function() look;
    late QueueWorker worker;
    late Future<int> run;
    var looks = 0;

    Future<void> start() async {
      app = await boot();
      final made = app.container.make<QueueManager>();
      log = MemoryHandler();
      looks = 0;
      final manager = QueueManager(
        config: made.config,
        registry: made.registry,
        events: made.events,
        container: made.container,
        processor: made.processor,
        lockStore: made.lockStore,
        isDownForMaintenance: () async {
          looks++;
          return look();
        },
      )..extend('memory', MemoryQueue.new);
      worker = QueueWorker(
        manager,
        logger: Logger(minimumLevel: LogLevel.error, handlers: [log]),
      );
      await manager.push(const _Ping());
      // The time that a look may take is a few milliseconds here.
      run = runZoned(
        () => worker.run(quick),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) =>
              parent.createTimer(
                zone,
                duration >= const Duration(seconds: 1)
                    ? const Duration(milliseconds: 20)
                    : duration,
                callback,
              ),
        ),
      );
      run.ignore();
    }

    Future<void> more() async {
      final now = looks;
      await until(() => looks > now + 3, 'further looks');
    }

    Future<void> end() async {
      worker.stop();
      expect(await run.timeout(const Duration(seconds: 5)), 0);
    }

    for (final (fails, failing) in <(String, FutureOr<bool> Function())>[
      ('throws', () => throw TimeoutException('the store is gone')),
      ('stalls', () => Completer<bool>().future),
    ]) {
      test('$fails at the first look makes the worker wait, with one line in '
          'the log', () async {
        look = failing;
        await start();
        await more();
        expect(_Ping.handled, 0);
        expect(log.records, hasLength(1));

        look = () => false;
        await until(() => _Ping.handled == 1, 'the job once it is known');
        await end();
      });

      test('$fails later leaves the worker as it was', () async {
        look = () => false;
        await start();
        await until(() => _Ping.handled == 1, 'the first job');
        look = failing;
        await more();
        await worker.manager.push(const _Ping());
        await until(() => _Ping.handled == 2, 'a job during the outage');

        look = () => true;
        await more();
        look = failing;
        await more();
        await worker.manager.push(const _Ping());
        await more();
        expect(_Ping.handled, 2, reason: 'an outage does not bring it up');
        expect(log.records, hasLength(1));
        await end();
      });
    }
    test('a forced look does not ask leaves what it said last', () async {
      look = () => true;
      await start();
      await more();
      await end();
      final driver = worker.manager.connection();
      Future<bool> runs({bool force = false}) =>
          worker.runNextJob(driver, WorkerOptions(force: force));
      expect(await runs(force: true), isTrue);
      look = () => throw StateError('the store is gone');
      await worker.manager.push(const _Ping());
      expect(await runs(), isFalse, reason: 'it may still be down');
      look = () => false;
      expect(await runs(), isTrue);
    });
  });

  test('a store that cannot be read keeps the state read last', () async {
    final app = await boot(cacheDriver);
    await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
    final manager = app.container.make<QueueManager>();
    await manager.push(const _Ping());
    final worker = QueueWorker(manager);
    final run = worker.run(quick);
    await until(() => shared.looks > 0, 'a look');
    shared.broken = true;
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(_Ping.handled, 0, reason: 'an outage does not bring it up');

    shared.broken = false;
    await app.maintenanceMode.deactivate();
    await until(() => _Ping.handled == 1, 'the job after `up`');
    shared.broken = true;
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    await manager.push(const _Ping());
    await until(() => _Ping.handled == 2, 'a job during the outage');
    worker.stop();
    await run;
  });

  test('a worker that starts while the store cannot be read waits', () async {
    final app = await boot(cacheDriver);
    shared.broken = true;
    final manager = app.container.make<QueueManager>();
    await manager.push(const _Ping());
    final worker = QueueWorker(manager);
    final run = worker.run(quick);
    await until(() => shared.looks > 2, 'three looks');
    expect(_Ping.handled, 0);

    shared.broken = false;
    await until(() => _Ping.handled == 1, 'the job once it is known');
    worker.stop();
    await run;
  });

  test('a worker that starts while the store cannot be made waits', () async {
    final app = await boot(cacheDriver);
    shared.unmade = true;
    final manager = app.container.make<QueueManager>();
    await manager.push(const _Ping());
    final worker = QueueWorker(manager);
    final run = worker.run(quick);
    final since = Stopwatch()..start();
    final before = shared.tries;
    await until(() => shared.tries > before + 1, 'two tries');
    // As often as it would be read.
    expect(since.elapsed, greaterThan(const Duration(milliseconds: 900)));
    expect(_Ping.handled, 0);

    shared.unmade = false;
    await until(() => _Ping.handled == 1, 'the job once it is known');
    worker.stop();
    await run;
  });

  test('an answer that comes late does not bring up what is down', () async {
    final app = await boot(cacheDriver);
    final isDown = app.container.make<QueueManager>().isDownForMaintenance!;
    final late = shared.late = Completer<void>();
    final answers = <bool>[];
    final first = isDown().then(answers.add);
    await until(() => shared.looks == 1, 'the first read');
    await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
    final second = isDown().then(answers.add);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    late.complete();
    await Future.wait([first, second]);
    answers.add(await isDown());
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    answers.add(await isDown());
    expect(answers.last, isTrue);
    expect(
      answers.skipWhile((down) => !down),
      everyElement(isTrue),
      reason: 'down, then up again: $answers',
    );
  });

  test('a read that never ends is given up, and what it says after that '
      'counts for nothing', () async {
    final app = await boot(cacheDriver);
    final manager = app.container.make<QueueManager>();
    await manager.push(const _Ping());
    Future<void> work() => QueueWorker(manager)
        .run(
          const WorkerOptions(
            sleep: Duration(milliseconds: 20),
            stopWhenEmpty: true,
          ),
        )
        .timeout(const Duration(seconds: 40));
    // It has read that the application is up, and does not say so.
    final late = shared.late = Completer<void>();
    await work();
    expect(_Ping.handled, 0, reason: 'nobody knows whether it is down');

    await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
    shared.broken = true;
    late.complete();
    await pumpEventQueue();
    await work();
    expect(_Ping.handled, 0, reason: 'it was up before `down`');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('all who ask at once share one read', () async {
    final app = await boot(cacheDriver);
    final isDown = app.container.make<QueueManager>().isDownForMaintenance!;
    expect(await Future.wait([for (var i = 0; i < 5; i++) isDown()]), [
      for (var i = 0; i < 5; i++) false,
    ]);
    expect(shared.looks, 1);
  });

  for (final broken in [false, true]) {
    test(
      'a store is asked once a second at most while '
      '${broken ? 'it cannot be read' : 'the application is down'}',
      () async {
        final app = await boot(cacheDriver);
        await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
        shared.broken = broken;
        final isDown = app.container.make<QueueManager>().isDownForMaintenance!;
        final watch = Stopwatch()..start();
        for (var i = 0; i < 50; i++) {
          expect(await isDown(), isTrue);
        }
        expect(shared.looks, inInclusiveRange(1, 1 + watch.elapsed.inSeconds));
      },
    );
  }

  test('a store is not asked for each job', () async {
    final app = await boot(cacheDriver);
    final manager = app.container.make<QueueManager>();
    for (var i = 0; i < 50; i++) {
      await manager.push(const _Ping());
    }
    final watch = Stopwatch()..start();
    await QueueWorker(manager).run(
      const WorkerOptions(
        sleep: Duration(milliseconds: 20),
        stopWhenEmpty: true,
      ),
    );
    expect(_Ping.handled, 50);
    expect(shared.looks, inInclusiveRange(1, 2 + watch.elapsed.inSeconds));
  });
}
