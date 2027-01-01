import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../../daravel/test/support/side_by_side.dart';

/// The workers' application: top-level, as the master's factory must be.
Application timersApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'memory',
        })
        .withLogLevel(LogLevel.critical)
        .create();

/// An application whose boot waits for something that never answers.
Application hungApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withProviders([_HungProvider()])
        .create();

/// An application that hangs while it boots, with a database session open.
Application hungOnSessionApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_CONNECTION': 'mysql'})
        .withDatabaseDriver('mysql', (_, _) => _SessionDriver())
        .withLogLevel(LogLevel.critical)
        .withProviders([_HungOnSessionProvider()])
        .create();

final class _HungOnSessionProvider extends ServiceProvider {
  @override
  void register(Container container) {}

  @override
  Future<void> boot(Container container) async {
    await container.make<DatabaseManager>().connection();
    await Completer<void>().future;
  }
}

/// A database on a server, with one session.
final class _SessionDriver implements SessionTerminatingDriver {
  @override
  String get name => 'mysql';

  @override
  SqlDialect get dialect => SqlDialect.mysql;

  @override
  bool get isConnected => true;

  @override
  Future<void> connect() async {}

  @override
  Future<void> close() async {}

  @override
  List<String> sessionIds() => const ['41'];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// An application that cannot be built.
Application brokenApp() => throw StateError('no such setting');

/// [timersApp] that cannot be built the first time: [marker] says so.
ApplicationFactory brokenOnce(String marker) => () {
  try {
    File(marker).createSync(exclusive: true);
  } on FileSystemException {
    return timersApp();
  }
  return brokenApp();
};

final class _HungProvider extends ServiceProvider {
  @override
  void register(Container container) {}

  @override
  Future<void> boot(Container container) => Completer<void>().future;
}

/// A queue whose sizes answer only once [hold] completes: an evaluation
/// slower than the balance cooldown.
final class _HeldDriver implements QueueDriver {
  Completer<void>? hold;
  int sizes = 0;
  int waits = 0;

  @override
  String get name => 'held';

  @override
  Future<int> size(String queue) async {
    sizes++;
    await hold?.future;
    return 1000;
  }

  @override
  Future<Duration?> oldestWait(String queue) async {
    waits++;
    return const Duration(minutes: 5);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A queue that cannot be reached.
final class _DownDriver implements QueueDriver {
  void Function()? asked;

  @override
  String get name => 'down';

  @override
  Future<int> size(String queue) async {
    asked?.call();
    throw const SocketException('Connection refused');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A signal store whose reads answer only once [hold] completes, and that
/// counts them.
final class _HeldStore implements CacheStore {
  final Map<String, Object?> values = {};
  Completer<void>? hold;

  /// Writes answer only once it completes.
  Completer<void>? holdWrites;
  bool down = false;
  int reads = 0;
  int writes = 0;

  @override
  StateScope get scope => StateScope.process;

  @override
  Future<Object?> get(String key) async {
    reads++;
    if (down) {
      throw const SocketException('Connection refused');
    }
    await hold?.future;
    return values[key];
  }

  @override
  Future<void> forever(String key, Object? value) async {
    writes++;
    await holdWrites?.future;
    values[key] = value;
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async =>
      values[key] = value;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A store that takes locks and fails to release them, and that fails to
/// keep a value for ever while [refuseKey].
final class _KeepsLocks implements CacheStore {
  final Map<String, Object?> values = {};
  bool refuseKey = false;

  @override
  StateScope get scope => StateScope.process;

  @override
  Future<Object?> get(String key) async => values[key];

  @override
  Future<void> forever(String key, Object? value) async {
    if (refuseKey) {
      throw const SocketException('Connection reset');
    }
    values[key] = value;
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async =>
      values[key] = value;

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async =>
      true;

  @override
  Future<bool> releaseLock(String name, String owner) =>
      throw const SocketException('Connection reset');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Counts the snapshots the master asks its store for; each answers only
/// once [hold] completes.
final class _CountingChannel implements CoordinatorChannel {
  int snapshots = 0;
  Completer<void>? hold;

  @override
  StateScope get scope => StateScope.process;

  @override
  bool get isRemote => false;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 1),
  }) async {
    if (op == 'snapshot') {
      snapshots++;
      await hold?.future;
    }
    return op == 'rates' ? '{"per_second":0,"avg_ms":null}' : null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The timers made while [watch] runs, as a process sees them: a live one
/// keeps it from ending.
final class _Timers {
  /// Those that will still fire.
  final Set<Timer> live = {};

  /// How many were cancelled after they had fired: kept for nothing.
  int cancelledLate = 0;

  R watch<R>(R Function() body) => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (_, parent, zone, duration, f) {
        late final _Watched timer;
        timer = _Watched(
          this,
          parent.createTimer(zone, duration, () {
            live.remove(timer);
            f();
          }),
        );
        live.add(timer);
        return timer;
      },
      createPeriodicTimer: (_, parent, zone, period, f) {
        late final _Watched timer;
        timer = _Watched(
          this,
          parent.createPeriodicTimer(zone, period, (_) => f(timer)),
        );
        live.add(timer);
        return timer;
      },
    ),
  );
}

final class _Watched implements Timer {
  _Watched(this.timers, this.inner);

  final _Timers timers;
  final Timer inner;

  @override
  bool get isActive => inner.isActive;

  @override
  int get tick => inner.tick;

  @override
  void cancel() {
    if (!inner.isActive) {
      timers.cancelledLate++;
    }
    timers.live.remove(this);
    inner.cancel();
  }
}

Future<void> until(bool Function() done, String what) async {
  final deadline = DateTime.now().add(const Duration(seconds: 30));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// What happens when the work of a periodic timer takes longer than its
/// period: a second run must not start beside the first (Review #148, #153).
void main() => sideBySide('the timers of a master', timers);

void timers(Cases cases) {
  final Cases(:test) = cases;
  test('a worker whose spawn throws leaves the pool: it would count as '
      'running for ever, and no resize would replace it', () async {
    final port = ReceivePort();
    addTearDown(port.close);
    final master = HorizonMaster(
      unsendable(port),
      const HorizonConfig(
        plans: [
          SupervisorPlan(
            name: SupervisorName('s'),
            queues: [QueueName('a')],
            minProcesses: 2,
            maxProcesses: 2,
          ),
        ],
        heartbeat: Duration(seconds: 1),
      ),
      driver: (_) => _HeldDriver(),
      logger: Logger(minimumLevel: LogLevel.critical),
      store: _CountingChannel(),
    );
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    await expectLater(master.start(), throwsA(anything));
    expect(master.workers('s'), isEmpty, reason: 'no worker without isolate');
  });

  test(
    'a worker that cannot be started in place of one that is gone is '
    'tried again: the pool does not stay short, and nothing is uncaught',
    () async {
      final port = ReceivePort();
      addTearDown(port.close);
      // What cannot be sent to an isolate, while there is some.
      final held = <Object>[];
      final log = StringBuffer();
      final master = HorizonMaster(
        endsHolding(held),
        const HorizonConfig(
          plans: [
            SupervisorPlan(
              name: SupervisorName('s'),
              queues: [QueueName('a')],
              maxProcesses: 1,
            ),
          ],
          heartbeat: Duration(seconds: 1),
        ),
        driver: (_) => _HeldDriver(),
        logger: Logger(minimumLevel: LogLevel.info, out: log, err: log),
        store: _CountingChannel(),
        crashDelay: (_) => const Duration(milliseconds: 100),
      );
      addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
      int started() => 'started on [a]'.allMatches('$log').length;
      await master.start();
      held.add(port);
      await until(
        () => 'could not start a worker'.allMatches('$log').length > 1,
        'two tries that failed',
      );
      final before = started();
      held.clear();
      await until(() => started() > before, 'a worker');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('an evaluation under way when the master stops asks the queue nothing '
      'more after it, and a second stop does not wait for it again', () async {
    final driver = _HeldDriver();
    final master = HorizonMaster(
      timersApp,
      const HorizonConfig(
        plans: [
          SupervisorPlan(
            name: SupervisorName('s'),
            queues: [QueueName('a')],
            balance: BalanceStrategy.auto,
            minProcesses: 1,
            maxProcesses: 1,
            balanceCooldown: Duration(milliseconds: 50),
            sleep: Duration(milliseconds: 50),
          ),
        ],
        heartbeat: Duration(seconds: 1),
      ),
      driver: (_) => driver,
      logger: Logger(minimumLevel: LogLevel.critical),
      store: _CountingChannel(),
    );
    await master.start();
    await until(() => master.workers('s').every((w) => w.ready), 'the worker');
    final hold = driver.hold = Completer<void>();
    final before = driver.sizes;
    await until(() => driver.sizes > before, 'an evaluation');
    await master.stop(timeout: const Duration(seconds: 1));
    final again = Stopwatch()..start();
    await master.stop(timeout: const Duration(seconds: 20));
    expect(again.elapsed, lessThan(const Duration(seconds: 1)));

    final waits = driver.waits;
    hold.complete();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(driver.waits, waits);
  });

  /// A plan of one worker, started and ready, whose signals are [signals].
  Future<HorizonMaster> running(
    CacheStore signals, {
    ApplicationFactory factory = timersApp,
  }) async {
    final master = HorizonMaster(
      factory,
      const HorizonConfig(
        plans: [
          SupervisorPlan(
            name: SupervisorName('s'),
            queues: [QueueName('a')],
            balance: BalanceStrategy.off,
            maxProcesses: 1,
            sleep: Duration(milliseconds: 50),
          ),
        ],
        heartbeat: Duration(milliseconds: 500),
      ),
      driver: (_) => _HeldDriver(),
      logger: Logger(minimumLevel: LogLevel.critical),
      store: _CountingChannel(),
      signals: CacheRepository(signals),
    );
    await master.start();
    await until(() => master.workers('s').every((w) => w.ready), 'the worker');
    return master;
  }

  test('a stop tells the workers at once, and ends, while the signal store '
      'does not answer', () async {
    final signals = _HeldStore();
    final master = await running(signals);
    final worker = master.workers('s').single;
    signals.holdWrites = Completer<void>();
    final watch = Stopwatch()..start();
    final stopping = master.stop(timeout: const Duration(seconds: 20));
    await worker.exited.timeout(const Duration(seconds: 5));
    await stopping.timeout(const Duration(seconds: 10));
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    expect(master.workers('s'), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('what a store or the queue never answered leaves no timer behind a '
      'stop: the process can end', () async {
    final timers = _Timers();
    final signals = _HeldStore();
    final driver = _HeldDriver();
    await timers.watch(() async {
      final master = HorizonMaster(
        timersApp,
        const HorizonConfig(
          plans: [
            SupervisorPlan(
              name: SupervisorName('s'),
              queues: [QueueName('a')],
              balance: BalanceStrategy.auto,
              minProcesses: 0,
              maxProcesses: 1,
              balanceCooldown: Duration(milliseconds: 50),
            ),
          ],
          heartbeat: Duration(seconds: 1),
        ),
        driver: (_) => driver,
        logger: Logger(minimumLevel: LogLevel.critical),
        store: _CountingChannel(),
        signals: CacheRepository(signals),
      );
      driver.hold = Completer<void>();
      await master.start();
      await until(() => driver.sizes > 0, 'an evaluation');
      signals
        ..hold = Completer<void>()
        ..holdWrites = Completer<void>();
      final reads = signals.reads;
      await until(() => signals.reads > reads, 'a poll');
      await master.stop(timeout: const Duration(seconds: 5));
    });
    expect(timers.live, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('the status is kept fresh while a stop waits for its workers: they '
      'are not counted as gone', () async {
    final signals = _HeldStore();
    final master = HorizonMaster(
      hungApp,
      const HorizonConfig(
        plans: [
          SupervisorPlan(
            name: SupervisorName('s'),
            queues: [QueueName('a')],
            balance: BalanceStrategy.off,
            maxProcesses: 1,
          ),
        ],
      ),
      driver: (_) => _HeldDriver(),
      logger: Logger(minimumLevel: LogLevel.critical),
      store: _CountingChannel(),
      signals: CacheRepository(signals),
    );
    await master.start();
    final stopping = master.stop(timeout: const Duration(seconds: 7));
    final asked = DateTime.now().millisecondsSinceEpoch;
    await Future<void>.delayed(const Duration(seconds: 6));
    final state = await HorizonSignals.status(
      CacheRepository(signals),
      'horizon',
    );
    expect(state['state'], 'inactive');
    expect((state['supervisors']! as Map)['s'], hasLength(1));
    expect(state['at'], greaterThan(asked + 3000));
    await stopping;
  }, timeout: const Timeout(Duration(minutes: 2)));

  HorizonMaster idle(
    CacheStore signals,
    CoordinatorChannel channel, [
    void Function()? onTerminate,
  ]) => HorizonMaster(
    timersApp,
    const HorizonConfig(
      plans: [
        SupervisorPlan(
          name: SupervisorName('s'),
          queues: [QueueName('a')],
          minProcesses: 0,
          maxProcesses: 1,
        ),
      ],
      heartbeat: Duration(seconds: 1),
    ),
    driver: (_) => _HeldDriver(),
    logger: Logger(minimumLevel: LogLevel.critical),
    store: channel,
    signals: CacheRepository(signals),
    onTerminate: onTerminate,
  );

  test('a write of the status that is never answered is given up before the '
      'status is that of a master that is gone', () async {
    final signals = _HeldStore();
    final store = CacheRepository(signals);
    final master = idle(signals, _CountingChannel());
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    await master.start();
    signals.holdWrites = Completer<void>();
    final writes = signals.writes;
    await until(() => signals.writes > writes, 'a write');
    signals.holdWrites = null;
    final hung = DateTime.now();
    var state = await HorizonSignals.status(store, 'horizon');
    final before = state['at'];
    while (state['at'] == before && state['state'] == 'running') {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      state = await HorizonSignals.status(store, 'horizon');
    }
    expect(state['state'], 'running');
    // With the very next interval, not the one after it: the status before
    // would run out in that moment.
    expect(
      DateTime.now().difference(hung),
      lessThan(const Duration(milliseconds: 7500)),
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a stop writes its last status also when the write before it is never '
      'answered', () async {
    final signals = _HeldStore();
    final master = idle(signals, _CountingChannel());
    await master.start();
    signals.holdWrites = Completer<void>();
    final writes = signals.writes;
    await until(() => signals.writes > writes, 'a write');
    signals.holdWrites = null;
    await master.stop(timeout: const Duration(seconds: 5));
    final state = await HorizonSignals.status(
      CacheRepository(signals),
      'horizon',
    );
    expect(state['state'], 'inactive');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('the status of a master that is gone lists no workers', () async {
    final store = CacheRepository(MemoryStore());
    Future<Map<String, Object?>> aged(int ms, String state) async {
      await HorizonSignals.publishStatus(store, 'horizon', {
        'state': state,
        'at': DateTime.now().millisecondsSinceEpoch - ms,
        'supervisors': {
          'web': [
            {'name': 'w1', 'busy': false},
          ],
        },
      });
      return HorizonSignals.status(store, 'horizon');
    }

    final gone = await aged(16000, 'running');
    expect(gone['state'], 'inactive');
    expect(gone['supervisors'], isEmpty);
    // One that stops says so itself, and its workers are still there.
    final stopping = await aged(1000, 'inactive');
    expect(stopping['supervisors'], hasLength(1));
  });

  test('a worker that was still being started when the stop came is told to '
      'stop too', () async {
    const plan = SupervisorPlan(
      name: SupervisorName('s'),
      queues: [QueueName('a')],
      balance: BalanceStrategy.auto,
      minProcesses: 0,
      maxProcesses: 1,
      balanceCooldown: Duration(hours: 1),
      sleep: Duration(milliseconds: 50),
    );
    HorizonMaster master() => HorizonMaster(
      timersApp,
      const HorizonConfig(plans: [plan], heartbeat: Duration(seconds: 1)),
      driver: (_) => _HeldDriver(),
      logger: Logger(minimumLevel: LogLevel.critical),
      store: _CountingChannel(),
    );
    final first = master();
    await first.start();
    final scaling = first.balance(plan);
    await until(() => first.workers('s').isNotEmpty, 'the spawn under way');
    final worker = first.workers('s').single;
    final watch = Stopwatch()..start();
    await first.stop(timeout: const Duration(seconds: 20));
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    await scaling;
    await worker.exited.timeout(const Duration(seconds: 1));

    // Its isolate is there, and has not said yet where it takes commands.
    final third = master();
    await third.start();
    await third.balance(plan);
    watch.reset();
    await third.stop(timeout: const Duration(seconds: 20));
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));

    // With no time at all: the deadline passes before the isolate is there.
    final second = master();
    await second.start();
    final scalingToo = second.balance(plan);
    await until(() => second.workers('s').isNotEmpty, 'the spawn under way');
    final late = second.workers('s').single;
    await second.stop(timeout: Duration.zero);
    await scalingToo;
    await late.exited.timeout(const Duration(seconds: 1));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a stop while the master starts ends the start: no timer is left, and '
      'no other supervisor begins', () async {
    SupervisorPlan plan(String name) => SupervisorPlan(
      name: SupervisorName(name),
      queues: const [QueueName('a')],
      balance: BalanceStrategy.auto,
      minProcesses: 1,
      maxProcesses: 1,
    );
    final timers = _Timers();
    final signals = _HeldStore();
    late HorizonMaster master;
    await timers.watch(() async {
      master = HorizonMaster(
        timersApp,
        HorizonConfig(
          plans: [plan('one'), plan('two')],
          heartbeat: const Duration(seconds: 1),
          memoryLimit: 100000,
        ),
        driver: (_) => _HeldDriver(),
        logger: Logger(minimumLevel: LogLevel.critical),
        store: _CountingChannel(),
        signals: CacheRepository(signals),
      );
      final starting = master.start();
      await until(() => master.workers('one').isNotEmpty, 'the first spawn');
      await master.stop(timeout: const Duration(seconds: 5));
      await starting;
    });
    expect(timers.live, isEmpty);
    expect(master.workers('two'), isEmpty);
    expect(jsonDecode('${signals.values.values.single}'), {
      'state': 'inactive',
      'at': isA<int>(),
      'supervisors': {'one': isEmpty},
    });
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a supervisor paused while it grows grows no further', () async {
    const plan = SupervisorPlan(
      name: SupervisorName('s'),
      queues: [QueueName('a')],
      balance: BalanceStrategy.auto,
      minProcesses: 1,
      maxProcesses: 4,
      balanceMaxShift: 4,
      balanceCooldown: Duration(hours: 1),
      sleep: Duration(milliseconds: 50),
    );
    final master = HorizonMaster(
      timersApp,
      const HorizonConfig(plans: [plan], heartbeat: Duration(seconds: 1)),
      driver: (_) => _HeldDriver(),
      logger: Logger(minimumLevel: LogLevel.critical),
      store: _CountingChannel(),
    );
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    await master.start();
    final scaling = master.balance(plan);
    // At once: a spawn takes a few milliseconds.
    while (master.workers('s').length < 2) {
      await Future<void>.delayed(Duration.zero);
    }
    master.pauseSupervisor('s');
    await scaling;
    expect(master.workers('s'), hasLength(2));
    master.resumeSupervisor('s');
    await master.balance(plan);
    expect(master.workers('s'), hasLength(4));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a fixed supervisor paused before it starts has all its workers, each '
      'on its queue', () async {
    final master = HorizonMaster(
      timersApp,
      const HorizonConfig(
        plans: [
          SupervisorPlan(
            name: SupervisorName('s'),
            queues: [QueueName('a'), QueueName('b')],
            balance: BalanceStrategy.simple,
            minProcesses: 1,
            maxProcesses: 2,
          ),
        ],
        heartbeat: Duration(seconds: 1),
      ),
      driver: (_) => _HeldDriver(),
      logger: Logger(minimumLevel: LogLevel.critical),
      store: _CountingChannel(),
    );
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    master.pause();
    await master.start();
    master.resume();
    expect([for (final w in master.workers('s')) w.queues], ['a', 'b']);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a pool of workers that cannot run is not filled over and over while '
      'it starts: a vacancy that waits for its delay is taken', () async {
    final log = StringBuffer();
    final master = HorizonMaster(
      brokenApp,
      const HorizonConfig(
        plans: [
          SupervisorPlan(
            name: SupervisorName('s'),
            queues: [QueueName('a')],
            balance: BalanceStrategy.off,
            maxProcesses: 4,
          ),
        ],
        heartbeat: Duration(seconds: 1),
      ),
      driver: (_) => _HeldDriver(),
      logger: Logger(minimumLevel: LogLevel.info, out: log, err: log),
      store: _CountingChannel(),
      crashDelay: (_) => const Duration(seconds: 5),
    );
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    unawaited(master.start());
    await Future<void>.delayed(const Duration(seconds: 3));
    expect('started on [a]'.allMatches('$log').length, 4);
    // Each vacancy is filled after its delay.
    await until(
      () => 'started on [a]'.allMatches('$log').length >= 8,
      'the workers in their place',
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a worker that fails before its queues are shared out is replaced by '
      'one on the queues nobody has', () async {
    final folder = Directory.systemTemp.createTempSync('horizon_once');
    addTearDown(() => folder.deleteSync(recursive: true));
    final log = StringBuffer();
    final sizes = Completer<void>();
    final master = HorizonMaster(
      brokenOnce('${folder.path}/failed'),
      const HorizonConfig(
        plans: [
          SupervisorPlan(
            name: SupervisorName('s'),
            queues: [QueueName('a'), QueueName('b')],
            balance: BalanceStrategy.simple,
            minProcesses: 2,
            maxProcesses: 2,
          ),
        ],
        heartbeat: Duration(seconds: 1),
      ),
      driver: (_) => _HeldDriver()..hold = sizes,
      logger: Logger(minimumLevel: LogLevel.info, out: log, err: log),
      store: _CountingChannel(),
      crashDelay: (_) => const Duration(seconds: 2),
    );
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    final started = master.start();
    await until(() => '$log'.contains('could not run'), 'the one that failed');
    expect(master.workers('s'), hasLength(1));
    sizes.complete();
    await started;
    await until(() => master.workers('s').length == 2, 'the one in its place');
    expect([for (final w in master.workers('s')) w.queues]..sort(), ['a', 'b']);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a vacancy that an evaluation filled is not filled again when its '
      'delay is over', () async {
    final log = StringBuffer();
    late HorizonMaster master;
    const plan = SupervisorPlan(
      name: SupervisorName('s'),
      queues: [QueueName('a')],
      maxProcesses: 1,
      balanceCooldown: Duration(minutes: 5),
    );
    var crashes = 0;
    master = HorizonMaster(
      brokenApp,
      const HorizonConfig(plans: [plan], heartbeat: Duration(seconds: 1)),
      driver: (_) => _HeldDriver(),
      logger: Logger(minimumLevel: LogLevel.info, out: log, err: log),
      store: _CountingChannel(),
      crashDelay: (_) {
        if (++crashes > 1) {
          return const Duration(minutes: 1);
        }
        scheduleMicrotask(() => unawaited(master.balance(plan)));
        return const Duration(seconds: 3);
      },
    );
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    await master.start();
    await until(() => crashes == 2, 'the second one gone too');
    await Future<void>.delayed(const Duration(seconds: 4));
    expect('started on [a]'.allMatches('$log').length, 2);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a timer that started another worker is not kept', () async {
    final timers = _Timers();
    await timers.watch(() async {
      final log = StringBuffer();
      final master = HorizonMaster(
        brokenApp,
        const HorizonConfig(
          plans: [
            SupervisorPlan(
              name: SupervisorName('s'),
              queues: [QueueName('a')],
              balance: BalanceStrategy.off,
              maxProcesses: 1,
            ),
          ],
          heartbeat: Duration(seconds: 1),
        ),
        driver: (_) => _HeldDriver(),
        logger: Logger(minimumLevel: LogLevel.info, out: log, err: log),
        store: _CountingChannel(),
        crashDelay: (_) => const Duration(milliseconds: 20),
      );
      await master.start();
      await until(
        () => 'started on [a]'.allMatches('$log').length > 3,
        'three workers in place of others',
      );
      await master.stop(timeout: const Duration(seconds: 5));
    });
    expect(timers.cancelledLate, 0);
    expect(timers.live, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a master whose start fails keeps no worker of the plans it had '
      'started', () async {
    final driver = _DownDriver();
    final master = HorizonMaster(
      timersApp,
      const HorizonConfig(
        plans: [
          SupervisorPlan(
            name: SupervisorName('s'),
            queues: [QueueName('a')],
            balance: BalanceStrategy.off,
            minProcesses: 2,
            maxProcesses: 2,
            sleep: Duration(milliseconds: 50),
          ),
        ],
        heartbeat: Duration(seconds: 1),
      ),
      driver: (_) => driver,
      logger: Logger(minimumLevel: LogLevel.critical),
      store: _CountingChannel(),
    );
    final started = <HorizonWorker>[];
    driver.asked = () => started.addAll(master.workers('s'));
    await expectLater(master.start(), throwsA(isA<SocketException>()));
    expect(started, hasLength(2));
    await Future.wait([for (final w in started) w.exited])
        .timeout(const Duration(seconds: 10));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('an evaluation the queue never answers is given up: the next one '
      'asks again', () async {
    final driver = _HeldDriver();
    final log = StringBuffer();
    final master = HorizonMaster(
      timersApp,
      const HorizonConfig(
        plans: [
          SupervisorPlan(
            name: SupervisorName('s'),
            queues: [QueueName('a')],
            balance: BalanceStrategy.auto,
            minProcesses: 0,
            maxProcesses: 1,
            balanceCooldown: Duration(milliseconds: 50),
            sleep: Duration(milliseconds: 50),
          ),
        ],
        heartbeat: Duration(seconds: 1),
      ),
      driver: (_) => driver,
      logger: Logger(minimumLevel: LogLevel.warning, out: log, err: log),
      store: _CountingChannel(),
    )..answerTimeout = const Duration(milliseconds: 500);
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    driver.hold = Completer<void>();
    await master.start();
    await until(() => driver.sizes == 1, 'an evaluation');
    // The queue answers again, though never what it was asked before.
    driver.hold = null;
    await until(() => master.workers('s').isNotEmpty, 'a worker');
    expect('$log', contains('could not balance [s]'));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a balance slower than its cooldown does not overlap the next one: '
      'the pool never grows past maxProcesses', () async {
    final driver = _HeldDriver();
    const plan = SupervisorPlan(
      name: SupervisorName('s'),
      queues: [QueueName('a')],
      balance: BalanceStrategy.auto,
      minProcesses: 1,
      maxProcesses: 4,
      balanceMaxShift: 4,
      balanceCooldown: Duration(milliseconds: 50),
      sleep: Duration(milliseconds: 50),
    );
    final master = HorizonMaster(
      timersApp,
      const HorizonConfig(plans: [plan], heartbeat: Duration(seconds: 1)),
      driver: (_) => driver,
      logger: Logger(minimumLevel: LogLevel.critical),
      store: _CountingChannel(),
    );
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    // The first evaluation, at start, is let through.
    await master.start();
    // Then every evaluation waits on the queue for several cooldowns.
    driver.hold = Completer<void>();
    final before = driver.sizes;
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(
      driver.sizes - before,
      1,
      reason: 'one evaluation at a time, however many cooldowns pass',
    );
    driver.hold!.complete();
    driver.hold = null;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await until(
      () => master.workers('s').every((w) => w.ready),
      'the workers ready',
    );
    expect(
      master.workers('s').where((w) => !w.stopping),
      hasLength(lessThanOrEqualTo(4)),
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('two evaluations resizing at once never spawn past the target: the '
      'live workers are counted again on each spawn', () async {
    final driver = _HeldDriver();
    const plan = SupervisorPlan(
      name: SupervisorName('s'),
      queues: [QueueName('a')],
      balance: BalanceStrategy.auto,
      minProcesses: 1,
      maxProcesses: 4,
      balanceMaxShift: 4,
      // No periodic evaluation during the test: only the two below.
      balanceCooldown: Duration(hours: 1),
      sleep: Duration(milliseconds: 50),
    );
    final master = HorizonMaster(
      timersApp,
      const HorizonConfig(plans: [plan], heartbeat: Duration(seconds: 1)),
      driver: (_) => driver,
      logger: Logger(minimumLevel: LogLevel.critical),
      store: _CountingChannel(),
    );
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    await master.start();
    expect(master.workers('s'), hasLength(1));
    // Both read the queue (held), so both decide from one worker.
    driver.hold = Completer<void>();
    final both = Future.wait([master.balance(plan), master.balance(plan)]);
    await until(() => driver.sizes >= 2, 'both evaluations reading');
    driver.hold!.complete();
    driver.hold = null;
    await both;
    expect(
      master.workers('s').where((w) => !w.stopping),
      hasLength(4),
      reason: 'the target, not more',
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a paused supervisor is not scaled: its queue grows because nobody '
      'works it, and more workers would not either', () async {
    const plan = SupervisorPlan(
      name: SupervisorName('s'),
      queues: [QueueName('a')],
      balance: BalanceStrategy.auto,
      minProcesses: 1,
      maxProcesses: 3,
      balanceMaxShift: 3,
      // No periodic evaluation during the test: only those below.
      balanceCooldown: Duration(hours: 1),
      sleep: Duration(milliseconds: 50),
    );
    final master = HorizonMaster(
      timersApp,
      const HorizonConfig(plans: [plan], heartbeat: Duration(seconds: 1)),
      driver: (_) => _HeldDriver(),
      logger: Logger(minimumLevel: LogLevel.critical),
      store: _CountingChannel(),
    );
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    await master.start();
    master.pause();
    await master.balance(plan);
    expect(master.workers('s'), hasLength(1), reason: 'horizon:pause');
    master
      ..pauseSupervisor('s')
      ..resume();
    await master.balance(plan);
    expect(master.workers('s'), hasLength(1), reason: 'pause-supervisor');
    master.resumeSupervisor('s');
    await master.balance(plan);
    expect(master.workers('s'), hasLength(3), reason: 'works again');
  }, timeout: const Timeout(Duration(minutes: 2)));

  /// Returns once the clock shows another moment than now: that of Windows
  /// stands still between its ticks.
  Future<void> nextTick() async {
    final now = DateTime.now().microsecondsSinceEpoch;
    while (DateTime.now().microsecondsSinceEpoch <= now) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test('a master that cannot read the signals at its start does not obey the '
      'command that stopped the one before it', () async {
    final signals = _HeldStore();
    final repository = CacheRepository(signals);
    await HorizonSignals.send(repository, 'horizon', 'terminate');
    final channel = _CountingChannel();
    var terminated = false;
    final master = idle(signals, channel, () => terminated = true);
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    signals.down = true;
    await master.start();
    signals.down = false;
    final reads = signals.reads;
    await until(() => signals.reads > reads + 1, 'two polls');
    expect(terminated, isFalse);
    // Later ones are its own.
    await HorizonSignals.send(repository, 'horizon', 'snapshot');
    await until(() => channel.snapshots == 1, 'the snapshot');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a command sent while the master could not read the signals yet is '
      'done once it can', () async {
    final signals = _HeldStore();
    final repository = CacheRepository(signals);
    final channel = _CountingChannel();
    final master = idle(signals, channel);
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    signals.down = true;
    await master.start();
    signals.down = false;
    await nextTick();
    await HorizonSignals.send(repository, 'horizon', 'snapshot');
    await until(() => channel.snapshots == 1, 'the snapshot');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a command sent while the master starts is done, though its first '
      'reading of the signals already gives it', () async {
    final signals = _HeldStore()..hold = Completer<void>();
    final repository = CacheRepository(MemoryStore());
    final channel = _CountingChannel();
    final master = idle(signals, channel);
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    final starting = master.start();
    await nextTick();
    await HorizonSignals.send(repository, 'horizon', 'snapshot');
    for (final key in ['command', 'commands']) {
      await signals.forever(
        'horizon:horizon:$key',
        (await repository.store.get('horizon:horizon:$key'))!,
      );
    }
    signals.hold!.complete();
    signals.hold = null;
    await starting;
    await until(() => channel.snapshots == 1, 'the snapshot');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a terminate of the very moment of the start is one of before it: a '
      'master does not stop itself for that of its predecessor', () async {
    final signals = _HeldStore();
    var terminated = false;
    final master = idle(signals, _CountingChannel(), () => terminated = true);
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    // Where the clock has ticks, the start falls in the same one.
    await nextTick();
    final at = DateTime.now().microsecondsSinceEpoch;
    unawaited(signals.forever(HorizonSignals.key('horizon'), 'terminate|$at'));
    signals.down = true;
    await master.start();
    signals.down = false;
    final reads = signals.reads;
    await until(() => signals.reads > reads + 1, 'two polls');
    expect(terminated, isFalse);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a command from a machine whose clock is ahead, sent before the start, '
      'is not one of the new master', () async {
    final signals = _HeldStore();
    var terminated = false;
    final ahead = DateTime.now()
        .add(const Duration(minutes: 3))
        .microsecondsSinceEpoch;
    await signals.forever(HorizonSignals.key('horizon'), 'terminate|$ahead');
    final master = idle(signals, _CountingChannel(), () => terminated = true);
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    signals.down = true;
    await master.start();
    signals.down = false;
    final reads = signals.reads;
    await until(() => signals.reads > reads + 1, 'two polls');
    expect(terminated, isFalse);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('workers whose application cannot be built are replaced after the '
      'delay of a crash, not one after the other, and the error is '
      'logged', () async {
    final log = StringBuffer();
    final master = HorizonMaster(
      brokenApp,
      const HorizonConfig(
        plans: [
          SupervisorPlan(
            name: SupervisorName('s'),
            queues: [QueueName('a')],
            balance: BalanceStrategy.off,
            maxProcesses: 1,
          ),
        ],
      ),
      driver: (_) => _HeldDriver(),
      logger: Logger(minimumLevel: LogLevel.info, out: log, err: log),
      store: _CountingChannel(),
      crashDelay: (_) => const Duration(seconds: 30),
    );
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    await master.start();
    await until(() => master.workers('s').isEmpty, 'the worker gone');
    await Future<void>.delayed(const Duration(seconds: 1));
    expect('started on ['.allMatches('$log'), hasLength(1));
    expect('$log', contains('no such setting'));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a worker whose application hangs while it boots is killed and '
      'replaced', () async {
    final events = <(String, Map<String, Object?>)>[];
    final master = HorizonMaster(
      hungApp,
      const HorizonConfig(
        plans: [
          SupervisorPlan(
            name: SupervisorName('s'),
            queues: [QueueName('a')],
            balance: BalanceStrategy.off,
            maxProcesses: 1,
          ),
        ],
        heartbeat: Duration(milliseconds: 250),
      ),
      driver: (_) => _HeldDriver(),
      logger: Logger(minimumLevel: LogLevel.critical),
      store: _CountingChannel(),
      crashDelay: (_) => const Duration(milliseconds: 50),
      onEvent: (event, data) => events.add((event, data)),
    )..bootTimeout = const Duration(seconds: 2);
    addTearDown(() => master.stop(timeout: Duration.zero));
    await master.start();
    final first = master.workers('s').single;
    await until(
      () => master.workers('s').any((w) => w.name != first.name),
      'another worker',
    );
    expect(
      [
        for (final (event, data) in events)
          if (event == 'WorkerKilled') data['reason'],
      ],
      ['boot'],
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('the sessions a worker opened while it boots are ended when it is '
      'killed for that', () async {
    final ended = <(String, String)>[];
    final events = <(String, Map<String, Object?>)>[];
    final master = HorizonMaster(
      hungOnSessionApp,
      const HorizonConfig(
        plans: [
          SupervisorPlan(
            name: SupervisorName('s'),
            queues: [QueueName('a')],
            balance: BalanceStrategy.off,
            maxProcesses: 1,
          ),
        ],
        heartbeat: Duration(milliseconds: 250),
      ),
      driver: (_) => _HeldDriver(),
      logger: Logger(minimumLevel: LogLevel.critical),
      store: _CountingChannel(),
      crashDelay: (_) => const Duration(seconds: 30),
      terminateSession: (connection, id) async {
        ended.add((connection, id));
        return true;
      },
      onEvent: (event, data) => events.add((event, data)),
    )..bootTimeout = const Duration(seconds: 3);
    addTearDown(() => master.stop(timeout: Duration.zero));
    await master.start();
    final worker = master.workers('s').single;
    await until(() => events.any((e) => e.$1 == 'WorkerKilled'), 'the kill');
    expect(worker.ready, isFalse);
    final killed = events.firstWhere((e) => e.$1 == 'WorkerKilled').$2;
    expect(killed['reason'], 'boot');
    expect(ended, [('mysql', '41')]);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a poll of the signals that is never answered is given up: a later '
      'command is read', () async {
    final signals = _HeldStore();
    final channel = _CountingChannel();
    final master = idle(signals, channel)
      ..answerTimeout = const Duration(milliseconds: 500);
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    await master.start();
    signals.hold = Completer<void>();
    final reads = signals.reads;
    await until(() => signals.reads > reads, 'a poll');
    signals.hold = null;
    await HorizonSignals.send(CacheRepository(signals), 'horizon', 'snapshot');
    await until(() => channel.snapshots == 1, 'the snapshot');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('two snapshot commands read together run one after the other', () async {
    final signals = MemoryStore();
    final repository = CacheRepository(signals);
    final channel = _CountingChannel()..hold = Completer<void>();
    final master = idle(signals, channel);
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    await master.start();
    await HorizonSignals.send(repository, 'horizon', 'snapshot');
    await HorizonSignals.send(repository, 'horizon', 'snapshot');
    await until(() => channel.snapshots == 1, 'the first snapshot');
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(channel.snapshots, 1, reason: 'the first is under way');
    channel.hold!.complete();
    await until(() => channel.snapshots == 2, 'the second snapshot');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a command is later than one a command line of an earlier version sent '
      'from a machine whose clock is ahead', () async {
    final store = CacheRepository(MemoryStore());
    final ahead = DateTime.now()
        .add(const Duration(minutes: 3))
        .microsecondsSinceEpoch;
    await store.store.forever(HorizonSignals.key('horizon'), 'pause|$ahead');
    await HorizonSignals.send(store, 'horizon', 'continue');
    expect(
      [
        for (final (command, _) in await HorizonSignals.readSince(
          store,
          'horizon',
          ahead,
        ))
          command,
      ],
      ['continue'],
    );
  });

  test('a command that could not be sent does not come along with the next '
      'one', () async {
    final signals = _KeepsLocks()..refuseKey = true;
    final store = CacheRepository(signals);
    await expectLater(
      HorizonSignals.send(store, 'horizon', 'terminate'),
      throwsA(isA<SocketException>()),
    );
    signals.refuseKey = false;
    await HorizonSignals.send(store, 'horizon', 'snapshot');
    final commands = await HorizonSignals.readSince(store, 'horizon', 0);
    expect([for (final (command, _) in commands) command], ['snapshot']);
  });

  test('a command whose lock cannot be given back is sent once', () async {
    final store = CacheRepository(_KeepsLocks());
    await HorizonSignals.send(store, 'horizon', 'snapshot');
    expect(await HorizonSignals.readSince(store, 'horizon', 0), hasLength(1));
  });

  test('a poll slower than its second does not run a command twice', () async {
    final signals = _HeldStore();
    final channel = _CountingChannel();
    final master = HorizonMaster(
      timersApp,
      const HorizonConfig(
        plans: [
          SupervisorPlan(
            name: SupervisorName('s'),
            queues: [QueueName('a')],
            minProcesses: 0,
            maxProcesses: 1,
          ),
        ],
        heartbeat: Duration(seconds: 1),
      ),
      driver: (_) => _HeldDriver(),
      logger: Logger(minimumLevel: LogLevel.critical),
      store: channel,
      signals: CacheRepository(signals),
    );
    addTearDown(() => master.stop(timeout: const Duration(seconds: 20)));
    await master.start();
    // Reads now wait for several poll periods.
    signals.hold = Completer<void>();
    await HorizonSignals.send(CacheRepository(signals), 'horizon', 'snapshot');
    final readsBefore = signals.reads;
    await Future<void>.delayed(const Duration(milliseconds: 3500));
    expect(signals.reads - readsBefore, 1, reason: 'one poll at a time');
    signals.hold!.complete();
    signals.hold = null;
    await until(() => channel.snapshots > 0, 'the snapshot');
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(channel.snapshots, 1, reason: 'the command ran once');
  }, timeout: const Timeout(Duration(minutes: 2)));
}

/// A factory the worker isolate cannot receive (it holds a port): its spawn
/// throws.
ApplicationFactory unsendable(ReceivePort port) => () {
  port.hashCode;
  return timersApp();
};

/// A factory whose workers end at once, so that each is replaced; it cannot
/// be sent to an isolate while [held] holds something that cannot.
ApplicationFactory endsHolding(List<Object> held) =>
    () => throw StateError('no application ${held.length}');
