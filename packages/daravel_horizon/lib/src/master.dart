import 'dart:async';
import 'dart:io' show ProcessInfo;
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:meta/meta.dart';

import 'auto_scaler.dart';
import 'config.dart';
import 'messages.dart';
import 'pending_search.dart';
import 'reservation.dart';
import 'signals.dart';
import 'store/horizon_store.dart';
import 'worker_isolate.dart';

/// A worker isolate as the master sees it.
final class HorizonWorker {
  HorizonWorker._(this.name, this.plan);

  /// `horizon-<plan>-<n>`.
  final String name;

  /// Its supervisor.
  final SupervisorPlan plan;

  Isolate? _isolate;
  SendPort? _port;
  final Completer<void> _exited = Completer<void>();

  /// Whether it said [Exited] before it went (a clean exit).
  bool _saidExited = false;

  /// Whether it said that it could not run ([Exited.failed]).
  bool _failed = false;

  /// The queues it was last assigned, comma separated.
  String queues = '';

  /// The queues it was started with.
  String _startedOn = '';

  /// The last heartbeat (wall clock), or the spawn time before one.
  DateTime lastSeen = DateTime.now();

  /// Its last [Heartbeat].
  Heartbeat? last;

  /// The server sessions of its database connections, as last reported
  /// ([encodeSessions]).
  String sessions = '';

  /// Set once its sessions were ended after a kill or crash.
  Future<void>? _sessionsEnded;

  /// Whether it was asked to stop.
  bool stopping = false;

  /// Whether it booted (the lease applies from then on).
  bool ready = false;

  /// Whether it is being replaced for memory (a fresh one follows).
  bool recycling = false;

  /// The reclaim of its job after a lease kill, if one ran.
  Future<bool>? _reclaim;

  /// Whether [HorizonMaster.stop] killed it at its deadline: stop hands
  /// its job back, and its exit is not a crash.
  bool _killedAtStop = false;

  /// The reservation ([_reservation]) the master killed it for, when its
  /// job ran past its timeout: that attempt failed, which is not a crash.
  String? _timedOut;

  /// Whether the job of [_timedOut] is marked to fail
  /// ([HorizonMaster._markIfFails]), begun just before the kill.
  Future<bool>? _marking;

  /// Until when the reservation of that job is held for the decision
  /// ([HorizonMaster._hold]), if it could be.
  DateTime? _heldUntil;

  /// Its uuid, once marked, and whether the mark was there before its
  /// reservation ended, so before another worker could take it.
  String? _marked;
  bool _markedInTime = false;

  /// The reservation it runs now, as last reported.
  String get _reservation => '${last?.jobId}@${last?.jobReservedAtMs}';

  /// Fires when its job reaches its limit ([HorizonMaster._armLimit]), for
  /// the job named by [_limitFor] (its id and reservation).
  Timer? _limitTimer;
  String? _limitFor;

  /// Whether a timer waits for its job's limit: while it runs a job of a
  /// queue that reserves, never once the job ended or the master stopped.
  bool get limitArmed => _limitTimer != null;

  /// Whether its job was left to `retry_after` rather than reclaimed (too
  /// late: another worker may hold it already).
  bool _leftToRetryAfter = false;

  /// Whether reclaiming its job threw (the job stays reserved until
  /// `retry_after`).
  bool _reclaimFailed = false;

  /// Whether it runs a job now.
  bool get busy => last?.jobId != null;

  /// Completes when the isolate is gone.
  Future<void> get exited => _exited.future;

  void _send(WorkerCommand command) => _port?.send(command);
}

/// Told about what the master does: `WorkerKilled` reasons and scaling.
typedef HorizonEventSink = void Function(
  String event,
  Map<String, Object?> data,
);

/// Runs the supervisors of [config] (Blueprint #134 §3.4): a pool of worker
/// isolates per plan, sized by the auto-scaler ([decide]) every
/// `balanceCooldown`, each worker polling the queues its share says.
///
/// An idle worker silent longer than its lease ([idleLease]: four
/// heartbeats, longer on a SQLite file queue) is killed; a master that runs
/// late defers that judgment at most three lease rounds, which for a master
/// that stays late is more than three heartbeats. A worker running a job is
/// judged by that job's
/// contract instead, since synchronous work blocks its heartbeats too: it
/// is killed once the job runs past the timeout the processor enforces
/// plus `killGrace` (a margin before `retry_after` at the latest), the
/// attempt counted as timed out and the job made available at once
/// ([ReclaimableQueueDriver]; left to `retry_after` when that close to it); a job with no tries left then fails on its
/// next pop, as after any timeout. Only a worker that goes down on its
/// own while running a job counts towards quarantine (`quarantineAfter`).
/// Workers that exit are started again, after a backoff when they crashed.
/// [stop] drains.
final class HorizonMaster {
  /// A master of [config]'s plans, building worker applications with
  /// [factory]; [driver] and [defaultConnection] are where it reads queue
  /// sizes and reclaims jobs.
  HorizonMaster(
    this.factory,
    this.config, {
    required this.driver,
    required this.logger,
    this.defaultConnection,
    this.coordinator,
    this.store,
    HorizonStore? horizonStore,
    this.failedJobs,
    this.signals,
    this.isDownForMaintenance,
    this.name = 'horizon',
    this.onTerminate,
    this.restartAfterKill,
    this.onRestartNeeded,
    this.terminateSession,
    this.workerIdleTransactionTimeout,
    Duration? idleLease,
    this.onEvent,
    this.failsAfterTimeout,
    Duration Function(int crashes)? crashDelay,
  }) : _crashDelay = crashDelay ?? _defaultCrashDelay,
       idleLease = idleLease ?? HorizonConfig.idleLease(config.heartbeat),
       horizonStore =
           horizonStore ??
           (store == null ? null : ProcessHorizonStore(() => store));

  /// Builds each worker's application (`createApp`, top-level).
  final ApplicationFactory factory;

  /// The plans and limits.
  final HorizonConfig config;

  /// The queue connection of a plan (`null`: the default one).
  final QueueDriver Function(String? connection) driver;

  /// The name of the default queue connection: a job quarantined there is
  /// recorded, and so retried, under it.
  final String? defaultConnection;

  /// Logs spawns, crashes and kills.
  final Logger logger;

  /// The process's coordinator, shared with the workers.
  final SendPort? coordinator;

  /// The coordinator of the `process` store ([ProcessHorizonStore]), when
  /// no [horizonStore] is given. Without either, no rate is measured.
  final CoordinatorChannel? store;

  /// Where the rates of the auto-scaler come from and where snapshots are
  /// taken: the store the workers record into (`HORIZON_STORE`), else the
  /// `process` store behind [store].
  final HorizonStore? horizonStore;

  /// Where a quarantined job is recorded (`failed_jobs`).
  final FailedJobProvider? failedJobs;

  /// Where `horizon:pause`, `horizon:continue` and `horizon:terminate` are
  /// read from (`QueueManager.signalStore`); none without it.
  final CacheRepository? signals;

  /// Whether the application is down (`QueueManager.isDownForMaintenance`):
  /// an `auto` supervisor without `force` is not scaled then, since its
  /// workers wait. Every one is scaled when null.
  final Future<bool> Function()? isDownForMaintenance;

  /// This Horizon's name in [HorizonSignals] (`HORIZON_NAME`).
  final String name;

  /// Called after `horizon:terminate` stopped the workers.
  final void Function()? onTerminate;

  /// How long `horizon:terminate` waits for running jobs before it kills
  /// their workers: the timeout it gives [stop]
  /// (`HORIZON_SHUTDOWN_TIMEOUT` for `dartisan horizon`).
  @internal
  Duration shutdownTimeout = const Duration(seconds: 30);

  /// How long a worker may take from its start until it is ready, its
  /// application built and booted, before it is killed (reason `boot`) and
  /// replaced. Nothing shows sooner that it hangs: it sends no heartbeat
  /// while it boots.
  @internal
  Duration bootTimeout = const Duration(minutes: 1);

  /// How long the master waits for one answer of a queue or a store before
  /// it asks again in its next round: a question that is never answered
  /// must not be its last. Longer than the limits the drivers have of their
  /// own.
  @internal
  Duration answerTimeout = const Duration(minutes: 1);

  /// Why a kill needs a fresh process, or null when it does not: `sqlite_lock`
  /// for a SQLite file queue ([HorizonConfig.onSqliteFile]), whose write
  /// lock a killed worker keeps, or `sessions_not_terminable` for a
  /// database whose driver cannot end a killed worker's sessions
  /// ([SessionTerminatingDriver]). After the first kill the master calls
  /// [onRestartNeeded] once (`dartisan horizon` drains and exits 75).
  final String? restartAfterKill;

  /// Called once after the first kill when [restartAfterKill] is set.
  final void Function()? onRestartNeeded;

  bool _restartRequested = false;

  /// Ends a server session (`connection`, `id`) a killed worker reported
  /// ([Heartbeat.sessions]), so the server rolls back what it left open
  /// before the job is reclaimed; `false` when the server knew no such
  /// session. Without it, sessions are left to the server's
  /// `DB_IDLE_TRANSACTION_TIMEOUT`.
  final Future<bool> Function(String connection, String id)? terminateSession;

  /// `DB_IDLE_TRANSACTION_TIMEOUT` for the workers' applications
  /// ([HorizonConfig.workerIdleTransactionTimeout]); null leaves theirs.
  final Duration? workerIdleTransactionTimeout;

  /// How long an idle worker may stay silent before it is killed (reason
  /// `lease`): [HorizonConfig.idleLease], four heartbeats unless given (the
  /// commands give the SQLite file queue its longer one).
  final Duration idleLease;

  /// When the lease check last ran, and how many late rounds in a row it
  /// deferred ([HorizonConfig.deferLeaseRound]).
  DateTime? _lastLeaseCheck;
  int _deferredLeaseRounds = 0;

  /// Told about kills and scaling decisions.
  final HorizonEventSink? onEvent;

  /// Whether a job whose worker was killed past its timeout fails now
  /// (`JobProcessor.failsAfterTimeout`, the rule `queue:work` applies to
  /// its own timeouts): it reads the job's retry settings and the
  /// `job-exceptions:<uuid>` count only. That count lives in the queue's
  /// unique-lock store (`QUEUE_UNIQUE_LOCK_STORE`: `database`, `redis` or
  /// `process` by default), which the master and the workers of a process
  /// share; an isolate-scoped `memory` store would count apart in each
  /// isolate, as it already does between workers.
  /// Without it, every such job is made available again.
  final Future<bool> Function(JobPayload payload, int attempts, {int? tries})?
  failsAfterTimeout;

  /// The least time between two `LongWaitDetected` of one queue.
  static const Duration longWaitEvery = Duration(minutes: 5);

  /// When each `connection:queue` last had a `LongWaitDetected` (wall
  /// clock).
  final Map<String, DateTime> _longWaits = {};

  final Duration Function(int crashes) _crashDelay;

  static Duration _defaultCrashDelay(int crashes) =>
      crashes > 5 ? const Duration(minutes: 1) : Duration(seconds: crashes);

  final Map<String, List<HorizonWorker>> _pools = {};
  final Map<String, ScalingState> _states = {};
  final Map<String, int> _next = {};
  final Map<String, List<DateTime>> _crashes = {};
  final List<Timer> _timers = [];
  final ReceivePort _reports = ReceivePort();
  bool _stopping = false;
  bool _paused = false;

  /// Set when [stop] is done: the application may have closed its
  /// connections, and a query would open one that nobody closes, which
  /// keeps the process from ending.
  bool _stopped = false;

  /// What still uses the queue or a store on its own, for [stop] to wait
  /// for ([_settle]): the reclaim of a killed worker's job, a status write.
  final Set<Future<void>> _settling = {};

  /// Keeps [work] in [_settling] until it ends, and returns it.
  Future<T> _settle<T>(Future<T> work) {
    final done = work.then<void>((_) {}, onError: (Object _) {});
    _settling.add(done);
    unawaited(done.whenComplete(() => _settling.remove(done)));
    return work;
  }

  /// Waits for [_settling], and what that starts, for [limit] at most.
  Future<void> _settled(Duration limit) async {
    final watch = Stopwatch()..start();
    while (_settling.isNotEmpty) {
      final left = limit - watch.elapsed;
      if (left <= Duration.zero) {
        logger.warning(
          'Horizon stops without waiting longer for the queue or a store. '
          'The job of a worker that just died may stay reserved until '
          'retry_after.',
        );
        return;
      }
      await Future.wait([..._settling])
          .timeout(left, onTimeout: () => const <void>[]);
    }
  }

  /// Ends every deadline of [_answer] still running, for [stop].
  final Set<void Function()> _deadlines = {};

  /// What [asked] answers, given up after [limit] ([answerTimeout] unless
  /// given), or when [stop] is done: unlike that of `Future.timeout`, the
  /// timer goes then, which would keep the process from ending.
  Future<T> _answer<T>(Future<T> asked, {Duration? limit}) {
    final after = limit ?? answerTimeout;
    final answer = Completer<T>();
    void giveUp() {
      if (!answer.isCompleted) {
        answer.completeError(
          TimeoutException('No answer', after),
          StackTrace.current,
        );
      }
    }

    final timer = Timer(after, giveUp);
    void end() {
      timer.cancel();
      giveUp();
    }

    _deadlines.add(end);
    asked.then(
      (value) {
        if (!answer.isCompleted) {
          answer.complete(value);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!answer.isCompleted) {
          answer.completeError(error, stackTrace);
        }
      },
    );
    return answer.future.whenComplete(() {
      if (timer.isActive) {
        timer.cancel();
      }
      _deadlines.remove(end);
    });
  }

  /// The workers of [plan] now.
  List<HorizonWorker> workers(String plan) =>
      List.unmodifiable(_pools[plan] ?? const <HorizonWorker>[]);

  /// The last scaling state of [plan].
  ScalingState? state(String plan) => _states[plan];

  /// Starts every plan at `minProcesses` and its timers. When that fails,
  /// the workers started before are stopped first: a caller that tries
  /// again would add a second set beside them.
  Future<void> start() async {
    try {
      await _start();
    } on Object {
      await stop(timeout: shutdownTimeout);
      rethrow;
    }
  }

  Future<void> _start() async {
    _reports.listen(_onReport);
    _startedAt = DateTime.now().microsecondsSinceEpoch;
    // Asked at once: the sooner it answers, the less a command of before the
    // start can look like a later one ([_readBaseline]).
    final baseline = signals == null ? null : _readBaseline();
    for (final plan in config.plans) {
      _pools[plan.name.value] = [];
      _states[plan.name.value] = const ScalingState();
      await _resize(plan, plan.minProcesses, _spreadAll(plan));
      if (_stopping) {
        return; // Stopped meanwhile: nobody would cancel a timer made now.
      }
      if (plan.balance == BalanceStrategy.auto) {
        _timers.add(
          Timer.periodic(
            plan.balanceCooldown,
            (_) => unawaited(_settle(_tick(plan))),
          ),
        );
      } else {
        await balance(plan);
        if (_stopping) {
          return;
        }
      }
    }
    _timers.add(Timer.periodic(config.heartbeat, (_) => _checkLeases()));
    if (baseline != null) {
      await baseline;
      if (_stopping) {
        return;
      }
      _timers.add(
        Timer.periodic(const Duration(seconds: 1), (_) {
          // A read slower than a second must not let a second poll read the
          // same command and run it again.
          if (_polling) {
            return;
          }
          _polling = true;
          unawaited(_poll().whenComplete(() => _polling = false));
        }),
      );
      // Its state, for `horizon:status` and `horizon:list` in any process
      // that shares the store.
      await _publishStatus();
      if (_stopping) {
        return;
      }
      _timers.add(
        Timer.periodic(HorizonSignals.statusEvery, (_) => _publish()),
      );
    }
    if (config.memoryLimit > 0) {
      _timers.add(Timer.periodic(memoryCheck, (_) => _checkMemory(_rss())));
    }
  }

  // -- Commands from other processes (HorizonSignals) --------------------

  /// The moment of the last command seen; null while the store could not be
  /// read since the start ([_readBaseline]).
  int? _signalAt;

  /// The moment of [start], as [HorizonSignals.send] writes one.
  int _startedAt = 0;

  /// Whether a poll of the signal store is under way.
  bool _polling = false;

  /// The status write under way ([_publish]).
  Future<void>? _publishing;

  /// The plans whose periodic evaluation is under way.
  final Set<String> _balancing = {};

  /// The periodic evaluation of [plan]: skipped while the previous one
  /// still runs (a queue slower than the cooldown), since two evaluations
  /// read the same pool and would both resize it.
  Future<void> _tick(SupervisorPlan plan) async {
    final name = plan.name.value;
    if (!_balancing.add(name)) {
      return;
    }
    try {
      await balance(plan);
    } on Object catch (e) {
      if (!_stopped) {
        logger.warning('Horizon could not balance [$name]: $e');
      }
    } finally {
      _balancing.remove(name);
    }
  }

  /// Commands sent before this master started are not its own: the last of
  /// them, a `horizon:terminate` often, still is in the store. The first
  /// reading that succeeds, whenever that is, leaves out what is not later
  /// than [start], and what is later than now: it comes from a machine whose
  /// clock is ahead, and says nothing of the start. In doubt a command is an
  /// old one, also one of the clock tick of the start: to send it again is
  /// less than a master that stops itself.
  Future<void> _readBaseline() async {
    try {
      final last = await _answer(HorizonSignals.read(signals, name));
      final at = last?.$2 ?? 0;
      final now = DateTime.now().microsecondsSinceEpoch;
      _signalAt = at > _startedAt && at <= now ? _startedAt : at;
    } on Object catch (e) {
      if (!_stopped) {
        logger.warning('Could not read the Horizon signal: $e');
      }
    }
  }

  Future<void> _poll() async {
    if (_signalAt == null) {
      await _readBaseline();
    }
    final since = _signalAt;
    if (since == null) {
      return;
    }
    final List<(String, int)> commands;
    try {
      commands = await _answer(HorizonSignals.readSince(signals, name, since));
    } on Object catch (e) {
      if (!_stopped) {
        logger.warning('Could not read the Horizon signal: $e');
      }
      return;
    }
    for (final (command, at) in commands) {
      // Another reading, begun while this one waited for the store, may
      // have taken it.
      if (at > _signalAt! && !_stopping) {
        _signalAt = at;
        _obey(command);
      }
    }
  }

  /// Does what [command] says. Nothing here waits, so commands read
  /// together are done in the order they were sent.
  void _obey(String command) {
    logger.info('Horizon command: $command.');
    switch (command) {
      case 'pause':
        pause();
      case 'continue':
        resume();
      case final String command when command.startsWith('pause-supervisor:'):
        pauseSupervisor(command.substring('pause-supervisor:'.length));
      case final String command when command.startsWith('continue-supervisor:'):
        resumeSupervisor(command.substring('continue-supervisor:'.length));
      case 'terminate':
        unawaited(
          stop(timeout: shutdownTimeout).then((_) => onTerminate?.call()),
        );
      case 'snapshot':
        // horizon:snapshot: the store lives in this process's coordinator.
        // One after the other: two at once would count the same jobs.
        _snapshots = _snapshots.then((_) => snapshot());
        unawaited(_settle(_snapshots));
    }
  }

  /// The snapshots asked for by a command, which run in turn.
  Future<void> _snapshots = Future.value();

  /// Takes a metric snapshot in the store (`horizon:snapshot`).
  Future<void> snapshot() async {
    try {
      await horizonStore?.snapshot();
    } on Object catch (e) {
      logger.warning('Horizon snapshot failed: $e');
    }
  }

  /// The state [HorizonSignals.status] reads: running or paused, the
  /// supervisors paused on their own, and the workers of each.
  Map<String, Object?> status() => <String, Object?>{
    'state': _stopping ? 'inactive' : (_paused ? 'paused' : 'running'),
    'at': DateTime.now().millisecondsSinceEpoch,
    if (_pausedPlans.isNotEmpty) 'paused': [..._pausedPlans],
    'supervisors': {
      for (final MapEntry(key: plan, value: pool) in _pools.entries)
        plan: [
          for (final w in pool)
            {
              'name': w.name,
              'queues': w.queues,
              'processed': w.last?.processed ?? 0,
              'busy': w.busy,
              // Running a job that blocks its event loop: not reporting,
              // but not lost (it is judged by the job's timeout).
              if (w.busy && _silentFor(w) > config.heartbeat * 2)
                'silentMs': _silentFor(w).inMilliseconds,
              if (w.stopping) 'stopping': true,
            },
        ],
    },
    if (_timeouts.isNotEmpty) 'timedOut': [..._timeouts],
  };

  Duration _silentFor(HorizonWorker w) => DateTime.now().difference(w.lastSeen);

  /// The last jobs whose worker the master killed for their timeout
  /// (newest last), for `horizon:status`.
  final List<Map<String, Object?>> _timeouts = [];

  /// Writes the status, unless a write is under way: a slow store gets one
  /// at a time, not a pile of them.
  void _publish() {
    _publishing ??= _publishStatus().whenComplete(() => _publishing = null);
  }

  /// Writes the status once more, after the one under way, for
  /// [_leastSettling] each at most.
  Future<void> _publishLast() async {
    await _publishing?.timeout(_leastSettling, onTimeout: () {});
    try {
      await _publishStatus().timeout(_leastSettling);
    } on TimeoutException {
      logger.warning(
        'Horizon stops without its last status: the store does not answer.',
      );
    }
  }

  /// Given up before the next one is due ([HorizonSignals.statusEvery]),
  /// which is not written while this one is under way: the status before
  /// this one would run out by the one after it.
  Future<void> _publishStatus() async {
    try {
      await _answer(
        HorizonSignals.publishStatus(signals, name, status()),
        limit: HorizonSignals.statusEvery * 0.8,
      );
    } on Object catch (e) {
      logger.warning('Could not publish the Horizon status: $e');
    }
  }

  // -- Memory (HORIZON_MEMORY_LIMIT) --------------------------------------

  /// How often the process's memory is compared with `memoryLimit`.
  static const Duration memoryCheck = Duration(seconds: 5);

  /// The process's resident memory; replaceable for tests.
  int Function() rssReader = _defaultRss;

  static int _defaultRss() {
    try {
      return ProcessInfo.currentRss;
    } on Object {
      return 0;
    }
  }

  int _rss() => rssReader();

  /// Past `memoryLimit` megabytes of resident memory (the process's: worker
  /// isolates share one heap), replaces one worker, an idle one first, with
  /// a fresh one on the same queues; the next only once it is gone.
  void _checkMemory(int rss) {
    if (_stopping ||
        rss < config.memoryLimit * 1024 * 1024 ||
        _pools.values.any((pool) => pool.any((w) => w.recycling))) {
      return;
    }
    final candidates = [
      for (final pool in _pools.values)
        for (final w in pool)
          if (!w.stopping && w.ready) w,
    ]..sort((a, b) => (a.busy ? 1 : 0).compareTo(b.busy ? 1 : 0));
    if (candidates.isEmpty) {
      return;
    }
    final w = candidates.first
      ..recycling = true
      ..stopping = true;
    w._send(const Stop());
    onEvent?.call('SupervisorLooped', {
      'plan': w.plan.name.value,
      'reason': 'memory',
      'worker': w.name,
      'rss': rss,
    });
  }

  /// Every queue of [plan] for each of [count] workers.
  List<String> _spreadAll(SupervisorPlan plan) => [
    [for (final q in plan.queues) q.value].join(','),
  ];

  /// Tells [onEvent] `LongWaitDetected` for each queue of [connection]
  /// whose oldest job waits past its threshold, at most once per queue
  /// every [longWaitEvery] (wall clock); never for a queue whose threshold
  /// is 0, as in Laravel. Called by [balance].
  void detectLongWaits(String connection, List<QueueLoad> loads) {
    for (final load in loads) {
      final wait = load.oldestWait;
      if (wait == null ||
          wait <= load.targetWait ||
          load.targetWait == Duration.zero) {
        continue;
      }
      final key = '$connection:${load.queue.value}';
      final now = DateTime.now();
      final last = _longWaits[key];
      if (last != null && now.difference(last) < longWaitEvery) {
        continue;
      }
      _longWaits[key] = now;
      onEvent?.call('LongWaitDetected', {
        'connection': connection,
        'queue': load.queue.value,
        'seconds': wait.inSeconds,
        'threshold': load.targetWait.inSeconds,
      });
    }
  }

  /// One evaluation of [plan]: reads its queues and applies [decide].
  Future<ScalingDecision> balance(SupervisorPlan plan) async {
    final name = plan.name.value;
    final queue = driver(plan.connection);
    final loads = <QueueLoad>[];
    // Asked before each read: one after the stop would open a connection.
    void running() {
      if (_stopped) {
        throw StateError('Horizon has stopped.');
      }
    }

    for (final q in plan.queues) {
      running();
      final size = await _answer(queue.size(q.value));
      running();
      final wait = await _answer(queue.oldestWait(q.value));
      running();
      final (arrival, service) = await _rates(q.value);
      loads.add(
        QueueLoad(
          queue: q,
          size: size,
          oldestWait: wait,
          arrivalRate: arrival,
          serviceTime: service,
          targetWait: config.waitFor(queue.name, q.value),
        ),
      );
    }
    // The listeners of a long wait may use the application.
    running();
    detectLongWaits(queue.name, loads);
    final previous = ScalingState(
      workers: _pools[name]?.where((w) => !w.stopping).length ?? 0,
      arrival: _states[name]?.arrival ?? const {},
      service: _states[name]?.service ?? const {},
      calm: _states[name]?.calm ?? 0,
    );
    // Paused, the queue grows because nobody works it, and more workers
    // would not either: not scaled until it goes on, as in Laravel. The same
    // while the application is down. A fixed pool has one evaluation only,
    // which gives it its workers.
    if (plan.balance == BalanceStrategy.auto && !plan.force) {
      await _lookIfDown();
    }
    final paused = _scalingPaused(plan);
    final decision = paused
        ? ScalingDecision(
            total: previous.workers,
            perQueue: const {},
            shared: previous.workers,
            reason: _paused || _pausedPlans.contains(name) ? 'paused' : 'down',
            state: previous,
          )
        : decide(
            ScalingInput(
              plan: plan,
              queues: loads,
              alpha: config.ewmaAlpha,
              jobsPerProcess: config.jobsPerProcess,
            ),
            previous,
          );
    _states[name] = decision.state;
    final assignments = <String>[
      for (final MapEntry(key: q, value: n) in decision.perQueue.entries)
        for (var i = 0; i < n; i++) q,
      for (var i = 0; i < decision.shared; i++)
        [for (final q in plan.queues) q.value].join(','),
    ];
    if (!_stopping && !paused) {
      await _resize(plan, decision.total, assignments);
    }
    onEvent?.call('SupervisorLooped', {
      'plan': name,
      'reason': decision.reason,
      'before': previous.workers,
      'after': decision.total,
      'sizes': {for (final l in loads) l.queue.value: l.size},
    });
    return decision;
  }

  /// The jobs a second and the average run time of [queue] over the last
  /// minute, from the store; nulls when none is measured.
  Future<(double?, Duration?)> _rates(String queue) async {
    final store = horizonStore;
    if (store == null) {
      return (null, null);
    }
    try {
      final rates = await _answer(store.rates(queue));
      final avg = rates['avg_ms'] as num?;
      return (
        (rates['per_second'] as num?)?.toDouble(),
        avg == null ? null : Duration(microseconds: (avg * 1000).round()),
      );
    } on Object {
      return (null, null);
    }
  }

  /// [total] workers for [plan], given [assignments] (one queue list per
  /// worker, extra workers getting the last one); stops idle workers first.
  Future<void> _resize(
    SupervisorPlan plan,
    int total,
    List<String> assignments,
  ) async {
    final pool = _pools[plan.name.value]!;
    final live = [
      for (final w in pool)
        if (!w.stopping) w,
    ];
    if (live.length > total) {
      final idleFirst = [...live]
        ..sort((a, b) => (a.busy ? 1 : 0).compareTo(b.busy ? 1 : 0));
      for (final w in idleFirst.take(live.length - total)) {
        w.stopping = true;
        w._send(const Stop());
      }
    }
    final keep = [
      for (final w in pool)
        if (!w.stopping) w,
    ];
    String queuesFor(int i) => assignments.isEmpty
        ? _spreadAll(plan).first
        : assignments[i < assignments.length ? i : assignments.length - 1];
    _shared[plan.name.value] = [for (var i = 0; i < total; i++) queuesFor(i)];
    for (var i = 0; i < keep.length; i++) {
      final queues = queuesFor(i);
      if (keep[i].queues != queues) {
        keep[i].queues = queues;
        keep[i]._send(Assign(queues));
      }
    }
    // Counted again on each spawn: a worker joins the pool before its
    // spawn is awaited, and a resize the caller did not wait for may run
    // beside this one. A worker that went down waits for its delay
    // ([_replaceLater]), and its place is taken: the resize would start the
    // next at once, over and over. An evaluation of an `auto` pool fills
    // the places that were vacant before it, and ends their delays.
    final vacant = _vacancies(plan);
    final before = {if (plan.balance == BalanceStrategy.auto) ...vacant};
    int taken() =>
        pool.where((w) => !w.stopping).length +
        vacant.difference(before).length;
    while (taken() < total && !_stopping && !_scalingPaused(plan)) {
      if (vacant.intersection(before).firstOrNull case final delay?) {
        delay.cancel();
        vacant.remove(delay);
        _timers.remove(delay);
      }
      await _spawn(plan, queuesFor(taken()));
    }
  }

  /// Whether [plan] is not scaled now: an `auto` one that is paused, or
  /// whose workers wait because the application is down.
  bool _scalingPaused(SupervisorPlan plan) =>
      plan.balance == BalanceStrategy.auto &&
      (_paused ||
          _pausedPlans.contains(plan.name.value) ||
          _down && !plan.force);

  /// Whether the application was down at the last look ([_lookIfDown]).
  bool _down = false;

  /// One that fails or does not end leaves the state as it was.
  Future<void> _lookIfDown() async {
    try {
      if (isDownForMaintenance?.call() case final asked?) {
        _down = await _answer(asked, limit: const Duration(seconds: 5));
      }
    } on Object catch (error) {
      logger.debug('Horizon: could not see whether it is down: $error');
    }
  }

  /// The delays of the workers of [plan] that are gone and wait to be
  /// replaced ([_replaceLater]).
  Set<Timer> _vacancies(SupervisorPlan plan) => _vacant[plan.name.value] ??= {};
  final Map<String, Set<Timer>> _vacant = {};

  /// The queues of each worker of a pool, as [_resize] shared them out last.
  final Map<String, List<String>> _shared = {};

  Future<HorizonWorker> _spawn(SupervisorPlan plan, String queues) async {
    final planName = plan.name.value;
    final n = _next[planName] = (_next[planName] ?? 0) + 1;
    final worker = HorizonWorker._('horizon-$planName-$n', plan)
      ..queues = queues
      .._startedOn = queues;
    _pools[planName]!.add(worker);
    // Spawned paused, so its exit is reported on the report port, after
    // its Exited if it sent one (one port keeps the order): an exit
    // without Exited first is a crash.
    final Isolate isolate;
    try {
      isolate = await Isolate.spawn(
        horizonWorkerMain,
        HorizonWorkerStart(
          factory: factory,
          name: worker.name,
          queues: queues,
          master: _reports.sendPort,
          heartbeat: config.heartbeat,
          coordinator: coordinator,
          connection: plan.connection,
          tries: plan.tries,
          backoffSeconds: plan.backoff == null
              ? null
              : [for (final b in plan.backoff!) b.inSeconds],
          timeout: plan.timeout,
          sleep: plan.sleep,
          force: plan.force,
          maxJobs: plan.maxJobs,
          maxTime: plan.maxTime,
          idleTransactionTimeout: workerIdleTransactionTimeout,
        ),
        debugName: worker.name,
        paused: true,
      );
    } on Object {
      // Never started: a worker left in the pool without an isolate would
      // count as running for ever (a resize would never replace it).
      _pools[planName]?.remove(worker);
      rethrow;
    }
    isolate
      ..addOnExitListener(
        _reports.sendPort,
        response: <Object>['gone', worker.name],
      )
      ..addErrorListener(_reports.sendPort);
    if (worker.stopping) {
      // Stopped while it was being started: [stop] may be past its deadline,
      // and nobody would supervise it. It has run nothing yet.
      isolate.kill(priority: Isolate.immediate);
      return worker;
    }
    isolate.resume(isolate.pauseCapability!);
    worker._isolate = isolate;
    logger.info('Horizon worker ${worker.name} started on [$queues].');
    return worker;
  }

  HorizonWorker? _worker(String name) {
    for (final pool in _pools.values) {
      for (final w in pool) {
        if (w.name == name) {
          return w;
        }
      }
    }
    return null;
  }

  void _onReport(Object? message) {
    switch (message) {
      case [final String name, final SendPort port]:
        // A worker's first message: where it takes commands.
        final w = _worker(name);
        w?._port = port;
        if (w != null) {
          // What it was told before it could hear it.
          if (w.queues != w._startedOn) {
            port.send(Assign(w.queues));
          }
          if (_isPaused(w)) {
            port.send(const Pause());
          }
          if (w.stopping) {
            port.send(const Stop());
          }
        }
      case ['gone', final String name]:
        final w = _worker(name);
        if (w != null) {
          _onGone(w, crashed: !w._saidExited);
        }
      case ['booting', final String name, final String sessions]:
        // Only that: how long it boots is counted from its start.
        _worker(name)?.sessions = sessions;
      case ['judge', final String name, final String reservation]:
        // Sent by [_checkGrace]: its worker's earlier reports are read.
        if (_worker(name) case final w?) {
          _checkGrace(w, heard: reservation);
        }
      case [final String? error, final String? stack]:
        // An uncaught error of a worker (addErrorListener); fatal ones end
        // it, and its exit follows.
        logger.error('Horizon worker error: $error\n$stack');
      case final Ready ready:
        _worker(ready.worker)
          ?..ready = true
          ..sessions = ready.sessions
          ..lastSeen = DateTime.now();
      case final Heartbeat beat:
        final w = _worker(beat.worker);
        if (w != null) {
          w
            ..last = beat
            ..sessions = beat.sessions
            ..lastSeen = DateTime.now();
          _checkGrace(w);
        }
      case final Exited exited:
        _worker(exited.worker)
          ?.._saidExited = true
          .._failed = exited.code == Exited.failed;
    }
  }

  /// How long, from its reservation, the job [w] runs may go on before its
  /// isolate is killed: the timeout the processor enforces for it (the
  /// plan's `timeout` when set, otherwise the job's own) plus `killGrace`,
  /// but never later than [_reclaimMargin] before the driver's reservation
  /// ends ([_reservationExpiry]): from then on the driver may give the job
  /// to another worker, which would run it beside this one. Null when [w]
  /// runs no job.
  ///
  /// The processor counts its timeout from the start of `handle`, this
  /// limit from the reservation: earlier by the job's `fromJson` and its
  /// middleware, a difference `killGrace` covers in the usual case. It is
  /// not the processor's timeout to the millisecond.
  Duration? _jobLimit(HorizonWorker w) {
    final beat = w.last;
    if (beat == null || beat.jobId == null || beat.jobReservedAtMs == null) {
      return null;
    }
    final timeout = switch (beat.jobTimeoutMs) {
      final int ms => Duration(milliseconds: ms),
      // A worker of an older release, which does not report it: the plan's
      // timeout, otherwise the default of `Job.timeout` (one minute, also
      // what a payload without `timeout` reads as).
      null => w.plan.timeout ?? const Duration(minutes: 1),
    };
    // 0 or less is no time limit: then only the reservation's end counts.
    final limit = timeout > Duration.zero
        ? timeout + config.killGrace
        : const Duration(days: 365);
    final expiry = _reservationExpiry(w);
    if (expiry == null) {
      return limit;
    }
    final cap = expiry
        .subtract(_reclaimMargin)
        .difference(DateTime.fromMillisecondsSinceEpoch(beat.jobReservedAtMs!));
    return limit < cap ? limit : cap;
  }

  /// When the driver may give [w]'s job to another worker
  /// ([reservationExpiry], with this connection's `retry_after`); a worker
  /// whose driver counts with another `retry_after` is warned about once
  /// per supervisor ([_warnRetryAfter]). Null for a driver that does not
  /// reserve.
  ///
  /// The time is the clock of the process that pops next. Horizon's
  /// workers run in this process, on this clock; a worker in another
  /// process or host whose clock is δ ahead may take the job δ earlier,
  /// which only [_reclaimMargin] (less the master's own lateness) covers.
  /// The master compares with `DateTime.now()`, the drivers write with
  /// `Clock.now()`: the same in production, not while an application
  /// freezes or moves its `Clock` (a test) with Horizon running.
  DateTime? _reservationExpiry(HorizonWorker w) {
    final retryAfter = _retryAfter(w);
    final beat = w.last;
    if (retryAfter == null || beat == null) {
      return null;
    }
    final (:expiry, :mismatch) = reservationExpiry(
      retryAfter: retryAfter,
      reservedAtMs: beat.jobReservedAtMs,
      reservedUntilMs: beat.jobReservedUntilMs,
      reportedRetryAfterMs: beat.jobRetryAfterMs,
    );
    if (mismatch) {
      _warnRetryAfter(w, beat.jobRetryAfterMs!, retryAfter);
    }
    return expiry;
  }

  /// The supervisors already warned by [_warnRetryAfter].
  final Set<String> _retryAfterWarned = <String>{};

  void _warnRetryAfter(HorizonWorker w, int theirsMs, Duration ours) {
    if (!_retryAfterWarned.add(w.plan.name.value)) {
      return;
    }
    logger.warning(
      'Horizon supervisor ${w.plan.name.value}: its workers\' queue counts '
      'retry_after as $theirsMs ms, the master\'s connection as '
      '${ours.inMilliseconds} ms. The master kills a blocked job by the '
      'earlier of the two, up to a second early; give both the same '
      'QUEUE_RETRY_AFTER.',
    );
  }

  /// The `retry_after` of [w]'s connection, for a driver that reserves.
  Duration? _retryAfter(HorizonWorker w) => switch (driver(w.plan.connection)) {
    final ReservingQueueDriver reserving => reserving.retryAfter,
    _ => null,
  };

  /// How long before the reservation ends ([_reservationExpiry]) the master
  /// kills a blocked worker, and after which it no longer reclaims its job:
  /// a heartbeat, at least a second. It covers the master deciding late
  /// (a timer per job, [_armLimit], fires on time unless this isolate is
  /// busy) and the kill itself (an isolate in a synchronous loop exits
  /// about 0.1 ms after `Isolate.kill`, 1 ms at most in 30 runs).
  Duration get _reclaimMargin => config.reclaimMargin;

  /// A worker running a job is judged by that job's contract, not by its
  /// heartbeats: a handler doing synchronous work sends none, and is
  /// killed only past [_jobLimit] (reason `timeout`). Called on each
  /// heartbeat, by the master's periodic timer and by the job's own timer
  /// ([_armLimit]), so a worker that has gone silent is judged on time.
  ///
  /// It kills only once every report that had arrived is read, for the
  /// reservation that was asked about then ([heard]): another one, begun
  /// meanwhile, may be over in reports not read yet, and is asked about anew.
  ///
  /// Returns whether [w] runs a job (then the lease does not apply).
  bool _checkGrace(HorizonWorker w, {String? heard}) {
    final limit = _jobLimit(w);
    if (limit == null) {
      _disarmLimit(w);
      return false;
    }
    final started = DateTime.fromMillisecondsSinceEpoch(
      w.last!.jobReservedAtMs!,
    );
    if (w._isolate != null && DateTime.now().difference(started) > limit) {
      if (heard != w._reservation) {
        // Behind what the worker has sent already: a master that was held
        // up may find there that this job is over, and another one runs.
        _reports.sendPort.send(<Object>['judge', w.name, w._reservation]);
        return true;
      }
      w._timedOut = w._reservation;
      // Asked before the kill, and not waited for: a blocked job goes on
      // until it is killed. The mark names the attempt, and hits only a later
      // one, so it may come first.
      w._marking = _settle(_markIfFails(w, limit));
      _kill(w, 'timeout', reclaim: false);
    } else {
      _armLimit(w, started.add(limit));
    }
    return true;
  }

  /// Runs [_checkGrace] for [w] just past [deadline], once per job: a
  /// blocked worker sends no heartbeat, and the periodic check alone could
  /// come a whole heartbeat late, which is the whole [_reclaimMargin].
  void _armLimit(HorizonWorker w, DateTime deadline) {
    final beat = w.last!;
    // A new job, or the same one whose reservation was extended.
    final key =
        '${beat.jobId}@${beat.jobReservedAtMs}:${beat.jobReservedUntilMs}';
    if (w._limitFor == key && w._limitTimer != null) {
      return;
    }
    _disarmLimit(w);
    w._limitFor = key;
    final wait = deadline.difference(DateTime.now());
    w._limitTimer = Timer(
      (wait.isNegative ? Duration.zero : wait) +
          const Duration(milliseconds: 1),
      () {
        w._limitTimer = null;
        if (w._limitFor == key && w._isolate != null) {
          _checkGrace(w);
        }
      },
    );
  }

  void _disarmLimit(HorizonWorker w) {
    w._limitTimer?.cancel();
    w._limitTimer = null;
    w._limitFor = null;
  }

  /// Idle workers silent longer than [idleLease] are killed (reason
  /// `lease`), and those not ready after [bootTimeout] (reason `boot`). A job is reclaimed only when the worker reported it (a
  /// worker reports a job the moment it reserves it); one reserved but not
  /// reported yet comes back after `retry_after`. Workers running a job
  /// are left to [_checkGrace], every round.
  ///
  /// A round that runs late (this isolate was busy) may read heartbeats it
  /// has not handled yet, which wait behind it: it kills nobody, at most
  /// three rounds in a row ([HorizonConfig.deferLeaseRound]), and the first
  /// one deferred is logged as a warning with how late it ran.
  void _checkLeases() {
    final now = DateTime.now();
    final previous = _lastLeaseCheck;
    _lastLeaseCheck = now;
    final late = previous == null
        ? Duration.zero
        : now.difference(previous) - config.heartbeat;
    final defer = HorizonConfig.deferLeaseRound(
      late: late,
      deferred: _deferredLeaseRounds,
      heartbeat: config.heartbeat,
    );
    if (defer) {
      if (_deferredLeaseRounds == 0) {
        logger.warning(
          'Horizon master ${late.inMilliseconds} ms late: idle workers are '
          'judged on the next round.',
        );
      }
      _deferredLeaseRounds++;
    } else if (late <= HorizonConfig.lateness(config.heartbeat)) {
      _deferredLeaseRounds = 0;
    }
    for (final pool in _pools.values) {
      for (final w in [...pool]) {
        if (w._isolate == null || w._exited.isCompleted) {
          continue;
        }
        if (!w.ready) {
          // [HorizonWorker.lastSeen] is when it was started.
          if (!defer && now.difference(w.lastSeen) > bootTimeout) {
            _kill(w, 'boot', reclaim: false);
          }
          continue;
        }
        if (_checkGrace(w)) {
          continue;
        }
        if (!defer && now.difference(w.lastSeen) > idleLease) {
          _kill(w, 'lease', reclaim: true);
        }
      }
    }
  }

  void _kill(HorizonWorker w, String reason, {required bool reclaim}) {
    _disarmLimit(w);
    final isolate = w._isolate;
    if (isolate == null) {
      return;
    }
    w._isolate = null;
    isolate.kill(priority: Isolate.immediate);
    final job = w.last;
    logger.warning('Horizon worker ${w.name} killed ($reason).');
    // The killed isolate's sockets stay open while the process lives, and a
    // transaction it left keeps its locks: end its sessions first, so the
    // reclaimed job does not wait on them.
    final ended = _endSessions(w).then((result) {
      onEvent?.call('WorkerKilled', {
        'worker': w.name,
        'reason': reason,
        'job': job?.jobUuid,
        'sessionsTerminated': result.$1,
        'failed': result.$2,
      });
    });
    w._sessionsEnded = _settle(ended);
    if (restartAfterKill case final why? when !_restartRequested) {
      _restartRequested = true;
      logger.error(
        why == 'sqlite_lock'
            ? 'Horizon killed ${w.name} on a SQLite file queue: its write lock '
                  'stays held until this process restarts.'
            : 'Horizon killed ${w.name}, and the database driver cannot end '
                  'its sessions: their locks stay held until this process '
                  'restarts.',
      );
      onEvent?.call('SupervisorLooped', {
        'plan': w.plan.name.value,
        'reason': why,
        'worker': w.name,
      });
      onRestartNeeded?.call();
    }
    if (reclaim) {
      w._reclaim = _settle(ended.then((_) => _reclaim(w)));
    }
  }

  /// Ends the server sessions [w] last reported ([terminateSession]):
  /// (ended, failed).
  Future<(int, int)> _endSessions(HorizonWorker w) async {
    final terminate = terminateSession;
    final sessions = decodeSessions(w.sessions);
    w.sessions = '';
    if (terminate == null || sessions.isEmpty) {
      return (0, 0);
    }
    var ended = 0;
    var failed = 0;
    for (final MapEntry(key: connection, value: ids) in sessions.entries) {
      for (final id in ids) {
        try {
          if (await terminate(connection, id)) {
            ended++;
          }
        } on Object catch (e) {
          failed++;
          logger.error(
            // Its number: the whole id also names the database user.
            'Could not end session ${id.split(':').first} ($connection) of '
            '${w.name}: $e',
          );
        }
      }
    }
    if (ended > 0) {
      logger.info('Ended $ended database session(s) of ${w.name}.');
    }
    return (ended, failed);
  }

  /// Makes the job [w] held available again at once; true when it was
  /// still reserved.
  ///
  /// A driver with [AttemptReclaimableQueueDriver] reclaims it only while
  /// it is still the reservation [w] reported (its attempt): a job that
  /// left [w] just before the kill (released, or failed with tries left)
  /// and that another worker reserved since stays with that worker. One with
  /// [ReservationReclaimableQueueDriver] compares the reservation too: a job
  /// that was done and queued again since may have as many attempts.
  /// Another driver, or a report without an attempt, reclaims by id.
  ///
  /// Within [_reclaimMargin] of the end of the job's reservation
  /// ([_reservationExpiry]) the driver may have given it to another worker
  /// already, whose reservation a reclaim by id would release (a third
  /// worker could then run it beside the second). Then, unless the
  /// reservation was held for the decision ([_hold]), the job is left to
  /// `retry_after`, and [HorizonWorker._leftToRetryAfter] is set, whatever
  /// the driver.
  ///
  /// [pastWindow], when given, is the caller's own reading of
  /// [_pastReclaimWindow], used instead of reading it again.
  Future<bool> _reclaim(HorizonWorker w, {bool? pastWindow}) async {
    final job = w.last;
    final queue = job?.queue;
    final id = job?.jobId;
    if (_stopped) {
      w._leftToRetryAfter = true;
      return false;
    }
    final target = driver(w.plan.connection);
    if (queue == null || id == null || target is! ReclaimableQueueDriver) {
      return false;
    }
    if (pastWindow ?? _pastReclaimWindow(w)) {
      w._leftToRetryAfter = true;
      logger.info(
        'Job ${job?.jobUuid} of ${w.name} left to retry_after: it may '
        'have been given to another worker already.',
      );
      return false;
    }
    try {
      final attempt = job?.attempt;
      final done = await switch (target) {
        final ReservationReclaimableQueueDriver target when attempt != null =>
          target.reclaimReservation(
            queue,
            _key(id),
            attempts: attempt,
            reservation: job?.jobReservation,
          ),
        final AttemptReclaimableQueueDriver target when attempt != null =>
          target.reclaimReservation(queue, _key(id), attempts: attempt),
        _ => target.reclaim(queue, _key(id)),
      };
      logger.info(
        'Job ${job?.jobUuid} of ${w.name} '
        '${done ? 'reclaimed' : 'was no longer its reservation'}.',
      );
      return done;
    } on Object catch (e) {
      w._reclaimFailed = true;
      logger.error('Could not reclaim job $id: $e');
      return false;
    }
  }

  /// Whether [w]'s job is within [_reclaimMargin] of the end of its
  /// reservation ([_reservationExpiry]) or past it: the driver may have
  /// given it to another worker, so the master no longer acts on it.
  bool _pastReclaimWindow(HorizonWorker w) =>
      _pastWindow(_reservationExpiry(w));

  bool _pastWindow(DateTime? expiry) {
    if (expiry == null) {
      return false;
    }
    return !DateTime.now().isBefore(expiry.subtract(_reclaimMargin));
  }

  /// The id as the driver stores it: a number for the database queue.
  static Object _key(String id) => int.tryParse(id) ?? id;

  /// Crashes per job uuid; a job reaching `quarantineAfter` is quarantined.
  final Map<String, int> _jobCrashes = {};

  /// A worker went down while running a job: the job is reclaimed (unless
  /// the lease did it) and counted; past `quarantineAfter` crashes it goes
  /// to `failed_jobs` and leaves the queue instead of crashing the next
  /// worker too.
  Future<void> _afterCrash(HorizonWorker w) async {
    final job = w.last;
    final uuid = job?.jobUuid;
    if (job == null || job.jobId == null || job.queue == null) {
      return;
    }
    await w._sessionsEnded;
    await (w._reclaim ?? _reclaim(w));
    if (uuid == null) {
      return;
    }
    final crashes = _jobCrashes[uuid] = (_jobCrashes[uuid] ?? 0) + 1;
    if (_jobCrashes.length > 1000) {
      _jobCrashes.remove(_jobCrashes.keys.first);
    }
    if (crashes >= config.quarantineAfter && !_stopped) {
      _jobCrashes.remove(uuid);
      await _quarantine(w.plan, job.queue!, job.jobId!, uuid, crashes);
    }
  }

  /// A worker killed for running past its job's timeout ([_checkGrace]).
  /// The processor never got back control to count the attempt, so the
  /// master does what a timeout does in `queue:work`:
  /// - the attempt counts once: attempts go up when a job is reserved, and
  ///   the reclaim keeps them;
  /// - the master decides, from the retry settings the worker reported and
  ///   nothing else, whether the job fails now, by the rule of Laravel's
  ///   timeout handler ([failsAfterTimeout]: tries used up or `retryUntil`
  ///   passed, the last allowed exception, `failOnTimeout`);
  /// - a job that fails is **marked** in [signals] before it is made
  ///   available again, and the worker that reserves it next fails it
  ///   without running it, with `TimeoutExceededException` ("NAME has
  ///   timed out."): `failed_jobs`, its `failed()` hook and `JobFailed`
  ///   run there, in a worker's application, never in the master (a job
  ///   that blocked its isolate could block the master's the same way);
  /// - any other job is made available again at once (no backoff: the
  ///   driver cannot release a reserved job with a delay from outside its
  ///   worker);
  /// - it is not a crash, and never counts towards `quarantineAfter`.
  ///
  /// Unlike Laravel, a failing job is recorded at its next reservation, not
  /// at the moment of the timeout; in between it looks available. Without
  /// [signals] or [failsAfterTimeout], or once `retry_after` has passed,
  /// nothing is marked: a job with no tries left then fails on its next
  /// pop with `MaxAttemptsExceededException`, and a `failOnTimeout` job
  /// with tries left runs again.
  ///
  /// `JobExceptionOccurred` is not dispatched for the killed attempt (the
  /// master runs no worker application): the master logs a warning and
  /// tells [onEvent] `JobTimedOut`, with its `fate`.
  Future<void> _afterTimeout(HorizonWorker w) async {
    // Never fails: it runs unawaited in the master's zone.
    try {
      final job = w.last!;
      await w._sessionsEnded;
      if (_stopped) {
        return;
      }
      final limit = _jobLimit(w);
      final marked = await w._marking!;
      // Judged only now: the queue and the rule may have taken their time.
      final past = _pastWindow(w._heldUntil ?? _reservationExpiry(w));
      final reclaimed = await _reclaim(w, pastWindow: past);
      final store = signals;
      // One that came too late may still be read in time, or not.
      var willFail = marked && w._markedInTime;
      if (_stopped) {
        // Ended without it ([_settled]). A mark stays: the job comes back
        // after retry_after and fails then.
        return;
      }
      if (marked &&
          !reclaimed &&
          !w._reclaimFailed &&
          !w._leftToRetryAfter &&
          store != null) {
        // No longer reserved: the job ended just before the kill (its row
        // is gone), or was reserved again by another worker, so there is
        // nothing of this attempt to fail. A reclaim that failed, or came
        // too late, keeps the mark: the job comes back after retry_after
        // and fails then.
        await _unmark(w);
        willFail = false;
      }
      final fate = willFail
          ? 'will fail on next reservation'
          : reclaimed
          ? 'made available again'
          : w._leftToRetryAfter
          ? 'left to retry_after'
          : w._reclaimFailed
          ? 'could not be made available again'
          : 'was no longer its reservation';
      logger.warning(
        'Horizon job ${job.jobUuid ?? job.jobId} (${job.jobName}, attempt '
        '${job.attempt}) ran past its limit of ${limit?.inMilliseconds} ms '
        'on ${w.name}: the worker was killed, the attempt counted as timed '
        'out, and the job $fate.',
      );
      final data = <String, Object?>{
        'worker': w.name,
        'job': job.jobUuid,
        'name': job.jobName,
        'attempt': job.attempt,
        'limitSeconds': limit?.inSeconds,
        'reclaimed': reclaimed,
        'fate': fate,
        if (w._leftToRetryAfter) 'leftToRetryAfter': true,
        'at': DateTime.now().millisecondsSinceEpoch,
      };
      _timeouts.add(data);
      if (_timeouts.length > 20) {
        _timeouts.removeAt(0);
      }
      _publish();
      onEvent?.call('JobTimedOut', data);
    } on Object catch (error, stackTrace) {
      logger.error(
        'Horizon could not record the timeout of ${w.name}\'s job',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Takes the mark of [w]'s timed-out job back: that job left the worker
  /// just before the kill, so nothing of the attempt is there to fail.
  Future<void> _unmark(HorizonWorker w) async {
    if (!await w._marking! || _stopped) {
      return;
    }
    try {
      await HorizonSignals.unmarkTimedOut(signals!, w._marked!);
    } on Object catch (e) {
      logger.error('Could not take the mark of job ${w._marked} back: $e');
    }
  }

  /// Marks [w]'s job to fail on its next reservation when it fails after
  /// this timeout ([failsAfterTimeout] on the retry settings [w] reported); true
  /// when marked. Nothing is marked without a store, a rule or the job's retry
  /// settings, once the reservation has ended (the job may be another
  /// worker's, which did not see the mark), when the queue says it is lost,
  /// or when deciding or marking fails or takes longer than the reservation.
  Future<bool> _markIfFails(HorizonWorker w, Duration? limit) async {
    final job = w.last;
    final store = signals;
    final decide = failsAfterTimeout;
    final uuid = job?.jobUuid;
    if (job == null ||
        store == null ||
        decide == null ||
        uuid == null ||
        job.jobMaxTries == null) {
      return false;
    }
    final attempt = job.attempt ?? 1;
    // Now: [w] may report another job while this one is decided.
    var expiry = _reservationExpiry(w);
    bool ended() {
      final end = expiry;
      return end != null && !DateTime.now().isBefore(end);
    }

    // The job's retry settings, as the worker reported them: the rule reads
    // nothing else of a payload, and the master never sees the job's data.
    final settings = JobPayload(
      uuid: uuid,
      jobName: job.jobName ?? '',
      displayName: job.jobName ?? '',
      data: const <String, Object?>{},
      maxTries: job.jobMaxTries!,
      maxExceptions: job.jobMaxExceptions,
      failOnTimeout: job.jobFailsOnTimeout ?? false,
      backoffSeconds: const <int>[],
      timeout: Duration.zero,
      pushedAt: 0,
      retryUntil: job.jobRetryUntil,
    );
    // Past its end the job is left to retry_after, whatever the answer.
    Future<T> inTime<T>(Future<T> asked) =>
        _answer(asked, limit: expiry?.difference(DateTime.now()));
    try {
      final (:until, :lost) = await _hold(w, job, settings);
      if (until != null) {
        w._heldUntil = expiry = until;
      }
      // Asked only for a job that is still [w]'s: the answer counts an
      // exception of the job.
      if (lost ||
          _stopped ||
          ended() ||
          !await inTime(decide(settings, attempt, tries: w.plan.tries)) ||
          _stopped ||
          ended()) {
        return false;
      }
      final retryAfter = _retryAfter(w) ?? Duration.zero;
      await inTime(
        HorizonSignals.markTimedOut(
          store,
          uuid,
          attempt: attempt,
          limit: limit,
          // Past the next reservation even when the reclaim fails and the
          // job waits for retry_after.
          ttl: retryAfter * 2 > timedOutMarkTtl
              ? retryAfter * 2
              : timedOutMarkTtl,
        ),
      );
      w
        .._marked = uuid
        .._markedInTime = !ended();
      return true;
    } on Object catch (e) {
      logger.error(
        'Could not decide or mark the timed-out job $uuid of ${w.name}: $e; '
        'it is not failed for it.',
      );
      return false;
    }
  }

  /// Asks the queue to keep [job], which [w] is killed for, as long again as
  /// a pop does: the kill may come right before its reservation ends, and
  /// the decision then has that long. Returns until when; null when the
  /// queue cannot ([ExtendingQueueDriver]), does not answer, or extended
  /// nothing: the end known before stands then. `lost` when the queue says
  /// that the job is no longer this reservation ([ReservationQueueDriver]):
  /// it ended, or was released, just before.
  Future<({DateTime? until, bool lost})> _hold(
    HorizonWorker w,
    Heartbeat job,
    JobPayload settings,
  ) async {
    const nothing = (until: null, lost: false);
    final (id, queue, attempt) = (job.jobId, job.queue, job.attempt);
    try {
      final target = driver(w.plan.connection);
      if (target is! ExtendingQueueDriver ||
          id == null ||
          queue == null ||
          attempt == null) {
        return nothing;
      }
      final reserved = QueuedJob(
        id: _key(id),
        queue: queue,
        payload: settings,
        attempts: attempt,
        raw: '',
        reservation: job.jobReservation,
      );
      final until = await _answer(target.extend(reserved));
      if (until != null || target is! ReservationQueueDriver) {
        return (until: until, lost: false);
      }
      // Also null for one that ends there already.
      final state = await _answer(
        (target as ReservationQueueDriver).reservationOf(reserved),
      );
      return (until: null, lost: state != ReservationState.held);
    } on Object catch (e) {
      if (!_stopped) {
        logger.warning('Could not hold job $id of ${w.name}: $e');
      }
      return nothing;
    }
  }

  /// The least time a timed-out job's mark lives ([_markIfFails]): a job
  /// nobody reserves for that long is no longer failed by it, and runs
  /// again or fails by its tries.
  static const Duration timedOutMarkTtl = Duration(hours: 1);

  /// Moves job [id] of [queue] to `failed_jobs` with a
  /// [JobQuarantinedException] and removes it, through the queue driver and
  /// the failed job provider only.
  Future<void> _quarantine(
    SupervisorPlan plan,
    String queue,
    String id,
    String uuid,
    int crashes,
  ) async {
    final target = driver(plan.connection);
    final failed = failedJobs;
    if (target is! BrowsableQueueDriver || failed == null) {
      logger.error(
        'Job $uuid crashed $crashes workers; it cannot be quarantined on '
        'the [${target.name}] connection.',
      );
      return;
    }
    try {
      // The whole queue, page by page: a job taken back may sit behind
      // thousands of others.
      final search = await findPending(target, queue, id);
      final found = search.job;
      if (found == null) {
        if (!search.exhausted) {
          logger.error(
            'Job $uuid crashed $crashes workers; it is not among the first '
            '${search.read} pending jobs of [$queue], so it stays queued.',
          );
        }
        return; // Read to the end: gone (finished elsewhere, or deleted).
      }
      if (_stopped) {
        return; // It stays queued, and is judged again after a crash.
      }
      final job = QueuedJob(
        id: found.id,
        queue: queue,
        payload: JobPayload.decode(found.payload),
        attempts: found.attempts,
        raw: found.payload,
      );
      final exception = JobQuarantinedException(uuid, crashes);
      // One there is already is of a master that died after the record and
      // before the removal, or of a retry that did before it deleted it.
      // ignore: invalid_use_of_internal_member (the framework's own)
      final record = FailureRecord(
        failed,
        connection: plan.connection ?? defaultConnection ?? target.name,
        queue: queue,
        payload: found.payload,
        exception: '$exception\n${StackTrace.current}',
      );
      final recorded = await record.write(
        owned: switch (target) {
          final OwnershipQueueDriver queued => () => queued.owns(job),
          _ => null,
        },
      );
      if (recorded == null) {
        return; // A worker has taken it since, and may have recorded it.
      }
      if (_stopped) {
        logger.error(
          'Job $uuid is in failed_jobs, and stays in [$queue] too: Horizon '
          'stopped before it was removed.',
        );
        return;
      }
      if (target case final OwnershipQueueDriver queued) {
        if (!await queued.deleteOwned(job)) {
          // A worker took it between the search and this.
          await record.takeBack(
            recorded,
            // ignore: invalid_use_of_internal_member (the framework's own)
            last: FailureRecord.exceedsTries(
              job.payload,
              job.attempts + 1,
              plan.tries ?? job.payload.maxTries,
              DateTime.now(),
            ),
          );
          return;
        }
      } else {
        await target.delete(job);
      }
      logger.error('$exception; moved to failed_jobs.');
      onEvent?.call('JobQuarantined', {'job': uuid, 'crashes': crashes});
    } on Object catch (e) {
      logger.error('Could not quarantine job $uuid: $e');
    }
  }

  void _onGone(HorizonWorker w, {required bool crashed}) {
    _disarmLimit(w);
    if (!w._exited.isCompleted) {
      w._exited.complete();
    }
    _pools[w.plan.name.value]?.remove(w);
    if (crashed && !w._killedAtStop) {
      // A crashed isolate's sockets may stay open as a killed one's do.
      // (Those of one killed at the stop deadline are ended by stop.)
      w._sessionsEnded ??= _settle(_endSessions(w));
    }
    final running = crashed && w.last?.jobId != null && !w._killedAtStop;
    final timedOut = running && w._timedOut == w._reservation;
    if (running) {
      unawaited(
        _settle(switch (w._timedOut) {
          null => _afterCrash(w),
          _ when timedOut => _afterTimeout(w),
          // The one past its time ended just before the kill, which hit the
          // next: that one is neither timed out nor a crash.
          _ => Future.value(w._sessionsEnded).then((_) => _reclaim(w)),
        }),
      );
    }
    if (w._marking != null && !timedOut) {
      unawaited(_settle(_unmark(w)));
    }
    if (w.recycling && !_stopping) {
      _replace(w.plan, w.queues);
      return;
    }
    if (_stopping || w.stopping) {
      return;
    }
    final plan = w.plan;
    if (!crashed && !w._failed) {
      // It ended on its own (max jobs, max time, a restart): replace it.
      _replace(plan, w.queues);
      return;
    }
    _replaceLater(
      plan,
      w.queues,
      'Horizon worker ${w.name} ${w._failed ? 'could not run' : 'crashed'}',
    );
  }

  /// [_replace] after the delay of a crash, counted for [plan]; [what] went
  /// wrong is logged.
  void _replaceLater(SupervisorPlan plan, String queues, String what) {
    final now = DateTime.now();
    final recent = (_crashes[plan.name.value] ??= [])
      ..removeWhere((t) => now.difference(t) > const Duration(minutes: 1))
      ..add(now);
    final delay = _crashDelay(recent.length);
    logger.error('$what; starting another in ${delay.inMilliseconds} ms.');
    late final Timer timer;
    timer = Timer(delay, () {
      _timers.remove(timer);
      _vacancies(plan).remove(timer);
      if (!_stopping) {
        _replace(plan, queues);
      }
    });
    _timers.add(timer);
    _vacancies(plan).add(timer);
  }

  /// Starts a worker on [queues] in place of one that is gone, unless the
  /// pool of [plan] already has `maxProcesses` workers: an `auto` pool's
  /// evaluation may have filled it in the meantime (it counts neither a
  /// worker that is stopping nor one that is gone). Below that the worker
  /// is replaced, and an evaluation shrinks the pool by its own rules. One
  /// that cannot be started is tried again after the delay of a crash.
  ///
  /// In a fixed pool it gets the queues nobody has: they are shared out
  /// once, maybe while the one that is gone was not there to hear it.
  void _replace(SupervisorPlan plan, String queues) {
    final live = [
      for (final w in _pools[plan.name.value] ?? const <HorizonWorker>[])
        if (!w.stopping) w.queues,
    ];
    if (live.length < plan.maxProcesses) {
      final free = [
        if (plan.balance != BalanceStrategy.auto) ...?_shared[plan.name.value],
      ];
      live.forEach(free.remove);
      unawaited(
        _spawn(plan, free.firstOrNull ?? queues).then<void>(
          (_) {},
          onError: (Object e) {
            if (!_stopping) {
              _replaceLater(
                plan,
                queues,
                'Horizon could not start a worker of ${plan.name.value}: $e',
              );
            }
          },
        ),
      );
    }
  }

  /// Every worker stops taking jobs (`horizon:pause`).
  void pause() {
    _paused = true;
    for (final pool in _pools.values) {
      for (final w in pool) {
        w._send(const Pause());
      }
    }
  }

  /// Workers take jobs again (`horizon:continue`); a supervisor paused on
  /// its own stays paused.
  void resume() {
    _paused = false;
    for (final MapEntry(key: plan, value: pool) in _pools.entries) {
      if (_pausedPlans.contains(plan)) {
        continue;
      }
      for (final w in pool) {
        w._send(const Resume());
      }
    }
  }

  /// Supervisors paused on their own (`horizon:pause-supervisor`).
  final Set<String> _pausedPlans = {};

  /// The workers of supervisor [plan] stop taking jobs
  /// (`horizon:pause-supervisor`).
  void pauseSupervisor(String plan) {
    _pausedPlans.add(plan);
    for (final w in _pools[plan] ?? const <HorizonWorker>[]) {
      w._send(const Pause());
    }
  }

  /// Supervisor [plan] takes jobs again, unless all of Horizon is paused
  /// (`horizon:continue-supervisor`).
  void resumeSupervisor(String plan) {
    _pausedPlans.remove(plan);
    if (_paused) {
      return;
    }
    for (final w in _pools[plan] ?? const <HorizonWorker>[]) {
      w._send(const Resume());
    }
  }

  bool _isPaused(HorizonWorker w) =>
      _paused || _pausedPlans.contains(w.plan.name.value);

  /// Asks every worker to finish its job and exit, waits up to [timeout]
  /// (`HORIZON_SHUTDOWN_TIMEOUT` for `dartisan horizon`), then kills the
  /// rest (`WorkerKilled`, reason `shutdown`). Once a killed worker's exit
  /// is heard (a second at most), the job its last heartbeat names is made
  /// available again at once, its attempt counted; it is not a crash and
  /// never counts towards `quarantineAfter`. A worker that exited by
  /// itself meanwhile is not counted as killed. A job within a heartbeat
  /// of `retry_after`, reserved but not reported yet, or of a worker whose
  /// exit was not heard, is left to `retry_after`.
  ///
  /// What the queue, the database and the stores are asked for meanwhile
  /// (a killed worker's job, its sessions) gets what is left of [timeout],
  /// and two seconds at least; the last status two seconds more.
  Future<void> stop({Duration timeout = const Duration(seconds: 30)}) async {
    final watch = Stopwatch()..start();
    _stopping = true;
    for (final t in _timers) {
      t.cancel();
    }
    final all = [for (final pool in _pools.values) ...pool];
    for (final w in all) {
      w
        ..stopping = true
        .._send(const Stop());
    }
    // Not waited for: a store that does not answer holds no stop up.
    _publish();
    // Kept fresh while the workers finish: a status that ages is one of a
    // master that is gone, whose workers do not count ([HorizonSignals.status]).
    final fresh = signals == null
        ? null
        : Timer.periodic(HorizonSignals.statusEvery, (_) => _publish());
    await Future.wait([for (final w in all) w.exited])
        .timeout(timeout, onTimeout: () => const <void>[]);
    final killed = [
      for (final w in all)
        if (w._isolate != null && !w._exited.isCompleted) w,
    ];
    for (final w in killed) {
      _disarmLimit(w);
      final isolate = w._isolate!;
      w
        .._isolate = null
        .._killedAtStop = true;
      isolate.kill(priority: Isolate.immediate);
    }
    // A worker's messages reach `_reports` in the order it sent them, and
    // its exit after them all: once the exit is heard, its last heartbeat
    // is final, and does not name a job it finished just before the kill
    // (it reports when a job leaves). Heard within milliseconds; a second
    // at most.
    // So is that of one killed for its timeout right before the deadline.
    await Future.wait([for (final w in all) w.exited])
        .timeout(const Duration(seconds: 1), onTimeout: () => const <void>[]);
    for (final w in killed) {
      // Said Exited just before the kill: it ended by itself.
      if (!w._saidExited) {
        unawaited(_settle(_afterStopKill(w)));
      }
    }
    if (!_stopped) {
      // Once: the command stops a master that `horizon:terminate` stopped.
      final left = timeout - watch.elapsed;
      await _settled(left > _leastSettling ? left : _leastSettling);
      _stopped = true;
    }
    for (final w in all) {
      _disarmLimit(w);
    }
    _reports.close();
    // The status written above still lists the workers, and no timer
    // writes another one: without this, `horizon:terminate --wait` would
    // wait for workers that are gone whenever the process lives on (the
    // supervisor embedded in a server). A worker whose exit was not heard
    // before `_reports` closed would otherwise stay listed.
    for (final pool in _pools.values) {
      pool.clear();
    }
    fresh?.cancel();
    await _publishLast();
    for (final end in [..._deadlines]) {
      end();
    }
  }

  /// The least time [stop] gives [_settled].
  static const Duration _leastSettling = Duration(seconds: 2);

  /// A worker [stop] killed at its deadline: its sessions are ended, the
  /// kill is told (`WorkerKilled`, reason `shutdown`), and the job its last
  /// heartbeat names is made available again ([_reclaim]), but only once
  /// its exit was heard: before, that heartbeat may not be its last.
  Future<void> _afterStopKill(HorizonWorker w) async {
    final heard = w._exited.isCompleted;
    final job = w.last;
    logger.warning('Horizon worker ${w.name} killed (shutdown).');
    final ending = _endSessions(w);
    w._sessionsEnded = ending;
    final (ended, failed) = await ending;
    onEvent?.call('WorkerKilled', {
      'worker': w.name,
      'reason': 'shutdown',
      'job': job?.jobUuid,
      'sessionsTerminated': ended,
      'failed': failed,
    });
    if (job?.jobId == null) {
      return;
    }
    if (!heard) {
      logger.warning(
        'Job ${job?.jobUuid} of ${w.name} left to retry_after: the exit of '
        'its worker was not heard, so its last report may not be final.',
      );
      return;
    }
    await _reclaim(w);
  }
}

/// A job that brought its worker down `quarantineAfter` times in a row
/// (`HORIZON_QUARANTINE_AFTER`): recorded in `failed_jobs` with its payload,
/// so `queue:retry` can run it again once fixed, and removed from its queue.
final class JobQuarantinedException implements Exception {
  /// Job [uuid] crashed [crashes] workers.
  const JobQuarantinedException(this.uuid, this.crashes);

  /// The job's UUID.
  final String uuid;

  /// How many workers it brought down.
  final int crashes;

  @override
  String toString() =>
      'JobQuarantinedException: job $uuid brought down $crashes Horizon '
      'workers in a row';
}
