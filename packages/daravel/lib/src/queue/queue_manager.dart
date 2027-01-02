import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart' show sha1;
import 'package:meta/meta.dart';
import 'package:uuid/uuid.dart';

import '../foundation/cancellation.dart';
import '../foundation/clock.dart';

import '../cache/cache.dart';
import '../cache/stores.dart' show DatabaseStore;
import '../database/database_manager.dart';
import '../database/query_executor.dart';
import '../database/orm/model.dart';
import '../events/events.dart';
import '../foundation/config.dart';
import '../foundation/container.dart';
import '../foundation/retryable_job.dart';
import '../foundation/env.dart';
import '../foundation/exceptions.dart';
import '../logging/context.dart';
import '../logging/logger.dart';
import 'drivers.dart';
import 'failure_record.dart';
import 'job.dart';

/// `QUEUE_*` configuration (`config/queue.php` parity).
final class QueueConfig implements ConfigSection {
  /// Queue settings; usually from `.env` ([QueueConfig.fromEnv]).
  const QueueConfig({
    this.defaultConnection = 'sync',
    this.defaultQueue = 'default',
    this.table = 'jobs',
    this.failedTable = 'failed_jobs',
    this.retryAfter = const Duration(seconds: 90),
    this.afterCommit = true,
    this.uniqueLockStore = 'process',
    this.signalStore,
  });

  /// The settings in `QUEUE_*`.
  factory QueueConfig.fromEnv(Env env) {
    final connection = env.string('QUEUE_CONNECTION', 'sync');
    return QueueConfig(
      defaultConnection: connection,
      defaultQueue: env.filled('QUEUE_DEFAULT') ?? 'default',
      table: env.filled('QUEUE_TABLE') ?? 'jobs',
      failedTable: env.filled('QUEUE_FAILED_TABLE') ?? 'failed_jobs',
      retryAfter: env.duration(
        'QUEUE_RETRY_AFTER',
        const Duration(seconds: 90),
      ),
      afterCommit: env.boolean('QUEUE_AFTER_COMMIT', true),
      // `queue:work` processes release the locks that requests take: with
      // the database queue they must live where both see them.
      uniqueLockStore:
          env.filled('QUEUE_UNIQUE_LOCK_STORE') ??
          switch (connection) {
            'database' => 'database',
            'redis' => 'redis',
            _ => 'process',
          },
      signalStore: switch (env.maybeString('QUEUE_SIGNAL_STORE')) {
        null || '' => null,
        final name => name,
      },
    );
  }

  /// `sync` | `database` | `memory`.
  final String defaultConnection;

  /// The queue used when a job names none (`default`).
  final String defaultQueue;

  /// The jobs table (`jobs`).
  final String table;

  /// The failed jobs table (`failed_jobs`).
  final String failedTable;

  /// How long a reserved job may run before another worker takes it
  /// (`QUEUE_RETRY_AFTER`).
  final Duration retryAfter;

  /// Dispatches inside a transaction wait for the commit by default.
  final bool afterCommit;

  /// Cache store holding unique-job locks (`QUEUE_UNIQUE_LOCK_STORE`;
  /// `database` with the database queue, `redis` with the redis queue,
  /// `process` otherwise).
  final String uniqueLockStore;

  /// Cache store of `queue:restart` and `queue:pause` signals
  /// (`QUEUE_SIGNAL_STORE`): by default the `file` store with the database
  /// queue (one machine; `database` reaches every machine), [uniqueLockStore]
  /// otherwise.
  final String? signalStore;

  @override
  String get key => 'queue';

  @override
  Map<String, Object?> toMap() => <String, Object?>{
    'default': defaultConnection,
    'queue': defaultQueue,
    'after_commit': afterCommit,
    'connections': {
      'sync': {'driver': 'sync'},
      'memory': {'driver': 'memory'},
      'database': {
        'driver': 'database',
        'table': table,
        'retry_after': retryAfter.inSeconds,
      },
    },
    'failed': {'table': failedTable},
  };
}

/// Recorded pushes while [QueueManager.fake] is active.
final class QueueFake {
  /// Every job pushed while faked, with where it went.
  final List<({Job job, String queue, String connection, Duration? delay})>
  pushed = [];

  /// The pushed jobs of type [J], matching [where] when given.
  List<J> pushedJobs<J extends Job>([bool Function(J job)? where]) => [
    for (final entry in pushed)
      if (entry.job is J && (where == null || where(entry.job as J)))
        entry.job as J,
  ];

  /// Fails unless a job of type [J] (matching [where]) was pushed.
  void assertPushed<J extends Job>([bool Function(J job)? where]) {
    if (pushedJobs<J>(where).isEmpty) {
      throw StateError('Expected job [$J] to be pushed; it was not.');
    }
  }

  /// Fails unless a job of type [J] was pushed onto [queue].
  void assertPushedOn<J extends Job>(String queue) {
    if (!pushed.any((e) => e.job is J && e.queue == queue)) {
      throw StateError('Expected job [$J] on queue [$queue]; it was not.');
    }
  }

  /// Fails if a job of type [J] was pushed.
  void assertNotPushed<J extends Job>() {
    if (pushedJobs<J>().isNotEmpty) {
      throw StateError('Expected job [$J] not to be pushed; it was.');
    }
  }

  /// Fails if any job was pushed.
  void assertNothingPushed() {
    if (pushed.isNotEmpty) {
      throw StateError(
        'Expected no jobs; got ${pushed.map((e) => e.job.jobName).join(', ')}.',
      );
    }
  }

  /// How many jobs of type [J] were pushed.
  int pushedTimes<J extends Job>() => pushedJobs<J>().length;
}

/// Fluent dispatch (`dispatch($job)->onQueue('x')->delay(...)`). The job is
/// pushed in a microtask, after the setters chained on the dispatch, whether
/// or not it is awaited (as Laravel pushes from `PendingDispatch`'s
/// destructor); awaiting it yields the driver job id (`null` when a unique
/// job was skipped) or the push's error. A failed push nobody awaits is
/// logged; when it is the unique lock that cannot be taken, for a job that
/// waits for a transaction to commit, or a push onto the `database` queue
/// within that transaction, the transaction rolls back with the error. To
/// commit without the job, handle the error (`catchError`, `ignore`).
final class PendingDispatch implements Future<Object?> {
  /// A dispatch of [job], pushed in a microtask.
  PendingDispatch(this._manager, this.job) {
    final db = _manager.database;
    if (db == null || !db.callbacksWait) {
      scheduleMicrotask(_start);
      return;
    }
    // A body whose last statement this is returns before the microtask: its
    // transaction waits for it, or the push would come after the commit.
    final started = Completer<void>();
    scheduleMicrotask(() {
      _start();
      started.complete();
    });
    unawaited(db.holdOpen(() => started.future, innermost: true));
  }

  final QueueManager _manager;

  /// The job dispatched.
  final Job job;
  String? _queue;
  String? _connection;
  Duration? _delay;
  bool? _afterCommit;
  Future<Object?>? _future;
  bool _observed = false;

  PendingDispatch _set(void Function() change) {
    if (_future != null) {
      throw StateError(
        'The dispatch of ${job.displayName} was already pushed; chain '
        'onQueue/delay/... directly on Queue.dispatch(...).',
      );
    }
    change();
    return this;
  }

  /// Pushes onto [queue].
  PendingDispatch onQueue(String queue) => _set(() => _queue = queue);

  /// Pushes onto the connection [connection].
  PendingDispatch onConnection(String connection) =>
      _set(() => _connection = connection);

  /// Runs the job after [delay].
  PendingDispatch delay(Duration delay) => _set(() => _delay = delay);

  /// Laravel's `withoutDelay()`: at once, whatever delay the job declares.
  PendingDispatch withoutDelay() => _set(() => _delay = Duration.zero);

  /// Pushes only after the current transaction commits.
  PendingDispatch afterCommit() => _set(() => _afterCommit = true);

  /// Pushes at once, even inside a transaction.
  PendingDispatch beforeCommit() => _set(() => _afterCommit = false);

  Future<Object?> _push() => _future ??= _manager._pushFor(
    job,
    queue: _queue,
    connection: _connection,
    delay: _delay,
    afterCommit: _afterCommit,
    unheard: () => !_observed,
  );

  /// The microtask: pushes unless an `await` already did.
  void _start() {
    if (_future != null) {
      return;
    }
    unawaited(
      _push().then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          if (!_observed) {
            _manager.logger?.error(
              'Dispatching ${job.displayName} failed',
              error: error,
              stackTrace: stackTrace,
            );
          }
        },
      ),
    );
  }

  Future<Object?> get _run {
    _observed = true;
    return _push();
  }

  @override
  Stream<Object?> asStream() => _run.asStream();

  @override
  Future<Object?> catchError(Function onError, {bool Function(Object)? test}) =>
      _run.catchError(onError, test: test);

  @override
  Future<R> then<R>(
    FutureOr<R> Function(Object? value) onValue, {
    Function? onError,
  }) => _run.then(onValue, onError: onError);

  @override
  Future<Object?> timeout(
    Duration timeLimit, {
    FutureOr<Object?> Function()? onTimeout,
  }) => _run.timeout(timeLimit, onTimeout: onTimeout);

  @override
  Future<Object?> whenComplete(FutureOr<void> Function() action) =>
      _run.whenComplete(action);
}

/// Outcome of one processing attempt.
enum JobOutcome {
  /// The job finished and was removed.
  processed,

  /// The job was put back on the queue for a later attempt, or its
  /// reservation ran out here and it is left to the worker that takes it.
  released,

  /// The job asked to be removed without failing.
  deleted,

  /// The job failed for good and went to `failed_jobs`.
  failed,
}

/// Runs one reserved job through its middleware with timeout, retry and
/// failure bookkeeping (shared by the worker and the sync driver).
final class JobProcessor {
  /// A processor running jobs from [registry] in [container], reporting to
  /// [events] and recording failures in [failedJobs].
  JobProcessor({
    required this.registry,
    required this.events,
    required this.failedJobs,
    required this.container,
    this.logger,
    this.uniqueLockRelease,
    this.uniqueLockStore,
    this.debounceStore,
    this.exceptionStore,
    DateTime Function()? clock,
  }) : _clock = clock ?? _utcNow;

  /// Rebuilds jobs from their payloads.
  final JobRegistry registry;

  /// Receives the job lifecycle events.
  final EventDispatcher events;

  /// Records failed jobs.
  final FailedJobProvider failedJobs;

  /// The container jobs run in.
  final Container container;

  /// Logs job failures.
  final Logger? logger;

  /// Releases the unique-job lock named by the payload, without
  /// [uniqueLockStore].
  final Future<void> Function(String key)? uniqueLockRelease;

  /// Holds the locks of unique jobs. A finished job gives back the lock its
  /// own dispatch took, and never one a later dispatch has taken since.
  final CacheRepository? Function()? uniqueLockStore;

  /// Holds the owner of each debounced job.
  final CacheRepository? Function()? debounceStore;

  /// Counts the exceptions of jobs with [Job.maxExceptions]
  /// (`job-exceptions:<uuid>`, as Laravel's worker does in its cache).
  final CacheRepository? Function()? exceptionStore;

  /// The `retry_after` warnings already given, per connection and job.
  final Set<String> _retryAfterWarned = <String>{};

  /// The cache key debouncing [job] (Laravel's, ADR-041).
  static String debounceKey(Job job) =>
      QueueLockKeys.debounce(job.displayName, job.debounceId);
  final DateTime Function() _clock;

  /// The name the application gave the connection of a driver; set by the
  /// [QueueManager]. The driver knows only its kind (`database`), which
  /// several connections can share: a job recorded under that would be
  /// retried on another one.
  String Function(QueueDriver driver) _nameOf = _ownName;
  static String _ownName(QueueDriver driver) => driver.name;

  /// How many jobs can run again after a timeout with their handler still
  /// running (Dart cannot cancel it): released, or still reserved because
  /// the queue could not be told. The worker stops when it grows, so the
  /// process is restarted and attempt 1 does not run next to attempt 2.
  int timedOutAndReleased = 0;

  /// Called before a job is released with its handler still running, in a
  /// process that does not end with the worker (the scheduler's): answers how
  /// long that process goes on at most. The job waits at least so long, or
  /// another worker would run it beside that handler.
  @internal
  Duration Function()? onHandlerLeft;

  /// Called after [onHandlerLeft] when the job could not be released or
  /// failed, or its release was not answered in time: it stays reserved, and
  /// another worker takes it once that ends, however long the process goes on.
  @internal
  void Function()? onStillReserved;

  /// Whether an error says that something a job needs is away for now, as the
  /// application answers it with a 503 (`exceptions.unavailable`).
  @internal
  bool Function(Object error) isAway = _isUnreachable;

  static bool _isUnreachable(Object error) =>
      error is DatabaseUnreachableException;

  /// How long a release has while the handler still runs.
  static const Duration _releasePatience = Duration(seconds: 10);

  /// How long the middleware around a handler past its timeout has to end.
  static const Duration _unwindPatience = Duration(seconds: 5);

  /// How many handlers, or middleware before them, were given up past the
  /// timeout, whatever became of their jobs, and how many listeners past
  /// [listenerPatience]. Any of them may still run, and keep this process
  /// alive.
  int abandonedHandlers = 0;

  /// How long the listeners of a job's event, and its `failed()`, have at
  /// least; one of a job with a longer timeout, that of the worker when it has
  /// one, has that. Then the worker goes on without them, or one that never
  /// returns would hold it for ever.
  @internal
  Duration listenerPatience = const Duration(minutes: 1);

  /// Processes [queued] from [driver]. [tries]/[backoff] override the job's
  /// own values when the worker was started with `--tries/--backoff`.
  ///
  /// Inside cancellable work (the `sync` queue runs a job in the request
  /// that dispatches it) the handler is cancelled with that work: its
  /// [JobContext.cancellation] follows the [CancellationToken] of the
  /// caller. The bookkeeping around it is not, so the job is still recorded
  /// as failed and its unique lock given back.
  Future<JobOutcome> process(
    QueueDriver driver,
    QueuedJob queued, {
    int? tries,
    List<Duration>? backoff,
    Duration? timeout,
    Duration? extendEvery,
    void Function(QueuedJob job, DateTime until)? onReservationExtended,
  }) {
    return _processHeld(
      driver,
      queued,
      _hold(
        driver,
        queued,
        patience: _patienceFor(timeout ?? queued.payload.timeout),
        every: extendEvery,
        onExtended: onReservationExtended,
      ),
      tries: tries,
      backoff: backoff,
      timeout: timeout,
    );
  }

  /// [process] for a job whose reservation is kept already ([_hold]).
  Future<JobOutcome> _processHeld(
    QueueDriver driver,
    QueuedJob queued,
    _Reservation reservation, {
    required int? tries,
    required List<Duration>? backoff,
    required Duration? timeout,
  }) {
    final caller = CancellationToken.current;
    return CancellationToken.uncancellable(
      () => _process(
        driver,
        queued,
        reservation,
        caller: caller,
        tries: tries,
        backoff: backoff,
        timeout: timeout,
      ).whenComplete(reservation.end),
    );
  }

  _Reservation _hold(
    QueueDriver driver,
    QueuedJob queued, {
    required Duration patience,
    required Duration? every,
    required void Function(QueuedJob job, DateTime until)? onExtended,
  }) => _Reservation(
    driver,
    queued,
    patience: patience,
    every: every,
    onExtended: onExtended,
    logger: logger,
  );

  Future<JobOutcome> _process(
    QueueDriver driver,
    QueuedJob queued,
    _Reservation reservation, {
    required CancellationToken? caller,
    required int? tries,
    required List<Duration>? backoff,
    required Duration? timeout,
  }) async {
    final payload = queued.payload;
    final limit = timeout ?? payload.timeout;
    final Job job;
    try {
      job = registry.make(payload.jobName, payload.data);
    } on Object catch (error, stackTrace) {
      // An unknown job name, or a fromJson that throws on this payload (one
      // written by another release): retrying cannot help, and letting it
      // escape ended the worker with the row re-reserved for the next one.
      reservation.end();
      await _fail(
        driver,
        queued,
        error,
        stackTrace,
        job: null,
        maxTries: tries ?? payload.maxTries,
        limit: limit,
      );
      return .failed;
    }
    unawaited(_releaseAgain()); // Also where no worker loop runs (`sync`).
    final maxTries = (tries ?? payload.maxTries);
    final debounce = _debounceOf(payload, job);
    if (debounce != null) {
      var superseded = false;
      try {
        superseded = await debounce.isSuperseded(payload.debounceOwner!);
        if (!superseded) {
          // Also asks a store that answers a lost connection as a miss.
          await debounce.endBurst();
        }
      } on Object catch (error) {
        final wait = _outageWait(payload, backoff, queued.attempts);
        final last =
            driver is SyncQueue ||
            _isLastTry(payload, queued.attempts, maxTries, wait);
        logger?.warning(
          'Could not ask whether the debounced job ${payload.displayName} was '
          'replaced by a newer one; '
          '${last ? 'on its last try it counts as the newest' : 'it is tried '
                    'again in ${wait.inSeconds}s'}: $error',
        );
        if (!last) {
          reservation.end();
          await driver.release(queued, wait);
          return .released;
        }
        // Rather an older one too often than the newest one never.
      }
      if (superseded) {
        reservation.end();
        await _finish(driver, queued, payload);
        return .deleted;
      }
    }
    final ctx = JobContext(
      id: queued.id,
      attempt: queued.attempts,
      queue: queued.queue,
      connection: _nameOf(driver),
      payload: payload.data,
      maxTries: maxTries == 0 ? null : maxTries,
    );
    await _announce(
      payload,
      limit,
      JobProcessing(
        connection: _nameOf(driver),
        queue: queued.queue,
        jobName: payload.jobName,
        jobId: queued.id,
        attempt: queued.attempts,
        uuid: payload.uuid,
        displayName: payload.displayName,
        tags: payload.tags,
        // Also of a payload that was never read from text, where a time that
        // no DateTime holds is left out already.
        pushedAt: payload.pushedAt > 0 && payload.pushedAt <= 8640000000000
            ? DateTime.fromMillisecondsSinceEpoch(
                payload.pushedAt * 1000,
                isUtc: true,
              )
            : null,
        context: payload.context,
        timeout: limit,
      ),
    );
    if (queued.attemptsExhausted ||
        _alreadyExceeded(payload, queued.attempts, maxTries)) {
      // Laravel's markJobAsFailedIfAlreadyExceedsMaxAttempts: a job
      // reserved again after its last try (released by middleware such as
      // WithoutOverlapping, or abandoned past its timeout) fails without
      // running, instead of being released for ever. So does one whose
      // driver cannot count another attempt (the database queue at 255).
      reservation.end();
      await _fail(
        driver,
        queued,
        MaxAttemptsExceededException(
          payload.displayName,
          attempts: queued.attempts,
        ),
        StackTrace.current,
        job: job,
        maxTries: maxTries,
        limit: limit,
      );
      return .failed;
    }
    _warnRetryAfter(driver, payload.displayName, limit);
    if (!await reservation.begin()) {
      logger?.warning(
        'Job ${queued.id} on queue [${queued.queue}] was held up past '
        'retry_after before its handler began, by a listener or by work that '
        'blocked this isolate: it is left to the worker that takes it next.',
        <String, Object?>{'job_id': queued.id},
      );
      await _giveBackIfGone(driver, queued);
      return .released;
    }
    final stopwatch = Stopwatch()..start();
    Object? error;
    StackTrace? trace;
    var timedOut = false;
    // The first asynchronous error the handler leaves uncaught (a
    // fire-and-forget future) while it runs. It fails the attempt once the
    // handler has returned, never before: failing earlier released the job
    // and started attempt 2 beside attempt 1 in this very worker.
    (Object, StackTrace)? stray;
    var running = true;
    Timer? alarm;
    if (caller != null) {
      ctx.cancellation.follow(caller);
    }
    try {
      await ctx.cancellation.run(
        // Whether a failure is retried: not on `sync`, which runs the job
        // inline in its caller (a broadcast the coordinator sheds there is
        // dropped and told, as in a request, not raised for a retry).
        () => runZoned(
          zoneValues: {retryableJobKey: driver is! SyncQueue},
          () => container.runScoped<void>(
            'job',
            (scope) async {
              scope.work = payload.jobName;
              Context.current.hydrate(payload.context);
              // The time limit is that of the attempt, middleware included:
              // one that waits for ever would keep the job reserved, and the
              // worker, for ever. While the handler runs, the middleware
              // around it hears of the timeout as the handler's error, and
              // has [_unwindPatience] to clean up.
              final handlerGivenUp = Completer<Never>()..future.ignore();
              final attemptGivenUp = Completer<Never>()..future.ignore();
              var handling = false;
              TimeoutExceededException pastLimit() =>
                  TimeoutExceededException(payload.displayName, limit);
              void leave() {
                ctx.cancelled = true;
                attemptGivenUp.completeError(pastLimit(), StackTrace.current);
              }

              void giveUp() {
                if (!timedOut) {
                  timedOut = true;
                  abandonedHandlers++;
                  if (!handling) {
                    return leave();
                  }
                  ctx.cancelled = true;
                  handlerGivenUp.completeError(pastLimit(), StackTrace.current);
                } // Else the handler heard of it first, and has ended.
                alarm = Timer(_unwindPatience, leave);
              }

              // Only this timer is the job's timeout: a TimeoutException of
              // the handler's own (an HTTP client's) is an ordinary failure,
              // retried with backoff.
              // None for 0 or less, as Laravel's `pcntl_alarm(max($timeout, 0))`.
              if (limit > Duration.zero) {
                ctx.cancellation.expireIn(limit, ctx.givenUp);
                alarm = Timer(limit, giveUp);
              }
              final chain = _runWithMiddleware(ctx, job, () async {
                if (timedOut) {
                  // The middleware went on too late: the job was released or
                  // failed, and may run elsewhere.
                  throw pastLimit();
                }
                handling = true;
                try {
                  await Future.any([job.handle(ctx), handlerGivenUp.future]);
                } on OperationCancelledException {
                  if (!ctx.cancellation.expired) {
                    rethrow;
                  }
                  // A query stopped at the same moment, heard of before the
                  // timer: the same timeout, with a handler that has ended.
                  timedOut = true;
                  throw pastLimit();
                } finally {
                  handling = false;
                }
              });
              await Future.any([chain, attemptGivenUp.future]);
            },
            onUncaughtError: (e, s) {
              if (running && stray == null) {
                stray = (e, s);
              } else {
                logger?.error(
                  'Uncaught asynchronous error in job ${payload.displayName}',
                  error: e,
                  stackTrace: s,
                  context: <String, Object?>{'job_id': queued.id},
                );
              }
            },
          ),
        ),
      );
    } on OperationCancelledException catch (e, s) {
      // A middleware's own query, stopped at that moment as the handler's is.
      timedOut |= ctx.cancellation.expired;
      error = timedOut
          ? TimeoutExceededException(payload.displayName, limit)
          : e;
      trace = s;
    } catch (e, s) {
      error = e;
      trace = s;
    } finally {
      running = false;
      alarm?.cancel();
      ctx.cancellation
        ..unfollow()
        ..disarm();
      reservation.handled(_patienceFor(limit));
    }
    final strayError = stray;
    if (error == null && strayError != null) {
      (error, trace) = strayError;
    }
    final failure = ctx.failure;
    if (failure != null && error == null) {
      error = failure;
      trace = StackTrace.current;
    }
    if (timedOut && failure == null) {
      if (error != null && error is! TimeoutExceededException) {
        logger?.warning(
          'Job ${payload.displayName} ran out of time; what its middleware '
          'threw after that does not change it: $error',
          <String, Object?>{'job_id': queued.id},
        );
      }
      if (ctx.deleted) {
        error = null; // Dropped, as Laravel's `delete()` does at once.
      } else if (error is! TimeoutExceededException) {
        // A middleware caught it. The handler still runs, and Laravel's alarm
        // has ended the process by now, whatever is around the job.
        error = TimeoutExceededException(payload.displayName, limit);
        trace = StackTrace.current;
      }
    }
    if (error == null) {
      reservation.end();
      if (ctx.deleted) {
        await _finish(driver, queued, payload);
        return .deleted;
      }
      if (ctx.released) {
        return _release(
          driver,
          queued,
          ctx.releaseDelay ?? Duration.zero,
          debounce,
        );
      }
      if (!await _finish(driver, queued, payload)) {
        return .released; // Another worker runs it, and announces it.
      }
      await _announce(
        payload,
        limit,
        JobProcessed(
          connection: _nameOf(driver),
          queue: queued.queue,
          jobName: payload.jobName,
          jobId: queued.id,
          duration: stopwatch.elapsed,
          uuid: payload.uuid,
          attempt: queued.attempts,
        ),
      );
      return .processed;
    }
    reservation.wasAway = !timedOut && isAway(error);
    // `CallQueuedHandler::handleModelNotFound`: another attempt cannot bring
    // the row back.
    final missingModel = !timedOut && error is ModelNotFoundException;
    if (missingModel && job.deleteWhenMissingModels) {
      reservation.end();
      await _finish(driver, queued, payload);
      return .deleted;
    }
    // `ctx.delete()` is the last word, as in Laravel, whose worker neither
    // releases a deleted job that throws nor fails it.
    final dropped = ctx.deleted && failure == null;
    // A timeout counts towards maxExceptions too, as in Laravel's timeout
    // handler (failsAfterTimeout, for a worker killed past it, is this rule).
    // The handler's future was abandoned, not cancelled: it is still running.
    // A job on its last try never runs again, whatever becomes of it here.
    // Nor does one of the `sync` queue, whatever window it has (Laravel's
    // `SyncQueue::handleException` fails it at once).
    final lastTry =
        driver is SyncQueue || _exhausted(payload, queued.attempts, maxTries);
    final canRunBeside = timedOut && ctx.abandoned && !lastTry;
    // A step that fails (the store is down) leaves the job reserved: it runs
    // again once that ends, also one that was to fail with tries left.
    void stillReserved() {
      if (canRunBeside) {
        timedOutAndReleased++;
        onHandlerLeft?.call();
        onStillReserved?.call();
      }
    }

    Future<T> orStillReserved<T>(Future<T> step) async {
      try {
        return await step;
      } on Object {
        stillReserved();
        rethrow;
      }
    }

    final exhausted =
        dropped ||
        failure != null ||
        missingModel ||
        lastTry ||
        (timedOut
            ? await orStillReserved(
                failsAfterTimeout(payload, queued.attempts, tries: maxTries),
              )
            : !ctx.lockStoreFailed && await _exceptionsExhausted(payload));
    // Their time begins now: what came before, a slow store, had its own.
    await reservation.listening(_patienceFor(limit));
    await _announce(
      payload,
      limit,
      JobExceptionOccurred(
        connection: _nameOf(driver),
        queue: queued.queue,
        jobName: payload.jobName,
        jobId: queued.id,
        error: error,
        willRetry: !exhausted,
        uuid: payload.uuid,
        attempt: queued.attempts,
        stackTrace: trace,
      ),
    );
    // Not before the listeners: the queue does not know yet what became of
    // the job, and another worker would run it again.
    reservation.end();
    if (dropped) {
      logger?.error(
        'Job ${payload.displayName} threw after it was deleted; it does not '
        'run again',
        error: error,
        stackTrace: trace,
        context: <String, Object?>{'job_id': queued.id},
      );
      await _finish(driver, queued, payload);
      return .deleted;
    }
    if (exhausted) {
      final removed = await orStillReserved(
        _fail(
          driver,
          queued,
          error,
          trace ?? StackTrace.current,
          job: job,
          maxTries: maxTries,
          limit: limit,
        ),
      );
      if (!removed) {
        stillReserved();
      }
      return .failed;
    }
    // The worker that sees the job released beside its handler stops after its
    // bookkeeping, so the process is restarted (as Laravel kills a worker on
    // timeout) and attempt 1 does not go on next to attempt 2.
    final processEnds = canRunBeside
        ? onHandlerLeft?.call() ?? Duration.zero
        : Duration.zero;
    // Released by itself already: Laravel's handleJobException leaves that.
    var delay =
        ctx.releaseDelay ?? _backoffOf(payload, backoff, queued.attempts);
    if (ctx.lockStoreFailed) {
      final outage = _outageWait(payload, backoff, queued.attempts);
      if (delay < outage) {
        delay = outage;
      }
    }
    if (delay < processEnds) {
      delay = processEnds;
    }
    logger?.warning(
      'Job ${payload.displayName} attempt ${queued.attempts} failed; '
      'retrying in ${delay.inSeconds}s: $error',
    );
    final release = _release(driver, queued, delay, debounce);
    final outcome = await orStillReserved(
      processEnds == Duration.zero
          ? release
          : release.timeout(_releasePatience),
    );
    if (canRunBeside) {
      timedOutAndReleased++;
    }
    return outcome;
  }

  _Debounce? _debounceOf(JobPayload payload, Job job) {
    final store = payload.debounceOwner == null ? null : debounceStore?.call();
    return store == null ? null : _Debounce(store, job);
  }

  /// Puts [queued] back for another attempt after [delay]; a debounced job
  /// that a newer dispatch replaced while it ran is dropped instead, as it
  /// would be then.
  Future<JobOutcome> _release(
    QueueDriver driver,
    QueuedJob queued,
    Duration delay,
    _Debounce? debounce,
  ) async {
    if (debounce != null) {
      try {
        if (await debounce.isSuperseded(queued.payload.debounceOwner!)) {
          await _finish(driver, queued, queued.payload);
          return .deleted;
        }
        await debounce.expect(delay);
      } on Object catch (error) {
        // The attempt that follows asks the store again.
        logger?.warning(
          'Could not ask whether the debounced job '
          '${queued.payload.displayName} was replaced; it is tried again: '
          '$error',
        );
      }
    }
    await driver.release(queued, delay);
    if (driver is SyncQueue && queued.payload.uniqueKey != null) {
      await _releaseUnique(queued.payload); // It never runs again.
    }
    await _giveBackIfGone(driver, queued);
    return .released;
  }

  /// Laravel's `markJobAsFailedIfAlreadyExceedsMaxAttempts`: past
  /// `retryUntil`, or reserved more times than [maxTries] allows.
  bool _alreadyExceeded(JobPayload payload, int attempts, int maxTries) =>
      FailureRecord.exceedsTries(payload, attempts, maxTries, _clock());

  /// Whether a job that ran past its timeout on attempt [attempts] fails
  /// now rather than being tried again: Laravel's timeout handler, in its
  /// order:
  /// 1. its tries are used up, or `retryUntil` has passed ([tries], when
  ///    given, overriding the job's own as `--tries` does);
  /// 2. this timeout is its last allowed exception (`maxExceptions`, the
  ///    `job-exceptions:<uuid>` count goes up by one);
  /// 3. it fails on a timeout ([Job.failOnTimeout]).
  ///
  /// [process] applies it to a timeout its own timer saw. A supervisor that
  /// killed a worker blocked past the timeout asks it for the job the worker
  /// held: it reads only [payload] and the exception count, never the job's
  /// code (no `fromJson`, no hook, no listener).
  Future<bool> failsAfterTimeout(
    JobPayload payload,
    int attempts, {
    int? tries,
  }) async =>
      _exhausted(payload, attempts, tries ?? payload.maxTries) ||
      await _exceptionsExhausted(payload) ||
      payload.failOnTimeout;

  /// Fails [queued], just reserved, without running it, with [error]:
  /// `failed_jobs`, the job's `failed()` hook and `JobFailed`, as a job that
  /// fails after running does, and its unique lock released.
  /// For a job a supervisor decided must fail ([WorkerOptions.failBeforeRun]),
  /// such as one whose worker was killed past its timeout. A job that cannot
  /// be built (`fromJson` throws) fails without its hook.
  Future<void> failReserved(
    QueueDriver driver,
    QueuedJob queued,
    Object error, [
    StackTrace? stackTrace,
  ]) => _failReserved(driver, queued, error, stackTrace: stackTrace);

  /// [failReserved] at a worker that overrides the job's [timeout].
  Future<void> _failReserved(
    QueueDriver driver,
    QueuedJob queued,
    Object error, {
    StackTrace? stackTrace,
    Duration? timeout,
  }) async {
    final payload = queued.payload;
    Job? job;
    try {
      job = registry.make(payload.jobName, payload.data);
    } on Object {
      job = null;
    }
    await _fail(
      driver,
      queued,
      error,
      stackTrace ?? StackTrace.current,
      job: job,
      maxTries: payload.maxTries,
      limit: timeout ?? payload.timeout,
    );
  }

  /// Laravel's `markJobAsFailedIfWillExceedMaxExceptions`: counts this
  /// exception and answers whether it is the job's last allowed one.
  Future<bool> _exceptionsExhausted(JobPayload payload) async {
    final max = payload.maxExceptions;
    final store = exceptionStore?.call();
    if (max == null || max <= 0 || store == null) {
      return false;
    }
    final key = 'job-exceptions:${payload.uuid}';
    if (await store.get<int>(key) == null) {
      await store.put(key, 0, ttl: const Duration(days: 1));
    }
    if (await store.increment(key) >= max) {
      await store.forget(key);
      return true;
    }
    return false;
  }

  /// Warns once per job when its timeout reaches the driver's
  /// `retry_after`: past it, another worker may take the job while it runs
  /// (Laravel: "retry_after should always be larger than the timeout").
  void _warnRetryAfter(QueueDriver driver, String job, Duration timeout) {
    if (driver is! ReservingQueueDriver ||
        timeout < driver.retryAfter ||
        !_retryAfterWarned.add('${_nameOf(driver)}:$job')) {
      return;
    }
    logger?.warning(
      'Job $job may run for ${timeout.inSeconds}s, which is not less than '
      'retry_after (${driver.retryAfter.inSeconds}s) of the [${_nameOf(driver)}] '
      'queue. The worker keeps a running job reserved, but a worker that '
      'stops responding leaves it to another only after retry_after: set '
      'QUEUE_RETRY_AFTER above the longest job timeout.',
    );
  }

  /// Dispatches a job lifecycle event. A listener that throws is logged:
  /// it must not skip the bookkeeping around it (a job left reserved, a
  /// release or a failure not recorded, a unique lock never released). Nor
  /// must one that does not return ([_whilePatient]).
  Future<void> _announce<E extends Object>(
    JobPayload payload,
    Duration limit,
    E event,
  ) async {
    try {
      await _whilePatient(
        payload,
        limit,
        'A $E listener',
        events.dispatch(event),
      );
    } on Object catch (error, stackTrace) {
      logger?.error(
        'A $E listener threw; the job goes on',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Duration _patienceFor(Duration limit) =>
      limit > listenerPatience ? limit : listenerPatience;

  /// Waits for [work] of the application around a job, which may itself take
  /// [limit], for as long as it has ([listenerPatience]). [who] did not return
  /// by then is logged, and counts as a handler that was given up: it may
  /// still run.
  Future<void> _whilePatient(
    JobPayload payload,
    Duration limit,
    String who,
    Future<void> work,
  ) {
    final patience = _patienceFor(limit);
    return work.timeout(
      patience,
      onTimeout: () {
        abandonedHandlers++;
        logger?.error(
          '$who of the job ${payload.displayName} has not returned within '
          '${patience.inSeconds} seconds; the worker goes on without it',
        );
      },
    );
  }

  bool _exhausted(JobPayload payload, int attempts, int maxTries) {
    final retryUntil = payload.retryUntil;
    if (retryUntil != null) {
      return _clock().millisecondsSinceEpoch ~/ 1000 >= retryUntil;
    }
    return maxTries > 0 && attempts >= maxTries;
  }

  /// Whether a job released for [wait] now may find no try left: its tries
  /// or the attempts the database queue can count are used up, or its
  /// `retryUntil` comes before the try after the next one (the next one may
  /// be late, when the workers are busy).
  bool _isLastTry(
    JobPayload payload,
    int attempts,
    int maxTries,
    Duration wait,
  ) {
    final retryUntil = payload.retryUntil;
    return attempts >= DatabaseQueue.maxAttempts ||
        _exhausted(payload, attempts, maxTries) ||
        retryUntil != null &&
            _clock().add(wait * 2).millisecondsSinceEpoch ~/ 1000 >= retryUntil;
  }

  static Duration _backoffOf(
    JobPayload payload,
    List<Duration>? backoff,
    int attempt,
  ) => _backoff(
    backoff ?? [for (final s in payload.backoffSeconds) Duration(seconds: s)],
    attempt,
  );

  /// The wait after a try that a store of the queue's own (locks, debounce
  /// keys) kept from running: 5 seconds, then longer, up to a minute, or the
  /// job's backoff when that is longer. At once, again and again, a job used
  /// up its tries within seconds.
  static Duration _outageWait(
    JobPayload payload,
    List<Duration>? backoff,
    int attempt,
  ) {
    final own = _backoffOf(payload, backoff, attempt);
    final outage = QueueWorker.errorBackoff(
      const Duration(seconds: 5),
      attempt,
    );
    return own > outage ? own : outage;
  }

  static Duration _backoff(List<Duration> backoff, int attempt) {
    if (backoff.isEmpty) {
      return Duration.zero;
    }
    final index = attempt - 1;
    return index < backoff.length ? backoff[index] : backoff.last;
  }

  Future<void> _runWithMiddleware(JobContext ctx, Job job, JobNext core) {
    JobNext next = core;
    for (final middleware in job.middleware.reversed) {
      final downstream = next;
      next = () => middleware.handle(ctx, job, downstream);
    }
    return next();
  }

  /// Removes a job that is not tried again, and gives its unique lock back:
  /// together when both are in one database. Otherwise the lock goes first, as
  /// in Laravel's `CallQueuedHandler`: a worker killed in between leaves a job
  /// that runs again, which every job has to bear, and not an id whose
  /// dispatches are skipped until [Job.uniqueFor] ends (a year by default).
  ///
  /// False, with nothing removed or given back, when another worker has taken
  /// the job: it runs there, and its lock keeps a third one away until then.
  ///
  /// For a job that [failed], false whenever the removal was refused, also
  /// because the job is gone; and nothing is asked after that, as a question
  /// that fails would hide the refusal.
  Future<bool> _finish(
    QueueDriver driver,
    QueuedJob queued,
    JobPayload payload, {
    bool failed = false,
  }) async {
    if (payload.uniqueKey != null &&
        driver is DatabaseQueue &&
        _locksIn(driver)) {
      try {
        await driver.db.transaction(
          () async {
            // In the order of a dispatch, against deadlocks.
            await _giveBack(payload);
            if (!await driver.deleteOwned(queued) &&
                (failed || await _isLost(driver, queued))) {
              throw const _NotOwner(); // The driver warned.
            }
          },
          connection: driver.connection,
          attempts: _failAttempts,
        );
        return true;
      } on _NotOwner {
        return false;
      } on Object catch (error) {
        // One by one: the removal goes on trying for longer than this did.
        logger?.debug(
          'Could not remove job ${queued.id} together with its unique lock: '
          '$error',
        );
      }
    }
    if (payload.uniqueKey != null) {
      if (await _isLost(driver, queued)) {
        await driver.delete(queued); // Does nothing, and warns.
        return false;
      }
      await _releaseUnique(payload);
    }
    if (driver is! OwnershipQueueDriver) {
      await driver.delete(queued);
      return true;
    }
    return await driver.deleteOwned(queued) ||
        !failed && !await _isLost(driver, queued);
  }

  /// Whether another worker has reserved [queued] since this one did.
  static Future<bool> _isLost(QueueDriver driver, QueuedJob queued) async =>
      switch (driver) {
        ReservationQueueDriver() => await driver.reservationOf(queued) == .lost,
        OwnershipQueueDriver() => !await driver.owns(queued),
        _ => false,
      };

  /// Gives back the unique lock of a job that was cleared while a worker had
  /// it: it does not run again, and nobody else would. The dispatch's own
  /// lock only, so one whose payload does not name the owner keeps it: the job
  /// may have ended at another worker, and the lock be a later dispatch's.
  Future<void> _giveBackIfGone(QueueDriver driver, QueuedJob queued) async {
    final payload = queued.payload;
    if (payload.uniqueKey == null ||
        payload.uniqueOwner == null ||
        driver is! ReservationQueueDriver) {
      return;
    }
    try {
      if (await driver.reservationOf(queued) != .gone) {
        return;
      }
    } on Object catch (error) {
      // What was to be done with the job is done: this must not undo it.
      logger?.warning(
        'Could not ask whether job ${queued.id} was cleared; its unique lock '
        'stays: $error',
      );
      return;
    }
    await _releaseUnique(payload);
  }

  /// Whether the unique locks are rows of the database [driver] works on.
  bool _locksIn(DatabaseQueue driver) {
    final locks = uniqueLockStore?.call();
    final store = locks?.lockStore ?? locks?.store;
    final fallback = driver.db.config.defaultConnection;
    return store is DatabaseStore &&
        identical(store.db, driver.db) &&
        (store.connection ?? fallback) == (driver.connection ?? fallback);
  }

  /// Releases the unique lock of [payload]: the one its own dispatch took.
  /// A payload of an earlier release does not say which that is.
  Future<void> _giveBack(JobPayload payload) async {
    final key = payload.uniqueKey;
    if (key == null) {
      return;
    }
    final locks = uniqueLockStore?.call();
    if (locks == null) {
      await uniqueLockRelease?.call(key);
    } else if (payload.uniqueOwner case final owner?) {
      await locks.lock(key, owner: owner).release();
    } else {
      await locks.lock(key).forceRelease();
    }
  }

  /// [_giveBack], when a lock store that fails must not make a finished job
  /// run again: the worker tries again later ([_releaseAgain]).
  Future<void> _releaseUnique(JobPayload payload) async {
    try {
      // The job is still reserved: a store that does not answer must not
      // hold it until another worker takes it.
      await _giveBack(payload).timeout(_releaseLimit);
    } on Object catch (error) {
      final later = payload.uniqueOwner != null && _unreleased.length < 1000;
      if (later) {
        _unreleased[payload] = Clock.now();
      }
      logger?.warning(
        'The unique lock of a finished job could not be released: until it is, '
        'dispatches of this id are skipped. '
        '${later ? 'It is tried again for an hour, while this process takes '
                  'jobs' : 'Release it by hand'}'
        ': $error',
        {'job': payload.displayName, 'unique_key': payload.uniqueKey},
      );
    }
  }

  /// The finished jobs whose lock is still to be released, and since when.
  final Map<JobPayload, DateTime> _unreleased = Map.identity();
  bool _releasing = false;
  int _releasesFailed = 0;
  final Stopwatch _releaseWait = Stopwatch();

  /// Tries the locks of [_unreleased] again, at first after a second and then
  /// less often, up to once in half a minute. The caller does not wait.
  Future<void> _releaseAgain() async {
    if (_unreleased.isEmpty ||
        _releasing ||
        _releaseWait.isRunning &&
            _releaseWait.elapsed <
                Duration(
                  seconds: math.min(30, 1 << math.min(_releasesFailed, 5)),
                )) {
      return;
    }
    _releasing = true;
    _unreleased.removeWhere((_, since) => _isTriedEnough(since));
    final areAll = await _tryEach(_unreleased, (payload) async {
      try {
        await _giveBack(payload).timeout(_releaseLimit);
        return true;
      } on Object {
        return false;
      }
    });
    _releasesFailed = areAll ? 0 : _releasesFailed + 1;
    _releasing = false;
    _releaseWait
      ..reset()
      ..start();
  }

  /// How often [_recordThenFinish] and [_finish] try their transaction.
  static const int _failAttempts = 3;

  /// Records [queued] in `failed_jobs`, then removes it from the queue:
  /// in one transaction when both tables are on the same connection, so
  /// neither happens without the other; otherwise in that order, so a
  /// record that fails leaves the job in the queue instead of losing it,
  /// and a removal that fails after the record is logged (the job may run
  /// again). Stricter than Laravel, whose `Job::fail` deletes first and
  /// records from the `JobFailed` event.
  ///
  /// Null, with nothing recorded, when the driver says another worker
  /// reserved the job since ([OwnershipQueueDriver]): this worker ran past
  /// `retry_after` and the job runs elsewhere, so it is not failed here.
  /// In the transaction the removal decides (and the record is rolled
  /// back). Otherwise the driver is asked before the record, and when the
  /// removal is refused all the same, because another worker took the job in
  /// between, the record is taken back ([FailureRecord.takeBack]). A removal
  /// without an answer is tried once more. When that has none either, the job
  /// counts as failed: a failure told twice rather than never.
  ///
  /// A record refused because `failed_jobs` holds the job's uuid already
  /// does not decide by itself: ownership does. When the job is no longer
  /// this worker's (another worker failed it: two reservations at 255
  /// attempts, or a failure between asking and recording), it is not failed
  /// here; when it still is, or the driver cannot tell (`sync`, `memory`),
  /// the row there is of an earlier failure, and the new record takes its
  /// place ([FailureRecord.insteadOf]).
  ///
  /// A deadlock ends the whole transaction (PostgreSQL refuses its other
  /// statements, MySQL and MariaDB have rolled it back), so it is run again
  /// as a whole, [_failAttempts] times in all, and not the removal alone. After the
  /// last one the error is thrown: nothing is recorded, and the job stays
  /// reserved until `retry_after` and is failed again then.
  ///
  /// Answers the id of the record and whether the job left the queue; null
  /// when another worker has the job.
  Future<({Object id, bool removed})?> _recordThenFinish(
    QueueDriver driver,
    QueuedJob queued,
    Object error,
    StackTrace stackTrace, {
    required int maxTries,
  }) async {
    final record = FailureRecord(
      failedJobs,
      connection: _nameOf(driver),
      queue: queued.queue,
      payload: queued.raw,
      exception: '$error\n$stackTrace',
      ran: error is! MaxAttemptsExceededException,
    );
    void notOwner() => logger?.warning(
      'Job ${queued.id} on queue [${queued.queue}] ran past retry_after: '
      'another worker took it, so it is not failed here. Raise '
      'retry_after above the longest job.',
      <String, Object?>{'job_id': queued.id},
    );
    final failed = failedJobs;
    if (driver is DatabaseQueue &&
        failed is DatabaseFailedJobProvider &&
        identical(driver.db, failed.db) &&
        (driver.connection ?? driver.db.config.defaultConnection) ==
            (failed.connection ?? failed.db.config.defaultConnection)) {
      var released = false;
      try {
        return await driver.db.transaction(
          () async {
            Object? id;
            UniqueConstraintViolationException? recorded;
            StackTrace? recordedTrace;
            try {
              // A savepoint: a unique violation must not abort the
              // transaction (PostgreSQL) before the removal decides.
              id = await driver.db.transaction(
                record.log,
                connection: driver.connection,
              );
            } on UniqueConstraintViolationException catch (error, trace) {
              recorded = error;
              recordedTrace = trace;
            }
            if (!await driver.deleteOwned(queued)) {
              throw const _NotOwner(); // The driver warned.
            }
            if (recorded != null) {
              // Still this worker's job: the uuid was there before.
              id = switch (await record.earlier()) {
                final FailedJob earlier => await record.insteadOf(earlier),
                null => Error.throwWithStackTrace(recorded, recordedTrace!),
              };
            }
            // Of another store: once, however often this runs.
            if (_locksIn(driver)) {
              await _giveBack(queued.payload);
            } else if (!released) {
              released = true;
              await _releaseUnique(queued.payload);
            }
            return (id: id!, removed: true);
          },
          connection: driver.connection,
          attempts: _failAttempts,
        );
      } on _NotOwner {
        return null;
      }
    }
    if (driver is OwnershipQueueDriver && !await driver.owns(queued)) {
      notOwner();
      return null;
    }
    final id = await record.write(
      owned: driver is OwnershipQueueDriver ? () => driver.owns(queued) : null,
    );
    if (id == null) {
      notOwner();
      return null;
    }
    var removed = true;
    try {
      bool ended;
      try {
        ended = await _finish(driver, queued, queued.payload, failed: true);
      } on Object {
        if (driver is! ReservationQueueDriver) {
          rethrow; // It cannot tell a job that is gone from a lost one.
        }
        // No answer: the job is removed, is there still, or is another
        // worker's, who tells how it ends. Once more, and "gone" may be what
        // the first removal did.
        ended = await _finish(driver, queued, queued.payload);
      }
      if (!ended) {
        try {
          await record.takeBack(
            id,
            last:
                queued.attemptsExhausted ||
                _alreadyExceeded(queued.payload, queued.attempts + 1, maxTries),
          );
        } on Object catch (error, trace) {
          logger?.error(
            'Job ${queued.id} on queue [${queued.queue}] is in failed_jobs '
            'with the id $id, but another worker has it, or had',
            error: error,
            stackTrace: trace,
            context: <String, Object?>{'job_id': queued.id},
          );
        }
        return null; // The driver warned.
      }
    } on Object catch (removeError, removeTrace) {
      removed = false;
      logger?.error(
        'Job ${queued.id} is in failed_jobs but could not be removed from '
        'queue [${queued.queue}]; it may run again',
        error: removeError,
        stackTrace: removeTrace,
        context: <String, Object?>{'job_id': queued.id, 'queue': queued.queue},
      );
    }
    return (id: id, removed: removed);
  }

  /// Fails [queued] for good; false when it is still in the queue all the
  /// same, and runs again once its reservation ends.
  Future<bool> _fail(
    QueueDriver driver,
    QueuedJob queued,
    Object error,
    StackTrace stackTrace, {
    required Job? job,
    required int maxTries,
    required Duration limit,
  }) async {
    final recorded = await _recordThenFinish(
      driver,
      queued,
      error,
      stackTrace,
      maxTries: maxTries,
    );
    if (recorded == null) {
      // Another worker runs it, or it was cleared: no record, no hook, no event.
      await _giveBackIfGone(driver, queued);
      return true;
    }
    final failedId = recorded.id;
    logger?.error(
      'Job ${queued.payload.displayName} failed',
      error: error,
      stackTrace: stackTrace,
      context: <String, Object?>{'job_id': queued.id, 'queue': queued.queue},
    );
    try {
      if (job != null) {
        await _whilePatient(
          queued.payload,
          limit,
          'failed()',
          // Of a future with a value (an insert) a timeout wants one too.
          job.failed(error, stackTrace).then<void>((_) {}),
        );
      }
    } catch (hookError, hookTrace) {
      logger?.error(
        'failed() hook of ${queued.payload.displayName} threw',
        error: hookError,
        stackTrace: hookTrace,
      );
    }
    await _announce(
      queued.payload,
      limit,
      JobFailed(
        connection: _nameOf(driver),
        queue: queued.queue,
        jobName: queued.payload.jobName,
        jobId: queued.id,
        error: error,
        uuid: queued.payload.uuid,
        stackTrace: stackTrace,
        failedId: failedId,
      ),
    );
    return recorded.removed;
  }

  static DateTime _utcNow() => Clock.now().toUtc();
}

/// The reservation of a job that a worker holds.
///
/// It is extended every half `retry_after` (or as often as `every` says), so
/// a job running longer than that is not reserved again by another worker and
/// run twice at once. An [ExtendingQueueDriver] says until when.
final class _Reservation {
  _Reservation(
    this._driver,
    this._job, {
    required this._patience,
    required Duration? every,
    required this._onExtended,
    required this._logger,
  }) {
    final driver = _driver;
    if (driver is! ReservingQueueDriver) {
      return;
    }
    final half = driver.retryAfter ~/ 2;
    final interval = every ?? half;
    _due = interval < half ? interval : half;
    // Since the queue gave it, not since now: the process may have been
    // suspended in between, or [WorkerOptions.onReserved] have taken long.
    _confirmedAt = _job.reservedUntil?.subtract(driver.retryAfter) ?? _time;
    if (interval > Duration.zero) {
      // A wall-clock timer: a frozen test clock must not stop it.
      _timer = Timer.periodic(interval, (_) => _tick());
    }
  }

  final QueueDriver _driver;
  final QueuedJob _job;
  final void Function(QueuedJob job, DateTime until)? _onExtended;
  final Logger? _logger;

  /// How long it is extended before the handler begins, and once it has ended:
  /// a listener that never returns must not keep the job from the other
  /// workers for ever.
  Duration _patience;
  final Stopwatch _held = Stopwatch()..start();
  bool _begun = false;

  /// Whether the job failed for want of something that is away for now
  /// ([JobProcessor.isAway]).
  bool wasAway = false;

  Timer? _timer;
  bool _inFlight = false;

  /// After which time an extension was due.
  Duration _due = Duration.zero;

  /// Since when the queue is known to keep the job for this worker. The clock
  /// too: a suspended machine stops the stopwatch.
  final Stopwatch _sinceConfirmed = Stopwatch()..start();
  late DateTime _confirmedAt;

  /// Now, by the clock that says until when the job is reserved.
  DateTime get _time => switch (_driver) {
    final DatabaseQueue queue => queue.time,
    _ => Clock.now(),
  };

  /// One extension at a time: a tick while the previous one is still on its
  /// way (a slow database) is skipped, not queued behind it.
  void _tick() {
    if (_inFlight || !_begun && _held.elapsed >= _patience) {
      return;
    }
    _inFlight = true;
    unawaited(
      _extend().then<void>((_) {}, onError: _notExtended).whenComplete(() {
        _inFlight = false;
      }),
    );
  }

  void _notExtended(Object error) => _logger?.warning(
    'Could not extend the reservation of job ${_job.id}: $error',
  );

  /// Asks the queue for more time; false when an [ExtendingQueueDriver] says
  /// that nothing changed.
  Future<bool> _extend() async {
    final driver = _driver as ReservingQueueDriver;
    final asked = _time;
    if (driver is! ExtendingQueueDriver) {
      await driver.touch(_job);
      return true;
    }
    final until = await driver.extend(_job);
    if (until == null) {
      return false;
    }
    _confirmedAt = asked;
    _sinceConfirmed.reset();
    try {
      _onExtended?.call(_job, until);
    } on Object catch (error, stackTrace) {
      _logger?.error(
        'onReservationExtended failed for job ${_job.id}',
        error: error,
        stackTrace: stackTrace,
      );
    }
    return true;
  }

  /// The handler is to begin: whether the job is still this worker's. Asks
  /// the queue only when an extension is overdue, which it is when what ran
  /// until now blocked the isolate or took longer than [_patience].
  Future<bool> begin() async {
    _begun = true;
    final driver = _driver;
    if (!_overdue) {
      return true;
    }
    // Also when it has not ended yet: it might before the next extension.
    if (await _extend() && driver is ExtendingQueueDriver) {
      return true;
    }
    return switch (_driver) {
      final ReservationQueueDriver queue =>
        await queue.reservationOf(_job) == .held,
      final OwnershipQueueDriver queue => await queue.owns(_job),
      _ => true,
    };
  }

  /// Whether an extension should have come by now.
  bool get _overdue =>
      _driver is ReservingQueueDriver &&
      (_sinceConfirmed.elapsed > _due || _time.difference(_confirmedAt) > _due);

  /// The handler has ended. The count of its exceptions and then the listeners
  /// of its error ([listening]) come before the queue hears of it, and have
  /// [patience] each.
  void handled(Duration patience) {
    _begun = false;
    _patience = patience;
    _held.reset();
  }

  /// The listeners of an error are to begin. What came before may have taken
  /// longer than its [handled] allowed: then nothing has been extended since,
  /// and the next extension may come too late. One that another worker has by
  /// now stays that one's; the queue says so when it hears how this ended.
  Future<void> listening(Duration patience) async {
    handled(patience);
    if (_overdue) {
      try {
        await _extend();
      } on Object catch (error) {
        _notExtended(error);
      }
    }
  }

  /// Leaves the reservation as it is: the job is over here.
  void end() => _timer?.cancel();
}

/// Another retry of all failed jobs holds the lock
/// ([QueueManager.retryAllFailed]): two at once would push the same jobs
/// twice.
final class RetryAllRunningException extends DaravelException {
  /// Failed jobs are already being retried elsewhere.
  const RetryAllRunningException()
    : super('The failed jobs are already being retried; try again later.');
}

/// A failed job [QueueManager.retryAllFailed] left in `failed_jobs`, with
/// why: its payload could not be read, so it cannot run again, or it is still
/// in its queue ([JobStillQueuedException]).
typedef SkippedFailedJob = ({Object id, String uuid, String reason});

/// What one call of [QueueManager.retryAllFailed] did.
final class RetryAllResult {
  /// The outcome of one call.
  const RetryAllResult({
    required this.retried,
    required this.skipped,
    required this.skippedCount,
    required this.remaining,
    required this.after,
    required this.upTo,
  });

  /// The uuids of the jobs pushed back onto their queues.
  final List<String> retried;

  /// The first [QueueManager.maxSkippedReported] jobs left behind.
  final List<SkippedFailedJob> skipped;

  /// How many jobs were left behind.
  final int skippedCount;

  /// How many failed jobs up to [upTo] are still to retry: the call
  /// stopped at its limit or budget. 0 when it is done.
  final int remaining;

  /// The id to continue from in the next call.
  final int after;

  /// The largest id this run retries (the last failed job when it began):
  /// jobs failing again during it get later ids and are not retried in the
  /// same run. Null when there was nothing to retry, or when the failed job
  /// provider is not a [FailedJobPages].
  final int? upTo;
}

/// Connections, dispatching, unique jobs and faking (Laravel `QueueManager`
/// + `Bus::dispatch`).
final class QueueManager {
  /// A manager of the connections in [config].
  QueueManager({
    required this.config,
    required this.registry,
    required this.events,
    required this.container,
    required this.processor,
    this.database,
    this.lockStore,
    this._signalStore,
    this.logger,
    this.isDownForMaintenance,
  }) {
    processor._nameOf = _nameOf;
  }

  /// The queue settings.
  final QueueConfig config;

  /// The registered jobs.
  final JobRegistry registry;

  /// The event dispatcher.
  final EventDispatcher events;

  /// The container jobs run in.
  final Container container;

  /// Runs reserved jobs.
  final JobProcessor processor;

  /// The database of the database queue, when there is one.
  final DatabaseManager? database;

  /// Store for unique-job locks (`ShouldBeUnique`).
  final CacheRepository? lockStore;

  /// Where [restart] and [pause] signals live (defaults to [lockStore]):
  /// the commands run in a process of their own, so it must be a store the
  /// workers read too.
  CacheRepository? get signalStore => _signalStore ?? lockStore;
  final CacheRepository? _signalStore;

  /// Logs dispatches and failures.
  final Logger? logger;

  /// Whether the application is in maintenance mode (`dartisan down`): a
  /// [QueueWorker] asks before each look for a job and waits while it is,
  /// unless [WorkerOptions.force] is set. It never waits when null. While this
  /// fails, or has no answer within ten seconds, what it said last holds, and a
  /// worker that it never answered waits.
  final Future<bool> Function()? isDownForMaintenance;

  final Map<String, QueueDriver Function()> _factories = {};
  final Map<String, QueueDriver> _connections = <String, QueueDriver>{};
  QueueFake? _fake;

  /// Registers a connection factory.
  void extend(String name, QueueDriver Function() factory) =>
      _factories[name] = factory;

  /// The names of the configured connections.
  Iterable<String> get connectionNames => _factories.keys;

  /// Pushes the failed job [id] (its `failed_jobs` id or uuid) back onto
  /// the queue it failed on and forgets it, as `queue:retry` does (its
  /// unique lock is not taken again); the job, or null when no failed job
  /// matches. Of two calls at once one pushes the job, and the other answers
  /// null. Throws [JobStillQueuedException], and keeps the record, while the
  /// job has not left a queue that knows it by its uuid (Redis).
  ///
  /// A job of a Laravel application that shares `failed_jobs` goes back to the
  /// `jobs` table as Laravel wrote it, for its workers; one that failed on any
  /// other connection stays, with a [ForeignJobException].
  Future<FailedJob?> retryFailed(Object id) async {
    final failed = await processor.failedJobs.find(id);
    return failed != null && await _push(failed, _retryPayload(failed))
        ? failed
        : null;
  }

  /// The most skipped jobs a [RetryAllResult] lists
  /// ([RetryAllResult.skippedCount] counts them all).
  static const int maxSkippedReported = 100;

  /// [retryFailed] for every failed job (of [queue] when given), oldest
  /// first, a page of [pageSize] at a time (`queue:retry all`, Horizon's
  /// retry-all).
  ///
  /// One call stops after [limit] jobs or once [budget] has passed, and
  /// says how many are [RetryAllResult.remaining]; pass its
  /// [RetryAllResult.after] and [RetryAllResult.upTo] to the next call to
  /// go on. The run never goes past the last failed job there was when it
  /// began ([upTo]), so a job that fails again at once is not retried
  /// again by the same run.
  ///
  /// The budget is looked at before each page and each job, so a call can
  /// run past it by the job or the read under way when it passes, and by
  /// the count of the jobs left; taking and releasing the lock are outside
  /// it as well. On the `sync` connection the push of a job runs it, so
  /// the job under way takes as long as the job itself.
  ///
  /// A job whose payload cannot be read stays in `failed_jobs` and is
  /// reported as skipped (Laravel pushes such a payload as `null`), and so is
  /// one that has not left its queue yet ([JobStillQueuedException]); the
  /// others are still retried. Each call holds the lock `queue:retry-all`
  /// in [signalStore]: a second call while it runs, from another request or
  /// `dartisan`, throws [RetryAllRunningException] instead of pushing the
  /// same jobs twice. The lock reaches as far as that store: every process
  /// for the `file`, `database` or `redis` store, only its own process or
  /// isolate for a `process` or `isolate` one.
  Future<RetryAllResult> retryAllFailed({
    String? queue,
    int? limit,
    Duration? budget,
    int after = 0,
    int? upTo,
    int pageSize = 500,
    void Function(FailedJob failed)? onRetried,
    void Function(FailedJob failed, Object error)? onSkipped,
  }) async {
    // Longer than a call is allowed to take, so it does not expire under
    // it; a call without a budget (one that runs to the end) gets an hour.
    final ttl = budget == null
        ? const Duration(hours: 1)
        : budget * 3 + const Duration(seconds: 30);
    final lock = signalStore?.lock('queue:retry-all', ttl: ttl);
    if (lock != null && !await lock.acquire()) {
      throw const RetryAllRunningException();
    }
    try {
      return await _retryAll(
        queue: queue,
        limit: limit,
        budget: budget,
        after: after,
        upTo: upTo,
        pageSize: pageSize,
        onRetried: onRetried,
        onSkipped: onSkipped,
      );
    } finally {
      await lock?.release();
    }
  }

  Future<RetryAllResult> _retryAll({
    required String? queue,
    required int? limit,
    required Duration? budget,
    required int after,
    required int? upTo,
    required int pageSize,
    required void Function(FailedJob failed)? onRetried,
    required void Function(FailedJob failed, Object error)? onSkipped,
  }) async {
    final watch = Stopwatch()..start();
    final retried = <String>[];
    final skipped = <SkippedFailedJob>[];
    var skippedCount = 0;
    var handled = 0;
    bool stop() =>
        (limit != null && handled >= limit) ||
        (budget != null && watch.elapsed >= budget);
    Future<void> handle(FailedJob failed) async {
      handled++;
      void skip(Object error) {
        skippedCount++;
        if (skipped.length < maxSkippedReported) {
          skipped.add((id: failed.id, uuid: failed.uuid, reason: '$error'));
        }
        onSkipped?.call(failed, error);
      }

      final JobPayload payload;
      try {
        payload = _retryPayload(failed);
      } on Object catch (error) {
        return skip(error);
      }
      try {
        if (!await _push(failed, payload)) {
          return; // Retried by another call since the page was read.
        }
      } on JobStillQueuedException catch (error) {
        return skip(error);
      } on ConfigException catch (error) {
        return skip(error); // Its connection is not one of these.
      }
      retried.add(failed.uuid);
      onRetried?.call(failed);
    }

    final failedJobs = processor.failedJobs;
    if (failedJobs is! FailedJobPages) {
      // No pages: all of them at once, as before.
      final all = [
        for (final failed in await failedJobs.all())
          if (queue == null || failed.queue == queue) failed,
      ];
      var at = 0;
      for (; at < all.length && !stop(); at++) {
        await handle(all[at]);
      }
      return RetryAllResult(
        retried: retried,
        skipped: skipped,
        skippedCount: skippedCount,
        remaining: all.length - at,
        after: 0,
        upTo: null,
      );
    }
    final pages = failedJobs as FailedJobPages;
    final bound = upTo ?? await pages.lastId(queue: queue);
    var cursor = after;
    if (bound != null) {
      pages:
      while (!stop()) {
        final page = await pages.page(
          after: cursor,
          upTo: bound,
          limit: pageSize,
          queue: queue,
        );
        if (page.isEmpty) {
          break;
        }
        for (final failed in page) {
          if (stop()) {
            break pages;
          }
          cursor = failed.id as int;
          await handle(failed);
        }
      }
    }
    return RetryAllResult(
      retried: retried,
      skipped: skipped,
      skippedCount: skippedCount,
      remaining: bound == null
          ? 0
          : await pages.countBetween(after: cursor, upTo: bound, queue: queue),
      after: cursor,
      upTo: bound,
    );
  }

  /// The payload [failed] runs again with: its unique lock is not taken
  /// again, and its retry window ([Job.retryUntil]) starts again, as in
  /// Laravel (`RetryCommand::refreshRetryUntil`), or a job retried after the
  /// window would fail without running. Throws when it cannot be read.
  JobPayload _retryPayload(FailedJob failed) {
    if (DatabaseQueue.isForeignPayload(
      failed.payload,
      isKnownJob: registry.has,
    )) {
      final payload = JobPayload.laravelRetry(failed.payload);
      if (!_factories.containsKey(failed.connection) ||
          connection(failed.connection) is! DatabaseQueue) {
        throw ForeignJobException(failed.uuid, failed.connection);
      }
      return payload;
    }
    final payload = JobPayload.decode(failed.payload);
    return JobPayload.fromJson(<String, Object?>{
      ...payload.toJson(),
      'retryUntil': _newRetryUntil(payload),
      'uniqueKey': null,
      'uniqueOwner': null,
    });
  }

  /// The end of a retry window of [payload]'s job that starts now; null when
  /// the job has none. A job that cannot be built here keeps the end it had:
  /// the worker reports what is wrong with it.
  int? _newRetryUntil(JobPayload payload) {
    final Duration? window;
    try {
      window = registry.make(payload.jobName, payload.data).retryUntil;
    } on Object {
      return payload.retryUntil;
    }
    return window == null
        ? null
        : Clock.now().millisecondsSinceEpoch ~/ 1000 + window.inSeconds;
  }

  /// Pushes [payload], the job of [failed], and deletes the record; false when
  /// another retry does so, or has: pushed twice, the job would run twice.
  Future<bool> _push(FailedJob failed, JobPayload payload) async {
    // A queue outside the database does not look at the token.
    CancellationToken.current?.throwIfCancelled();
    final failedJobs = processor.failedJobs;
    final driver = connection(failed.connection);
    if (failedJobs is DatabaseFailedJobProvider &&
        _canPushWithin(failedJobs, driver)) {
      // The row goes first: another retry waits for it, and then finds none.
      // It is back when the push fails or this process dies before the end.
      return CancellationToken.uncancellable(
        () => failedJobs.db.transaction(() async {
          if (!await failedJobs.forget(failed.id)) {
            return false;
          }
          await driver.push(payload, queue: failed.queue);
          return true;
        }, connection: failedJobs.connection),
      );
    }
    final lock = signalStore?.lock(
      'queue:retry:${failed.uuid}',
      // On `sync` the push runs the job.
      ttl: payload.timeout + const Duration(minutes: 1),
    );
    if (lock != null && !await lock.acquire()) {
      return false;
    }
    try {
      if (await failedJobs.find(failed.id) == null) {
        return false;
      }
      await driver.push(payload, queue: failed.queue);
      // It is queued again: a record left behind would be retried once more.
      await CancellationToken.uncancellable(() => failedJobs.forget(failed.id));
      return true;
    } finally {
      await lock?.release();
    }
  }

  /// Whether [driver] can push while a transaction holds the record. Not the
  /// `sync` queue, which would run the job in it; and not a second SQLite
  /// connection, which may be to the same file and wait for its write lock.
  static bool _canPushWithin(
    DatabaseFailedJobProvider records,
    QueueDriver driver,
  ) {
    final db = records.db;
    final fallback = db.config.defaultConnection;
    return driver is! SyncQueue &&
        (driver is! DatabaseQueue ||
            db.dialectOf(records.connection) != SqlDialect.sqlite ||
            identical(driver.db, db) &&
                (driver.connection ?? fallback) ==
                    (records.connection ?? fallback));
  }

  /// The connection named [name] (default: `QUEUE_CONNECTION`).
  QueueDriver connection([String? name]) {
    final resolved = name ?? config.defaultConnection;
    final existing = _connections[resolved];
    if (existing != null) {
      return existing;
    }
    final factory = _factories[resolved];
    if (factory == null) {
      throw ConfigException(
        'Queue connection [$resolved] is not defined (available: '
        '${_factories.keys.join(', ')}).',
      );
    }
    final driver = factory();
    if (driver is SyncQueue) {
      driver.processor = (payload, queue) =>
          _processSync(driver, payload, queue);
    } else if (driver is ClearedLocksQueueDriver) {
      driver.onCleared = processor._releaseUnique;
    }
    return _connections[resolved] = driver;
  }

  /// The name [driver] was asked for by ([connection]); its own when it is
  /// not one of this manager's.
  String _nameOf(QueueDriver driver) {
    for (final MapEntry(key: name, value: known) in _connections.entries) {
      if (identical(known, driver)) {
        return name;
      }
    }
    return driver.name;
  }

  /// Fluent dispatch; await the result to push.
  PendingDispatch dispatch(Job job) => PendingDispatch(this, job);

  /// Pushes [job]; returns the driver id or `null` when a unique job with
  /// the same id is already pending.
  final Map<Type, ({String? queue, String? connection})> _routes = {};

  /// Laravel's `Queue::route()`: where jobs of type [T] go, kept in one place
  /// instead of on each class. A dispatch's own `onQueue` and the job's own
  /// `queue` still win. The type must match exactly, as a route is looked up
  /// by the job's class.
  void route<T extends Job>({String? queue, String? connection}) =>
      _routes[T] = (queue: queue, connection: connection);

  /// Pushes [job] onto its queue; returns its id. Made in a transaction that
  /// it belongs to and not awaited, a push that fails once the body has
  /// returned rolls the transaction back.
  Future<Object?> push(
    Job job, {
    String? queue,
    String? connection,
    Duration? delay,
    bool? afterCommit,
  }) => _pushFor(
    job,
    queue: queue,
    connection: connection,
    delay: delay,
    afterCommit: afterCommit,
  );

  /// [push]; with [unheard], a lock that cannot be taken rolls the
  /// transaction back when nothing awaits the dispatch, as it does when the
  /// body awaits it: the job would be missing from what commits.
  Future<Object?> _pushFor(
    Job job, {
    required String? queue,
    required String? connection,
    required Duration? delay,
    required bool? afterCommit,
    bool Function()? unheard,
  }) async {
    // Before the fake, so a test catches the mistake too.
    if (job.uniqueId != null && job.debounceFor != null) {
      throw StateError('A debounced job cannot also be unique.');
    }
    final fake = _fake;
    final routed = _routes[job.runtimeType];
    final targetQueue =
        queue ?? job.queue ?? routed?.queue ?? config.defaultQueue;
    final targetConnection =
        connection ??
        job.connection ??
        routed?.connection ??
        config.defaultConnection;
    if (fake != null) {
      fake.pushed.add((
        job: job,
        queue: targetQueue,
        connection: targetConnection,
        delay: delay,
      ));
      return fake.pushed.length;
    }
    final db = database;
    if ((afterCommit ?? config.afterCommit) && db != null) {
      if (!db.callbacksWait) {
        if (db.transactionLost) {
          // Cancelled work that goes on hears of it, as at a query.
          CancellationToken.current?.throwIfCancelled();
        }
        // The zone may outlive a commit or rollback. Let the database
        // route the push before taking any unique lock.
        var dropped = false;
        db.afterRollback(() {
          dropped = true;
          _logDropped(job);
        });
        if (dropped) {
          return null;
        }
        Object? id;
        await db.afterCommit(() async {
          id = await _pushNow(job, targetQueue, targetConnection, delay);
        });
        return id;
      }
      // Laravel's PendingDispatch::shouldDispatch and Queue::enqueueUsing:
      // the unique lock is taken now, at dispatch (the debounce owner only
      // after the push, after the commit: [_takeLocks]),
      // so a second transaction dispatching the same id is refused here and
      // not after its commit; a rollback gives it back, before a retry of
      // `transaction(attempts:)` runs the body again; the push itself waits
      // for the commit (G1.5).
      //
      // The hook comes first: the transaction can roll back while the store
      // has not answered yet, and a later push must know that this lock is
      // on its way back ([_rolledBackTakes]).
      final take = _LockTake(db);
      take.afterRollback(() => _rollBack(take));
      // Nobody has to await a dispatch, and a lock store in the database
      // takes its locks inside this transaction: its end waits for them.
      final locks = job.uniqueId == null
          ? await _takeLocks(job, delay)
          : await db.holdOpen(
              () => _takeLocks(job, delay, take),
              innermost: true,
              orFail:
                  'The transaction was rolled back: its body returned while '
                  'the unique lock of the job ${job.displayName} was being '
                  'taken, and the lock store has not answered.',
              unheard: unheard,
              isPart: true,
            );
      if (locks == null) {
        if (take.rolledBack) {
          _logDropped(job);
        }
        return null;
      }
      await db.afterCommitTo('pushing the job ${job.displayName}', () async {
        try {
          await _pushHeld(job, targetQueue, targetConnection, locks);
        } on Object catch (error, stackTrace) {
          // Logged once, by the database manager (an after-commit callback
          // that failed); counted here. A listener that throws must not
          // replace the push's own error.
          try {
            await events.dispatch(
              JobPushFailedAfterCommit(
                connection: targetConnection,
                queue: targetQueue,
                jobName: job.jobName,
                error: error,
              ),
            );
          } on Object catch (listenerError, listenerTrace) {
            logger?.error(
              'A JobPushFailedAfterCommit listener failed',
              error: listenerError,
              stackTrace: listenerTrace,
            );
          }
          Error.throwWithStackTrace(error, stackTrace);
        }
      });
      return null;
    }
    final driver = this.connection(targetConnection);
    if (driver is DatabaseQueue &&
        driver.db.inTransactionOn(driver.connection)) {
      _LockTake? take;
      if (job.uniqueId != null) {
        // A rollback takes the row away, so it gives the lock back: a retry
        // of the transaction would be skipped as a duplicate of nothing. That
        // of the transaction the row is in, which need not be the innermost.
        final held = take = _LockTake.withRows(driver.db, driver.connection);
        held.afterRollback(() => _rollBack(held));
      }
      // Nobody has to await a dispatch, and its row belongs to what commits:
      // the whole of it, the lock that comes first included.
      return driver.db.holdOpen(
        () => _pushNow(job, targetQueue, targetConnection, delay, take),
        connection: driver.connection,
        orFail:
            'The transaction was rolled back: its body returned while the job '
            '${job.displayName} was being put on the queue, and its lock '
            'store or the database has not answered.',
        unheard: unheard,
        isPart: true,
      );
    }
    return _pushNow(job, targetQueue, targetConnection, delay);
  }

  /// Says why a push of late work (a timer or an un-awaited future started
  /// in a transaction's body) queued nothing. One made in time is dropped by
  /// a rollback too, as its caller expects, and is not logged.
  void _logDropped(Job job) => logger?.debug(
    'Job ${job.displayName} was not pushed: the transaction it was dispatched '
    'from has rolled back. Start work that must outlive the transaction '
    'outside its body, or push with afterCommit: false.',
  );

  Future<Object?> _pushNow(
    Job job,
    String queue,
    String connection,
    Duration? delay, [
    _LockTake? take,
  ]) async {
    final locks = await _takeLocks(job, delay, take);
    if (locks == null) {
      if (take?.rolledBack ?? false) {
        _logDropped(job);
      }
      return null;
    }
    return _pushHeld(job, queue, connection, locks);
  }

  /// Takes [job]'s unique lock: null when it is held by a dispatch still
  /// pending (the job is skipped). The debounce owner is not taken here but
  /// after the push ([_pushHeld]): taken at a dispatch inside a transaction, it
  /// would make the job still queued drop itself while the transaction is
  /// open, and a rollback would then lose both.
  ///
  /// A cancel stops it before the first lock or not at all ([_acquireUnique]).
  ///
  /// With a [take], the push belongs to a transaction that may roll back
  /// meanwhile: the lock is then given back here, and null returned.
  Future<_DispatchLocks?> _takeLocks(
    Job job,
    Duration? delay, [
    _LockTake? take,
  ]) async {
    CancellationToken.current?.throwIfCancelled();
    final uniqueId = job.uniqueId;
    if (uniqueId == null) {
      return _DispatchLocks(null, null, delay, job, logger);
    }
    final store = lockStore;
    if (store == null) {
      throw const ConfigException('Unique jobs need a cache lock store.');
    }
    final uniqueKey = QueueLockKeys.unique(
      job.displayName,
      uniqueId,
      hashed: job.uniqueKeyHashesDisplayName,
    );
    await _rolledBackTakes(uniqueKey, job);
    if (take == null) {
      return _acquireUnique(store, uniqueKey, uniqueId, job, delay);
    }
    if (take.rolledBack) {
      return null;
    }
    final takes = _takes[uniqueKey] ??= [];
    takes.add(take);
    try {
      final locks = await _acquireUnique(
        store,
        uniqueKey,
        uniqueId,
        job,
        delay,
        take,
      );
      if (take.rolledBack) {
        if (locks != null) {
          await _giveBack(locks);
        }
        return null;
      }
      return take.locks = locks;
    } finally {
      takes.remove(take);
      if (takes.isEmpty) {
        _takes.remove(uniqueKey);
      }
      take.settled.complete();
    }
  }

  /// Undoes [take]: its transaction has rolled back. A lock that the store
  /// has not answered for is given back by the push itself: waiting for it
  /// here would hold up the caller of a transaction that timed out.
  Future<void> _rollBack(_LockTake take) async {
    take.rolledBack = true;
    if (take.locks case final locks?) {
      await _giveBack(locks);
    }
  }

  /// Gives back [locks] of a push that queued nothing, where the queries of
  /// the lock store work: a transaction around this may have ended. At once,
  /// so that the next try of a transaction finds the lock free, unless the
  /// store is in the database, on the connection of a broken transaction
  /// around this: then when that one has ended ([_waiting]), and this returns
  /// before.
  Future<void> _giveBack(_DispatchLocks locks) async {
    if (locks._released) {
      return; // Maybe by another push of its id ([_giveBackFirst]).
    }
    if (locks.uniqueKey != null) {
      _wait(locks);
    }
    await DatabaseManager.afterwards(
      () async {
        await CancellationToken.uncancellable(() => _release(locks));
        if (locks.isLeft) {
          _giveBackAgain(locks);
        }
      },
      queries: [
        for (final store in {lockStore?.store, lockStore?.lockStore})
          if (store case DatabaseStore(:final db, :final connection))
            (db, connection),
      ],
    );
  }

  /// Gives back [locks] now. A unique lock that the store did not take back
  /// is left to the next push of its id here ([_waiting]), and is tried again
  /// for the other processes ([_releaseAgain]).
  Future<void> _release(_DispatchLocks locks) async {
    await locks.release();
    if (locks.uniqueKey != null &&
        !locks._released &&
        (_unreleased.length < 1000 || _unreleased.containsKey(locks))) {
      _wait(locks);
      _unreleased.putIfAbsent(locks, Clock.now);
    } else {
      _waitNoMore(locks);
    }
  }

  /// The locks of jobs that will never be queued and that are not given back
  /// yet, by lock key: the next push here does it first, or it would be
  /// skipped as a duplicate of such a job. Dispatches of an id that fail at once
  /// leave one each, and any of these may be the one that the store has.
  final Map<String, Set<_DispatchLocks>> _waiting = {};

  void _wait(_DispatchLocks locks) =>
      (_waiting[locks.uniqueKey!] ??= Set.identity()).add(locks);

  void _waitNoMore(_DispatchLocks locks) {
    final left = _waiting[locks.uniqueKey];
    if (left != null && left.remove(locks) && left.isEmpty) {
      _waiting.remove(locks.uniqueKey);
    }
  }

  /// Those of [_waiting] that the store did not take back, and since when.
  final Map<_DispatchLocks, DateTime> _unreleased = Map.identity();
  bool _releasing = false;
  int _releasesFailed = 0;
  final Stopwatch _releaseWait = Stopwatch();

  /// Tries the locks of [_unreleased] again, as the worker does those of its
  /// finished jobs: at a push and when a worker looks for a job, at first at
  /// once, after a failure a second later and then less often, up to once in
  /// half a minute, for an hour. No timer: it would keep a command running.
  ///
  /// The caller does not wait, and may be in a transaction that rolls back,
  /// so this runs outside of its zone.
  void _releaseAgain() {
    if (_unreleased.isEmpty ||
        _releasing ||
        _releaseWait.isRunning &&
            _releaseWait.elapsed <
                Duration(
                  seconds: math.min(30, 1 << math.min(_releasesFailed - 1, 5)),
                )) {
      return;
    }
    _releasing = true;
    unawaited(
      Zone.root.run(() async {
        try {
          _unreleased.removeWhere((locks, since) {
            final isOver = _isTriedEnough(since);
            if (isOver) {
              _waitNoMore(locks);
            }
            return isOver;
          });
          final areAll = await _tryEach(_unreleased, (locks) async {
            await _giveBack(locks);
            return locks._released;
          });
          _releasesFailed = areAll ? 0 : _releasesFailed + 1;
          _releaseWait
            ..stop()
            ..reset();
          if (!areAll) {
            _releaseWait.start();
          }
        } finally {
          _releasing = false;
        }
      }),
    );
  }

  /// The unique locks being taken for transactions, by lock key.
  final Map<String, List<_LockTake>> _takes = {};

  /// Waits for the locks of [uniqueKey] that a rolled-back transaction is
  /// still taking: the store may already hold one for it, and this push (a
  /// retry of `transaction(attempts:)`, say) would be skipped as a duplicate
  /// of a job that is never queued (#1024). A store that does not answer
  /// fails this push, which rolls its transaction back, rather than hold it
  /// for ever or lose the job. A cancel ends the wait: no lock is held yet.
  Future<void> _rolledBackTakes(String uniqueKey, Job job) async {
    final pending = [
      for (final take in _takes[uniqueKey] ?? const <_LockTake>[])
        if (take.rolledBack) take.settled.future,
    ];
    if (pending.isEmpty) {
      return;
    }
    const limit = Duration(seconds: 10);
    final token = CancellationToken.current;
    final cancelled = Completer<void>();
    final listener = token?.onCancel(cancelled.complete);
    try {
      await Future.any([Future.wait(pending), cancelled.future]).timeout(
        limit,
        onTimeout: () => throw TimeoutException(
          'A transaction that rolled back is still taking the unique lock of '
          '${job.displayName}; the lock store has not answered',
          limit,
        ),
      );
    } finally {
      listener?.remove();
    }
    token?.throwIfCancelled();
  }

  /// Takes the unique lock, or leaves no key of it: one left behind would
  /// skip the dispatches of this id until it expires. So a cancel does not
  /// stop it between the store's answer and what is done with it.
  Future<_DispatchLocks?> _acquireUnique(
    CacheRepository store,
    String uniqueKey,
    String uniqueId,
    Job job,
    Duration? delay, [
    _LockTake? take,
  ]) => CancellationToken.uncancellable(() async {
    // Laravel's `uniqueFor` 0 is a lock that never expires; 365 days
    // here, so a lock left behind recovers (a deliberate difference,
    // ADR-041).
    final ttl = job.uniqueFor == Duration.zero
        ? const Duration(days: 365)
        : job.uniqueFor;
    while (_waiting[uniqueKey] != null) {
      await _giveBackFirst(_waiting[uniqueKey]!.first);
    }
    final unique = store.lock(uniqueKey, ttl: ttl);
    final locks = _DispatchLocks(uniqueKey, unique, delay, job, logger);
    try {
      if (await unique.acquire()) {
        if (_lockRows case DatabaseStore(:final db, :final connection)?) {
          // Its row may be in another transaction than the push waits for.
          db.afterRollbackAtOnceOn(connection, () {
            locks.isLost = true;
          });
        }
        return locks;
      }
    } catch (_) {
      // The store may have the key, and only its answer is lost.
      if (take == null || take.isOpen) {
        // First: the next push of the id waits for it then.
        _wait(locks);
        await _release(locks);
      } else if (take.rolledBack) {
        // Not waited for, here or by the next push: on a database of one
        // connection that push may hold the one this needs.
        unawaited(_giveBack(locks));
      } else {
        // The transaction can only roll back now, which gives it back. Not
        // waited for: its body may still run, and wait for this push.
        take.locks = locks;
      }
      rethrow;
    }
    _logSkipped(job, uniqueId, uniqueKey, ttl);
    return null;
  });

  /// Gives back the lock of [left] before another push takes that of its id.
  /// Not taken over with its owner: the job of a push that failed may be on
  /// the queue all the same, and gives back the lock of that owner when it
  /// ends. A store that fails now, or does not answer, fails the push, and
  /// [left] waits on.
  Future<void> _giveBackFirst(_DispatchLocks left) async {
    await left.unique!.release().timeout(_releaseLimit);
    left._released = left._isBack = true; // Others let it be now.
    _waitNoMore(left);
    _unreleased.remove(left);
    left.isLeft = true;
    _giveBackAgain(left);
  }

  /// The store of the unique locks when they are rows of a database.
  DatabaseStore? get _lockRows {
    final store = lockStore?.lockStore ?? lockStore?.store;
    return store is DatabaseStore ? store : null;
  }

  /// Gives back the lock of [left] once more when the transaction around this
  /// rolls back, which brings it back in a database store. When that was an
  /// inner one, this happens in the one around it, which may roll back too.
  void _giveBackAgain(_DispatchLocks left) {
    if (_lockRows case DatabaseStore(:final db, :final connection)?) {
      db.afterRollbackAtOnceOn(connection, () {
        left._released = left._isBack = false;
        return _giveBack(left);
      });
    }
  }

  /// When a skipped dispatch of a unique lock was last told, by its key.
  final Map<String, DateTime> _skipsTold = {};

  /// A skipped dispatch is what a unique job asks for, and also all that
  /// tells of a lock that was left behind: at `notice` once per id and hour
  /// in this isolate, else at `debug`.
  void _logSkipped(Job job, String uniqueId, String uniqueKey, Duration ttl) {
    final now = Clock.now();
    final told = _skipsTold[uniqueKey];
    if (told != null && now.difference(told) < const Duration(hours: 1)) {
      logger?.debug(
        'Unique job ${job.displayName} [$uniqueId] already pending; skipped.',
      );
      return;
    }
    if (_skipsTold.length >= 10000) {
      _skipsTold.remove(_skipsTold.keys.first);
    }
    _skipsTold
      ..remove(uniqueKey)
      ..[uniqueKey] = now;
    logger?.notice(
      'Unique job ${job.displayName} [$uniqueId] was not queued: its lock is '
      'held, by a job still pending or by one that was lost. More skipped '
      'dispatches of this id are logged at debug level for an hour.',
      {'job': job.displayName, 'unique_key': uniqueKey, 'ttl': ttl.inSeconds},
    );
  }

  /// Pushes [job] holding [locks], and makes a debounced one the newest once
  /// it is queued; a failed push gives back what was taken, and so does the
  /// rollback of a transaction the row lands in. That need not be the one the
  /// job waited for: an after-commit callback runs in the transaction around
  /// it.
  Future<Object?> _pushHeld(
    Job job,
    String queue,
    String connection,
    _DispatchLocks locks,
  ) async {
    _releaseAgain(); // Here: that of its id is given back.
    try {
      if (locks.isLost) {
        final unique = locks.unique!;
        if (!await unique.acquire()) {
          // Another dispatch took it meanwhile, and its job is the one.
          _logSkipped(job, job.uniqueId!, locks.uniqueKey!, unique.ttl);
          return null;
        }
        locks.isLost = false;
      }
      final driver = this.connection(connection);
      Future<Object?> pushed() => driver.push(
        JobPayload.forJob(
          job,
          uniqueKey: locks.uniqueKey,
          uniqueOwner: locks.unique?.owner,
          debounceOwner: locks.owner,
        ),
        queue: queue,
        delay: locks.wait,
      );
      final debounce = job.debounceFor;
      if (driver is DatabaseQueue &&
          (locks.unique != null || debounce != null)) {
        driver.db.afterRollbackAtOnceOn(
          driver.connection,
          () => _giveBack(locks),
        );
      }
      if (debounce != null) {
        CancellationToken.current?.throwIfCancelled();
        final store = lockStore;
        if (store == null) {
          throw const ConfigException('Debounced jobs need a cache store.');
        }
        final keys = _Debounce(store, job);
        // Whole, or a cancel in the middle would lose [undo].
        final (
          token,
          replaced,
          overdue,
          undo,
        ) = await CancellationToken.uncancellable(
          () => keys.prepare(locks.wait ?? debounce),
        );
        locks
          ..wait ??= overdue ? Duration.zero : debounce
          ..owner = token
          ..replaced = replaced
          ..undoDebounce = undo;
        // Now: the body of the transaction may end while the push runs.
        final inTransaction =
            driver is DatabaseQueue &&
            driver.db.inTransactionOn(driver.connection);
        final keysInTransaction = keys.isInTransaction;
        // The sync queue runs the job here, and a cancel must reach it.
        final id = driver is SyncQueue
            ? await pushed()
            : await CancellationToken.uncancellable(pushed);
        final db = database;
        if (inTransaction) {
          // The row is there once the transaction it is in commits, and a
          // statement that fails in one would end it.
          await driver.db.afterCommitOn(
            driver.connection,
            () => _own(keys, locks),
          );
        } else if (db != null && keysInTransaction) {
          await db.afterCommit(() => _own(keys, locks));
        } else {
          await _own(keys, locks);
        }
        return id;
      }
      // The unique lock was taken whole, and a queue outside the database
      // does not look at the token.
      CancellationToken.current?.throwIfCancelled();
      return await pushed();
    } catch (_) {
      // Nothing was queued: a unique lock left behind would skip every
      // dispatch of this id for `uniqueFor` (a year by default), and the
      // burst of a debounced one would be counted from this dispatch.
      await _giveBack(locks);
      rethrow;
    }
  }

  /// Makes the debounced dispatch of [locks], which is queued, the newest. A
  /// store that fails now does not fail the dispatch: its job runs, and the
  /// ones before it may too.
  Future<void> _own(_Debounce debounce, _DispatchLocks locks) =>
      CancellationToken.uncancellable(() async {
        try {
          await debounce.own(locks.owner!, locks.replaced, locks.wait!);
        } on Object catch (error) {
          if (debounce.isInTransaction) {
            // One that [DatabaseManager.afterCommit] does not know. The
            // database may have rolled it back, so its body must hear of it.
            rethrow;
          }
          logger?.warning(
            'The debounced job ${debounce.job.displayName} is queued, but the '
            'store could not note that it replaces the ones before it: they '
            'may run too: $error',
          );
        }
      });

  /// Pushes after [delay].
  Future<Object?> later(
    Duration delay,
    Job job, {
    String? queue,
    String? connection,
  }) => push(job, queue: queue, connection: connection, delay: delay);

  /// Pushes several jobs.
  Future<List<Object?>> bulk(
    Iterable<Job> jobs, {
    String? queue,
    String? connection,
  }) async => [
    for (final job in jobs)
      await push(job, queue: queue, connection: connection),
  ];

  /// Releases a unique-job lock (called by the processor).
  Future<void> releaseUniqueLock(String key) async {
    await lockStore?.lock(key).forceRelease();
  }

  Future<void> _processSync(
    SyncQueue driver,
    JobPayload payload,
    String queue,
  ) async {
    final queued = QueuedJob(
      id: payload.uuid,
      queue: queue,
      payload: payload,
      attempts: 1,
      raw: payload.encode(),
    );
    final outcome = await processor.process(driver, queued, tries: 1);
    if (outcome == .released) {
      logger?.warning(
        'Sync job ${payload.displayName} asked to be released; sync jobs cannot be retried.',
      );
    }
  }

  /// Records pushes instead of sending them (tests).
  QueueFake fake() => _fake = QueueFake();

  /// Undoes `fake()`.
  void restore() => _fake = null;

  /// Requests every running worker to stop after its current job.
  Future<void> restart() async {
    await signalStore?.store.put(
      'daravel:queue:restart',
      DateTime.now().toUtc().millisecondsSinceEpoch,
    );
  }

  /// Timestamp of the last [restart] request (epoch ms) or `null`.
  Future<int?> restartRequestedAt() async =>
      (await signalStore?.store.get('daravel:queue:restart')) as int?;

  static String _pauseKey(String connection, String queue) =>
      'daravel:queue:paused:$connection:$queue';

  /// Stops every worker from taking jobs off [queue] until [resume]
  /// (`queue:pause`); running jobs finish. Shared through the cache store,
  /// like [restart].
  Future<void> pause(String queue, {String? connection}) async => signalStore
      ?.store
      .forever(_pauseKey(_connectionName(connection), queue), true);

  /// Lets workers take jobs off [queue] again (`queue:continue`).
  Future<void> resume(String queue, {String? connection}) async {
    await signalStore?.store.forget(
      _pauseKey(_connectionName(connection), queue),
    );
  }

  /// Whether [queue] on [connection] is paused by [pause].
  Future<bool> isPaused(String queue, {String? connection}) async =>
      await signalStore?.store.get(
        _pauseKey(_connectionName(connection), queue),
      ) ==
      true;

  String _connectionName(String? connection) =>
      connection ?? config.defaultConnection;
}

/// `queue:work` options.
final class WorkerOptions {
  /// How a worker runs: which queues, how long, how many jobs.
  const WorkerOptions({
    this.connection,
    this.queues = const <String>['default'],
    this.tries,
    this.backoff,
    this.timeout,
    this.sleep = const Duration(seconds: 3),
    this.maxJobs,
    this.maxTime,
    this.stopWhenEmpty = false,
    this.force = false,
    this.memory,
    this.onReserved,
    this.failBeforeRun,
    this.onFinished,
    this.extendEvery,
    this.onReservationExtended,
  });

  /// Asked about each job after [onReserved] and before it is processed:
  /// an error to fail it with at once, without running it
  /// ([JobProcessor.failReserved]), or null to process it. For a supervisor
  /// that decided a job's fate while it could not act on it itself
  /// (`daravel_horizon` fails a job here whose last worker it killed past
  /// a timeout the job fails on). An error it throws is logged and the job
  /// is processed.
  final FutureOr<Object?> Function(QueuedJob job)? failBeforeRun;

  /// Called with each job the moment the driver reserved it, before it is
  /// decoded into a job (`fromJson`), announced (`JobProcessing`) or run:
  /// synchronously, so a supervisor hears of the job before anything of the
  /// job's own can block the isolate (`daravel_horizon` reports it then).
  /// An error it throws is logged and the job is processed all the same.
  /// Not called for a reservation the driver makes but has not returned
  /// yet (inside its own I/O).
  final void Function(QueuedJob job)? onReserved;

  /// Called with each job [onReserved] was told of once the worker is done
  /// with it, whatever happened: processed, failed, released, deleted
  /// (a superseded debounce), or failed before it ran (an unknown name,
  /// `fromJson` throwing, its tries used up). Synchronously, after
  /// `JobProcessed`/`JobFailed` when there are any; not every way out has
  /// an event, so a supervisor clears what it reported here. An error it
  /// throws is logged.
  final void Function(QueuedJob job)? onFinished;

  /// How often a running job's reservation is extended on a queue that
  /// reserves (`ReservingQueueDriver.touch`): half `retry_after` when
  /// null. A supervisor that kills a blocked job before its reservation
  /// ends (`daravel_horizon`) extends more often, so an extension reaches
  /// it in time. Must be above zero ([QueueWorker.run] refuses it
  /// otherwise); each extension is one write to the queue per running job.
  final Duration? extendEvery;

  /// Called with a running job and the new end of its reservation each time
  /// an [ExtendingQueueDriver] extended it (not when nothing changed). An
  /// error it throws is logged.
  final void Function(QueuedJob job, DateTime until)? onReservationExtended;

  /// The connection worked; the default one when null.
  final String? connection;

  /// Queues polled in priority order.
  final List<String> queues;

  /// Overrides the job's `tries` (`null` = use the job's own value).
  final int? tries;

  /// The waits between attempts, overriding the jobs' own.
  final List<Duration>? backoff;

  /// How long one job may run, overriding the jobs' own; [Duration.zero] is
  /// no limit.
  final Duration? timeout;

  /// How long to wait when the queue is empty.
  final Duration sleep;

  /// Stop after this many jobs (`--max-jobs`); 0 is no limit, as in Laravel.
  final int? maxJobs;

  /// Stop after this long (`--max-time`); [Duration.zero] is no limit.
  final Duration? maxTime;

  /// Stop when the queue is empty (`--stop-when-empty`).
  final bool stopWhenEmpty;

  /// Take jobs in maintenance mode too (`--force`). Without it a worker
  /// waits while the application is down ([QueueManager.isDownForMaintenance])
  /// and goes on once it is up.
  final bool force;

  /// Laravel's `--memory`: stop ([QueueWorker.exitMemoryLimit]) once the
  /// process's resident memory reaches this many megabytes after a job, for
  /// the process manager to start a fresh worker. No limit when null.
  final int? memory;
}

/// Polls queues and processes jobs (`dartisan queue:work`).
final class QueueWorker {
  /// A worker of [manager]'s queues.
  QueueWorker(this.manager, {this._logger});

  /// The queues worked.
  final QueueManager manager;
  final Logger? _logger;
  bool _stop = false;
  bool _paused = false;

  /// Whether the last look for a job was held by the maintenance mode.
  bool _down = false;

  /// The last answer to whether the application is in maintenance mode.
  bool? _saidDown;

  /// Whether the last look for a job ended before it had seen a whole queue
  /// ([DatabaseQueue.hasUnseen]): the next one follows at once.
  bool _looksOn = false;

  /// The queues that such a look, or one before it, has read to their end
  /// without a job. They wait until the others are through as well: beginning
  /// again each time, two long ones would never end together.
  final Set<String> _readThrough = {};

  /// The queues that the last look for a job left out, as they are paused.
  final Set<String> _pausedQueues = {};

  /// The queues, each with its connection, whose flag said so when it was last
  /// read.
  final Set<(String, String)> _knownPaused = {};

  /// Whether a flag had no answer in the look under way: the store is not
  /// waited for again for each of the other queues.
  bool _isUnanswered = false;

  /// While [run] runs: outside it a [stop] ends nothing.
  bool _running = false;

  /// The jobs this worker has processed.
  int processed = 0;

  /// Laravel's `EXIT_MEMORY_LIMIT`: what [run] returns once
  /// [WorkerOptions.memory] is reached.
  static const int exitMemoryLimit = 12;

  /// Set when the worker must be restarted rather than resumed: a job
  /// timed out and can run again while its handler still runs in this
  /// process. [run] then returns 1, like `queue:restart`.
  bool _restart = false;

  /// Errors of the database or the cache in a row (an outage): the worker
  /// waits longer between polls ([errorBackoff]) and logs less.
  int _errors = 0;

  /// When an error was last logged in full (wall clock), and how many were
  /// left out since.
  DateTime? _errorLoggedAt;
  int _errorsUnlogged = 0;

  final math.Random _random = math.Random();

  /// Stops after the current job.
  void stop() {
    _stop = true;
    _wakeIdle();
  }

  /// Whether the last job failed for want of something that is away for now:
  /// the next one would fail for the same reason.
  bool _wasAway = false;

  /// Completed by [stop] or [reassign] while the worker waits for work.
  Completer<void>? _idle;

  /// Whether that wait is the pause of an outage, which only [stop] ends: what
  /// is away is so for the jobs of other queues too.
  bool _isOutage = false;

  void _wakeIdle() {
    final idle = _idle;
    if (idle != null && !idle.isCompleted && (_stop || !_isOutage)) {
      idle.complete();
    }
  }

  /// The queues polled, set by [run] from [WorkerOptions.queues] and
  /// changed by [reassign]; null outside [run] until [reassign].
  List<String>? _queues;

  /// The queues this worker polls now, in priority order (empty before
  /// [run] when [reassign] was not called).
  List<String> get queues => _queues ?? const <String>[];

  /// Polls [queues] (in priority order) from the next job on, instead of
  /// [WorkerOptions.queues]: for a supervisor moving workers between queues
  /// (`daravel_horizon`'s auto-scaling). The job running finishes first; an
  /// idle worker polls the new queues at once, one that waits as something is
  /// away after that wait. Called before [run], it replaces the queues that run
  /// starts with.
  void reassign(List<String> queues) {
    _queues = List<String>.unmodifiable(queues);
    _logger?.info('Worker reassigned to [${queues.join(', ')}].');
    _wakeIdle();
  }

  /// Stops taking new jobs (the current one finishes) until [resume]; for
  /// embedding supervisors. [QueueManager.pause] pauses a queue for every
  /// worker instead.
  void pause() => _paused = true;

  /// Takes jobs again after [pause].
  void resume() {
    _paused = false;
    _wakeIdle();
  }

  /// Whether [pause] is in effect.
  bool get paused => _paused;

  /// The wait after [errors] failed polls in a row: [sleep] after the
  /// first, doubled for each further one, at most a minute (never less than
  /// [sleep]). The worker adds up to 20 % of jitter below it.
  static Duration errorBackoff(Duration sleep, int errors) {
    const cap = Duration(minutes: 1);
    if (errors <= 1 || sleep >= cap) {
      return sleep;
    }
    var wait = sleep < const Duration(milliseconds: 1)
        ? const Duration(milliseconds: 1)
        : sleep;
    for (var i = 1; i < errors && wait < cap; i++) {
      wait *= 2;
    }
    return wait < cap ? wait : cap;
  }

  /// Runs until stopped, [WorkerOptions.maxJobs]/[WorkerOptions.maxTime]
  /// are reached, or the queue is empty with [WorkerOptions.stopWhenEmpty].
  /// Returns the exit code: 0; 1 when stopped by `queue:restart` (or for a
  /// restart after a timeout); [exitMemoryLimit] past
  /// [WorkerOptions.memory]. Errors of the database or the cache (a worker
  /// started during an outage, a signal store that fails) are logged and
  /// retried with a growing wait; they do not end it. Nor does a job that could
  /// not reach its database: the same wait comes before the next job, or with
  /// [WorkerOptions.stopWhenEmpty] the end.
  Future<int> run(WorkerOptions options) => Scope.loop(() => _run(options));

  Future<int> _run(WorkerOptions options) async {
    if (options.extendEvery case final every? when every <= Duration.zero) {
      throw ArgumentError.value(every, 'extendEvery', 'must be above zero');
    }
    _stop = false;
    _restart = false;
    _looksOn = false;
    _errors = 0;
    final started = DateTime.now().toUtc();
    final driver = manager.connection(options.connection);
    _queues ??= List<String>.unmodifiable(options.queues);
    _logger?.info(
      'Processing jobs from [${queues.join(', ')}] on connection '
      '[${manager._nameOf(driver)}].',
    );
    final timeout = options.timeout;
    if (timeout != null &&
        driver is ReservingQueueDriver &&
        timeout >= driver.retryAfter) {
      _logger?.warning(
        '--timeout=${timeout.inSeconds} is not less than retry_after '
        '(${driver.retryAfter.inSeconds}s) of the [${manager._nameOf(driver)}] queue: a '
        'job of a worker that stops responding runs again elsewhere only '
        'after retry_after. Set QUEUE_RETRY_AFTER above the timeout.',
      );
    }
    // The restart signal at start. While it cannot be read, one is new that was
    // given since then, or a little before: the clock of another machine may be
    // behind, and one restart too many does less harm than one that is missed.
    var (markKnown, restartMark) = await _restartSignal();
    final since = started
        .subtract(const Duration(minutes: 1))
        .millisecondsSinceEpoch;
    _running = true;
    final forgetContext = Context.keep();
    final maxTime = options.maxTime;
    bool isOver() =>
        maxTime != null &&
        maxTime != Duration.zero &&
        DateTime.now().toUtc().difference(started) >= maxTime;
    // Jobs in a row that could not reach what they need.
    var away = 0;
    try {
      while (!_stop) {
        final ran = await runNextJob(driver, options);
        if (ran) {
          // What listeners of the job's events added. Not after a look that
          // found nothing: another worker may have a job in this context.
          forgetContext();
          processed++;
        }
        final maxJobs = options.maxJobs;
        if (maxJobs != null && maxJobs != 0 && processed >= maxJobs ||
            isOver()) {
          break;
        }
        // Waits first, as the worker of Laravel does, and looks then whether it
        // is to end: a job pushed after `queue:restart` may be one that only
        // the next release knows.
        var isLast = false;
        var hasWaited = false;
        if (!ran) {
          if (_looksOn) {
            await Future<void>.delayed(Duration.zero); // [stop] comes in.
          } else if (options.stopWhenEmpty) {
            isLast = true;
          } else {
            await _waitForWork(driver, options);
            hasWaited = true;
          }
        } else if (!_wasAway) {
          away = 0;
        } else if (options.stopWhenEmpty) {
          isLast = true; // As Laravel's, whenever a job lost its connection.
        } else if (!_stop) {
          final wait = _jittered(options.sleep, ++away);
          _logger?.notice(
            'A job could not reach what it needs; the worker takes the next '
            'one in ${wait.inMilliseconds} ms.',
          );
          await _idleFor(wait, isOutage: true);
          hasWaited = true;
        }
        if (hasWaited && (_stop || isOver())) {
          break;
        }
        final memory = options.memory;
        if (ran && memory != null && _memoryExceeded(memory)) {
          _logger?.warning(
            'Memory limit of ${memory}MB reached; the worker stops for a '
            'fresh one.',
          );
          return exitMemoryLimit;
        }
        final (read, restart) = await _restartSignal();
        if (read) {
          if (restart != null &&
              restart != restartMark &&
              (markKnown || restart >= since)) {
            _logger?.info('Restart requested; worker stopping.');
            return 1;
          }
          if (!markKnown) {
            (markKnown, restartMark) = (true, restart);
          }
        }
        // The store may have taken its time to answer.
        if (isLast || isOver()) {
          break;
        }
      }
    } finally {
      _running = false;
      _queues = null;
      if (driver is WakeableQueueDriver) {
        try {
          await driver.stopWaiting();
        } on Object catch (error, stackTrace) {
          _reportError('Could not stop waiting for jobs', error, stackTrace);
        }
      }
    }
    return _restart ? 1 : 0;
  }

  static bool _memoryExceeded(int megabytes) {
    try {
      return ProcessInfo.currentRss >= megabytes * 1024 * 1024;
    } on Object {
      return false;
    }
  }

  /// Whether the `queue:restart` timestamp could be read, and its value: a
  /// signal store that fails is reported and read again on the next loop.
  Future<(bool, int?)> _restartSignal() async {
    try {
      return (true, await manager.restartRequestedAt().timeout(_patience));
    } on Object catch (error, stackTrace) {
      _failed('Could not read the queue:restart signal', error, stackTrace);
      return (false, null);
    }
  }

  /// Up to [WorkerOptions.sleep] (longer during an outage, see
  /// [errorBackoff]): less when the driver wakes the worker on a push
  /// ([WakeableQueueDriver]) or [stop] is called.
  Future<void> _waitForWork(QueueDriver driver, WorkerOptions options) async {
    if (_stop) {
      // Meanwhile, when there was no wait to wake.
      return;
    }
    // Not the paused ones: a driver that ends its wait for a job that is due
    // there would do so again at once, without end, and a word about a new job
    // would go to a worker that does not take it.
    final queues = [
      if (!_paused && !_down)
        for (final queue in _queues ?? options.queues)
          if (!_pausedQueues.contains(queue)) queue,
    ];
    // As Laravel's pauseWorker: `--sleep=0` does not mean asking without end
    // whether the application is up.
    final sleep = _down && options.sleep <= Duration.zero
        ? const Duration(seconds: 1)
        : options.sleep;
    if (_errors > 0) {
      return _idleFor(_jittered(options.sleep, _errors), isOutage: true);
    }
    if (driver is! WakeableQueueDriver || queues.isEmpty) {
      return _idleFor(sleep);
    }
    final idle = _idle = Completer<void>();
    try {
      await Future.any([driver.waitForWork(queues, sleep), idle.future]);
    } on Object catch (error, stackTrace) {
      // The wake-up connection (a LISTEN) could not be opened: sleep.
      _failed('Could not wait for jobs', error, stackTrace);
      if (!idle.isCompleted) {
        await _idleFor(options.sleep, isOutage: true);
      }
    } finally {
      _idle = null;
    }
  }

  /// [errorBackoff] with jitter, so workers that failed together do not retry
  /// together.
  Duration _jittered(Duration sleep, int errors) {
    final wait =
        errorBackoff(sleep, errors) * (0.8 + 0.2 * _random.nextDouble());
    return wait < sleep ? sleep : wait;
  }

  /// Waits for [wait], or until [_wakeIdle]: the timer goes either way, which
  /// would keep the process of a worker that has stopped alive.
  Future<void> _idleFor(Duration wait, {bool isOutage = false}) async {
    final idle = _idle = Completer<void>();
    _isOutage = isOutage;
    final timer = Timer(wait, idle.complete);
    try {
      await idle.future;
    } finally {
      timer.cancel();
      _idle = null;
      _isOutage = false;
    }
  }

  /// Counts an error of the outage under way and reports it.
  void _failed(String message, Object error, StackTrace stackTrace) {
    _errors++;
    _reportError(message, error, stackTrace);
  }

  /// Logs the first error of an outage in full, then at most one a minute
  /// with the number left out, instead of a stack trace on every poll.
  void _reportError(String message, Object error, StackTrace stackTrace) {
    final now = DateTime.now();
    final last = _errorLoggedAt;
    if (last != null && now.difference(last) < const Duration(minutes: 1)) {
      _errorsUnlogged++;
      return;
    }
    final unlogged = _errorsUnlogged;
    _errorLoggedAt = now;
    _errorsUnlogged = 0;
    _logger?.error(
      unlogged == 0
          ? '$message; retrying'
          : '$message; retrying ($unlogged more errors since the last report)',
      error: error,
      stackTrace: stackTrace,
    );
  }

  /// A poll succeeded: the outage under way, if any, is over.
  void _recovered() {
    if (_errors > 1) {
      _logger?.info('Queue worker recovered after $_errors errors in a row.');
    }
    _errors = 0;
  }

  /// Whether [queue] is paused ([QueueManager.pause]). While the flag cannot be
  /// read (the signal store fails, or gives no answer), which is reported, what
  /// was read last holds, and a queue of which none was read is not paused: its
  /// jobs keep running rather than wait for the store.
  Future<bool> _isPaused(String queue, WorkerOptions options) async {
    final known = (manager._connectionName(options.connection), queue);
    if (_isUnanswered) {
      return _knownPaused.contains(known);
    }
    try {
      final isPaused = await manager
          .isPaused(queue, connection: options.connection)
          .timeout(_patience);
      isPaused ? _knownPaused.add(known) : _knownPaused.remove(known);
      return isPaused;
    } on Object catch (error, stackTrace) {
      _isUnanswered = error is TimeoutException;
      final wasPaused = _knownPaused.contains(known);
      _reportError(
        'Could not read the queue:pause flag of [$queue]; '
        '${wasPaused ? 'it stays paused' : 'working it'}',
        error,
        stackTrace,
      );
      return wasPaused;
    }
  }

  /// How long a look at the maintenance mode, the restart signal or the flag of a
  /// paused queue may take: longer than that of the application itself at the
  /// first, which has an answer of its own after five seconds.
  static const Duration _patience = Duration(seconds: 10);

  /// Whether maintenance mode holds this worker, said once each way. While that
  /// cannot be read, what was read last holds, and a worker that never read it
  /// waits: an outage must not send it into a migration.
  Future<bool> _isDown(WorkerOptions options) async {
    final isDown = manager.isDownForMaintenance;
    var down = false;
    if (!options.force && isDown != null) {
      try {
        down = _saidDown = await isDown().timeout(_patience);
      } on Object catch (error, stackTrace) {
        down = _down = _saidDown ?? true;
        _reportError(
          'Could not read whether the application is in maintenance mode; the '
          'worker ${down ? 'waits' : 'goes on'}',
          error,
          stackTrace,
        );
      }
    }
    if (down != _down) {
      _down = down;
      _logger?.info(
        down
            ? 'The application is in maintenance mode; the worker waits.'
            : 'The application is up again; the worker goes on.',
      );
    }
    return down;
  }

  /// Processes at most one job; returns whether one was found. Paused
  /// workers and paused queues ([QueueManager.pause]) are skipped, and so is
  /// every queue in maintenance mode, without [WorkerOptions.force]. The
  /// queues are those of [reassign] when set, else [WorkerOptions.queues].
  Future<bool> runNextJob(QueueDriver driver, WorkerOptions options) async {
    final processor = manager.processor;
    if (!_looksOn) {
      _readThrough.clear();
    }
    _looksOn = false;
    _wasAway = false;
    _pausedQueues.clear();
    _isUnanswered = false;
    unawaited(processor._releaseAgain());
    manager._releaseAgain();
    if (_paused || await _isDown(options)) {
      return false;
    }
    final sinceAsked = Stopwatch()..start();
    for (final queue in _queues ?? options.queues) {
      if (_readThrough.contains(queue)) {
        continue;
      }
      try {
        if (await _isPaused(queue, options)) {
          _pausedQueues.add(queue);
          continue;
        }
        if (_running && _stop) {
          return false; // Nor asks a store that may be slow to answer.
        }
        // Not before each queue, only after a server that took its time: that
        // costs nothing else. As in Laravel's daemon, a worker that is asking
        // its queues when the application goes down may take one job yet.
        if (sinceAsked.elapsed >= const Duration(seconds: 1)) {
          if (await _isDown(options)) {
            return false;
          }
          sinceAsked.reset();
        }
        if (_paused || _running && _stop) {
          // Meanwhile. A long job would be cut off with the process that stops.
          return false;
        }
        final job = await driver.pop(queue);
        _recovered();
        if (job == null) {
          if (driver is DatabaseQueue && driver.hasUnseen(queue)) {
            _looksOn = true;
          } else {
            _readThrough.add(queue);
          }
          continue;
        }
        _looksOn = false;
        final reserved = options.onReserved;
        if (reserved != null) {
          try {
            reserved(job);
          } on Object catch (error, stackTrace) {
            // A listener's failure must not lose the job it was told of.
            _logger?.error(
              'onReserved failed for job ${job.id}',
              error: error,
              stackTrace: stackTrace,
            );
          }
        }
        final before = processor.timedOutAndReleased;
        // From here on, not from the start of the handler: what runs before
        // it may take longer than the reservation.
        final reservation = processor._hold(
          driver,
          job,
          patience: processor._patienceFor(
            options.timeout ?? job.payload.timeout,
          ),
          every: options.extendEvery,
          onExtended: options.onReservationExtended,
        );
        try {
          Object? failWith;
          if (options.failBeforeRun case final ask?) {
            try {
              failWith = await ask(job);
            } on Object catch (error, stackTrace) {
              _logger?.error(
                'failBeforeRun failed for job ${job.id}; it runs',
                error: error,
                stackTrace: stackTrace,
              );
            }
          }
          if (failWith != null) {
            reservation.end();
            await processor._failReserved(
              driver,
              job,
              failWith,
              timeout: options.timeout,
            );
          } else {
            await processor._processHeld(
              driver,
              job,
              reservation,
              tries: options.tries,
              backoff: options.backoff,
              timeout: options.timeout,
            );
            _wasAway = reservation.wasAway;
          }
        } finally {
          final finished = options.onFinished;
          if (finished != null) {
            try {
              finished(job);
            } on Object catch (error, stackTrace) {
              _logger?.error(
                'onFinished failed for job ${job.id}',
                error: error,
                stackTrace: stackTrace,
              );
            }
          }
          // Also when the job could not be released: this worker would take
          // it itself after retry_after.
          if (processor.timedOutAndReleased != before) {
            _logger?.warning(
              'Job ${job.payload.displayName} timed out and can run again '
              'while its handler still runs; the worker stops for a restart.',
            );
            _restart = true;
            _stop = true;
          }
        }
        return true;
      } on CorruptPayloadException catch (error, stackTrace) {
        // A job that cannot run goes to failed_jobs, instead of ending the
        // worker: recorded first, then removed from the queue, so a record
        // that fails leaves it there for another try.
        _logger?.error(
          'Job ${error.id} failed',
          error: error,
          stackTrace: stackTrace,
        );
        try {
          await FailureRecord(
            processor.failedJobs,
            connection: manager._nameOf(driver),
            queue: error.queue,
            payload: error.raw,
            exception: '$error\n$stackTrace',
            ran: false,
          ).write();
        } on Object catch (logError, logTrace) {
          _failed(
            'Could not record failed job ${error.id}; it stays in the queue '
            'and is tried again after retry_after',
            logError,
            logTrace,
          );
          return true;
        }
        try {
          await error.remove?.call();
        } on Object catch (removeError, removeTrace) {
          _failed(
            'Job ${error.id} is in failed_jobs but could not be removed from '
            'queue [${error.queue}]; it is tried again after retry_after',
            removeError,
            removeTrace,
          );
        }
        return true;
      } on Object catch (error, stackTrace) {
        // A transient failure of the database or the cache (pop, the pause
        // flag, bookkeeping): reported, then the loop waits as if the queue
        // were empty, longer while it lasts, instead of the worker dying.
        _failed('Queue worker error on [$queue]', error, stackTrace);
        _looksOn = false;
        return false;
      }
    }
    return false;
  }
}

/// Which dispatch of a debounced job runs (Laravel's `DebounceLock`): the
/// last one owns the key, and each job asks when a worker takes it, so this
/// works on every driver.
///
/// The key stays when its job has run or failed for good. The dispatches it
/// replaced can still be queued, due later than the newest (one with a longer
/// delay, or a burst past [Job.debounceMaxWait]), and a missing key means
/// that the store lost it: they would run after the newest one. It ends by
/// itself, [_grace] after the last of them fell due.
final class _Debounce {
  /// Past the near copy of the `process` store: it would still name the
  /// owner this isolate saw last, and drop the newest dispatch.
  _Debounce(CacheRepository store, this.job)
    : store = store.withoutNearCache(),
      key = JobProcessor.debounceKey(job);

  final CacheRepository store;
  final Job job;
  final String key;

  /// The name releases before 1.28 used. Those up to 1.30 still read it, and
  /// their workers forget [key] when the newest job is done: during a deploy
  /// this one keeps the older dispatches from running. Remove both uses in
  /// the minor release after 1.31.
  String get _oldKey => 'debounced_job:${job.jobName}:${job.debounceId}';

  String get _firstKey => '$key:first_dispatched_at';

  /// Until when a dispatch is delayed, for those delayed longer than
  /// [Job.debounceFor]: the owners after it have to live as long.
  String get _dueKey => '$key:last_due_at';

  Duration get _debounce => job.debounceFor ?? Duration.zero;

  /// How long a job may wait past the moment it is due (a backlog, a paused
  /// queue, a reservation that ran out) and still find the key.
  Duration get _grace {
    final tenfold = _debounce * 10;
    return tenfold > const Duration(hours: 1)
        ? tenfold
        : const Duration(hours: 1);
  }

  static int get _now => Clock.now().millisecondsSinceEpoch;

  /// Whether what is written now is part of an open transaction.
  bool get isInTransaction => switch (store.store) {
    DatabaseStore(:final db, :final connection) => db.inTransactionOn(
      connection,
    ),
    _ => false,
  };

  /// Whether a newer dispatch took over from [owner]. Not when there is no
  /// owner at all: the store may have lost it, and a lost update is worse
  /// than an extra run.
  Future<bool> isSuperseded(String owner) async {
    final current =
        await store.get<String>(key) ?? await store.get<String>(_oldKey);
    return current != null && _isNewer(current, owner);
  }

  /// Whether the dispatch [current] is newer than [owner]. An older one can
  /// still have the key when a worker takes the job of [owner]: that is
  /// written after the push ([own]).
  ///
  /// A dispatch of an earlier release, or of Laravel, says nothing of when it
  /// was. Such an [owner] had the key before its push, so any other is newer.
  static bool _isNewer(String current, String owner) {
    if (current == owner) {
      return false;
    }
    final own = _momentOf(owner);
    final other = _momentOf(current);
    return own == null || other != null && other > own;
  }

  static int? _momentOf(String? owner) {
    final colon = owner?.indexOf(':') ?? -1;
    return colon < 0 ? null : int.tryParse(owner!.substring(0, colon));
  }

  /// Counts the dispatches of this key, for all machines: their clocks and
  /// what they have read may differ by more than two dispatches lie apart.
  /// A hash: the `cache` table refuses a key longer than 255 characters, and
  /// [key] may fill that.
  String get _countKey =>
      'laravel_debounced_job_order:${sha1.convert(utf8.encode(key))}';

  /// The place of a new dispatch in the order of all, after [above]. A
  /// counter that is new, or that the store lost, starts at the time in
  /// microseconds, which is above all that were counted from an earlier time.
  Future<int> _nextMoment([int above = 0]) => store.raise(
    _countKey,
    Clock.now().microsecondsSinceEpoch,
    above: above,
    ttl: _grace * 2,
  );

  /// Takes back the [start] of a burst that the dispatch of [moment] wrote,
  /// unless there was another dispatch since: it counts from this start, or
  /// from one of its own (the database took ours away with the transaction).
  ///
  /// No store deletes a value under a condition on another, so it looks again
  /// afterwards. A dispatch takes its moment before it reads the start: one
  /// that read ours before it went is seen here, and gets it back.
  Future<void> _undoStart(int start, int moment, Duration ttl) async {
    // The `database` store keeps a counter as a plain number, as Laravel does.
    Future<bool> isLast() async =>
        await store.getIntact(_countKey, foreign: int.tryParse) == moment;
    if (await store.get<int>(_firstKey) != start || !await isLast()) {
      return;
    }
    await store.forget(_firstKey);
    if (!await isLast()) {
      await store.add(_firstKey, start, ttl: ttl);
    }
  }

  /// The job runs: a dispatch from now on is the first of a new burst.
  Future<void> endBurst() => store.forget(_firstKey);

  /// Notes that a job of this key falls due after [wait].
  Future<void> expect(Duration wait) async {
    if (wait <= _debounce) {
      return; // Every owner lives longer.
    }
    final due = _now + wait.inMilliseconds;
    if (due > (await store.get<int>(_dueKey) ?? 0)) {
      await store.put(_dueKey, due, ttl: wait + _grace);
    }
  }

  /// Prepares a dispatch that waits for [wait]. Answers its name as an owner
  /// (its place in the order, and a random part), the owner of now, whether
  /// the burst passed [Job.debounceMaxWait], and how to undo what that wrote
  /// when the push then fails. It owns the key only once it is queued ([own]).
  Future<(String, String?, bool, Future<void> Function()?)> prepare(
    Duration wait,
  ) async {
    // The first statement of a dispatch, as it writes. Read before it, the
    // key would fix what a transaction sees, and MariaDB since 11.6 refuses
    // to write what another one has changed since (error 1020).
    var moment = await _nextMoment();
    String? current;
    try {
      // Strictly: a dispatch without the store throws, on Redis too.
      current = await store.getStrict<String>(key);
    } on DamagedCacheEntryException {
      // Nobody can own it: the next one writes it anew.
    }
    if (_momentOf(current) case final last? when last >= moment) {
      // The store lost the counter, and this clock is behind.
      moment = await _nextMoment(last);
    }
    final owner = '$moment:${const Uuid().v4()}';
    // Before the owner is written: whoever writes one after this reads it.
    await expect(wait);
    final maxWait = job.debounceMaxWait;
    if (maxWait == null) {
      return (owner, current, false, null);
    }
    final ttl = _lifeAfter(wait);
    final first = await store.get<int>(_firstKey);
    if (first == null) {
      final start = _now;
      await store.put(_firstKey, start, ttl: ttl);
      return (owner, current, false, () => _undoStart(start, moment, ttl));
    }
    if (_now - first >= maxWait.inMilliseconds) {
      await store.forget(_firstKey);
      return (
        owner,
        current,
        true,
        () => store.put(_firstKey, first, ttl: ttl),
      );
    }
    return (owner, current, false, null);
  }

  Duration _lifeAfter(Duration wait) =>
      (wait > _debounce ? wait : _debounce) + _grace;

  /// Makes the dispatch [owner], which waits for [wait] and is on the queue by
  /// now, the owner, unless a newer one is already: one that says nothing of
  /// its place is, when it is not [replaced], who had the key before. From
  /// here on the older ones do not run; had it been so before the push, a push
  /// that failed, or a process that ended, would have lost them for nothing.
  Future<void> own(String owner, String? replaced, Duration wait) async {
    final ttl = _lifeAfter(wait);
    for (var attempt = 1; ; attempt++) {
      final current = await store.get<String>(key);
      if (current != null &&
          current != replaced &&
          (_momentOf(current) == null || !_isNewer(owner, current))) {
        break;
      }
      // Of dispatches that come here at once, an older one must not write
      // over a newer one: the newer one would run beside the newest.
      final written = await store.putOver(key, current, owner, ttl: ttl);
      if (!written && current == null && attempt > 1) {
        // Nobody was faster: there is an entry that this framework cannot
        // read, such as the owner of a Laravel application.
        await store.put(key, owner, ttl: ttl);
      } else if (!written) {
        if (attempt >= 100) {
          throw StateError('[$key] kept changing.');
        }
        continue;
      }
      await store.put(_oldKey, owner, ttl: ttl);
      break;
    }
    final due = await store.get<int>(_dueKey);
    if (due != null) {
      final needed = Duration(milliseconds: due - _now) + _grace;
      if (needed > ttl) {
        // Not written again: a newer dispatch may own them by now.
        await store.touch(key, needed);
        await store.touch(_oldKey, needed);
      }
    }
  }
}

/// How long a lock store may take to give back a lock: one that does not
/// answer must not hold up a job, a dispatch or the tries of other locks.
const Duration _releaseLimit = Duration(seconds: 5);

/// Whether a lock that is left [since] then is not tried any more.
bool _isTriedEnough(DateTime since) =>
    Clock.now().difference(since) >= const Duration(hours: 1);

/// One round of tries to give back the locks that are [left], by since when
/// they are: [giveBack] tells whether one is gone, and this whether each is.
///
/// Four beside each other, so one without an answer does not keep the others
/// waiting. One that failed goes behind them. The round is over after eight of
/// these: of a store that is away they tell enough.
Future<bool> _tryEach<T extends Object>(
  Map<T, DateTime> left,
  Future<bool> Function(T lock) giveBack,
) async {
  final all = left.keys.toList().iterator;
  var failed = 0;
  Future<void> tries() async {
    while (failed < 8 && all.moveNext()) {
      final lock = all.current;
      final isGone = await giveBack(lock);
      final since = left.remove(lock);
      if (!isGone) {
        failed++;
        if (since != null) {
          left[lock] = since;
        }
      }
    }
  }

  await Future.wait([for (var i = 0; i < 4; i++) tries()]);
  return failed == 0;
}

/// The unique lock one dispatch holds until its push, and its debounce owner
/// (G1.5): given back when the push fails or its transaction rolls back.
final class _DispatchLocks {
  _DispatchLocks(this.uniqueKey, this.unique, this.wait, this.job, this.logger);

  final String? uniqueKey;
  final Lock? unique;
  Duration? wait;
  final Job job;
  final Logger? logger;
  String? owner;

  /// Who had the debounce key when [owner] was named.
  String? replaced;
  Future<void> Function()? undoDebounce;

  /// Whether a rollback took the unique lock away, in a database store, from
  /// a job that is still to be pushed.
  bool isLost = false;

  /// Whether its push failed and left the unique lock to a later one, which may
  /// have given it back in a transaction.
  bool isLeft = false;

  /// Whether there is nothing to give back, or a try to do it runs: false again
  /// after a store that failed, which may still have the unique lock.
  bool _released = false;

  /// Whether the store has taken the unique lock back, for any of those that
  /// tried: another that fails later changes nothing. Until a rollback brings
  /// the lock back.
  bool _isBack = false;

  /// Gives back the one it holds, once; again after a store that failed.
  Future<void> release() async {
    if (_released) {
      return;
    }
    _released = true;
    try {
      await unique?.release().timeout(_releaseLimit);
      _isBack = true;
      if (undoDebounce case final undo?) {
        await CancellationToken.uncancellable(undo).timeout(_releaseLimit);
      }
    } on Object catch (error, stackTrace) {
      // A job has a unique lock or a debounce.
      _released = _isBack || unique == null;
      logger?.error(
        'Could not undo the locks of a failed push of ${job.displayName}',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}

/// The unique lock a push inside a transaction is taking.
final class _LockTake {
  /// For a push that waits for the innermost transaction.
  _LockTake(DatabaseManager db)
    : afterRollback = db.afterRollbackAtOnce,
      _isOpen = (() => db.callbacksWait);

  /// For a push that puts its row in the transaction on [connection].
  _LockTake.withRows(DatabaseManager db, String? connection)
    : afterRollback = ((callback) =>
          db.afterRollbackAtOnceOn(connection, callback)),
      _isOpen = (() => db.inTransactionOn(connection));

  /// Runs a callback when the transaction of the push rolls back.
  final void Function(FutureOr<void> Function() callback) afterRollback;
  final bool Function() _isOpen;

  /// Whether the body of that transaction still runs.
  bool get isOpen => _isOpen();

  bool rolledBack = false;

  /// The lock, once the store gave it, or failed, before a rollback.
  _DispatchLocks? locks;

  /// Completes when the store has answered, and the lock of a transaction
  /// that rolled back meanwhile is given back.
  final Completer<void> settled = Completer<void>();
}

/// Thrown inside the failed-job transaction to roll the record back when
/// the job turned out to be another worker's.
final class _NotOwner implements Exception {
  const _NotOwner();
}
