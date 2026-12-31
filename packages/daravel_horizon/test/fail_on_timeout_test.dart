import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/commands.dart' show horizonWorkerLines;
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:test/test.dart';

final String _temp = '${Directory.systemTemp.path}${Platform.pathSeparator}';

/// The database of the current test: a top-level initializer runs again in
/// every worker isolate, so the path is kept in a file they all read.
final String _dbMarker = '${_temp}horizon_fot_db_$pid.txt';

String get dbPath {
  final marker = File(_dbMarker);
  return marker.existsSync()
      ? marker.readAsStringSync()
      : '${_temp}horizon_fot_$pid.sqlite';
}

/// What the jobs did, one line each: `start:<label>:<attempt>`,
/// `failed:<label>:<error type>`.
final String logPath = '${_temp}horizon_fot_log_$pid.txt';

List<String> logged() =>
    File(logPath).existsSync() ? File(logPath).readAsLinesSync() : const [];

void log(String line) =>
    File(logPath).writeAsStringSync('$line\n', mode: FileMode.append);

/// Blocks its isolate on attempt 1 (a synchronous loop: the worker's own
/// timer never fires, so only the master's kill ends it); later attempts
/// return at once.
final class Blocks extends Job {
  const Blocks(
    this.label, {
    this.failsOnTimeout = false,
    this.maxTries = 3,
    this.note = '',
    this.seconds,
  });

  factory Blocks.fromJson(Map<String, Object?> json) => Blocks(
    json['label']! as String,
    failsOnTimeout: json['fot'] == true,
    maxTries: (json['tries']! as num).toInt(),
    note: json['note'] as String? ?? '',
    seconds: (json['seconds'] as num?)?.toInt(),
  );

  final String label;
  final bool failsOnTimeout;
  final int maxTries;

  /// Data of the job's own, which must never reach the master.
  final String note;

  /// Its own timeout, for a plan without one.
  final int? seconds;

  @override
  String get jobName => 'blocks';

  @override
  Duration get timeout =>
      seconds == null ? super.timeout : Duration(seconds: seconds!);

  @override
  int get tries => maxTries;

  @override
  bool get failOnTimeout => failsOnTimeout;

  @override
  Map<String, Object?> toJson() => {
    'label': label,
    'fot': failsOnTimeout,
    'tries': maxTries,
    'note': note,
    'seconds': seconds,
  };

  @override
  Future<void> handle(JobContext ctx) async {
    log('start:$label:${ctx.attempt}');
    if (label == 'healthy') {
      return Future<void>.delayed(const Duration(seconds: 2));
    }
    if (label == 'short') {
      return Future<void>.delayed(const Duration(milliseconds: 300));
    }
    if (label == 'brief') {
      return Future<void>.delayed(const Duration(milliseconds: 1500));
    }
    if (label == 'late') {
      // Blocked past its timeout until the master has decided about it.
      final watch = Stopwatch()..start();
      while (!logged().contains('decided') &&
          watch.elapsed < const Duration(seconds: 20)) {
        sleep(const Duration(milliseconds: 10));
      }
      return;
    }
    if (label == 'every' || ctx.attempt == 1) {
      final watch = Stopwatch()..start();
      while (watch.elapsed < const Duration(seconds: 20)) {}
    }
  }

  @override
  Future<void> failed(Object error, StackTrace stackTrace) async =>
      log('failed:$label:${error.runtimeType}');
}

/// A value of the job's data the master must never see.
const String secretNote = 'job-data-marker-4f1c';

/// [inner] as a queue that cannot extend a reservation.
final class _HoldsNothing
    implements ReservingQueueDriver, AttemptReclaimableQueueDriver {
  _HoldsNothing(this.inner);

  final QueueDriver inner;

  @override
  String get name => inner.name;

  @override
  Duration get retryAfter => (inner as ReservingQueueDriver).retryAfter;

  @override
  Future<int> size(String queue) => inner.size(queue);

  @override
  Future<Duration?> oldestWait(String queue) => inner.oldestWait(queue);

  @override
  Future<bool> reclaimReservation(
    String queue,
    Object jobId, {
    required int attempts,
  }) => (inner as AttemptReclaimableQueueDriver).reclaimReservation(
    queue,
    jobId,
    attempts: attempts,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// [inner] as a queue that knows a reservation by the id of its job only,
/// and takes [slow] to say that it extended none.
final class _HoldsLate implements ExtendingQueueDriver, ReclaimableQueueDriver {
  _HoldsLate(this.inner, this.slow, this.reclaims);

  final QueueDriver inner;
  final Duration slow;
  final List<Object> reclaims;

  @override
  String get name => inner.name;

  @override
  Duration get retryAfter => (inner as ReservingQueueDriver).retryAfter;

  @override
  Future<int> size(String queue) => inner.size(queue);

  @override
  Future<Duration?> oldestWait(String queue) => inner.oldestWait(queue);

  @override
  Future<DateTime?> extend(QueuedJob job) =>
      Future<DateTime?>.delayed(slow, () => null);

  @override
  Future<bool> reclaim(String queue, Object jobId) async {
    reclaims.add(jobId);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The database queue [inner] where [first] happens just before the master's
/// question to hold a job reaches it. The master asks once it has decided to
/// kill the job's worker, and before it does.
final class _Before
    implements
        ExtendingQueueDriver,
        AttemptReclaimableQueueDriver,
        ReservationQueueDriver {
  _Before(this.inner, this.first);

  final DatabaseQueue inner;
  final FutureOr<void> Function(QueuedJob job) first;

  @override
  String get name => inner.name;

  @override
  Duration get retryAfter => inner.retryAfter;

  @override
  Future<int> size(String queue) => inner.size(queue);

  @override
  Future<Duration?> oldestWait(String queue) => inner.oldestWait(queue);

  @override
  Future<DateTime?> extend(QueuedJob job) async {
    await first(job);
    return inner.extend(job);
  }

  @override
  Future<ReservationState> reservationOf(QueuedJob job) =>
      inner.reservationOf(job);

  @override
  Future<bool> reclaimReservation(
    String queue,
    Object jobId, {
    required int attempts,
  }) => inner.reclaimReservation(queue, jobId, attempts: attempts);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A store of the signals that keeps what the master ever wrote.
final class _Written implements CacheStore {
  final MemoryStore inner = MemoryStore();
  final List<String> puts = [];

  @override
  StateScope get scope => inner.scope;

  @override
  Future<Object?> get(String key) => inner.get(key);

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) {
    puts.add(key);
    return inner.put(key, value, ttl: ttl);
  }

  @override
  Future<void> forever(String key, Object? value) => inner.forever(key, value);

  @override
  Future<bool> forget(String key) => inner.forget(key);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Application fotApp() => _fotApp('90s');

/// Workers whose queue gives a reserved job to another after 4 s.
Application shortRetryApp() => _fotApp('4s');

Application _fotApp(String retryAfter) =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': dbPath,
          'QUEUE_CONNECTION': 'database',
          'QUEUE_RETRY_AFTER': retryAfter,
          'CACHE_STORE': 'file',
        })
        .withLogLevel(LogLevel.error)
        .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
        .withJobs([JobDefinition('blocks', Blocks.fromJson)])
        .create();

/// What [until] prints when it times out, besides the jobs' log: set by
/// [main] to the master's log and the rows of `jobs` (#617), so a failure
/// tells a job left reserved from a worker that came late.
Future<String> Function() describe = () async => '';

Future<void> until(
  FutureOr<bool> Function() done,
  String what, {
  int seconds = 60,
}) async {
  final waited = Stopwatch()..start();
  final deadline = DateTime.now().add(Duration(seconds: seconds));
  while (!await done()) {
    if (DateTime.now().isAfter(deadline)) {
      // The master runs in this isolate: a wait well past [seconds] shows
      // the isolate was stalled, not only the workers.
      final ms = waited.elapsedMilliseconds;
      String state;
      try {
        state = await describe();
      } on Object catch (error) {
        state = 'the state could not be read: $error';
      }
      fail(
        'timed out waiting for $what: waited $ms ms of $seconds s '
        '(log: ${logged()})\n$state',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

/// Horizon's master decides, from the payload its killed worker reported,
/// whether a job blocked past its timeout fails, and marks it; the worker
/// that reserves it next fails it without running it (Laravel's timeout
/// handler: tries, maxExceptions, failOnTimeout). The master runs none of
/// the job's code.
void main() {
  late Application app;
  final events = <(String, Map<String, Object?>)>[];
  final masterLog = StringBuffer();
  var tests = 0;

  setUp(() async {
    events.clear();
    masterLog.clear();
    File(_dbMarker)
        .writeAsStringSync('${_temp}horizon_fot_${pid}_${++tests}.sqlite');
    for (final path in [dbPath, logPath]) {
      if (File(path).existsSync()) {
        File(path).deleteSync();
      }
    }
    app = fotApp();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });
  tearDown(() async {
    await app.shutdown();
    try {
      File(dbPath).deleteSync();
    } on FileSystemException {
      // A killed worker may still hold it.
    }
  });
  tearDownAll(() {
    for (final path in [_dbMarker, logPath]) {
      try {
        File(path).deleteSync();
      } on FileSystemException {
        // Already gone.
      }
    }
  });

  describe = () async {
    String rows;
    try {
      rows = (await app.run(
        () => DB.table('jobs').select([
          'id',
          'attempts',
          'reserved_at',
          'available_at',
        ]).get(),
      )).join('\n');
    } on Object catch (error) {
      rows = 'could not be read: $error';
    }
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final told = events.map((e) => '${e.$1} ${jsonEncode(e.$2)}').join('\n');
    return 'jobs at $now s (QUEUE_RETRY_AFTER 90 s):\n$rows\n'
        'events:\n$told\n'
        'master log:\n$masterLog';
  };

  late Coordinator coordinator;
  setUp(
    () => coordinator = createStandardCoordinator()..register(HorizonService()),
  );
  tearDown(() => coordinator.close());

  // When the master asked for its queue connection, and how long it takes
  // to decide whether a timed-out job fails.
  final asked = <DateTime>[];
  Future<void> Function()? beforeDeciding;

  // Holds the master's isolate up, when it asks for its queue connection to
  // judge a job (a busy process).
  void Function()? stall;
  setUp(() {
    asked.clear();
    beforeDeciding = null;
    stall = null;
  });

  HorizonMaster master({
    int? tries,
    Duration? timeout = const Duration(seconds: 2),
    Duration killGrace = const Duration(seconds: 1),
    Application? driverApp,
    ApplicationFactory factory = fotApp,
    QueueDriver Function(QueueDriver)? as,
    CacheStore? signals,
  }) {
    final queues = (driverApp ?? app).container.make<QueueManager>();
    return HorizonMaster(
      factory,
      HorizonConfig(
        plans: [
          SupervisorPlan(
            name: const SupervisorName('s'),
            queues: const [QueueName('a')],
            balance: BalanceStrategy.off,
            maxProcesses: 1,
            timeout: timeout,
            tries: tries,
            sleep: const Duration(milliseconds: 50),
          ),
        ],
        heartbeat: const Duration(milliseconds: 100),
        killGrace: killGrace,
      ),
      driver: (connection) {
        asked.add(DateTime.now());
        stall?.call();
        final driver = queues.connection(connection);
        return as?.call(driver) ?? driver;
      },
      logger: Logger(
        minimumLevel: LogLevel.debug,
        out: masterLog,
        err: masterLog,
      ),
      coordinator: coordinator.listen(),
      store: LocalCoordinatorChannel(coordinator),
      failedJobs: queues.processor.failedJobs,
      signals: signals == null ? queues.signalStore : CacheRepository(signals),
      failsAfterTimeout: (payload, attempts, {tries}) async {
        await beforeDeciding?.call();
        return queues.processor.failsAfterTimeout(
          payload,
          attempts,
          tries: tries,
        );
      },
      onEvent: (event, data) => events.add((event, data)),
      crashDelay: (_) => const Duration(milliseconds: 50),
    );
  }

  Future<List<Map<String, Object?>>> failedRows() =>
      app.run(() => DB.table('failed_jobs').get());
  Future<int> jobRows() =>
      app.run(() async => (await DB.table('jobs').get()).length);
  List<Map<String, Object?>> timedOut() => [
    for (final (event, data) in events)
      if (event == 'JobTimedOut') data,
  ];

  test('a failOnTimeout job killed past its timeout fails on its next '
      'reservation, without running again: TimeoutExceededException in '
      'failed_jobs, its failed() hook run by a worker', () async {
    await app.run(
      () => Queue.push(
        const Blocks('fot', failsOnTimeout: true, note: secretNote),
        queue: 'a',
      ),
    );
    final m = master();
    addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
    await m.start();
    await until(
      () async => (await failedRows()).isNotEmpty,
      'the job in failed_jobs',
    );
    final row = (await failedRows()).single;
    expect('${row['exception']}', contains('TimeoutExceededException: '));
    expect('${row['exception']}', contains('Blocks has timed out.'));
    await until(
      () => logged().contains('failed:fot:TimeoutExceededException'),
      'the failed() hook',
    );
    expect(await jobRows(), 0, reason: 'the job left the queue');
    expect(logged().where((l) => l.startsWith('start:')), [
      'start:fot:1',
    ], reason: 'never run again');
    expect(timedOut().single['fate'], 'will fail on next reservation');
    // The job's own data reaches none of what the master keeps, shows or
    // logs: it decides from the retry settings alone.
    final shown = <String, String>{
      'status': jsonEncode(m.status()),
      'stored status': jsonEncode(
        await HorizonSignals.status(
          app.container.make<QueueManager>().signalStore,
          'horizon',
        ),
      ),
      'horizon:list': horizonWorkerLines(m.status())
          .join(String.fromCharCode(10)),
      'events': events
          .map((e) => '${e.$1} ${jsonEncode(e.$2)}')
          .join(String.fromCharCode(10)),
      'master log': '$masterLog',
    };
    for (final MapEntry(:key, :value) in shown.entries) {
      expect(value, isNot(contains(secretNote)), reason: key);
    }
    expect(shown['events'], contains('JobTimedOut'), reason: 'not empty');
    // Removed once the job failed (not when it was read).
    final key = HorizonSignals.timedOutKey('${timedOut().single['job']}');
    await until(
      () async =>
          await app.run(() => Queue.manager.signalStore!.store.get(key)) ==
          null,
      'the mark removed',
    );
    await m.stop(timeout: const Duration(seconds: 20));
  }, timeout: const Timeout(Duration(minutes: 2)));

  /// Waits for [line] in the jobs' log without letting this isolate go on.
  void holdUntil(String line) {
    final watch = Stopwatch()..start();
    while (!logged().contains(line) &&
        watch.elapsed < const Duration(seconds: 20)) {
      sleep(const Duration(milliseconds: 20));
    }
  }

  test('a master that was held up reads what its workers said meanwhile '
      'before it judges a job by its timeout: the job is over, and the next '
      'one is not killed for it', () async {
    await app.run(() async {
      await Queue.push(const Blocks('short', seconds: 1), queue: 'a');
      await Queue.push(
        const Blocks('healthy', seconds: 60, failsOnTimeout: true),
        queue: 'a',
      );
    });
    final m = master(timeout: null, killGrace: Duration.zero);
    addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
    // While it looks at the first job's report, that job ends, the next one
    // starts, and the first one's time passes.
    stall = () {
      if (m.workers('s').any((w) => w.busy)) {
        stall = null;
        holdUntil('start:healthy:1');
        sleep(const Duration(seconds: 1));
      }
    };
    await m.start();
    await until(() async => await jobRows() == 0, 'both jobs done');
    expect(events.where((e) => e.$1 == 'WorkerKilled'), isEmpty);
    expect(logged(), ['start:short:1', 'start:healthy:1']);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a judgement is about the job it was asked for: a master held up '
      'again before it comes to it does not kill the job after the next '
      'one', () async {
    await app.run(() async {
      for (final job in const [
        Blocks('short', seconds: 1),
        Blocks('brief', seconds: 2),
        Blocks('healthy', seconds: 60, failsOnTimeout: true),
      ]) {
        await Queue.push(job, queue: 'a');
      }
    });
    final m = master(timeout: null, killGrace: Duration.zero);
    addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
    // At the first job's report until the second runs, and at that one's
    // until the third does; each time past the limit of the job.
    final held = <int>{};
    final next = [('start:brief:1', 1000), ('start:healthy:1', 2000)];
    stall = () {
      final at = m.workers('s').firstOrNull?.last?.jobReservedAtMs;
      if (at != null && next.isNotEmpty && held.add(at)) {
        final (line, limit) = next.removeAt(0);
        holdUntil(line);
        while (DateTime.now().millisecondsSinceEpoch - at < limit + 50) {
          sleep(const Duration(milliseconds: 10));
        }
      }
    };
    await m.start();
    await until(() async => await jobRows() == 0, 'every job done');
    expect(events.where((e) => e.$1 == 'WorkerKilled'), isEmpty);
    expect(logged(), ['start:short:1', 'start:brief:1', 'start:healthy:1']);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a job that a worker began just before it was killed for the one '
      'before it does not inherit that timeout: it is available again at '
      'once, and runs', () async {
    await app.run(() async {
      await Queue.push(
        const Blocks('late', seconds: 1, failsOnTimeout: true),
        queue: 'a',
      );
      await Queue.push(
        const Blocks('healthy', seconds: 60, failsOnTimeout: true),
        queue: 'a',
      );
    });
    // The first job is past its time and still runs, with every report read:
    // the kill is decided. It ends, and the next one begins, before the kill
    // takes effect.
    final m = master(
      timeout: null,
      killGrace: Duration.zero,
      as: (queue) => _Before(queue as DatabaseQueue, (_) {
        log('decided');
        holdUntil('start:healthy:1');
      }),
    );
    addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
    final late = jsonDecode(
      '${(await app.run(() => DB.table('jobs').orderBy('id').first()))!['payload']}',
    ) as Map<String, Object?>;
    await m.start();
    await until(() async => await jobRows() == 0, 'both jobs done');
    expect(logged(), [
      'start:late:1',
      'decided',
      'start:healthy:1',
      'start:healthy:2',
    ]);
    expect(timedOut(), isEmpty, reason: 'the one past its time had ended');
    final marks = app.container.make<QueueManager>().signalStore!.store;
    await until(
      () async =>
          await marks.get(HorizonSignals.timedOutKey('${late['uuid']}')) ==
          null,
      'its mark taken back',
      seconds: 5,
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a failOnTimeout job whose worker is killed because its reservation '
      'ends soon, before its timeout and the grace, never runs '
      'again', () async {
    final short = shortRetryApp();
    await short.boot();
    addTearDown(short.shutdown);
    await app.run(
      () => Queue.push(const Blocks('cap', failsOnTimeout: true), queue: 'a'),
    );
    final m = master(
      timeout: const Duration(seconds: 1),
      killGrace: const Duration(seconds: 10),
      driverApp: short,
      factory: shortRetryApp,
    );
    addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
    await m.start();
    await until(() async => await jobRows() == 0, 'the job gone');
    expect(logged(), ['start:cap:1', 'failed:cap:TimeoutExceededException']);
    expect(await failedRows(), hasLength(1));
    expect(timedOut().single['fate'], 'will fail on next reservation');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test(
    'the queue is asked to hold a timed-out job before its worker is '
    'killed: the decision has the whole margin before the next reservation',
    () async {
      await app.run(
        () => Queue.push(const Blocks('ask', failsOnTimeout: true), queue: 'a'),
      );
      final killed = <bool>[];
      stall = () {
        if (logged().contains('start:ask:1')) {
          killed.add('$masterLog'.contains('killed ('));
        }
      };
      final m = master();
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(() async => await jobRows() == 0, 'the job gone');
      await until(() => logged().length > 1, 'its failed() hook');
      expect(killed.first, isFalse);
      expect(logged(), ['start:ask:1', 'failed:ask:TimeoutExceededException']);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('the reservation of a job killed for its timeout is held while the '
      'master decides: it fails, however near its end the kill was', () async {
    final short = shortRetryApp();
    await short.boot();
    addTearDown(short.shutdown);
    await app.run(
      () => Queue.push(const Blocks('slow', failsOnTimeout: true), queue: 'a'),
    );
    // The kill comes a second before the reservation ends.
    beforeDeciding = () =>
        Future<void>.delayed(const Duration(milliseconds: 1500));
    final m = master(
      timeout: const Duration(seconds: 1),
      killGrace: const Duration(seconds: 10),
      driverApp: short,
      factory: shortRetryApp,
    );
    addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
    await m.start();
    await until(() => logged().length > 1, 'the job taken again');
    expect(logged(), ['start:slow:1', 'failed:slow:TimeoutExceededException']);
    expect(timedOut().single['fate'], 'will fail on next reservation');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a decision that comes after the end of a reservation the queue '
      'cannot hold marks nothing and promises nothing: the job may run '
      'again', () async {
    final short = shortRetryApp();
    await short.boot();
    addTearDown(short.shutdown);
    await app.run(
      () => Queue.push(const Blocks('slow', failsOnTimeout: true), queue: 'a'),
    );
    // The kill comes a second before the reservation ends.
    beforeDeciding = () => Future<void>.delayed(const Duration(seconds: 3));
    final m = master(
      timeout: const Duration(seconds: 1),
      killGrace: const Duration(seconds: 10),
      driverApp: short,
      factory: shortRetryApp,
      as: _HoldsNothing.new,
    );
    addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
    await m.start();
    await until(() => timedOut().isNotEmpty, 'the timeout told');
    expect(timedOut().single['fate'], 'left to retry_after');
    final mark = await app.run(
      () => Queue.manager.signalStore!.store.get(
        HorizonSignals.timedOutKey('${timedOut().single['job']}'),
      ),
    );
    expect(mark, isNull);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a queue that says too late that it holds nothing: the job is left to '
      'retry_after, as another worker may have it by then', () async {
    final short = shortRetryApp();
    await short.boot();
    addTearDown(short.shutdown);
    await app.run(() => Queue.push(const Blocks('slow'), queue: 'a'));
    final reclaims = <Object>[];
    // Killed after two seconds of four, and answered after five.
    final m = master(
      timeout: const Duration(seconds: 1),
      driverApp: short,
      factory: shortRetryApp,
      as: (queue) => _HoldsLate(queue, const Duration(seconds: 3), reclaims),
    );
    addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
    await m.start();
    await until(() => timedOut().isNotEmpty, 'the timeout told');
    expect(reclaims, isEmpty);
    expect(timedOut().single['fate'], 'left to retry_after');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a job that its worker released just before the kill is never '
      'marked: another worker may reserve it at once', () async {
    await app.run(
      () => Queue.push(const Blocks('left', failsOnTimeout: true), queue: 'a'),
    );
    var decided = 0;
    beforeDeciding = () async => decided++;
    final signals = _Written();
    final m = master(
      as: (queue) => _Before(
        queue as DatabaseQueue,
        (job) => queue.release(job, const Duration(minutes: 1)),
      ),
      signals: signals,
    );
    addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
    await m.start();
    await until(() => timedOut().isNotEmpty, 'the timeout told');
    expect(signals.puts, isEmpty);
    expect(decided, 0, reason: 'the decision counts an exception of the job');
    expect(timedOut().single['fate'], 'was no longer its reservation');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a decision that never comes is given up with the reservation: the '
      'timeout is told, and the job left to retry_after', () async {
    final short = shortRetryApp();
    await short.boot();
    addTearDown(short.shutdown);
    await app.run(
      () => Queue.push(const Blocks('mute', failsOnTimeout: true), queue: 'a'),
    );
    beforeDeciding = () => Completer<void>().future;
    final m = master(
      timeout: const Duration(seconds: 1),
      killGrace: const Duration(seconds: 10),
      driverApp: short,
      factory: shortRetryApp,
    );
    addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
    await m.start();
    await until(() => timedOut().isNotEmpty, 'the timeout told');
    expect(timedOut().single['fate'], 'left to retry_after');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('stop() waits until a job killed for its timeout meanwhile is marked '
      'and available again, and nothing is asked of the queue after '
      'it', () async {
    await app.run(
      () => Queue.push(const Blocks('stop', failsOnTimeout: true), queue: 'a'),
    );
    beforeDeciding = () => Future<void>.delayed(const Duration(seconds: 1));
    final m = master();
    addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
    await m.start();
    await until(() => logged().contains('start:stop:1'), 'the job running');
    await m.stop(timeout: const Duration(seconds: 20));
    final stopped = DateTime.now();

    expect(timedOut().single['fate'], 'will fail on next reservation');
    final row = await app.run(() => DB.table('jobs').first());
    expect(row!['reserved_at'], isNull, reason: 'available at once');
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(asked.where((at) => at.isAfter(stopped)), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('stop() ends in its own time when that takes too long; the job is '
      'then left to retry_after', () async {
    await app.run(
      () => Queue.push(const Blocks('hung', failsOnTimeout: true), queue: 'a'),
    );
    final decide = Completer<void>();
    beforeDeciding = () => decide.future;
    final m = master();
    addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
    await m.start();
    await until(() => logged().contains('start:hung:1'), 'the job running');
    final watch = Stopwatch()..start();
    await m.stop(timeout: const Duration(seconds: 6));
    expect(watch.elapsed, lessThan(const Duration(seconds: 12)));
    expect('$masterLog', contains('killed (timeout)'));
    final stopped = DateTime.now();

    decide.complete();
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(asked.where((at) => at.isAfter(stopped)), isEmpty);
    final row = await app.run(() => DB.table('jobs').first());
    expect(row!['reserved_at'], isNotNull, reason: 'left to retry_after');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a mark fails only a later reservation, and reading it does not '
      'remove it', () async {
    final store = app.container.make<QueueManager>().signalStore!;
    final payload = JobPayload.forJob(const Blocks('m'));
    QueuedJob reserved(int attempts) => QueuedJob(
      id: 1,
      queue: 'a',
      payload: payload,
      attempts: attempts,
      raw: payload.encode(),
    );
    await HorizonSignals.markTimedOut(
      store,
      payload.uuid,
      attempt: 2,
      limit: const Duration(seconds: 3),
      ttl: const Duration(minutes: 1),
    );
    expect(await HorizonSignals.timedOutError(store, reserved(2)), isNull);
    final error = await HorizonSignals.timedOutError(store, reserved(3));
    expect(error?.message, 'Blocks has timed out.');
    expect(error?.duration, const Duration(seconds: 3));
    expect(
      await HorizonSignals.timedOutError(store, reserved(3)),
      isNotNull,
      reason: 'still marked until the worker removes it',
    );
    await HorizonSignals.unmarkTimedOut(store, payload.uuid);
    expect(await HorizonSignals.timedOutError(store, reserved(3)), isNull);
  });

  test('when failing the marked job throws (failed_jobs cannot be written), '
      'the mark stays: no JobFailed, so the next reservation fails it again '
      'rather than run it', () async {
    await app.run(() async {
      await Queue.push(const Blocks('lost', failsOnTimeout: true), queue: 'a');
      await DB.statement('DROP TABLE failed_jobs');
    });
    final m = master();
    addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
    await m.start();
    await until(() => timedOut().isNotEmpty, 'the kill past the timeout');
    expect(timedOut().single['fate'], 'will fail on next reservation');
    // Attempt 2 is reserved and failed before it runs: the failed_jobs
    // insert throws before the row is removed, so the row stays (it is not
    // lost) and JobFailed never comes.
    await until(
      () => app.run(() async {
        final row = await DB.table('jobs').first();
        return row != null && (row['attempts']! as num) >= 2;
      }),
      'attempt 2 reserved',
    );
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(await jobRows(), 1, reason: 'not lost: failed_jobs was not written');
    final key = HorizonSignals.timedOutKey('${timedOut().single['job']}');
    expect(
      await app.run(() => Queue.manager.signalStore!.store.get(key)),
      isNotNull,
      reason: 'kept: the job was not recorded as failed',
    );
    expect(logged().where((l) => l.startsWith('start:')), [
      'start:lost:1',
    ], reason: 'never run again');
    await m.stop(timeout: const Duration(seconds: 20));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a timeout on the last try fails with TimeoutExceededException, as '
      "Laravel's handler does, not MaxAttemptsExceededException", () async {
    await app.run(() => Queue.push(const Blocks('every'), queue: 'a'));
    final m = master(tries: 2);
    addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
    await m.start();
    await until(
      () async => (await failedRows()).isNotEmpty,
      'the job in failed_jobs',
      seconds: 90,
    );
    final row = (await failedRows()).single;
    expect('${row['exception']}', contains('has timed out.'));
    expect(timedOut().map((t) => t['fate']), [
      'made available again',
      'will fail on next reservation',
    ]);
    expect(logged().where((l) => l.startsWith('start:')), [
      'start:every:1',
      'start:every:2',
    ]);
    await m.stop(timeout: const Duration(seconds: 20));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a job with tries left and no failOnTimeout is made available again '
      'and runs again; nothing is marked', () async {
    await app.run(() => Queue.push(const Blocks('retry'), queue: 'a'));
    final m = master();
    addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
    await m.start();
    // Attempt 2 starts about 3 s in (the 2 s timeout, the 1 s kill grace,
    // a new worker). Waited for one step at a time, so a wait that times
    // out names the step that did not come (#617), with the master's log
    // and the job's row:
    // 1. the kill, about 3 s in;
    await until(
      () => events.any((e) => e.$1 == 'WorkerKilled'),
      'the kill past the timeout',
      seconds: 30,
    );
    // 2. the killed isolate's exit: only then does the master record the
    //    timeout (JobTimedOut), reclaim the job and start another worker;
    await until(
      () => timedOut().isNotEmpty,
      'the killed worker gone (JobTimedOut)',
      seconds: 30,
    );
    // 3. the release: a job left reserved fails here, at once, rather than
    //    as an attempt 2 that waits for QUEUE_RETRY_AFTER (90 s);
    expect(
      timedOut().single['fate'],
      'made available again',
      reason: await describe(),
    );
    // 4. a new worker boots and reserves the job, which is available: only
    //    the runner's speed is left to wait for.
    await until(() => logged().contains('start:retry:2'), 'attempt 2');
    await until(() async => await jobRows() == 0, 'attempt 2 done');
    expect(await failedRows(), isEmpty);
    final uuid = '${timedOut().single['job']}';
    expect(
      await app.run(
        () => Queue.manager.signalStore!.store.get(
          HorizonSignals.timedOutKey(uuid),
        ),
      ),
      isNull,
    );
    await m.stop(timeout: const Duration(seconds: 20));
    // Above its waits (30, 30, 60 and 60 s) and the 20 s stop, so a wait
    // that times out prints its state rather than the test timing out
    // first.
  }, timeout: const Timeout(Duration(minutes: 4)));
}
