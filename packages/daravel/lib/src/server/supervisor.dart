import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import '../cache/stores.dart';
import '../database/database_manager.dart';
import '../database/query_executor.dart' show SessionReassignedException;
import '../foundation/application.dart';
import '../foundation/processors.dart';
import '../foundation/serve_guard.dart';
import '../http/rate_limiter.dart';
import '../http/server_engine.dart';
import '../http/stop_census.dart';
import '../logging/logger.dart';
import '../observability/metrics.dart';
import 'broadcast.dart';
import 'channels.dart';
import 'coordinator.dart';
import 'crash_window.dart';
import 'memory_watch.dart';
import 'ready_timeout.dart';
import 'worker_reports.dart';

/// Creates an unbooted [Application]. Must be a top-level function (or a
/// closure capturing nothing) so it can be sent to worker isolates.
typedef ApplicationFactory = Application Function();

/// Runs in the main isolate with the booted [Application] there and the
/// [Supervisor] (ApplicationBuilder.withSupervisorHook). A hook that needs
/// the application after it returns must return a function, called at
/// shutdown; when every hook returns null the application is shut down at
/// once.
typedef SupervisorHook = FutureOr<void Function()?> Function(
  Application app,
  Supervisor supervisor,
);

/// The key `IdempotentMiddleware` keeps an answer under, after the prefix.
final RegExp _idempotencyRecord = RegExp(r'idempotency:[0-9a-f]{64}$');

/// Builds the standard coordinator: rate limiting, process cache, merged
/// metrics (with the coordinator's own counters), broadcast fan-out,
/// channel membership and worker reports.
///
/// [processCacheMaxEntries] bounds the `process` cache store
/// (`CACHE_PROCESS_MAX_ENTRIES`); the least recently used entries go first.
/// [onWarning] is told once when that is the stored answer of a
/// `RouteEntry.idempotent` route: a repeat of its request runs again.
///
/// Revoked JWT ids, when the cache store is in memory, live in a store of
/// their own ([ProcessCacheService.jwtDenylistServiceName]) of
/// [jwtDenylistMaxEntries] (`JWT_DENYLIST_MAX_ENTRIES`), so keys the
/// application caches cannot evict them. Expired ids go first; if a live
/// one must go, [onWarning] is told once (a revoked token would be
/// accepted again). So it is when more keys than [MemoryRateLimitStore.maxKeys]
/// have an open window, and a count is dropped before that is over.
Coordinator createStandardCoordinator({
  int processCacheMaxEntries = 10000,
  int jwtDenylistMaxEntries = 100000,
  void Function(String message)? onWarning,
  Duration lagWarn = const Duration(milliseconds: 5),
  Duration lagShed = const Duration(milliseconds: 50),
}) {
  final coordinator = Coordinator(lagWarn: lagWarn, lagShed: lagShed);
  // Registered before the channel membership, so a crashed worker's ports
  // are gone when its members are announced as removed.
  final broadcast = BroadcastService();
  var warned = false;
  var warnedOfAnswer = false;
  return coordinator
    ..register(
      RateLimitService(
        MemoryRateLimitStore(
          onLiveEviction: () => onWarning?.call(
            'Rate limits: more than ${MemoryRateLimitStore.defaultMaxKeys} '
            'keys had an open window, so the counts of those with the fewest '
            'hits were dropped and start again. '
            'CACHE_LIMITER=database or redis has no such bound.',
          ),
        ),
      ),
    )
    ..register(
      ProcessCacheService(
        MemoryStore(
          maxEntries: processCacheMaxEntries,
          onLiveEviction: (key) {
            if (!warnedOfAnswer && _idempotencyRecord.hasMatch(key)) {
              warnedOfAnswer = true;
              onWarning?.call(
                'Idempotent routes: the process cache store is full '
                '($processCacheMaxEntries entries), so a stored answer was '
                'dropped before its time and a repeat of its request runs '
                'again. Raise CACHE_PROCESS_MAX_ENTRIES, or use a database '
                'or Redis cache store (CACHE_STORE, or store: of the route).',
              );
            }
          },
        ),
      ),
    )
    ..register(
      ProcessCacheService(
        MemoryStore(
          maxEntries: jwtDenylistMaxEntries,
          onLiveEviction: (_) {
            if (!warned) {
              warned = true;
              onWarning?.call(
                'JWT denylist: more than $jwtDenylistMaxEntries revoked '
                'tokens are live, so the oldest was dropped and is accepted '
                'again. Raise JWT_DENYLIST_MAX_ENTRIES, or use a database '
                'or Redis cache store (CACHE_STORE).',
              );
            }
          },
        ),
        ProcessCacheService.jwtDenylistServiceName,
      ),
    )
    ..register(MetricsService(coordinatorStats: coordinator.stats))
    ..register(broadcast)
    ..register(ChannelMembershipService(broadcast: broadcast))
    ..register(WorkerReportService());
}

/// Sent by a worker once its server is bound.
final class WorkerReady {
  /// Worker [index] listens on [port] and takes orders on [control].
  const WorkerReady(
    this.index,
    this.port,
    this.control, {
    this.transport,
    this.closesWithIsolate = false,
  });

  /// The worker's index.
  final int index;

  /// The port it listens on.
  final int port;

  /// Where the supervisor sends it orders.
  final SendPort control;

  /// The HTTP engine other than `dart:io` it serves through
  /// ([ServerEngine.engineName]), or null.
  final String? transport;

  /// Whether that [transport] ends with the worker's isolate
  /// ([ServerTransportInfo.closesWithIsolate]).
  final bool closesWithIsolate;

  /// The [transport], if it outlives the worker.
  String? get _shared => closesWithIsolate ? null : transport;
}

/// Sent by a worker that serves through a [ServerTransport] once that has
/// let go of its connections: a worker lost before it leaves them, and its
/// share of the new ones, with the transport ([Supervisor._lostTransport]).
final class _TransportClosed {
  const _TransportClosed(this.index, this.generation);

  final int index;
  final int generation;
}

/// Sent by a worker once its server has stopped, with what became of its
/// connections ([ServerEngine.stopCensus]). Before its [WorkerDrained]: the
/// release of the application comes between them, which waits for a statement
/// that nobody answers, and the worker may be killed in it.
final class _ServerStopped {
  const _ServerStopped(this.index, this.generation, this.census);

  final int index;
  final int generation;
  final StopCensus? census;
}

/// Sent by a worker when the server sessions of its database connections
/// change ([DatabaseManager.openSessions]): the supervisor ends them if
/// it kills the worker or the worker dies, since a dead isolate's sockets
/// stay open, and its sessions keep their transactions and locks, for as
/// long as the process lives (#207).
final class WorkerSessions {
  /// Worker [index], spawned as [generation], holds [sessions] and the
  /// SQLite files of the connections [sqliteFiles].
  const WorkerSessions(
    this.index,
    this.generation,
    this.sessions, {
    this.sqliteFiles = const [],
  });

  /// The worker's index.
  final int index;

  /// Which spawn of worker [index] reports: a late report of an isolate
  /// already replaced is dropped.
  final int generation;

  /// Session ids by connection name.
  final Map<String, List<String>> sessions;

  /// The connections open on a SQLite file
  /// ([DatabaseManager.openSqliteFiles]): nothing ends them, so a kill
  /// leaves their lock until the process exits, with a warning.
  final List<String> sqliteFiles;
}

/// Sent by a worker that failed to boot or bind, or whose serving or
/// drain failed after it was ready.
final class WorkerFailed {
  /// Worker [index] (its spawn [generation]) failed: [error].
  const WorkerFailed(
    this.index,
    this.error, {
    this.generation,
    this.releasing = false,
  });

  /// The worker's index.
  final int index;

  /// Why it failed.
  final String error;

  /// Which spawn of worker [index] failed, counted from 1. A failure of an
  /// earlier spawn, which can come in after its replacement was spawned,
  /// does not fail the replacement. Null counts as the current spawn.
  final int? generation;

  /// Whether the worker is still closing what it opened, and sends a
  /// [WorkerDrained] once it has.
  final bool releasing;
}

/// Sent by a worker after draining.
final class WorkerDrained {
  /// Worker [index] finished its requests and stopped.
  const WorkerDrained(this.index, {this.generation});

  /// The worker's index.
  final int index;

  /// Which spawn of it, as [WorkerFailed.generation].
  final int? generation;
}

/// Sent by a worker whose application asked to be started again
/// ([Application.restart], `reverb:restart`) before it exits: the
/// supervisor spawns it again at once, without counting a crash.
@pragma('vm:deeply-immutable')
final class WorkerRestarting {
  /// Worker [index] is restarting.
  const WorkerRestarting(this.index);

  /// The worker's index.
  final int index;
}

final class _WorkerSpawn {
  const _WorkerSpawn({
    required this.index,
    required this.factory,
    required this.options,
    required this.coordinator,
    required this.supervisor,
    required this.environment,
    required this.generation,
  });

  final int index;
  final int generation;
  final ApplicationFactory factory;
  final ServeOptions options;
  final SendPort coordinator;
  final SendPort supervisor;
  final Map<String, String> environment;
}

final class _Worker {
  _Worker(this.index);

  /// Between `Isolate.spawn` and its answer: no isolate yet, and stop()
  /// waits for it. Also while the end of one that failed to start is waited
  /// for.
  bool spawning = false;

  final int index;
  Isolate? isolate;
  SendPort? control;
  int? port;
  bool drained = false;

  /// The [ServerTransport] it serves through and shares with the others,
  /// from its [WorkerReady] until its [_TransportClosed]; null on `dart:io`
  /// and on one that ends with its isolate.
  String? transport;

  /// Whether it listens with `dart:io`. True until its [WorkerReady] tells:
  /// the engine that was named may have fallen back to it.
  bool sharesListener = true;

  /// Whether the supervisor killed it: its server may have drained, but
  /// what it still held (a request in a transaction) stays open.
  bool killed = false;

  /// Counts its spawns, from 1: each message a spawn sends carries its
  /// count ([WorkerFailed.generation], [WorkerSessions.generation]), so
  /// one of an earlier isolate, come in after the respawn, is told apart.
  /// Incremented once per spawn, in [Supervisor._spawn].
  int generation = 0;

  /// Whether it has connections: from its [WorkerReady] to its end.
  bool isServing = false;

  /// What it said of them as it stopped.
  StopCensus? census;

  /// Its last report of the sessions and SQLite files it holds.
  WorkerSessions? report;
  bool restarting = false;

  /// Completes when the isolate exits ([Supervisor.rollingRestart]).
  Completer<void>? exited;

  /// Completes with whether its replacement became ready.
  Completer<bool>? replaced;

  /// Set while a worker that failed to start closes what it opened;
  /// completes when it has, or has exited.
  Completer<void>? releasing;
  ReceivePort? exitPort;
  ReceivePort? errorPort;
}

/// Main-isolate supervisor (ADR-004): spawns N HTTP workers that bind the
/// same port with `shared: true`, hosts the [Coordinator] for
/// `process`-scope state, waits for readiness, respawns crashed workers
/// with backoff and orchestrates a graceful drain on signals.
final class Supervisor {
  /// A supervisor of worker isolates built by [factory].
  Supervisor(
    this.factory,
    this.options, {
    Logger? logger,
    Coordinator? coordinator,
    this.maxCrashesPerMinute = 5,
    this.environment = const <String, String>{},
    this.ownsCoordinator = true,
    this.onStopping,
    this.terminateSession,
  }) : logger = logger ?? Logger(),
       coordinator = coordinator ?? createStandardCoordinator();

  /// Builds each worker's application.
  final ApplicationFactory factory;

  /// Ends the server session `id` of the database connection named
  /// [connection] from another connection (`pg_terminate_backend`,
  /// `KILL CONNECTION`: [DatabaseManager.terminateSession]); true when it
  /// was ended.
  ///
  /// A killed worker isolate's sockets stay open for as long as the
  /// process lives, and so do its database sessions, with their
  /// transactions and row locks (#207). Workers report their sessions
  /// ([WorkerSessions], about once a second), and the supervisor ends
  /// those of a worker it kills (its ready timeout, a rolling restart or a
  /// stop that timed out) or that died without draining. Without it they
  /// are left, with a warning. `serveWith` sets it from the application's
  /// database configuration. A connection opened less than a report
  /// interval before the kill is not known, nor is a SQLite file's lock,
  /// which only a process restart releases.
  ///
  /// The sessions of one connection name are ended one after another,
  /// also across workers killed at once: one that is not ended within 5
  /// seconds leaves the others, and one that now serves another client
  /// ([SessionReassignedException]: a pooler in between) leaves them with
  /// a warning, and no session of that connection is ended for the rest of
  /// this supervisor's life. The driver ends an id only while it still
  /// names the session reported. [done] completes once they are over.
  /// `serveWith` gives none with `DB_TERMINATE_ORPHANED_SESSIONS=false`.
  final Future<bool> Function(
    String connection,
    String id,
    bool Function() proceed,
  )?
  terminateSession;

  /// How often a worker reports its sessions when they change.
  static const Duration sessionReportInterval = Duration(seconds: 1);

  /// How long ending one session may take.
  static const Duration _terminateTimeout = Duration(seconds: 5);

  /// How long more an ending that did not answer in [_terminateTimeout]
  /// holds the endings queued on its connection name: past it, nothing more
  /// is ended on that name ([_reassigned]), since what the ending will do is
  /// not known.
  static const Duration _settleCap = Duration(seconds: 10);

  /// The serve options.
  final ServeOptions options;

  /// Logs worker starts, crashes and stops.
  final Logger logger;

  /// Shares process-wide state between workers.
  final Coordinator coordinator;

  /// Put in the environment of every worker before it boots, over its own
  /// values: the numbers `APP_ISOLATES=auto` and `DB_POOL_SIZE=auto` stand
  /// for in the application of the main isolate
  /// (`Application.serverSizing`).
  final Map<String, String> environment;

  /// Whether [done] closes [coordinator]. `false` when its creator still
  /// needs it once the workers are gone, and closes it itself
  /// (`Application.serveWith`, whose embedded workers use it until they
  /// have stopped).
  final bool ownsCoordinator;

  /// Called once, when [stop] starts (a signal, a crash loop, a failed
  /// start, a caller), before the workers are asked to drain.
  final void Function()? onStopping;

  /// Crash-loop threshold: when this many workers have exited unexpectedly
  /// within a minute (the fifth exit by default), the supervisor shuts
  /// down with exit code 1.
  final int maxCrashesPerMinute;

  final List<_Worker> _workers = <_Worker>[];
  late final CrashWindow _crashes = CrashWindow(maxCrashesPerMinute);
  final Completer<void> _done = Completer<void>();
  final List<StreamSubscription<ProcessSignal>> _signals = [];

  /// The respawns that wait for their delay.
  final Set<Timer> _respawns = <Timer>{};

  /// How long a worker that failed to start may take to close what it
  /// opened before it is killed: a little more than the application gives
  /// itself ([Application.failedStartTimeout]).
  static const Duration _releaseAllowance = Duration(seconds: 12);

  /// How long the end of a killed isolate is waited for. It ends at the next
  /// step of its Dart code, so only one that stands in a native call takes
  /// longer.
  static const Duration _killAllowance = Duration(seconds: 2);
  late final ReceivePort _inbox;
  late final SendPort _coordinatorPort;
  bool _stopping = false;

  /// Until every worker is ready, or one has failed.
  bool _starting = true;
  int _exitCode = 0;

  /// Whether a signal stopped it before every worker was ready, and none had
  /// failed: [start] throws for a worker that did not get ready any more,
  /// though nothing is wrong.
  @internal
  bool get stoppedWhileStarting => _stoppedWhileStarting;
  bool _stoppedWhileStarting = false;

  /// Restarts the whole process: the isolates share one heap and one limit.
  late final MemoryWatch _memory = MemoryWatch(
    thresholds: options.memory,
    logger: logger,
    restart: () {
      _exitCode = MemoryThresholds.exitCode;
      return stop();
    },
    setReady: (ready) {
      _unready = !ready;
      for (final worker in _workers) {
        worker.control?.send(ready ? 'ready' : 'unready');
      }
    },
  );

  /// Whether the memory makes readiness fail; a worker spawned meanwhile is
  /// told once it is ready.
  bool _unready = false;

  /// The session endings still running ([_endSessions]): [done] waits for
  /// them, so that what ends them (serveWith's database manager) is not
  /// closed under them, nor opened again after its close.
  final Set<Future<void>> _cleanups = <Future<void>>{};
  bool _finished = false;

  /// The [terminateSession] calls under way, also those the supervisor
  /// stopped waiting for.
  final Set<Future<void>> _terminations = <Future<void>>{};

  /// Set before [done] completes: a [terminateSession] still under way
  /// ends nothing from then on (its `proceed` answers false).
  bool _stopped = false;

  /// Completes when every worker has stopped, and the database sessions of
  /// those that were killed or died have been ended.
  Future<void> get done => _done.future;

  /// Exit code to use after [done]: 1 on a crash loop,
  /// [MemoryThresholds.exitCode] when it stopped for its memory.
  int get exitCode => _exitCode;

  /// Ports reported by ready workers (all equal with `shared: true`).
  List<int> get ports => [
    for (final w in _workers)
      if (w.port != null) w.port!,
  ];

  /// Spawns the workers and waits until all are ready.
  ///
  /// When one of them fails (it reports an error, exits before it is
  /// ready, or is not ready within [ServeOptions.readyTimeout]), the
  /// workers that did become ready are stopped as [stop] does and [done]
  /// completes before this throws the first failure.
  Future<void> start() async {
    _coordinatorPort = coordinator.listen();
    _inbox = ReceivePort('daravel-supervisor');
    _inbox.listen(_onMessage);
    if (options.handleSignals) {
      _installSignalHandlers();
    }
    final failures = <(Object, StackTrace)>[];
    final readiness = <Future<void>>[];
    for (var i = 0; i < options.isolates; i++) {
      final worker = _Worker(i);
      _workers.add(worker);
      readiness.add(
        _spawn(worker).catchError((Object error, StackTrace stackTrace) {
          failures.add((error, stackTrace));
          _starting = false;
        }),
      );
    }
    // Every worker settles (ready or failed) before stop() below: one
    // whose isolate was still being spawned has no isolate yet, so stop()
    // could finish without it, and it would serve until its ready
    // timeout killed it.
    await Future.wait(readiness);
    if (failures.isNotEmpty) {
      // The ready workers serve on the shared port and call the
      // coordinator: left running, they kept the process alive and the
      // port bound after start() failed, and each of their coordinator
      // calls timed out once serveWith closed the coordinator (#442).
      await stop();
      final (error, stackTrace) = failures.first;
      Error.throwWithStackTrace(error, stackTrace);
    }
    if (_stopping) {
      return;
    }
    _starting = false;
    logger.info(
      'Daravel supervisor: ${options.isolates} workers listening on '
      'http://${options.host}:${ports.isEmpty ? options.port : ports.first}',
    );
    _memory.start();
  }

  /// Boots, serves until stopped and returns the exit code.
  Future<int> run() async {
    await start();
    await done;
    return exitCode;
  }

  final Map<int, Completer<void>> _ready = <int, Completer<void>>{};

  Future<void> _spawn(_Worker worker) async {
    final ready = Completer<void>();
    _ready[worker.index] = ready;
    worker.drained = false;
    worker.restarting = false;
    worker.report = null;
    worker.killed = false;
    worker.census = null;
    worker.transport = null;
    worker.sharesListener = true;
    final generation = ++worker.generation;
    final exitPort = ReceivePort();
    final errorPort = ReceivePort();
    worker.exitPort = exitPort;
    worker.errorPort = errorPort;
    // Paused until it is tracked: a stop() while it is being spawned
    // kills it before it runs, as nothing would drain it.
    worker.spawning = true;
    final Isolate isolate;
    try {
      isolate = await Isolate.spawn<_WorkerSpawn>(
        _workerMain,
        _WorkerSpawn(
          index: worker.index,
          factory: factory,
          options: options,
          coordinator: _coordinatorPort,
          supervisor: _inbox.sendPort,
          environment: environment,
          generation: generation,
        ),
        debugName: 'daravel-worker-${worker.index}',
        onExit: exitPort.sendPort,
        onError: errorPort.sendPort,
        errorsAreFatal: true,
        paused: true,
      );
    } on Object {
      worker.spawning = false;
      _ready.remove(worker.index);
      exitPort.close();
      errorPort.close();
      if (_stopping) {
        _checkAllStopped();
      }
      rethrow;
    }
    worker.spawning = false;
    if (_stopping) {
      _ready.remove(worker.index);
      exitPort.close();
      errorPort.close();
      worker.exitPort = null;
      worker.errorPort = null;
      isolate.kill(priority: Isolate.immediate);
      worker.replaced?.complete(false);
      worker.replaced = null;
      logger.debug(
        'Worker ${worker.index} spawned after the stop; killed before it ran.',
      );
      _checkAllStopped();
      return;
    }
    worker.isolate = isolate;
    errorPort.listen((Object? message) {
      if (message is List<Object?> && message.length == 2) {
        logger.error(
          'Worker ${worker.index} error: ${message[0]}',
          error: message[0],
          stackTrace: message[1] == null
              ? null
              : StackTrace.fromString('${message[1]}'),
        );
      }
    });
    // Killed before it was ready: of its end only the listener matters, and
    // that it has come.
    var givenUp = false;
    // It may have bound the port, and has not closed it.
    var unclosed = false;
    final ended = Completer<void>();
    exitPort.listen((_) {
      if (!ended.isCompleted) {
        ended.complete();
      }
      if (givenUp) {
        _ending.remove(exitPort);
        exitPort.close();
        if (unclosed) {
          _onUnclosed(worker);
        }
        return;
      }
      if (!worker.drained) {
        // Killed once it had drained, it had closed its server.
        _onUnclosed(worker);
      }
      _onWorkerExit(worker);
    });
    isolate.resume(isolate.pauseCapability!);
    try {
      await ready.future.timeout(options.readyTimeout);
    } on Object catch (error) {
      // Not ready: it timed out (still booting, or hung) or it reported
      // WorkerFailed. Either way the caller reports this failure (start()
      // throws, a respawn counts it), so its exit must not be counted
      // again as a crash: it is marked given up first, and the isolate is
      // killed. Without the kill a worker that timed out went on, bound
      // the port once ready and served as a worker nobody tracked,
      // drained or counted, next to the one spawned in its place.
      _ready.remove(worker.index);
      unclosed = error is TimeoutException;
      if (worker.releasing case final releasing?) {
        await releasing.future.timeout(
          _releaseAllowance,
          onTimeout: () {
            unclosed = true;
            logger.warning(
              'Worker ${worker.index} failed to start, and did not close what '
              'it had opened within ${_releaseAllowance.inSeconds}s; killing '
              'it. $error',
            );
          },
        );
        worker.releasing = null;
      }
      givenUp = true;
      if (ended.isCompleted) {
        // It ended by itself meanwhile: no other message will come.
        exitPort.close();
      } else {
        _ending.add(exitPort);
      }
      errorPort.close();
      worker.exitPort = null;
      worker.errorPort = null;
      worker.isolate = null;
      worker.spawning = true;
      isolate.kill(priority: Isolate.immediate);
      // Its exit is not reported: what it opened while it booted is ended
      // here.
      _endSessionsLater(worker, 'killed before it was ready');
      // What it registered goes too, once it has ended: until then it may
      // register more, and what it sent before is still on its way.
      await ended.future.timeout(_killAllowance, onTimeout: () {});
      worker.spawning = false;
      _forget(worker);
      if (_stopping) {
        // Its exit is not reported: the stop must not wait for it.
        _checkAllStopped();
      }
      if (error is TimeoutException) {
        throw StateError(
          'Worker ${worker.index} did not become ready within '
          '${readyTimeoutText(options.readyTimeout)}. Set SERVER_READY_TIMEOUT to '
          'a longer time when its boot needs it.',
        );
      }
      rethrow;
    }
    if (_stopping) {
      // A respawn that completed while the supervisor was already
      // draining: tell it, or it would serve until the shutdown deadline
      // kills it.
      worker.control?.send('drain');
    }
  }

  /// The inbox listener runs on the main isolate, where an uncaught error
  /// ends the process: a message with an index outside [_workers] is
  /// dropped, not thrown on.
  void _onMessage(Object? message) {
    _Worker? workerAt(int index) =>
        index >= 0 && index < _workers.length ? _workers[index] : null;
    switch (message) {
      case WorkerReady():
        final worker = workerAt(message.index);
        final ready = _ready.remove(message.index);
        if (worker == null || ready == null) {
          // Nobody is waiting: a worker killed after its ready timeout
          // whose message was already in flight. Its ports are dead, but a
          // transport that isolates share goes on with it.
          final transport = message._shared;
          if (worker != null && transport != null && !_stopping) {
            _lostTransport(worker, transport);
          }
          return;
        }
        worker.control = message.control;
        worker.port = message.port;
        worker.transport = message._shared;
        worker.sharesListener = message.transport == null;
        worker.isServing = true;
        if (_unready) {
          message.control.send('unready');
        }
        ready.complete();
        worker.replaced?.complete(true);
        worker.replaced = null;
        logger.debug('Worker ${message.index} ready on port ${message.port}');
      case WorkerFailed():
        final failed = workerAt(message.index);
        final generation = message.generation;
        if (failed != null &&
            generation != null &&
            generation != failed.generation) {
          // An earlier isolate's, come in after the respawn: the spawn
          // waiting to be ready is not the one that failed.
          logger.warning(
            'Worker ${message.index} failed in an earlier isolate (spawn '
            '$generation): ${message.error}',
          );
          return;
        }
        final ready = _ready.remove(message.index);
        if (ready == null) {
          // It was ready: its serving or its drain failed (a rolling
          // restart's). Its exit is what counts; the replacement, spawned
          // after it, has not failed.
          logger.warning(
            'Worker ${message.index} failed after it was ready: '
            '${message.error}',
          );
          return;
        }
        if (message.releasing) {
          failed?.releasing = Completer<void>();
        }
        ready.completeError(
          StateError('Worker ${message.index} failed: ${message.error}'),
        );
        failed?.replaced?.complete(false);
        failed?.replaced = null;
      case WorkerDrained():
        final worker = workerAt(message.index);
        if (worker != null &&
            (message.generation ?? worker.generation) == worker.generation) {
          worker.drained = true;
          _released(worker);
        }
      case _ServerStopped():
        final worker = workerAt(message.index);
        if (worker != null && worker.generation == message.generation) {
          worker.census = message.census;
        }
      case WorkerSessions():
        final worker = workerAt(message.index);
        if (worker != null && worker.generation == message.generation) {
          worker.report = message;
        }
      case WorkerRestarting():
        workerAt(message.index)?.restarting = true;
      case _TransportClosed():
        final worker = workerAt(message.index);
        if (worker != null && worker.generation == message.generation) {
          worker.transport = null;
        }
    }
  }

  void _released(_Worker worker) {
    if (worker.releasing case final releasing? when !releasing.isCompleted) {
      releasing.complete();
    }
  }

  void _onWorkerExit(_Worker worker) {
    if (worker.releasing != null) {
      // It failed to start: _spawn, which waits for this, reports that.
      _released(worker);
      return;
    }
    worker.exitPort?.close();
    worker.errorPort?.close();
    if (_stopping &&
        worker.isServing &&
        !worker.killed &&
        !worker.drained &&
        _exitCode == 0) {
      // It crashed while it drained: the stop was not a clean one.
      _exitCode = 1;
    }
    _takeCensus(worker);
    if (worker.killed || !worker.drained) {
      // Killed (a rolling restart whose drain timed out: its server may
      // have stopped, but a request still held its transaction) or
      // crashed: its sockets stay open, and its sessions with them. One
      // that drained and ended by itself has none open, whatever it last
      // reported: an open socket keeps its isolate alive.
      _endSessionsLater(
        worker,
        worker.killed ? 'killed after its drain timed out' : 'crashed',
      );
    }
    worker.isolate = null;
    worker.control = null;
    worker.port = null;
    worker.exited?.complete();
    worker.exited = null;
    _forget(worker);
    // Died before ready without a WorkerFailed (an uncaught asynchronous
    // error, Isolate.exit): nothing else would complete its readiness
    // before the ready timeout, so its exit does (#442).
    final ready = _ready.remove(worker.index);
    ready?.completeError(
      StateError('Worker ${worker.index} exited before it was ready.'),
    );
    if (_stopping) {
      // No replacement comes: a rolling restart waiting for one ends.
      worker.replaced?.complete(false);
      worker.replaced = null;
      _checkAllStopped();
      return;
    }
    if (worker.transport case final transport?) {
      _lostTransport(worker, transport);
      return;
    }
    if (ready != null) {
      // The readiness future reports it (start() throws, a respawn
      // counts it).
      return;
    }
    if (worker.restarting) {
      // Asked for (`reverb:restart`): not a crash, and no backoff.
      logger.info('Worker ${worker.index} restarting.');
      unawaited(_respawn(worker));
      return;
    }
    final backoff = _crashes.add();
    if (backoff == null) {
      logger.error(
        'Crash loop: ${_crashes.length} worker exits within a minute; '
        'shutting down with exit code 1.',
      );
      _exitCode = 1;
      unawaited(stop());
      return;
    }
    logger.warning(
      'Worker ${worker.index} exited unexpectedly; respawning in '
      '${backoff.inSeconds}s.',
    );
    late final Timer timer;
    timer = Timer(backoff, () {
      _respawns.remove(timer);
      unawaited(_respawn(worker));
    });
    _respawns.add(timer);
  }

  /// What the workers that ended in the stop said of their connections.
  final List<StopCensus> _censuses = <StopCensus>[];

  /// Those that served, and ended in the stop without a word of it.
  final List<int> _silent = <int>[];
  bool _killedSilent = false;

  /// Whether the stop cut requests off because its time was over.
  @internal
  bool get wasForced => _wasForced;
  bool _wasForced = false;
  final Stopwatch _sinceStop = Stopwatch();

  /// [worker] has ended: what it said of its connections goes into the line
  /// of the stop ([_logCensus]), or into one of its own when it ends alone. Of
  /// one that crashed there is nothing to say but that, and
  /// [_onWorkerExit] does, unless a restart was asked for.
  void _takeCensus(_Worker worker) {
    if (!worker.isServing) {
      return;
    }
    worker.isServing = false;
    final census = worker.census;
    worker.census = null;
    if (_stopping) {
      _wasForced = _wasForced || (census?.wasForced ?? worker.killed);
      if (census != null) {
        _censuses.add(census);
      } else {
        _silent.add(worker.index);
        _killedSilent = _killedSilent || worker.killed;
      }
    } else if (census != null) {
      census.logTo(
        logger,
        'Worker ${worker.index} stopped',
        more: {'worker': worker.index},
      );
    } else if (worker.killed || worker.restarting) {
      logger.warning(
        'Worker ${worker.index} ${worker.killed ? 'was killed' : 'ended'} '
        'before it could say what became of its connections.',
        {'worker': worker.index},
      );
    }
  }

  /// The line of the stop: what became of the connections of all workers.
  /// The numbers are of those that told; the others are named.
  void _logCensus() {
    if (_censuses.isEmpty && _silent.isEmpty) {
      return; // None has served.
    }
    _silent.sort();
    final census = _censuses.isEmpty
        ? StopCensus(
            engine: 'unknown',
            elapsed: _sinceStop.elapsed,
            isTimedOut: _killedSilent,
          )
        : StopCensus.sum(_censuses);
    try {
      census.logTo(
        logger,
        'Server stopped',
        more: {
          'workers': _censuses.length + _silent.length,
          'missing_workers': _silent,
          if (_killedSilent) 'timed_out': true,
        },
        missing: _silent,
      );
    } on Object {
      // A log that fails keeps no stop from its end.
    }
  }

  /// Has the coordinator forget [worker], whose isolate has ended. Its
  /// presence members and broadcast ports would otherwise outlive it: ghosts
  /// in every presence channel, and a port per respawn that only ever grew.
  void _forget(_Worker worker) =>
      coordinator.forgetWorker('daravel-worker-${worker.index}');

  /// Stops the server, with exit code 1 as after a crash loop, when
  /// [worker] is gone without [transport] having let go of it.
  ///
  /// The isolates of a process share one native server there, and it is
  /// not told of an isolate's end: it goes on handing the lost worker its
  /// share of the new connections, and nobody ever answers those, a
  /// replacement notwithstanding. `dart:io` hands them to the isolates
  /// left (on Windows with some help, [_onUnclosed]). Only the end of the
  /// process clears it, so the process manager starts the server again.
  /// Not for a transport that ends with its isolate
  /// ([ServerTransportInfo.closesWithIsolate]): that worker is replaced.
  void _lostTransport(_Worker worker, String transport) {
    logger.error(
      'Worker ${worker.index} ended without closing the $transport engine, '
      'which goes on handing it connections that nobody answers: shutting '
      'down with exit code 1, for the process manager to start the server '
      'again.',
    );
    worker
      ..transport = null
      ..replaced?.complete(false)
      ..replaced = null;
    _exitCode = 1;
    unawaited(stop());
  }

  /// The exit ports of workers killed before they were ready, until their
  /// isolates have ended.
  final Set<ReceivePort> _ending = <ReceivePort>{};

  /// The workers whose isolates have ended without closing their server,
  /// until [_releaseListeners] runs.
  final Set<int> _unclosed = <int>{};

  /// Whether `dart:io` goes on handing connections to an isolate that has
  /// ended, as it does on Windows ([_onUnclosed]).
  bool get _keepsEndedListeners => Platform.isWindows || debugTreatAsWindows;

  /// Has the listener of [worker] released, whose isolate has ended without
  /// closing its server (it crashed, or was killed).
  ///
  /// The isolates share one listener, and `dart:io` hands the new
  /// connections round among those registered on it. An isolate that ends
  /// without closing stays registered until its socket object is collected
  /// as garbage. Linux and macOS pass it over once it has left a few
  /// connections unaccepted; Windows goes on handing it its share
  /// (`TokenCounter` in the SDK's `runtime/bin/eventhandler.h`). Such a
  /// connection waits until the next one comes, which may then wait in its
  /// place. So the garbage is collected there at once, after the exits that
  /// have come in by now: one collection serves them all.
  void _onUnclosed(_Worker worker) {
    if (_stopping || !worker.sharesListener || !_keepsEndedListeners) {
      return;
    }
    if (_unclosed.isEmpty) {
      Timer.run(_releaseListeners);
    }
    _unclosed.add(worker.index);
  }

  void _releaseListeners() {
    final workers = _unclosed.toList()..sort();
    _unclosed.clear();
    if (_stopping) {
      return;
    }
    final watch = Stopwatch()..start();
    final collected = debugCollect();
    final ended =
        '${workers.length == 1 ? 'Worker' : 'Workers'} '
        '${workers.join(' and ')} ended without closing its server';
    if (collected) {
      logger.warning(
        '$ended: collected the garbage of the process, so that Windows hands '
        'it no more connections (${watch.elapsedMilliseconds} ms).',
      );
      return;
    }
    logger.error(
      '$ended, and the garbage collection that releases its listener did not '
      'run: some new connections wait from now on until another one comes, '
      'or time out. Restart the server, and run several processes of one '
      'isolate each on Windows (APP_PROCESSES with APP_ISOLATES=1), which do '
      'not have this.',
    );
  }

  Future<void> _respawn(_Worker worker) async {
    if (_stopping) {
      return;
    }
    try {
      await _spawn(worker);
    } catch (error, stackTrace) {
      logger.error(
        'Respawn of worker ${worker.index} failed',
        error: error,
        stackTrace: stackTrace,
      );
      worker.replaced?.complete(false);
      worker.replaced = null;
      _onWorkerExit(worker);
    }
  }

  Future<RollingRestart>? _rolling;
  Completer<RollingRestart>? _pendingRoll;

  /// The longest ready timeout asked for the pending round.
  Duration _pendingTimeout = Duration.zero;

  /// Called with the outcome of each [rollingRestart] (the application
  /// dispatches it as [WorkersRestarted]).
  void Function(RollingRestart result)? onRollingRestart;

  /// Restarts the workers one at a time, so the others keep serving: each
  /// is drained, and the next one only once its replacement is ready.
  ///
  /// A worker's drain is bounded as at shutdown
  /// ([ServeOptions.shutdownTimeout], then the isolate is killed, as
  /// [stop] does); [readyTimeout] ([ServeOptions.readyTimeout] when null)
  /// counts from the moment the old worker exited. A replacement that is not ready within it, or that fails,
  /// ends the round there ([WorkerRestartStatus.timedOut] or
  /// [WorkerRestartStatus.failed]): the workers left keep serving the old
  /// code, and the usual respawn and backoff take care of the failed one.
  /// A worker that is respawning already when its turn comes is
  /// [WorkerRestartStatus.skipped]. While stopping, every worker is
  /// skipped.
  ///
  /// One round at a time: called during a round, it runs one more round
  /// after it (however many calls came meanwhile, with the longest
  /// [readyTimeout] of theirs), whose result the later calls get.
  Future<RollingRestart> rollingRestart({Duration? readyTimeout}) {
    final timeout = readyTimeout ?? options.readyTimeout;
    if (_rolling != null) {
      if (_pendingRoll == null || timeout > _pendingTimeout) {
        _pendingTimeout = timeout;
      }
      return (_pendingRoll ??= Completer<RollingRestart>()).future;
    }
    final round = _roll(timeout);
    _rolling = round;
    unawaited(
      round.whenComplete(() {
        _rolling = null;
        final pending = _pendingRoll;
        _pendingRoll = null;
        if (pending != null) {
          pending.complete(rollingRestart(readyTimeout: _pendingTimeout));
        }
      }),
    );
    return round;
  }

  /// Called with each worker's index before its drain in a rolling
  /// restart: a test throws here to check that a round never fails.
  @visibleForTesting
  void Function(int index)? debugBeforeDrain;

  /// Treats this system as Windows when a worker ends without closing its
  /// server, in tests.
  @visibleForTesting
  bool debugTreatAsWindows = false;

  /// Collects the garbage then, and tells whether it did.
  @visibleForTesting
  bool Function() debugCollect = collectsGarbage;

  /// Handles [message] as one from a worker: a test sends one whose
  /// arrival order it cannot otherwise bring about.
  @visibleForTesting
  void debugMessage(Object? message) => _onMessage(message);

  /// The spawn count of worker [index] ([WorkerFailed.generation]), so a
  /// test can name an earlier spawn.
  @visibleForTesting
  int debugGeneration(int index) => _workers[index].generation;

  /// How many workers killed before they were ready have not ended yet.
  @visibleForTesting
  int get debugEnding => _ending.length;

  Future<RollingRestart> _roll(Duration readyTimeout) async {
    final watch = Stopwatch()..start();
    final outcomes = <WorkerRestartOutcome>[];
    var stopped = false;
    logger.info('Rolling restart of ${_workers.length} workers.');
    for (final worker in _workers) {
      final started = watch.elapsed;
      var killed = false;
      WorkerRestartOutcome outcome(WorkerRestartStatus status) =>
          WorkerRestartOutcome(
            worker.index,
            status,
            watch.elapsed - started,
            killed: killed,
          );
      final isolate = worker.isolate;
      if (stopped ||
          _stopping ||
          isolate == null ||
          // Failed to start, and closes what it had opened.
          worker.releasing != null ||
          _ready.containsKey(worker.index)) {
        outcomes.add(outcome(WorkerRestartStatus.skipped));
        continue;
      }
      // A round never fails as a future: a call during it gets the next
      // round's result, possibly in another zone, which a failure would
      // not reach. An unexpected error ends the round here: this worker
      // failed, the rest skipped.
      var drained = false;
      try {
        debugBeforeDrain?.call(worker.index);
        final exited = worker.exited = Completer<void>();
        final replaced = worker.replaced = Completer<bool>();
        worker.restarting = true;
        drained = true;
        worker.control?.send('drain');
        await exited.future.timeout(
          options.shutdownTimeout + const Duration(seconds: 2),
          onTimeout: () {
            logger.warning(
              'Killing worker ${worker.index} after its drain timed out.',
            );
            worker.killed = killed = true;
            isolate.kill(priority: Isolate.immediate);
            return exited.future;
          },
        );
        final ready = await replaced.future.timeout(
          readyTimeout,
          onTimeout: () => false,
        );
        if (ready) {
          outcomes.add(outcome(WorkerRestartStatus.restarted));
          continue;
        }
        final timedOut = !replaced.isCompleted;
        worker.replaced = null;
        outcomes.add(
          outcome(
            timedOut
                ? WorkerRestartStatus.timedOut
                : WorkerRestartStatus.failed,
          ),
        );
        logger.error(
          'Rolling restart stopped: the replacement of worker '
          '${worker.index} '
          '${timedOut ? 'was not ready within ${readyTimeoutText(readyTimeout)} (SERVER_READY_TIMEOUT)' : 'failed'}; '
          'the other workers keep serving.',
        );
        stopped = true;
      } on Object catch (error, stackTrace) {
        logger.error(
          'Rolling restart stopped: worker ${worker.index} failed '
          'unexpectedly; the other workers keep serving.',
          error: error,
          stackTrace: stackTrace,
        );
        worker.replaced = null;
        if (!drained) {
          worker.restarting = false;
        }
        outcomes.add(outcome(WorkerRestartStatus.failed));
        stopped = true;
      }
    }
    final result = RollingRestart(outcomes, watch.elapsed);
    logger.info(
      'Rolling restart ${result.completed ? 'done' : 'incomplete'}: '
      '${result.summary} in ${result.elapsed.inMilliseconds} ms.',
    );
    try {
      onRollingRestart?.call(result);
    } on Object catch (error, stackTrace) {
      logger.error(
        'Rolling restart listener failed',
        error: error,
        stackTrace: stackTrace,
      );
    }
    return result;
  }

  /// Whether a stop has begun (also one that came while [start] ran).
  @internal
  bool get stopping => _stopping;

  /// Drains every worker (graceful) and completes [done].
  Future<void> stop() async {
    if (_stopping) {
      return done;
    }
    _stopping = true;
    _sinceStop.start();
    _memory.stop();
    // A timer left would keep the program running after [done].
    for (final timer in _respawns) {
      timer.cancel();
    }
    _respawns.clear();
    try {
      onStopping?.call();
    } on Object catch (error, stackTrace) {
      logger.error('onStopping failed', error: error, stackTrace: stackTrace);
    }
    for (final subscription in _signals) {
      await subscription.cancel();
    }
    _signals.clear();
    for (final worker in _workers) {
      worker.control?.send('drain');
    }
    // Every worker may already be gone (a failed start, a crash loop):
    // then nothing will report an exit, and [done] would wait for the
    // deadline below.
    _checkAllStopped();
    final deadline = options.shutdownTimeout + const Duration(seconds: 2);
    await _finishing.future.timeout(
      deadline,
      onTimeout: () {
        for (final worker in _workers) {
          if (worker.isolate case final isolate?) {
            logger.warning('Killing worker ${worker.index} after timeout.');
            worker.killed = true;
            isolate.kill(priority: Isolate.immediate);
            // An application that goes on after stop() (a test, a host
            // embedding the server) would otherwise keep its sessions.
            _endSessionsLater(worker, 'killed at the stop');
          }
        }
      },
    );
    // The last exit finishes the stop ([_onWorkerExit]).
    await _finishing.future.timeout(
      _killAllowance,
      onTimeout: () {
        for (final worker in _workers) {
          if (worker.isolate != null) {
            worker.isolate = null;
            _takeCensus(worker);
            _forget(worker);
          }
        }
        _finish();
      },
    );
    await done;
  }

  /// [_endSessions], tracked until it ends ([_cleanups]).
  void _endSessionsLater(_Worker worker, String why) {
    final ending = _endSessions(worker, why).catchError(
      (Object error, StackTrace stackTrace) => logger.error(
        'Ending the sessions of worker ${worker.index} failed',
        error: error,
        stackTrace: stackTrace,
      ),
    );
    _cleanups.add(ending);
    unawaited(ending.whenComplete(() => _cleanups.remove(ending)));
  }

  /// Ends the sessions [worker] last reported ([terminateSession]), once:
  /// it is dead or killed ([why]), and its sockets stay open.
  Future<void> _endSessions(_Worker worker, String why) async {
    final report = worker.report;
    worker.report = null;
    if (report == null) {
      return;
    }
    final WorkerSessions(:sessions, :sqliteFiles) = report;
    if (sqliteFiles.isNotEmpty) {
      logger.warning(
        'Worker ${worker.index} $why with the SQLite file of connection '
        '${sqliteFiles.join(', ')} open: its lock is released only by a '
        'restart of the process.',
      );
    }
    if (sessions.isEmpty) {
      return;
    }
    final terminate = terminateSession;
    final count = sessions.values.fold<int>(0, (n, ids) => n + ids.length);
    if (terminate == null) {
      logger.warning(
        'Worker ${worker.index} $why with $count database session(s) open; '
        'nothing ends them (no terminateSession; serveWith gives none with '
        'DB_TERMINATE_ORPHANED_SESSIONS=false), so their transactions and '
        'locks stay until the process exits.',
      );
      return;
    }
    // One session at a time per connection name, across workers (two
    // killed at once queue on the name), so that ending them takes one
    // connection of each database, and the databases at once. A session
    // that is not ended in time leaves the others of its connection: the
    // server does not answer.
    var requested = 0;
    var skipped = 0;
    await Future.wait<void>([
      for (final MapEntry(key: connection, value: ids) in sessions.entries)
        _onConnection(connection, () async {
          for (final (i, id) in ids.indexed) {
            // The whole id also names the database user or the application.
            final number = id.split(':').first;
            if (_reassigned.contains(connection)) {
              // A pooler is in between: nothing more is ended on it.
              skipped += ids.length - i;
              return;
            }
            // Settled whenever the ending answers, late or not: a
            // reassignment told after the wait below is recorded too.
            late final Future<void> settled;
            try {
              // Asked by the driver right before it ends the session: an
              // ending that outlives the wait below ends nothing once this
              // supervisor has stopped ([_completeDone]) or its connection
              // name was given up ([_markReassigned]). A terminator that
              // throws before it returns its future fails that future, so
              // every failure takes the path below.
              final ending = Future<bool>.sync(
                () => terminate(
                  connection,
                  id,
                  () => !_stopped && !_reassigned.contains(connection),
                ),
              );
              settled = ending.then<void>(
                (_) {},
                onError: (Object error) {
                  if (error is SessionReassignedException) {
                    _markReassigned(
                      connection,
                      'Worker ${worker.index}: session $number of connection '
                      '$connection now serves another client '
                      '(${error.message}): a pooler such as PgBouncer in '
                      'transaction mode seems to be in between, so no '
                      'session of connection $connection is ended from now '
                      'on. Set DB_TERMINATE_ORPHANED_SESSIONS=false behind '
                      'such a pooler.',
                    );
                  }
                },
              );
              _terminations.add(settled);
              unawaited(
                settled.whenComplete(() => _terminations.remove(settled)),
              );
              if (await ending.timeout(_terminateTimeout)) {
                requested++;
              }
            } on SessionReassignedException {
              skipped += ids.length - i;
              return;
            } on TimeoutException {
              final left = ids.length - i - 1;
              logger.error(
                'Could not end session $number ($connection) of worker '
                '${worker.index}: no answer within '
                '${_terminateTimeout.inSeconds}s.',
              );
              if (left > 0) {
                logger.warning(
                  'Worker ${worker.index}: connection $connection did not '
                  'answer in time; its other $left session(s) are left.',
                );
              }
              // The next ending of this name waits until this one is
              // settled: two at once on one database, or one after a
              // reassignment not yet told, is what the queue prevents.
              try {
                await settled.timeout(_settleCap);
              } on TimeoutException {
                _markReassigned(
                  connection,
                  'Worker ${worker.index}: session $number of connection '
                  '$connection still had no answer '
                  '${(_terminateTimeout + _settleCap).inSeconds}s after it '
                  'was asked to end; what it does is not known, so no '
                  'session of connection $connection is ended from now on.',
                );
              }
              return;
            } on Object catch (error) {
              logger.error(
                'Could not end session $number ($connection) of worker '
                '${worker.index}: $error',
              );
            }
          }
        }),
    ]);
    logger.info(
      'Worker ${worker.index} $why: termination requested for $requested of '
      'its $count database session(s)'
      '${skipped == 0 ? '' : ' ($skipped left behind a pooler)'}.',
    );
  }

  /// The connection names on which a session changed hands
  /// ([SessionReassignedException]): a pooler is in between, and no
  /// session of theirs is ended for the rest of this supervisor's life.
  /// So is a name whose ending never answered ([_settleCap]).
  final Set<String> _reassigned = <String>{};

  /// Ends nothing more on [connection], with one warning, [message],
  /// whenever that is learned (also after the wait for the ending that
  /// tells it).
  void _markReassigned(String connection, String message) {
    if (_reassigned.add(connection)) {
      logger.warning(message);
    }
  }

  /// The last session ending queued on each connection name ([_onConnection]).
  final Map<String, Future<void>> _endings = <String, Future<void>>{};

  /// Runs [body] after the endings already queued on [connection], from
  /// any worker: one session of a database is ended at a time.
  Future<void> _onConnection(String connection, Future<void> Function() body) {
    final previous = _endings[connection] ?? Future<void>.value();
    final next = previous.then((_) => body());
    // The queue goes on after a failure; the failure is the caller's.
    final queued = next.then<void>((_) {}, onError: (Object _) {});
    _endings[connection] = queued;
    unawaited(
      queued.whenComplete(() {
        if (identical(_endings[connection], queued)) {
          _endings.remove(connection);
        }
      }),
    );
    return next;
  }

  void _checkAllStopped() {
    if (_workers.every((w) => w.isolate == null && !w.spawning)) {
      _finish();
    }
  }

  /// Completes when every worker has ended, before what is left to do for
  /// [done].
  final Completer<void> _finishing = Completer<void>();

  void _finish() {
    if (_finished) {
      return;
    }
    _finished = true;
    _logCensus();
    _finishing.complete();
    _inbox.close();
    for (final port in _ending) {
      port.close();
    }
    _ending.clear();
    if (ownsCoordinator) {
      coordinator.close();
    }
    unawaited(_completeDone());
  }

  /// Completes [done] once no session ending runs ([_cleanups]); one that
  /// outlived its wait is told to end nothing ([_stopped]) and waited for
  /// as long again, so none ends a session after [done].
  Future<void> _completeDone() async {
    while (_cleanups.isNotEmpty) {
      await Future.wait(List.of(_cleanups));
    }
    _stopped = true;
    if (_terminations.isNotEmpty) {
      try {
        await Future.wait(List.of(_terminations)).timeout(_terminateTimeout);
      } on TimeoutException {
        logger.warning(
          '${_terminations.length} database session ending(s) still had no '
          'answer when the supervisor stopped; they were told to end '
          'nothing.',
        );
      }
    }
    _done.complete();
  }

  void _installSignalHandlers() {
    _signals.add(
      ProcessSignal.sigint.watch().listen((_) => _onSignal('SIGINT')),
    );
    if (!Platform.isWindows) {
      _signals.add(
        ProcessSignal.sigterm.watch().listen((_) => _onSignal('SIGTERM')),
      );
    }
    if (hangupStops()) {
      _signals.add(
        ProcessSignal.sighup.watch().listen((_) => _onSignal('SIGHUP')),
      );
    }
  }

  /// Whether `SIGINT`, `SIGTERM` or `SIGHUP` stopped the server: its process is to
  /// end.
  @internal
  bool get stoppedBySignal => _stoppedBySignal;
  bool _stoppedBySignal = false;

  void _onSignal(String name) {
    _stoppedBySignal = true;
    logger.info('Received $name, draining ${_workers.length} workers...');
    _stoppedWhileStarting = _starting && !_stopping;
    unawaited(stop());
  }

  /// The worker isolate's entry point. The application is built, booted
  /// and served in a [ServeGuard], so an uncaught error of what a
  /// provider started at boot does not end the isolate once it serves.
  static Future<void> _workerMain(_WorkerSpawn spawn) {
    final guard = ServeGuard();
    return guard.run(() => _runWorker(spawn, guard));
  }

  static Future<void> _runWorker(_WorkerSpawn spawn, ServeGuard guard) async {
    ServerEngine.tellsChoice = spawn.index == 0 && spawn.generation == 1;
    final control = ReceivePort('daravel-worker-${spawn.index}');
    final channel = RemoteCoordinatorChannel(
      spawn.coordinator,
      worker: 'daravel-worker-${spawn.index}',
    );
    final Application app;
    _SessionReporter? reporting;
    var failed = false;
    void reportFailure(Object error, {bool releasing = false}) {
      if (!failed) {
        failed = true;
        spawn.supervisor.send(
          WorkerFailed(
            spawn.index,
            '$error',
            generation: spawn.generation,
            releasing: releasing,
          ),
        );
      }
    }

    try {
      app = guard.create(spawn.factory);
      reporting = _reportSessions(app, spawn);
      final options = spawn.options;
      app
        // At once, with the sessions open now: closing them may take longer
        // than the supervisor waits.
        ..onStartFailed = (error) {
          reporting?.report();
          reportFailure(error, releasing: true);
        }
        ..coordinator = channel
        ..markSupervised()
        // What the server runs, also when `serve` flags rather than the
        // environment said it: the default of HASH_CONCURRENCY counts it.
        ..overrideEnv({
          ...spawn.environment,
          'APP_ISOLATES': '${options.isolates}',
          'SERVER_EMBED_QUEUE': '${options.embedQueue}',
          'SERVER_EMBED_SCHEDULER': '${options.embedScheduler}',
          'SERVER_EMBED_WORKERS': options.embedWorkers.join(','),
          EmbeddedQueueWorkers.variable: options.embedQueueWorkers.join(';'),
        });
      await app.boot();
    } catch (error) {
      reporting?.cancel();
      reportFailure(error);
      spawn.supervisor.send(
        WorkerDrained(spawn.index, generation: spawn.generation),
      );
      control.close();
      return;
    }
    final engineOptions = ServeOptions(
      host: spawn.options.host,
      port: spawn.options.port,
      isolates: 1,
      shared: true,
      idleTimeout: spawn.options.idleTimeout,
      shutdownTimeout: spawn.options.shutdownTimeout,
      requestTimeout: spawn.options.requestTimeout,
      sendTimeout: spawn.options.sendTimeout,
      handleSignals: false,
      readyTimeout: spawn.options.readyTimeout,
      maxInFlight: spawn.options.maxInFlight,
      maxQueueDelay: spawn.options.maxQueueDelay,
      maxConcurrency: spawn.options.maxConcurrency,
      concurrency: spawn.options.concurrency,
      maxBodyBytes: spawn.options.maxBodyBytes,
      maxHeaderBytes: spawn.options.maxHeaderBytes,
      maxHeaderLineBytes: spawn.options.maxHeaderLineBytes,
      maxHeaders: spawn.options.maxHeaders,
      accessLog: spawn.options.accessLog,
      drainGrace: spawn.options.drainGrace,
      drainDelay: spawn.options.drainDelay,
      engine: spawn.options.engine,
    );
    control.listen((Object? message) {
      switch (message) {
        case 'drain':
          // serve() below ends with it, and reports its failure.
          app.shutdown().ignore();
        case 'unready' || 'ready':
          app.markMemoryHigh(message == 'unready');
      }
    });
    try {
      await app.serve(
        options: engineOptions,
        onStarted: (engine) {
          final transport = engine.engineName == ServeOptions.ioEngine
              ? null
              : engine.engineName;
          spawn.supervisor.send(
            WorkerReady(
              spawn.index,
              engine.port ?? spawn.options.port,
              control.sendPort,
              transport: transport,
              closesWithIsolate: engine.transportClosesWithIsolate,
            ),
          );
          unawaited(
            engine.done.then((_) {
              spawn.supervisor.send(
                _ServerStopped(
                  spawn.index,
                  spawn.generation,
                  engine.stopCensus,
                ),
              );
              if (transport != null && !engine.transportHeld) {
                spawn.supervisor.send(
                  _TransportClosed(spawn.index, spawn.generation),
                );
              }
            }),
          );
        },
      );
      if (app.restartRequested) {
        spawn.supervisor.send(WorkerRestarting(spawn.index));
      }
    } catch (error) {
      reportFailure(error);
    } finally {
      reporting.cancel();
      spawn.supervisor.send(
        WorkerDrained(spawn.index, generation: spawn.generation),
      );
      channel.close();
      control.close();
    }
  }

  /// Reports [app]'s database sessions to the supervisor when they change,
  /// from its boot on ([WorkerSessions]); the database manager is read
  /// once made, never made for this.
  static _SessionReporter _reportSessions(
    Application app,
    _WorkerSpawn spawn,
  ) => _SessionReporter(app, spawn)..start();
}

/// A worker's reports of its database sessions ([WorkerSessions]): when
/// they change, and once more when it stops reporting, so the supervisor
/// knows what was still open at its drain (a connection closed since the
/// last tick is not ended, nor a SQLite file closed since named).
final class _SessionReporter {
  _SessionReporter(this.app, this.spawn);

  final Application app;
  final _WorkerSpawn spawn;
  Timer? _timer;
  Map<String, List<String>> _lastSessions = const {};
  List<String> _lastFiles = const [];

  void start() {
    _timer = Timer.periodic(Supervisor.sessionReportInterval, (_) => report());
  }

  /// Sends what is open now, when it changed since the last report.
  void report() {
    final Map<String, List<String>> sessions;
    final List<String> sqliteFiles;
    try {
      final db = app.container.resolved<DatabaseManager>();
      sessions = db?.openSessions() ?? const {};
      sqliteFiles = db?.openSqliteFiles() ?? const [];
    } on Object {
      return;
    }
    const equality = DeepCollectionEquality();
    if (equality.equals(sessions, _lastSessions) &&
        equality.equals(sqliteFiles, _lastFiles)) {
      return;
    }
    _lastSessions = sessions;
    _lastFiles = sqliteFiles;
    spawn.supervisor.send(
      WorkerSessions(
        spawn.index,
        spawn.generation,
        sessions,
        sqliteFiles: sqliteFiles,
      ),
    );
  }

  /// Reports a last time, and stops.
  void cancel() {
    if (_timer case final timer?) {
      timer.cancel();
      _timer = null;
      report();
    }
  }
}

/// How one worker fared in a [Supervisor.rollingRestart].
enum WorkerRestartStatus {
  /// Drained, and its replacement is ready.
  restarted,

  /// Its replacement was not ready in time: the round stopped here.
  timedOut,

  /// Its replacement failed to start: the round stopped here.
  failed,

  /// Not restarted: respawning already, after a stopped round, or while
  /// the supervisor stops.
  skipped,
}

/// One worker's part of a [RollingRestart].
final class WorkerRestartOutcome {
  /// Worker [index] ended as [status] after [elapsed].
  const WorkerRestartOutcome(
    this.index,
    this.status,
    this.elapsed, {
    this.killed = false,
  });

  /// The worker's index.
  final int index;

  /// How it fared.
  final WorkerRestartStatus status;

  /// From its turn to its replacement's readiness (or the round's end).
  final Duration elapsed;

  /// Whether its isolate had to be killed because its drain timed out, which
  /// cuts off the requests it was still answering. [status] tells how its
  /// replacement fared.
  final bool killed;
}

/// The outcome of [Supervisor.rollingRestart].
final class RollingRestart {
  /// [workers] in their order, over [elapsed].
  const RollingRestart(this.workers, this.elapsed);

  /// Each worker, in order.
  final List<WorkerRestartOutcome> workers;

  /// The round's length.
  final Duration elapsed;

  /// Whether every worker was restarted; false for a round with no
  /// worker (a supervisor always has one, `isolates` being at least 2).
  bool get completed =>
      workers.isNotEmpty &&
      workers.every((w) => w.status == WorkerRestartStatus.restarted);

  /// How many workers ended in each status, and how many of those had to be
  /// killed (`restarted 3 (1 killed), failed 1`).
  String get summary {
    final parts = <String>[];
    for (final status in WorkerRestartStatus.values) {
      final ended = workers.where((w) => w.status == status);
      final killed = ended.where((w) => w.killed).length;
      if (ended.isNotEmpty) {
        parts.add(
          '${status.name} ${ended.length}'
          '${killed == 0 ? '' : ' ($killed killed)'}',
        );
      }
    }
    return parts.join(', ');
  }
}

/// Dispatched in the main isolate after each [Supervisor.rollingRestart]
/// (for Pulse or Horizon to record).
final class WorkersRestarted {
  /// The round's [result].
  const WorkersRestarted(this.result);

  /// How it went.
  final RollingRestart result;
}
