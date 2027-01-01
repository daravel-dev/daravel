import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:test/test.dart';

final String _temp = '${Directory.systemTemp.path}${Platform.pathSeparator}';

/// Where the running test's files are named, for the worker isolates (they
/// build their application from this file's top-level code, so they read
/// it rather than share a variable).
final String _testMarker = '${_temp}horizon_master_test_$pid.txt';

/// The files of one test, each its own: named by the test's number.
///
/// A worker the master killed keeps its SQLite handle open while the
/// process lives, and one killed between the open and the close of a write
/// (the `watch` handler rewrites [alive] all the time) keeps that file
/// open, in practice for good. Windows cannot delete an open file (errno 32
/// or 5), and a file shared between tests used to fail every later test in
/// `setUp` (#754): a file of a test is never one of the next.
final class _TestFiles {
  _TestFiles(String base)
    : db = '$base.sqlite',
      marks = '${base}_marks.txt',
      stuck = '${base}_stuck',
      extended = '${base}_extended',
      alive = '${base}_alive',
      starts = '${base}_starts';

  /// The running test's, as `setUp` names them in [_testMarker].
  factory _TestFiles.current() =>
      _TestFiles(File(_testMarker).readAsStringSync());

  final String db;

  /// The marks the jobs write ([marks()]).
  final String marks;

  /// The `stuck-pop` job blocked once.
  final String stuck;

  /// The reservation the `silent` job extended, as `reserved_at`.
  final String extended;

  /// The `watch` handler's beat ([_WatchingDriver]).
  final String alive;

  /// When each `cap` or `silent` attempt started.
  final String starts;

  List<String> get all => [db, marks, stuck, extended, alive, starts];
}

/// This isolate's test files: set each time its application is built,
/// so a worker isolate (it builds its own at its start) keeps those of the
/// test that started it, even past that test's end.
late _TestFiles _files;

String get dbPath => _files.db;
String get marksPath => _files.marks;
String get stuckPath => _files.stuck;
String get extendedPath => _files.extended;
String get alivePath => _files.alive;
String get startsPath => _files.starts;

/// Blocks its isolate's event loop (no heartbeat) on its first attempt.
final class Hang extends Job {
  const Hang(this.label, {this.ms = 0});
  factory Hang.fromJson(Map<String, Object?> json) {
    final label = json['label']! as String;
    if (label == 'stuck-pop' && !File(stuckPath).existsSync()) {
      // Blocks between the pop and the JobProcessing report, once: the
      // master sees an idle worker that stopped answering.
      File(stuckPath).writeAsStringSync('');
      final watch = Stopwatch()..start();
      while (watch.elapsed < const Duration(seconds: 3)) {}
    }
    return Hang(label, ms: (json['ms'] as num?)?.toInt() ?? 0);
  }
  final String label;
  final int ms;
  @override
  String get jobName => 'hang';
  @override
  int get tries => 3;
  @override
  List<JobMiddleware> get middleware =>
      label == 'released' ? const [_ReleaseFirst()] : const [];
  @override
  Map<String, Object?> toJson() => {'label': label, 'ms': ms};
  @override
  Future<void> handle(JobContext ctx) async {
    if (label == 'cap') {
      // Each execution's start, to check that none overlaps another.
      File(startsPath).writeAsStringSync(
        '${ctx.attempt}@${DateTime.now().millisecondsSinceEpoch}'
        '${String.fromCharCode(10)}',
        mode: FileMode.append,
      );
      if (ctx.attempt == 1) {
        final watch = Stopwatch()..start();
        while (watch.elapsed < const Duration(milliseconds: 2500)) {}
      }
    }
    if (label == 'silent') {
      File(startsPath).writeAsStringSync(
        '${ctx.attempt}@${DateTime.now().millisecondsSinceEpoch}'
        '${String.fromCharCode(10)}',
        mode: FileMode.append,
      );
      if (ctx.attempt == 1) {
        // An extension whose report never reaches the master: the row is
        // kept a second longer, then the isolate blocks, so the worker
        // neither extends nor reports anything more.
        final row = await DB.table('jobs').where('id', ctx.id).first();
        final extended = (row!['reserved_at']! as num).toInt() + 1;
        await DB.table('jobs').where('id', ctx.id).update({
          'reserved_at': extended,
        });
        File(extendedPath).writeAsStringSync('$extended');
        final watch = Stopwatch()..start();
        while (watch.elapsed < const Duration(seconds: 6)) {}
      }
    }
    if (label == 'boom') {
      // Brings its worker down on every attempt.
      Isolate.current.kill(priority: Isolate.immediate);
      await Completer<void>().future;
    }
    if (label == 'slow' || label == 'over') {
      // Synchronous work on every attempt (a PDF, a big JSON), from the
      // handler's first line: 5 s, or 6 s for one past its timeout.
      final watch = Stopwatch()..start();
      final length = Duration(seconds: label == 'slow' ? 5 : 6);
      while (watch.elapsed < length) {}
    }
    if (label == 'watch') {
      // Stays alive without blocking, saying so every few milliseconds
      // ([_WatchingDriver] reads it), and watches its own row: a master
      // that handed the job back before the kill lets it see the row free.
      final until = DateTime.now().add(const Duration(seconds: 30));
      var beats = 0;
      while (DateTime.now().isBefore(until)) {
        File(alivePath).writeAsStringSync('${beats++}');
        final row = await DB.table('jobs').where('id', ctx.id).first();
        if (row == null || row['reserved_at'] == null) {
          File(marksPath).writeAsStringSync(
            '${ctx.queue}:watch-saw-free:${ctx.attempt}\n',
            mode: FileMode.append,
          );
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }
    if (label == 'hang' && ctx.attempt == 1) {
      final watch = Stopwatch()..start();
      while (watch.elapsed < const Duration(seconds: 20)) {}
    }
    await Future<void>.delayed(Duration(milliseconds: ms));
    File(marksPath).writeAsStringSync(
      '${ctx.queue}:$label:${ctx.attempt}\n',
      mode: FileMode.append,
    );
  }
}

Application masterApp() => _masterApp('90s');

/// Workers whose queue hands a reserved job to another after 3 s.
Application shortRetryApp() => _masterApp('3s');

Application _masterApp(String retryAfter) {
  _files = _TestFiles.current();
  return Application.configure(basePath: _basePath())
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
      .withJobs([JobDefinition('hang', Hang.fromJson)])
      .create();
}

/// The marks the jobs wrote. Several worker isolates append to one file at
/// once, and on Windows some appends are lost: check what a mark says, never
/// how many there are.
List<String> marks() =>
    File(marksPath).existsSync() ? File(marksPath).readAsLinesSync() : const [];

Future<void> until(
  bool Function() done,
  String what, {
  int seconds = 30,
  Future<String> Function()? diagnose,
}) async {
  final deadline = DateTime.now().add(Duration(seconds: seconds));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      final diagnosis = diagnose == null ? '' : '\n${await diagnose()}';
      fail('timed out waiting for $what$diagnosis');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// Fails the test if a `watch` handler still beats once the test's master
/// has stopped: its worker must have been killed, and a handler that
/// outlived its test would write into that test's files while the next
/// test runs.
Future<void> _noWatchHandlerLeft() async {
  final alive = File(alivePath);
  if (!alive.existsSync()) {
    return;
  }
  final before = alive.readAsStringSync();
  // The handler beats every few milliseconds.
  await Future<void>.delayed(const Duration(milliseconds: 500));
  if (alive.readAsStringSync() != before) {
    fail('a watch handler still runs after its master stopped');
  }
}

/// What Windows answers when a file it is asked to delete is held open:
/// ERROR_ACCESS_DENIED (5) and ERROR_SHARING_VIOLATION (32).
const _heldCodes = {5, 32};

/// Deletes the file at [path], if it is there, at the end of its test.
///
/// A worker isolate the master killed can keep a file open, in practice
/// for good: its SQLite database, or a file it was killed in the middle of
/// writing (`Isolate.kill` does not let the write close it).
/// Windows refuses to delete a file held so (errno 32, a sharing
/// violation, or 5, access denied, which a virus scanner holding a file
/// just written also gives): such a file is left for the temporary
/// directory's own cleanup, and no later test uses its name
/// ([_TestFiles]), so there is no retry. Any other failure is thrown.
void _deleteTestFile(String path) {
  try {
    if (File(path).existsSync()) {
      File(path).deleteSync();
    }
  } on FileSystemException catch (error) {
    if (!Platform.isWindows || !_heldCodes.contains(error.osError?.errorCode)) {
      rethrow;
    }
  }
}

void main() {
  late Application app;
  final events = <(String, Map<String, Object?>)>[];

  // What the master logged at warning and above: shown when a wait times
  // out (it is quiet otherwise).
  final masterLog = StringBuffer();

  var tests = 0;
  setUp(() async {
    events.clear();
    masterLog.clear();
    File(_testMarker)
        .writeAsStringSync('${_temp}horizon_master_${pid}_${++tests}');
    // Left by an earlier process of the same pid, never by this one.
    for (final path in _TestFiles.current().all) {
      if (File(path).existsSync()) {
        File(path).deleteSync();
      }
    }
    app = masterApp();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });

  tearDown(() async {
    await app.shutdown();
    await _noWatchHandlerLeft();
    _files.all.forEach(_deleteTestFile);
  });
  tearDownAll(() {
    try {
      File(_testMarker).deleteSync();
    } on FileSystemException {
      // Already gone.
    }
  });

  // The process's coordinator with Horizon's store, shared with the
  // workers (as `withCoordinatorService` registers it).
  late Coordinator coordinator;
  setUp(
    () => coordinator = createStandardCoordinator()..register(HorizonService()),
  );
  tearDown(() => coordinator.close());

  HorizonMaster master(
    SupervisorPlan plan, {
    // Not about the lease of an idle worker (no test here is): a heartbeat
    // a loaded runner keeps up with. At 100 ms that lease is 400 ms, and
    // idle workers were killed (reason lease) on a busy Windows runner.
    // The reclaim margin stays 1 s, its floor, so job limits are the same.
    Duration heartbeat = const Duration(milliseconds: 500),
    Duration killGrace = const Duration(seconds: 10),
    ApplicationFactory factory = masterApp,
    Application? driverApp,
    Duration crashDelay = const Duration(milliseconds: 50),
    int quarantineAfter = 2,
    QueueDriver Function(QueueDriver)? wrap,
  }) => HorizonMaster(
    factory,
    HorizonConfig(
      plans: [plan],
      heartbeat: heartbeat,
      killGrace: killGrace,
      quarantineAfter: quarantineAfter,
      // A short target wait, so a backlog of 20 ms jobs needs workers.
      waits: const {'database:a': Duration(seconds: 1)},
    ),
    defaultConnection: 'main',
    driver: (connection) {
      final queue = (driverApp ?? app).container
          .make<QueueManager>()
          .connection(connection);
      return wrap == null ? queue : wrap(queue);
    },
    logger: Logger(
      minimumLevel: LogLevel.warning,
      out: masterLog,
      err: masterLog,
    ),
    coordinator: coordinator.listen(),
    store: LocalCoordinatorChannel(coordinator),
    failedJobs: app.container.make<QueueManager>().processor.failedJobs,
    onEvent: (event, data) => events.add((event, data)),
    crashDelay: (_) => crashDelay,
  );

  /// What a timed-out wait shows: [extra], the queue's rows (waiting and
  /// reserved), failed jobs, each worker of [plan], the master's warnings
  /// and the last 30 events.
  Future<String> diagnosis(
    HorizonMaster m,
    String plan,
    Map<String, Object?> extra,
  ) async {
    final lines = <String>[
      for (final e in extra.entries) '${e.key}: ${e.value}',
    ];
    try {
      await app.run(() async {
        final rows = await DB.table('jobs').get();
        final reserved = rows.where((r) => r['reserved_at'] != null).toList();
        lines
          ..add('jobs rows: ${rows.length}, reserved: ${reserved.length}')
          ..addAll([
            for (final r in reserved.take(5))
              '  reserved id ${r['id']} attempts ${r['attempts']} '
                  'reserved_at ${r['reserved_at']} available_at ${r['available_at']}',
          ])
          ..add('failed_jobs: ${(await DB.table('failed_jobs').get()).length}');
      });
    } on Object catch (error) {
      lines.add('jobs not readable: $error');
    }
    final now = DateTime.now();
    lines.add('workers of $plan: ${m.workers(plan).length}');
    for (final w in m.workers(plan)) {
      lines.add(
        '  ${w.name} ready ${w.ready} busy ${w.busy} stopping ${w.stopping} '
        'recycling ${w.recycling} queues [${w.queues}] '
        'seen ${now.difference(w.lastSeen).inMilliseconds} ms ago '
        'processed ${w.last?.processed}',
      );
    }
    lines
      ..add('marks: ${marks().length}')
      ..add('master log:\n$masterLog')
      ..add('last events:');
    for (final (event, data) in events.skip(
      events.length > 30 ? events.length - 30 : 0,
    )) {
      lines.add('  $event $data');
    }
    return lines.join('\n');
  }

  test(
    'a backlog scales the pool up, at most balanceMaxShift at a time',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await app.run(() async {
        for (var i = 0; i < 300; i++) {
          await Queue.push(Hang('j$i', ms: 20), queue: 'a');
        }
      });
      final m = master(
        const SupervisorPlan(
          name: SupervisorName('s'),
          queues: [QueueName('a')],
          maxProcesses: 3,
          balanceMaxShift: 2,
          balanceCooldown: Duration(milliseconds: 300),
          sleep: Duration(milliseconds: 50),
        ),
        // Not about kills: a heartbeat a loaded runner keeps up with (at
        // 100 ms its lease is 400 ms, and healthy workers were killed one
        // after another on a stalled Windows runner)...
        heartbeat: const Duration(milliseconds: 500),
        // ...and a job a killed worker had reserved but not reported yet
        // (the master cannot reclaim it) back within the test, not after
        // the default 90 s.
        factory: shortRetryApp,
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(() => m.workers('s').length == 3, 'three workers');
      // The master tells of a resize once it is done: the pool may list its
      // three workers a moment before (a loaded runner), so wait for it.
      List<(int, int)> ups() => [
        for (final (event, data) in events)
          if (event == 'SupervisorLooped' && data['reason'] == 'scale-up')
            (data['before']! as int, data['after']! as int),
      ];
      await until(
        () => ups().isNotEmpty,
        'the scale-up event',
        diagnose: () => diagnosis(m, 's', const {}),
      );
      expect(ups().first, (1, 3));
      var left = 300;
      var polls = 0;
      final pollErrors = <String>[];
      final poll = Timer.periodic(const Duration(milliseconds: 200), (_) async {
        try {
          left = await app.run(() => Queue.size('a'));
          polls++;
        } on Object catch (error) {
          pollErrors.add('$error');
        }
      });
      addTearDown(poll.cancel);
      await until(
        () => left == 0,
        'an empty queue',
        seconds: 90,
        diagnose: () => diagnosis(m, 's', {
          'left': left,
          'polls': polls,
          'poll errors': pollErrors.take(5).toList(),
        }),
      );
      await m.stop(timeout: const Duration(seconds: 20));
      expect(m.workers('s'), isEmpty);
      // The workers recorded every job in the store, and the master read
      // the rates from it. A worker the master killed (its heartbeats late
      // on a loaded runner) may have lost the record of the job it had just
      // finished, or run a reclaimed job a second time: each kill moves the
      // count by at most one. Without a kill it is exactly 300.
      final service =
          coordinator.service(HorizonService.serviceName)! as HorizonService;
      final kills = events.where((e) => e.$1 == 'WorkerKilled').length;
      final completed = service.stats()['completed']! as int;
      if ((completed - 300).abs() > kills) {
        fail(
          'completed $completed of 300 with $kills kill(s)\n'
          '${await diagnosis(m, 's', {'completed': completed})}',
        );
      }
      expect(service.rates('a')['avg_ms'], greaterThanOrEqualTo(20));
    },
  );

  List<Map<String, Object?>> eventsNamed(String name) => [
    for (final (event, data) in events)
      if (event == name) data,
  ];

  SupervisorPlan plan({Duration? timeout, int? tries, int workers = 1}) =>
      SupervisorPlan(
        name: const SupervisorName('s'),
        queues: const [QueueName('a')],
        balance: BalanceStrategy.off,
        maxProcesses: workers,
        timeout: timeout,
        tries: tries,
        sleep: const Duration(milliseconds: 50),
      );

  test(
    'a job blocking its isolate (5 s, heartbeat 1 s, timeout 60 s) finishes '
    'once: no kill, no rerun; the master knew it started, and shows the '
    'worker busy, not lost',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await app.run(() => Queue.push(const Hang('slow'), queue: 'a'));
      final m = master(
        plan(timeout: const Duration(seconds: 60)),
        heartbeat: const Duration(seconds: 1),
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      Map<String, Object?>? worker() {
        final workers =
            (m.status()['supervisors']! as Map<String, Object?>)['s']
                as List<Object?>?;
        return workers == null || workers.isEmpty
            ? null
            : workers.first! as Map<String, Object?>;
      }

      // The job blocks from the first line of handle: the report made when
      // it started (JobProcessing, before the middleware and handle) is
      // all the master hears, and enough.
      await until(
        () => worker()?['silentMs'] != null,
        'the busy worker shown as not reporting',
        diagnose: () => diagnosis(m, 's', {'status': m.status()}),
      );
      expect(worker()!['busy'], isTrue);
      expect(m.workers('s').single.last?.jobReservedAtMs, isNotNull);
      await until(() => marks().contains('a:slow:1'), 'the job done');
      // Time for a wrong kill or a rerun to show.
      await Future<void>.delayed(const Duration(seconds: 3));
      await m.stop(timeout: const Duration(seconds: 20));
      expect(eventsNamed('WorkerKilled'), isEmpty);
      expect(marks(), ['a:slow:1']);
      expect(
        await app.run(() async => (await DB.table('failed_jobs').get()).length),
        0,
      );
    },
  );

  test(
    'a job blocking past its timeout is killed after timeout + killGrace '
    '(reason timeout), reclaimed at once and tried again; not a crash',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await app.run(() => Queue.push(const Hang('hang'), queue: 'a'));
      final m = master(
        plan(timeout: const Duration(seconds: 2)),
        killGrace: const Duration(seconds: 1),
      );
      final watch = Stopwatch()..start();
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(
        () => marks().contains('a:hang:2'),
        'attempt 2 on a new worker',
        diagnose: () => diagnosis(m, 's', const {}),
      );
      // retry_after is 90 s: only the reclaim brings it back this soon.
      expect(watch.elapsed, lessThan(const Duration(seconds: 30)));
      expect(watch.elapsed, greaterThan(const Duration(seconds: 3)));
      final killed = eventsNamed('WorkerKilled');
      expect(killed.single['reason'], 'timeout');
      expect(killed.single['job'], isNotNull);
      final timedOut = eventsNamed('JobTimedOut').single;
      expect(timedOut['attempt'], 1);
      expect(timedOut['limitSeconds'], 3);
      expect(timedOut['reclaimed'], isTrue);
      expect(eventsNamed('JobQuarantined'), isEmpty);
      expect(m.status()['timedOut'], hasLength(1));
      await m.stop(timeout: const Duration(seconds: 20));
    },
  );

  test(
    'a plan with timeout 0 has no time limit: a job that blocks past '
    'killGrace is not killed',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await app.run(() => Queue.push(const Hang('slow'), queue: 'a'));
      final m = master(
        plan(timeout: Duration.zero),
        killGrace: const Duration(seconds: 1),
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(
        () => marks().isNotEmpty || eventsNamed('WorkerKilled').isNotEmpty,
        'the job done',
        diagnose: () => diagnosis(m, 's', const {}),
      );
      expect(eventsNamed('WorkerKilled'), isEmpty);
      expect(marks(), ['a:slow:1']);
      await m.stop(timeout: const Duration(seconds: 20));
    },
  );

  test(
    'at the stop deadline the worker is killed before its job is handed '
    'back: a handler still alive never sees its row free',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await app.run(() => Queue.push(const Hang('watch'), queue: 'a'));
      _WatchingDriver? watching;
      final m = master(
        plan(timeout: const Duration(seconds: 60)),
        wrap: (queue) => watching ??= _WatchingDriver(queue),
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(
        () => m.workers('s').any((w) => w.busy),
        'the job running',
        diagnose: () => diagnosis(m, 's', const {}),
      );
      await m.stop(timeout: const Duration(seconds: 1));
      // Time for a handler that outlived the hand-back to write its mark.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(marks(), isEmpty, reason: 'the handler saw its row free');
      expect(watching!.handlerAliveAtReclaim, [
        false,
      ], reason: 'one hand-back, after the handler was gone');
      final rows = await app.run(() => DB.table('jobs').get());
      expect(rows.single['reserved_at'], isNull, reason: 'handed back');
      expect(eventsNamed('WorkerKilled').single['reason'], 'shutdown');
    },
  );

  test(
    'a killed worker\'s job reserved again by another worker before the '
    'hand-back stays with that worker: the master reclaims by the attempt '
    'the killed worker reported (#746)',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await app.run(
        () => Queue.push(const Hang('raced', ms: 30000), queue: 'a'),
      );
      _RacingDriver? racing;
      final m = master(
        plan(timeout: const Duration(seconds: 60)),
        wrap: (queue) => racing ??= _RacingDriver(
          queue,
          // The job left the worker just before the kill and another
          // worker reserved it: attempts + 1, reserved now.
          reserveAgain: (id) => app.run(
            () => DB.table('jobs').where('id', id).update({
              'attempts': 2,
              'reserved_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
            }),
          ),
        ),
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(
        () => m.workers('s').any((w) => w.busy),
        'the job running',
        diagnose: () => diagnosis(m, 's', const {}),
      );
      await m.stop(timeout: const Duration(seconds: 1));
      expect(eventsNamed('WorkerKilled').single['reason'], 'shutdown');
      expect(racing!.reclaims, ['attempts 1']);
      final row = (await app.run(() => DB.table('jobs').get())).single;
      expect(row['reserved_at'], isNotNull, reason: 'still the second one\'s');
      expect(row['attempts'], 2);
    },
  );

  test(
    'a worker reports when a job leaves it, not only at its next heartbeat: '
    'the master sees it idle at once',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await app.run(() => Queue.push(const Hang('released'), queue: 'a'));
      // The first periodic heartbeat comes 10 s after the worker started;
      // the job is reserved and released long before that.
      final m = master(plan(), heartbeat: const Duration(seconds: 10));
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (true) {
        final r = await app.run(() => DB.table('jobs').first());
        if (r != null && r['reserved_at'] == null && r['attempts'] == 1) {
          break;
        }
        if (DateTime.now().isAfter(deadline)) {
          fail('never released: ${await diagnosis(m, 's', {'row': r})}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final released = Stopwatch()..start();
      await until(
        () => m.workers('s').single.last?.jobId == null,
        'the master to see the worker idle',
        seconds: 1,
        diagnose: () => diagnosis(m, 's', const {}),
      );
      expect(released.elapsed, lessThan(const Duration(seconds: 1)));
      expect(m.workers('s').single.busy, isFalse);
    },
  );

  test(
    'a job that left its worker just before the stop deadline is not handed '
    'back by it: the worker reports at once that it runs nothing',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await app.run(() => Queue.push(const Hang('released'), queue: 'a'));
      // A long heartbeat: only the report made when the job leaves tells
      // the master before the deadline.
      final m = master(plan(), heartbeat: const Duration(seconds: 5));
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      Future<Map<String, Object?>?> row() =>
          app.run(() => DB.table('jobs').first());
      // Released for an hour: no longer reserved.
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (true) {
        final r = await row();
        if (r != null && r['reserved_at'] == null && r['attempts'] == 1) {
          break;
        }
        if (DateTime.now().isAfter(deadline)) {
          fail('never released: ${await diagnosis(m, 's', {'row': r})}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      // Well inside one heartbeat: the worker's last heartbeat still
      // names the job. A worker of another process reserves it now.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      await app.run(
        () => DB.table('jobs').update({
          'reserved_at': now,
          'available_at': now,
          'attempts': 2,
        }),
      );
      await m.stop(timeout: Duration.zero);
      final r = await row();
      expect(
        r?['reserved_at'],
        now,
        reason: 'the other reservation must not be released',
      );
      expect(r?['attempts'], 2);
    },
  );

  test(
    'a job still running at the stop deadline: its worker is killed (reason '
    'shutdown) and the job made available at once, its attempt counted, '
    'not a crash; the next master runs it long before retry_after',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await app.run(() => Queue.push(const Hang('hang'), queue: 'a'));
      // Timeout 60 s: only the stop deadline ends the 20 s attempt. One
      // crash quarantines a job: a shutdown kill must not count as one.
      // Two workers: the idle one exits when told, and is not killed.
      final first = master(
        plan(timeout: const Duration(seconds: 60), workers: 2),
        quarantineAfter: 1,
      );
      addTearDown(() => first.stop(timeout: const Duration(seconds: 20)));
      await first.start();
      await until(
        () =>
            first.workers('s').length == 2 &&
            first.workers('s').every((w) => w.ready) &&
            first.workers('s').any((w) => w.busy),
        'two workers, one running the job',
        diagnose: () => diagnosis(first, 's', const {}),
      );
      final watch = Stopwatch()..start();
      await first.stop(timeout: const Duration(seconds: 1));
      expect(
        watch.elapsed,
        lessThan(const Duration(seconds: 10)),
        reason: 'the deadline bounds the stop',
      );
      final killed = eventsNamed('WorkerKilled');
      expect(killed.single['reason'], 'shutdown');
      expect(killed.single['job'], isNotNull);
      // Time for a quarantine of the killed worker's job to show.
      await Future<void>.delayed(const Duration(seconds: 1));
      final rows = await app.run(() => DB.table('jobs').get());
      expect(rows, hasLength(1), reason: 'not lost');
      expect(rows.single['reserved_at'], isNull, reason: 'available again');
      expect(rows.single['attempts'], 1, reason: 'the attempt counted once');
      expect(eventsNamed('JobQuarantined'), isEmpty);
      expect(eventsNamed('JobTimedOut'), isEmpty);
      expect(
        await app.run(() async => (await DB.table('failed_jobs').get()).length),
        0,
      );

      final again = Stopwatch()..start();
      final second = master(plan(timeout: const Duration(seconds: 60)));
      addTearDown(() => second.stop(timeout: const Duration(seconds: 20)));
      await second.start();
      await until(
        () => marks().contains('a:hang:2'),
        'attempt 2 on the next master',
        diagnose: () => diagnosis(second, 's', const {}),
      );
      // retry_after is 90 s: only the reclaim brings it back this soon.
      expect(again.elapsed, lessThan(const Duration(seconds: 30)));
      await second.stop(timeout: const Duration(seconds: 20));
      expect(await app.run(() => Queue.size('a')), 0);
    },
  );

  test(
    'tries 1: the job cut short at the stop deadline has no try left, and '
    'the next master records it in failed_jobs at once (not lost, not run)',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await app.run(() => Queue.push(const Hang('hang'), queue: 'a'));
      final first = master(
        plan(timeout: const Duration(seconds: 60), tries: 1),
      );
      addTearDown(() => first.stop(timeout: const Duration(seconds: 20)));
      await first.start();
      await until(
        () => first.workers('s').any((w) => w.busy),
        'the job running',
        diagnose: () => diagnosis(first, 's', const {}),
      );
      await first.stop(timeout: const Duration(seconds: 1));
      expect(eventsNamed('WorkerKilled').single['reason'], 'shutdown');

      final second = master(
        plan(timeout: const Duration(seconds: 60), tries: 1),
      );
      addTearDown(() => second.stop(timeout: const Duration(seconds: 20)));
      await second.start();
      var rows = const <Map<String, Object?>>[];
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (rows.isEmpty && DateTime.now().isBefore(deadline)) {
        rows = await app.run(() => DB.table('failed_jobs').get());
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      await second.stop(timeout: const Duration(seconds: 20));
      expect(
        rows,
        hasLength(1),
        reason: await diagnosis(second, 's', const {}),
      );
      expect(
        '${rows.single['exception']}',
        contains('attempted too many times'),
      );
      expect(marks(), isEmpty, reason: 'attempt 2 never ran');
      expect(await app.run(() => Queue.size('a')), 0);
    },
  );

  test(
    'tries 2: each attempt past its timeout is killed and counted once, then '
    'the job fails as after a timeout (failed_jobs, not quarantined)',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await app.run(() => Queue.push(const Hang('over'), queue: 'a'));
      final m = master(
        plan(timeout: const Duration(seconds: 2), tries: 2),
        killGrace: const Duration(seconds: 1),
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      // The table is read between polls (`until` takes a getter).
      var rows = const <Map<String, Object?>>[];
      final deadline = DateTime.now().add(const Duration(seconds: 60));
      while (rows.isEmpty && DateTime.now().isBefore(deadline)) {
        rows = await app.run(() => DB.table('failed_jobs').get());
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      await m.stop(timeout: const Duration(seconds: 20));
      expect(rows, hasLength(1), reason: await diagnosis(m, 's', const {}));
      expect(
        '${rows.single['exception']}',
        contains('attempted too many times'),
      );
      final killed = eventsNamed('WorkerKilled');
      expect(killed.map((k) => k['reason']), ['timeout', 'timeout']);
      expect(eventsNamed('JobTimedOut').map((t) => t['attempt']), [
        1,
        2,
      ], reason: 'each attempt counted once');
      expect(eventsNamed('JobQuarantined'), isEmpty);
      expect(marks(), isEmpty, reason: 'no attempt finished');
      expect(await app.run(() => Queue.size('a')), 0);
    },
  );

  test(
    'a job that leaves without a lifecycle event (unknown name, tries used '
    'up on its pop, released by middleware) leaves the worker idle: no kill '
    'once its limit has passed',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      // Each alone: a later job's own events would clear a report left
      // behind and hide it.
      for (final (what, push, handled)
          in <(String, Future<void> Function(), Future<bool> Function())>[
            (
              'an unknown job name',
              () => Queue.push(const _Stranger(), queue: 'a'),
              () async => (await DB.table('failed_jobs').get()).length == 1,
            ),
            (
              'tries used up on its pop',
              () async {
                await Queue.push(const Hang('used-up'), queue: 'a');
                await DB.table('jobs').update({'attempts': 3});
              },
              () async => (await DB.table('failed_jobs').get()).length == 1,
            ),
            (
              'released by middleware, unrun',
              () => Queue.push(const Hang('released'), queue: 'a'),
              () async {
                final row = await DB.table('jobs').first();
                return row != null &&
                    row['reserved_at'] == null &&
                    row['attempts'] == 1;
              },
            ),
          ]) {
        await app.run(() async {
          await DB.table('jobs').delete();
          await DB.table('failed_jobs').delete();
          await push();
        });
        events.clear();
        // A limit of 2 s from the reservation (timeout 1 s + killGrace 1 s).
        final m = master(
          plan(timeout: const Duration(seconds: 1)),
          killGrace: const Duration(seconds: 1),
        );
        await m.start();
        final deadline = DateTime.now().add(const Duration(seconds: 30));
        while (!await app.run(handled) && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(await app.run(handled), isTrue, reason: what);
        // Past its limit: a report left behind would have the master kill
        // the idle worker now.
        await Future<void>.delayed(const Duration(seconds: 3));
        expect(eventsNamed('WorkerKilled'), isEmpty, reason: what);
        expect(m.workers('s').single.busy, isFalse, reason: what);
        await m.stop(timeout: const Duration(seconds: 20));
      }
      expect(marks(), isEmpty, reason: 'none of them ran');
    },
  );

  test(
    'a worker blocked in a job\'s fromJson is known to run that job (it '
    'reported it at the reservation): killed past its timeout, the job '
    'reclaimed at once, not after retry_after',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await app.run(() => Queue.push(const Hang('stuck-pop'), queue: 'a'));
      // retry_after is 90 s: only a reclaim brings attempt 2 this soon.
      final m = master(
        plan(timeout: const Duration(seconds: 1)),
        killGrace: const Duration(seconds: 1),
      );
      final watch = Stopwatch()..start();
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(
        () => marks().contains('a:stuck-pop:2'),
        'the job done on its second attempt',
        diagnose: () => diagnosis(m, 's', const {}),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 30)));
      final killed = eventsNamed('WorkerKilled');
      expect(killed.single['reason'], 'timeout');
      expect(
        killed.single['job'],
        isNotNull,
        reason: 'the worker reported the job when it reserved it',
      );
      expect(eventsNamed('JobTimedOut').single['reclaimed'], isTrue);
      await m.stop(timeout: const Duration(seconds: 20));
    },
  );

  test(
    'retry_after caps the limit: the blocked worker is killed a margin '
    'before it (reason timeout), and its job left to retry_after',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      // The master's connection says retry_after 3 s, its workers' 90 s:
      // the master trusts what a worker's driver reports only when both
      // say the same, and otherwise kills by the earlier of the two.
      final short = shortRetryApp();
      await short.boot();
      addTearDown(short.shutdown);
      await app.run(() => Queue.push(const Hang('over'), queue: 'a'));
      final m = master(
        plan(timeout: const Duration(seconds: 60)),
        driverApp: short,
      );
      final watch = Stopwatch()..start();
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(
        () => eventsNamed('JobTimedOut').isNotEmpty,
        'the kill before retry_after',
        diagnose: () => diagnosis(m, 's', const {}),
      );
      // The job blocks 6 s; the kill came by the master's 3 s, taken to
      // count whole seconds (a second less), less the margin (1 s): about
      // 1 s after the reservation, not at 60 s + killGrace.
      expect(watch.elapsed, lessThan(const Duration(seconds: 6)));
      expect(eventsNamed('WorkerKilled').first['reason'], 'timeout');
      final timedOut = eventsNamed('JobTimedOut').first;
      expect(timedOut['limitSeconds'], 1);
      expect(
        '$masterLog',
        contains(
          "its workers' queue counts retry_after as 90000 ms, the "
          "master's connection as 3000 ms",
        ),
      );
      expect(timedOut['reclaimed'], isFalse);
      expect(timedOut['leftToRetryAfter'], isTrue);
      await m.stop(timeout: const Duration(seconds: 20));
    },
  );

  test(
    'workers and master on different retry_after: one warning per '
    'supervisor however many jobs are killed; no limit timer after stop',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final short = shortRetryApp();
      await short.boot();
      addTearDown(short.shutdown);
      await app.run(() async {
        await Queue.push(const Hang('over'), queue: 'a');
        await Queue.push(const Hang('over'), queue: 'a');
      });
      final m = master(
        plan(timeout: const Duration(seconds: 60)),
        driverApp: short,
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(
        () => eventsNamed('JobTimedOut').length == 2,
        'two kills before retry_after',
        diagnose: () => diagnosis(m, 's', const {}),
      );
      expect(
        "its workers' queue counts retry_after".allMatches('$masterLog'),
        hasLength(1),
      );
      final workers = [...m.workers('s')];
      await m.stop(timeout: const Duration(seconds: 20));
      expect([for (final w in workers) w.limitArmed], everyElement(isFalse));
    },
  );

  test(
    'the same retry_after on both sides: a job that ends before its limit '
    'is not killed, and its timer goes with it',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final short = shortRetryApp();
      await short.boot();
      addTearDown(short.shutdown);
      await app.run(() => Queue.push(const Hang('quick', ms: 200), queue: 'a'));
      final m = master(
        plan(timeout: const Duration(seconds: 60)),
        factory: shortRetryApp,
        driverApp: short,
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(() => marks().contains('a:quick:1'), 'the job ran');
      // Past the end of its reservation (3 s at most): a timer left armed
      // would have fired by now.
      await Future<void>.delayed(const Duration(milliseconds: 3500));
      expect(eventsNamed('WorkerKilled'), isEmpty);
      expect(eventsNamed('JobTimedOut'), isEmpty);
      expect('$masterLog', isNot(contains('retry_after as')));
      expect([for (final w in m.workers('s')) w.limitArmed], [false]);
    },
  );

  test(
    'retry_after 3 s: a job awaiting 5 s keeps extending its reservation, '
    'the master follows, and it runs once without a kill',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final short = shortRetryApp();
      await short.boot();
      addTearDown(short.shutdown);
      await app.run(
        () => Queue.push(const Hang('awaits', ms: 5000), queue: 'a'),
      );
      final m = master(
        plan(timeout: const Duration(seconds: 60)),
        factory: shortRetryApp,
        driverApp: short,
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(
        () => marks().contains('a:awaits:1'),
        'the job done',
        diagnose: () => diagnosis(m, 's', const {}),
      );
      // Past any second reservation it could have been handed out on.
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(eventsNamed('WorkerKilled'), isEmpty);
      expect(eventsNamed('JobTimedOut'), isEmpty);
      expect(marks(), ['a:awaits:1']);
    },
  );

  test(
    'a stop ends although the queue does not answer when the job of a '
    'killed worker is handed back',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await app.run(() => Queue.push(const Hang('hang'), queue: 'a'));
      _RacingDriver? silent;
      final m = master(
        plan(timeout: const Duration(seconds: 60)),
        wrap: (queue) => silent ??= _RacingDriver(
          queue,
          reserveAgain: (_) => Completer<void>().future,
        ),
      );
      await m.start();
      await until(
        () => m.workers('s').any((w) => w.busy),
        'the job running',
        diagnose: () => diagnosis(m, 's', const {}),
      );
      final watch = Stopwatch()..start();
      await m
          .stop(timeout: const Duration(seconds: 1))
          .timeout(const Duration(seconds: 15));
      expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
      expect(silent!.reclaims, ['attempts 1']);
      expect('$masterLog', contains('Horizon stops without waiting longer'));
    },
  );

  test(
    'queues given to a worker that is still starting reach it: it polls '
    'only its own',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final m = master(
        SupervisorPlan(
          name: const SupervisorName('s'),
          queues: const [QueueName('a'), QueueName('b')],
          balance: BalanceStrategy.simple,
          maxProcesses: 2,
          sleep: const Duration(milliseconds: 50),
        ),
        // Answers at once: the first worker, started on both queues, is
        // given `a` before its isolate has said a word.
        wrap: _InstantDriver.new,
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      expect([for (final w in m.workers('s')) w.queues], ['a', 'b']);
      await until(() => m.workers('s').every((w) => w.ready), 'the workers');
      await app.run(() async {
        await Queue.push(const Hang('one', ms: 1500), queue: 'b');
        await Queue.push(const Hang('two', ms: 1500), queue: 'b');
      });
      await until(() => m.workers('s').any((w) => w.busy), 'the first job');
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(
        [for (final w in m.workers('s')) (w.queues, w.last?.queue)],
        [('a', null), ('b', 'b')],
      );
    },
  );

  test(
    'an extension the master never hears of: the job is killed by its first '
    'reservation and runs again only after the extended one ends',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final short = shortRetryApp();
      await short.boot();
      addTearDown(short.shutdown);
      await app.run(() => Queue.push(const Hang('silent'), queue: 'a'));
      final m = master(
        plan(timeout: const Duration(seconds: 60)),
        factory: shortRetryApp,
        driverApp: short,
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(
        () => marks().contains('a:silent:2'),
        'attempt 2',
        diagnose: () => diagnosis(m, 's', const {}),
      );
      await m.stop(timeout: const Duration(seconds: 20));
      expect(eventsNamed('JobTimedOut').single['leftToRetryAfter'], isTrue);
      final starts = [
        for (final line in File(startsPath).readAsLinesSync())
          (int.parse(line.split('@')[0]), int.parse(line.split('@')[1])),
      ];
      expect(starts.map((s) => s.$1), [1, 2]);
      // reserved_at moved to second e: no worker may take the job before
      // second e + 3, although attempt 1 was killed a second or more before.
      final extended = int.parse(File(extendedPath).readAsStringSync());
      expect(starts[1].$2, greaterThanOrEqualTo((extended + 3) * 1000));
    },
  );

  test(
    'with two workers and retry_after 3 s, a job killed at the cap runs '
    'exactly twice and never beside itself: no reclaim after the limit',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final short = shortRetryApp();
      await short.boot();
      addTearDown(short.shutdown);
      await app.run(() => Queue.push(const Hang('cap'), queue: 'a'));
      // Workers whose queue hands a reserved job to another after 3 s, as
      // the master's own connection says.
      final m = master(
        SupervisorPlan(
          name: const SupervisorName('s'),
          queues: const [QueueName('a')],
          balance: BalanceStrategy.off,
          minProcesses: 2,
          maxProcesses: 2,
          timeout: const Duration(seconds: 60),
          sleep: const Duration(milliseconds: 50),
        ),
        factory: shortRetryApp,
        driverApp: short,
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(
        () => marks().contains('a:cap:2'),
        'attempt 2 after retry_after',
        diagnose: () => diagnosis(m, 's', const {}),
      );
      // Time for a third execution to show, if a reclaim freed attempt 2.
      await Future<void>.delayed(const Duration(seconds: 4));
      await m.stop(timeout: const Duration(seconds: 20));
      final starts = [
        for (final line in File(startsPath).readAsLinesSync())
          (int.parse(line.split('@')[0]), int.parse(line.split('@')[1])),
      ];
      expect(starts.map((s) => s.$1), [1, 2], reason: 'exactly two runs');
      // Attempt 1 ran until its kill, 2 s (the cap) after it started:
      // attempt 2 began after that, so the two never ran side by side. It
      // came from the driver's retry_after, not from a reclaim (below).
      expect(
        starts[1].$2 - starts[0].$2,
        greaterThanOrEqualTo(2000),
        reason: 'attempt 2 started after attempt 1 was killed',
      );
      final timedOut = eventsNamed('JobTimedOut').single;
      expect(timedOut['reclaimed'], isFalse);
      expect(timedOut['leftToRetryAfter'], isTrue);
      expect(marks(), ['a:cap:2']);
    },
  );

  // A master can die between the record and the removal of the job.
  for (final recorded in [false, true]) {
    test(
      'a job that brings its worker down twice is quarantined in failed_jobs'
      '${recorded ? ', also when a master that died has recorded it already' : ''}',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        await app.run(() async {
          await Queue.push(const Hang('boom'), queue: 'a');
          if (recorded) {
            final queue = Queue.connection() as DatabaseQueue;
            await App.make<QueueManager>().processor.failedJobs.log(
              connection: 'main',
              queue: 'a',
              payload: (await queue.pending('a')).single.payload,
              exception: 'before',
            );
          }
        });
        final m = master(
          const SupervisorPlan(
            name: SupervisorName('s'),
            queues: [QueueName('a')],
            balance: BalanceStrategy.off,
            maxProcesses: 1,
            sleep: Duration(milliseconds: 50),
          ),
        );
        addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
        await m.start();
        await until(
          () => events.any((e) => e.$1 == 'JobQuarantined'),
          'the quarantine',
        );
        final failed = await app.run(
          () => App.make<QueueManager>().processor.failedJobs.all(),
        );
        expect(failed, hasLength(1));
        expect(failed.single.exception, contains('JobQuarantinedException'));
        expect(failed.single.queue, 'a');
        expect(failed.single.connection, 'main', reason: 'not the driver');
        expect(await app.run(() => Queue.size('a')), 0);
        final quarantined = events.firstWhere((e) => e.$1 == 'JobQuarantined');
        expect(quarantined.$2['crashes'], 2);
        await m.stop(timeout: const Duration(seconds: 20));
      },
    );
  }

  test(
    'a crashed worker of an auto pool is not replaced past maxProcesses once '
    'an evaluation has filled the pool',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await app.run(() => Queue.push(const Hang('boom'), queue: 'a'));
      final m = master(
        const SupervisorPlan(
          name: SupervisorName('s'),
          queues: [QueueName('a')],
          maxProcesses: 1,
          balanceCooldown: Duration(milliseconds: 300),
          sleep: Duration(milliseconds: 50),
        ),
        // Far longer than an evaluation: the pool is full again when the
        // delayed replacement is due.
        crashDelay: const Duration(seconds: 1),
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(
        () => events.any((e) => e.$1 == 'JobQuarantined'),
        'the quarantine',
      );
      // Past both delayed replacements (one per crash) and an evaluation.
      var most = 0;
      final watch = Stopwatch()..start();
      while (watch.elapsed < const Duration(milliseconds: 2500)) {
        final live = m.workers('s').where((w) => !w.stopping).length;
        if (live > most) {
          most = live;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(most, 1, reason: await diagnosis(m, 's', {'most': most}));
      await m.stop(timeout: const Duration(seconds: 20));
    },
  );

  test(
    'horizon:pause, continue and terminate reach it through the signal store',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final signals = app.container.make<QueueManager>().signalStore;
      final m = HorizonMaster(
        masterApp,
        HorizonConfig(
          plans: const [
            SupervisorPlan(
              name: SupervisorName('s'),
              queues: [QueueName('a')],
              balance: BalanceStrategy.off,
              maxProcesses: 1,
              sleep: Duration(milliseconds: 50),
            ),
          ],
          heartbeat: const Duration(milliseconds: 100),
        ),
        driver: (c) => app.container.make<QueueManager>().connection(c),
        logger: Logger(minimumLevel: LogLevel.critical),
        signals: signals,
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      // A command from before it started is not its own.
      await HorizonSignals.send(signals, 'horizon', 'terminate');
      await m.start();
      await until(() => m.workers('s').any((w) => w.ready), 'a ready worker');

      await HorizonSignals.send(signals, 'horizon', 'pause');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      await app.run(() => Queue.push(const Hang('while-paused'), queue: 'a'));
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(marks(), isEmpty);

      await HorizonSignals.send(signals, 'horizon', 'continue');
      await until(() => marks().isNotEmpty, 'the job after continue');

      await HorizonSignals.send(signals, 'horizon', 'terminate');
      await until(() => m.workers('s').isEmpty, 'every worker gone');
    },
  );

  test(
    'commands sent within one reading of the signals all reach the master, '
    'in the order they were sent',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final signals = app.container.make<QueueManager>().signalStore;
      SupervisorPlan plan(String name, String queue) => SupervisorPlan(
        name: SupervisorName(name),
        queues: [QueueName(queue)],
        balance: BalanceStrategy.off,
        maxProcesses: 1,
        sleep: const Duration(milliseconds: 50),
      );
      final m = HorizonMaster(
        masterApp,
        HorizonConfig(
          plans: [plan('s', 'a'), plan('t', 'b')],
          heartbeat: const Duration(milliseconds: 500),
        ),
        driver: (c) => app.container.make<QueueManager>().connection(c),
        logger: Logger(minimumLevel: LogLevel.critical),
        signals: signals,
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await HorizonSignals.send(signals, 'horizon', 'pause-supervisor:t');
      await m.start();
      await until(
        () => ['s', 't'].every((n) => m.workers(n).any((w) => w.ready)),
        'two ready workers',
      );

      // One before the start does not count; these three are read at once.
      for (final command in ['pause', 'pause-supervisor:s', 'continue']) {
        await HorizonSignals.send(signals, 'horizon', command);
      }
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      await app.run(() async {
        await Queue.push(const Hang('while-paused'), queue: 'a');
        await Queue.push(const Hang('goes-on'), queue: 'b');
      });
      await until(() => marks().isNotEmpty, 'the job of the other supervisor');
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(marks(), hasLength(1));

      await HorizonSignals.send(signals, 'horizon', 'continue-supervisor:s');
      await until(() => marks().length == 2, 'the job after continue');
      // One a command line of 1.30 or earlier sent: under the one key only.
      await signals!.store.forever(
        HorizonSignals.key('horizon'),
        'terminate|${DateTime.now().microsecondsSinceEpoch}',
      );
      await until(() => m.workers('s').isEmpty, 'every worker gone');
    },
  );

  test(
    'the status a terminate leaves lists no worker once they have exited, so '
    'horizon:terminate --wait ends for a Horizon whose process lives on',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final signals = app.container.make<QueueManager>().signalStore;
      final m = HorizonMaster(
        masterApp,
        HorizonConfig(
          plans: const [
            SupervisorPlan(
              name: SupervisorName('s'),
              queues: [QueueName('a')],
              balance: BalanceStrategy.off,
              maxProcesses: 2,
              sleep: Duration(milliseconds: 50),
            ),
          ],
          // As the `master` helper above: an idle lease a loaded runner keeps.
          heartbeat: const Duration(milliseconds: 500),
        ),
        driver: (c) => app.container.make<QueueManager>().connection(c),
        logger: Logger(minimumLevel: LogLevel.critical),
        signals: signals,
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(
        () => m.workers('s').where((w) => w.ready).length == 2,
        'two ready workers',
      );

      // As the embedded supervisor is stopped: by the command alone, with
      // nothing stopping the master a second time.
      await HorizonSignals.send(signals, 'horizon', 'terminate');
      await until(() => m.workers('s').isEmpty, 'every worker gone');
      // The status is written after the last worker has gone: read it
      // until then, for a few seconds.
      var status = const <String, Object?>{};
      var listed = -1;
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (listed != 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        status = await HorizonSignals.status(signals, 'horizon');
        listed = (status['supervisors']! as Map<String, Object?>).values
            .fold<int>(0, (sum, w) => sum + (w! as List<Object?>).length);
      }
      expect(listed, 0, reason: 'workers still listed: $status');
      expect(status['state'], 'inactive');
    },
  );

  test(
    'past HORIZON_MEMORY_LIMIT workers are replaced one at a time',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final m = HorizonMaster(
        masterApp,
        HorizonConfig(
          plans: const [
            SupervisorPlan(
              name: SupervisorName('s'),
              queues: [QueueName('a')],
              balance: BalanceStrategy.off,
              maxProcesses: 2,
              sleep: Duration(milliseconds: 50),
            ),
          ],
          heartbeat: const Duration(milliseconds: 100),
          memoryLimit: 1, // MB: always past it
        ),
        driver: (c) => app.container.make<QueueManager>().connection(c),
        logger: Logger(minimumLevel: LogLevel.critical),
        onEvent: (event, data) => events.add((event, data)),
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      final first = {for (final w in m.workers('s')) w.name};
      await until(
        () => events.where((e) => e.$2['reason'] == 'memory').length >= 2,
        'two recycles',
      );
      await until(
        () => m.workers('s').where((w) => !w.stopping).length == 2,
        'two live workers',
      );
      final now = {for (final w in m.workers('s')) w.name};
      expect(now.difference(first), isNotEmpty, reason: 'fresh workers');
      // Never more than one recycled at a time.
      expect(
        m.workers('s').where((w) => w.recycling).length,
        lessThanOrEqualTo(1),
      );
    },
  );

  test(
    'pauseSupervisor pauses one supervisor only',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final m = HorizonMaster(
        masterApp,
        HorizonConfig(
          plans: const [
            SupervisorPlan(
              name: SupervisorName('one'),
              queues: [QueueName('a')],
              balance: BalanceStrategy.off,
              maxProcesses: 1,
              sleep: Duration(milliseconds: 50),
            ),
            SupervisorPlan(
              name: SupervisorName('two'),
              queues: [QueueName('b')],
              balance: BalanceStrategy.off,
              maxProcesses: 1,
              sleep: Duration(milliseconds: 50),
            ),
          ],
          heartbeat: const Duration(milliseconds: 100),
        ),
        driver: (c) => app.container.make<QueueManager>().connection(c),
        logger: Logger(minimumLevel: LogLevel.critical),
      );
      addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
      await m.start();
      await until(
        () => [...m.workers('one'), ...m.workers('two')].every((w) => w.ready),
        'ready workers',
      );
      m.pauseSupervisor('one');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await app.run(() async {
        await Queue.push(const Hang('held'), queue: 'a');
        await Queue.push(const Hang('free'), queue: 'b');
      });
      await until(() => marks().contains('b:free:1'), 'the other supervisor');
      expect(marks(), isNot(contains('a:held:1')));
      m.resumeSupervisor('one');
      await until(() => marks().contains('a:held:1'), 'after continue');
    },
  );

  group('the lease of an idle worker', () {
    // Heartbeat 500 ms: four heartbeats are 2 s.
    const beat = Duration(milliseconds: 500);

    /// Pushes a short job due in 1 s, then holds the SQLite write lock: the
    /// idle worker sees the job and waits for the lock to reserve it, inside
    /// one blocking call, sending nothing. The lock is held 4 s, or, with
    /// [whileHeld], 1.5 s, then while [whileHeld] runs, and released at
    /// once after it.
    Future<void> blockTheWorker({void Function()? whileHeld}) async {
      await app.run(
        () => app.container.make<QueueManager>().later(
          const Duration(seconds: 1),
          const Hang('blocked', ms: 10),
          queue: 'a',
        ),
      );
      await app.run(
        () => DB.transaction(() async {
          await DB.statement('CREATE TABLE IF NOT EXISTS _lease_lock (x)');
          await DB.statement('INSERT INTO _lease_lock VALUES (1)');
          await Future<void>.delayed(const Duration(milliseconds: 1500));
          if (whileHeld == null) {
            await Future<void>.delayed(const Duration(milliseconds: 2500));
          } else {
            whileHeld();
          }
        }),
      );
    }

    test(
      'an idle worker waiting for the SQLite write lock is not killed with '
      'the lease of a SQLite file queue (busy_timeout + 2 heartbeats)',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final m = HorizonMaster(
          masterApp,
          HorizonConfig(plans: [plan()], heartbeat: beat),
          driver: (c) => app.container.make<QueueManager>().connection(c),
          logger: Logger(minimumLevel: LogLevel.critical),
          onEvent: (event, data) => events.add((event, data)),
          idleLease: HorizonConfig.idleLease(
            beat,
            sqliteBusyTimeout: const Duration(seconds: 5),
          ),
        );
        addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
        await m.start();
        await until(() => m.workers('s').any((w) => w.ready), 'a ready worker');
        await blockTheWorker();
        await until(() => marks().contains('a:blocked:1'), 'the job done');
        expect(eventsNamed('WorkerKilled'), isEmpty);
      },
    );

    test(
      'a master late while an idle worker is silent does not kill it on '
      'the late round: the next round hears from it',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final m = master(plan(), heartbeat: beat);
        addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
        await m.start();
        await until(() => m.workers('s').any((w) => w.ready), 'a ready worker');
        await blockTheWorker(
          whileHeld: () {
            // This isolate (the master's) busy, for real, 2.5 s.
            final watch = Stopwatch()..start();
            while (watch.elapsed < const Duration(milliseconds: 2500)) {}
          },
        );
        await until(() => marks().contains('a:blocked:1'), 'the job done');
        expect(eventsNamed('WorkerKilled'), isEmpty);
      },
    );
  });
}

/// This file's own directory, by name and pid: the master and its worker
/// isolates share it (the file signal store, Horizon's status), and test
/// files running in parallel do not.
String _basePath() => (Directory(
  '${Directory.systemTemp.path}${Platform.pathSeparator}horizon_master_base_$pid',
)..createSync(recursive: true)).path;

/// Releases the job for an hour without running it (as a rate limit or
/// `WithoutOverlapping` does): a way out with no lifecycle event after
/// `JobProcessing`.
final class _ReleaseFirst implements JobMiddleware {
  const _ReleaseFirst();

  @override
  Future<void> handle(JobContext ctx, Job job, JobNext next) async =>
      ctx.release(const Duration(hours: 1));
}

/// A job the workers' registry does not know: it fails before it runs.
final class _Stranger extends Job {
  const _Stranger();
  @override
  String get jobName => 'stranger';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async {}
}

/// The database queue as the master sees it, noting for each reclaim
/// whether the `watch` handler still ran when it began: that handler
/// rewrites [alivePath] every few milliseconds while its isolate lives.
final class _WatchingDriver
    implements ReservingQueueDriver, ReclaimableQueueDriver {
  _WatchingDriver(this.inner);

  final QueueDriver inner;

  final List<bool> handlerAliveAtReclaim = [];

  @override
  Future<bool> reclaim(String queue, Object jobId) async {
    String? stamp() => File(alivePath).existsSync()
        ? File(alivePath).readAsStringSync()
        : null;
    final before = stamp();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    handlerAliveAtReclaim.add(stamp() != before);
    return (inner as ReclaimableQueueDriver).reclaim(queue, jobId);
  }

  @override
  Duration get retryAfter => (inner as ReservingQueueDriver).retryAfter;

  @override
  Future<void> touch(QueuedJob job) =>
      (inner as ReservingQueueDriver).touch(job);

  @override
  String get name => inner.name;

  @override
  StateScope get scope => inner.scope;

  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) => inner.push(payload, queue: queue, delay: delay);

  @override
  Future<QueuedJob?> pop(String queue) => inner.pop(queue);

  @override
  Future<void> release(QueuedJob job, Duration delay) =>
      inner.release(job, delay);

  @override
  Future<void> delete(QueuedJob job) => inner.delete(job);

  @override
  Future<int> size(String queue) => inner.size(queue);

  @override
  Future<Duration?> oldestWait(String queue) => inner.oldestWait(queue);

  @override
  Future<int> clear(String queue) => inner.clear(queue);
}

/// The database queue as the master sees it, whose sizes need no query.
final class _InstantDriver extends _WatchingDriver {
  _InstantDriver(super.inner);

  @override
  Future<int> size(String queue) async => 0;

  @override
  Future<Duration?> oldestWait(String queue) async => null;
}

/// The database queue as the master sees it, with the reclaim that checks
/// the attempt ([AttemptReclaimableQueueDriver]): before each reclaim it
/// runs [reserveAgain], as when another worker reserved the job since, and
/// notes which form the master called.
final class _RacingDriver
    implements ReservingQueueDriver, AttemptReclaimableQueueDriver {
  _RacingDriver(this.inner, {required this.reserveAgain});

  final QueueDriver inner;

  final Future<void> Function(Object jobId) reserveAgain;

  /// `id only` or `attempts N`, one per reclaim.
  final List<String> reclaims = [];

  AttemptReclaimableQueueDriver get _reclaimable =>
      inner as AttemptReclaimableQueueDriver;

  @override
  Future<bool> reclaim(String queue, Object jobId) async {
    reclaims.add('id only');
    await reserveAgain(jobId);
    return _reclaimable.reclaim(queue, jobId);
  }

  @override
  Future<bool> reclaimReservation(
    String queue,
    Object jobId, {
    required int attempts,
  }) async {
    reclaims.add('attempts $attempts');
    await reserveAgain(jobId);
    return _reclaimable.reclaimReservation(queue, jobId, attempts: attempts);
  }

  @override
  Duration get retryAfter => (inner as ReservingQueueDriver).retryAfter;

  @override
  Future<void> touch(QueuedJob job) =>
      (inner as ReservingQueueDriver).touch(job);

  @override
  String get name => inner.name;

  @override
  StateScope get scope => inner.scope;

  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) => inner.push(payload, queue: queue, delay: delay);

  @override
  Future<QueuedJob?> pop(String queue) => inner.pop(queue);

  @override
  Future<void> release(QueuedJob job, Duration delay) =>
      inner.release(job, delay);

  @override
  Future<void> delete(QueuedJob job) => inner.delete(job);

  @override
  Future<int> size(String queue) => inner.size(queue);

  @override
  Future<Duration?> oldestWait(String queue) => inner.oldestWait(queue);

  @override
  Future<int> clear(String queue) => inner.clear(queue);
}
