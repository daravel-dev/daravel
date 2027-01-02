import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';

import 'config.dart';
import 'messages.dart';
import 'signals.dart';
import 'store/horizon_store.dart';
import 'store/process_store.dart';

/// What a worker isolate gets when it is spawned. Sent once, at spawn, so
/// it may hold the application factory (a top-level function).
final class HorizonWorkerStart {
  /// Worker [name] of the master at [master], polling [queues] (comma
  /// separated) with `options`.
  const HorizonWorkerStart({
    required this.factory,
    required this.name,
    required this.queues,
    required this.master,
    required this.heartbeat,
    this.coordinator,
    this.connection,
    this.tries,
    this.backoffSeconds,
    this.timeout,
    this.sleep = const Duration(seconds: 3),
    this.force = false,
    this.maxJobs,
    this.maxTime,
    this.idleTransactionTimeout,
  });

  /// Builds the worker's application (`createApp`).
  final ApplicationFactory factory;

  /// The worker's name, also its isolate's debug name.
  final String name;

  /// The queues it starts on, comma separated.
  final String queues;

  /// Where it sends its port, then [WorkerReport]s.
  final SendPort master;

  /// How often it sends a [Heartbeat] (wall clock).
  final Duration heartbeat;

  /// The process's coordinator, shared with the HTTP workers.
  final SendPort? coordinator;

  /// The queue connection; the default one when null.
  final String? connection;

  /// Overrides the jobs' tries.
  final int? tries;

  /// Overrides the jobs' backoff, in seconds.
  final List<int>? backoffSeconds;

  /// Overrides the jobs' timeout.
  final Duration? timeout;

  /// The wait of an idle worker between polls.
  final Duration sleep;

  /// Whether it takes jobs in maintenance mode too.
  final bool force;

  /// The worker exits after this many jobs, for a fresh one.
  final int? maxJobs;

  /// The worker exits after this long, for a fresh one.
  final Duration? maxTime;

  /// `DB_IDLE_TRANSACTION_TIMEOUT` for the worker's application, set before
  /// it boots (`HorizonConfig.workerIdleTransactionTimeout`); null leaves
  /// the environment's.
  final Duration? idleTransactionTimeout;
}

/// The entry of a Horizon worker isolate: boots its own application, runs
/// a [QueueWorker] on the queues the master assigns, reports a [Heartbeat]
/// with the job it is running, and obeys [Assign], [Pause], [Resume] and
/// [Stop]. Ends with [Exited] (an isolate killed or crashed sends nothing).
Future<void> horizonWorkerMain(HorizonWorkerStart start) async {
  SafeDirectories.install();
  final inbox = ReceivePort();
  // By name: workers may answer in any order.
  start.master.send(<Object>[start.name, inbox.sendPort]);
  Application? app;
  Timer? beat;
  var code = 0;
  try {
    app = start.factory();
    if (start.idleTransactionTimeout case final idle?) {
      app.overrideEnv({'DB_IDLE_TRANSACTION_TIMEOUT': '${idle.inSeconds}'});
    }
    if (start.coordinator case final port?) {
      app.coordinator = RemoteCoordinatorChannel(port, worker: start.name);
    }
    final booted = app;
    // What a boot that hangs has opened by then: no heartbeat, so it is not
    // taken for a worker that runs.
    beat = Timer.periodic(start.heartbeat, (_) {
      if (booted.container.resolved<DatabaseManager>() case final database?) {
        final open = encodeSessions(database.openSessions());
        start.master.send(<Object>['booting', start.name, open]);
      }
    });
    await booted.boot();
    beat.cancel();
    final database = booted.container.make<DatabaseManager>();
    String sessions() => encodeSessions(database.openSessions());
    final queues = booted.container.make<QueueManager>();
    final signals = queues.signalStore;
    // Jobs failing for a timeout mark, until their mark is removed.
    final failing = <String>{};
    final worker = QueueWorker(
      booted.container.make<QueueManager>(),
      logger: booted.logger,
    )..reassign(Assign(start.queues).list);

    // The job running now: reported the moment the driver reserved it
    // (onReserved), cleared by the worker's own lifecycle events.
    String? jobId;
    String? jobUuid;
    String? queue;
    int? reservedAt;
    int? reservedUntil;
    int? retryAfterMs;
    int? timeoutMs;
    String? jobName;
    int? attempt;
    String? reservation;
    JobPayload? payload;
    void clear() {
      jobId = jobUuid = queue = jobName = reservation = payload = null;
      reservedAt = reservedUntil = retryAfterMs = timeoutMs = attempt = null;
    }

    void report() => start.master.send(
      Heartbeat(
        start.name,
        processed: worker.processed,
        jobId: jobId,
        jobUuid: jobUuid,
        queue: queue,
        jobReservedAtMs: reservedAt,
        jobReservedUntilMs: reservedUntil,
        jobRetryAfterMs: retryAfterMs,
        jobTimeoutMs: timeoutMs,
        jobName: jobName,
        attempt: attempt,
        jobReservation: reservation,
        jobMaxTries: payload?.maxTries,
        jobRetryUntil: payload?.retryUntil,
        jobMaxExceptions: payload?.maxExceptions,
        jobFailsOnTimeout: payload?.failOnTimeout,
        sessions: sessions(),
      ),
    );
    // The recorder: every finished job goes to the Horizon store in the
    // coordinator, without waiting (a store that fails never holds a job).
    final horizon = booted.config.hasSection<HorizonConfig>()
        ? booted.config.section<HorizonConfig>()
        : null;
    final silencedNames = {...?horizon?.silenced};
    final silencedTags = {...?horizon?.silencedTags};
    final store = horizonStoreOf(booted.container);
    final running = <String, (String, List<String>)>{};
    // Best effort, never awaited: a store that fails never holds a job.
    void record(RecordedJob job) => unawaited(store.record(job));
    booted.container.make<EventDispatcher>()
      ..listen<JobProcessing>((e) {
        // Reported already, at the reservation (onReserved below): only
        // what the dashboard records once the job ends.
        if (e.uuid case final String uuid) {
          running[uuid] = (e.displayName ?? e.jobName, e.tags);
        }
      })
      ..listen<JobProcessed>((e) {
        clear();
        final (name, tags) =
            running.remove(e.uuid) ?? (e.jobName, const <String>[]);
        // HORIZON_SILENCED / silencedTags: listed apart, as Horizon's
        // "silenced" jobs (by class or tag).
        final silenced =
            silencedNames.contains(name) ||
            silencedNames.contains(e.jobName) ||
            tags.any(silencedTags.contains);
        record(
          RecordedJob(
            uuid: e.uuid ?? '${e.jobId}',
            name: name,
            queue: e.queue,
            status: silenced ? 'silenced' : 'completed',
            at: Clock.now().millisecondsSinceEpoch,
            tags: tags,
            durationMs: e.duration.inMilliseconds,
            worker: start.name,
          ),
        );
      })
      ..listen<JobFailed>((e) {
        clear();
        // A job failed for its timeout mark: the mark goes now, not before
        // (a worker dying first leaves it for the next reservation), and
        // not when failing threw (failed_jobs could not be written: the job
        // must fail at its next reservation, not run again).
        if (signals != null && failing.remove(e.uuid)) {
          unawaited(
            HorizonSignals.unmarkTimedOut(
              signals,
              e.uuid!,
            ).then((_) {}, onError: (Object _) {}),
          );
        }
        final (name, tags) =
            running.remove(e.uuid) ?? (e.jobName, const <String>[]);
        record(
          RecordedJob(
            uuid: e.uuid ?? '${e.jobId}',
            name: name,
            queue: e.queue,
            status: 'failed',
            at: Clock.now().millisecondsSinceEpoch,
            tags: tags,
            worker: start.name,
            error: '${e.error}'.split('\n').first,
          ),
        );
      })
      ..listen<JobExceptionOccurred>((_) => clear());
    // A wall-clock timer: a frozen test clock must not stop it.
    beat = Timer.periodic(start.heartbeat, (_) => report());

    inbox.listen((message) {
      switch (message) {
        case final Assign assign:
          worker.reassign(assign.list);
        case Pause():
          worker.pause();
        case Resume():
          worker.resume();
        case Stop():
          worker.stop();
      }
    });
    start.master.send(Ready(start.name, sessions: sessions()));
    report();
    // How often a running job's reservation is extended: half of what the
    // master leaves it (the shortest reservation less its margin), so an
    // extension reaches the master well before it would kill the job. A
    // driver of its own is extended every half retry_after, as elsewhere.
    final connectionName =
        start.connection ??
        booted.config.section<QueueConfig>().defaultConnection;
    final extendEvery = switch (queues.connection(start.connection)) {
      final ReservingQueueDriver reserving =>
        switch (HorizonConfig.shortestReservation(
          connectionName,
          reserving.retryAfter,
        )) {
          final Duration shortest
              when shortest > HorizonConfig.marginFor(start.heartbeat) =>
            (shortest - HorizonConfig.marginFor(start.heartbeat)) ~/ 2,
          _ => null,
        },
      _ => null,
    };
    code = await booted.container.runScoped<int>(
      'job',
      (_) => worker.run(
        WorkerOptions(
          connection: start.connection,
          extendEvery: extendEvery,
          // The master follows an extended reservation: it would otherwise
          // kill the job by the end of the first one.
          onReservationExtended: (job, until) {
            if ('${job.id}' == jobId && job.attempts == attempt) {
              reservedUntil = until.millisecondsSinceEpoch;
              report();
            }
          },
          queues: worker.queues,
          tries: start.tries,
          backoff: start.backoffSeconds == null
              ? null
              : [for (final s in start.backoffSeconds!) Duration(seconds: s)],
          timeout: start.timeout,
          sleep: start.sleep,
          force: start.force,
          maxJobs: start.maxJobs,
          maxTime: start.maxTime,
          // At once, before fromJson, JobProcessing or the handler can block
          // the event loop: the master then always has the job's id to
          // reclaim, and its limit counts from the reservation, as the
          // driver's retry_after does. The one report a job used to send at
          // JobProcessing, moved here: no message more per job.
          onReserved: (job) {
            jobId = '${job.id}';
            jobUuid = job.payload.uuid;
            queue = job.queue;
            reservedAt = DateTime.now().millisecondsSinceEpoch;
            reservedUntil = job.reservedUntil?.millisecondsSinceEpoch;
            retryAfterMs = switch (queues.connection(start.connection)) {
              final ReservingQueueDriver reserving =>
                reserving.retryAfter.inMilliseconds,
              _ => null,
            };
            // The timeout the processor will enforce: the plan's, otherwise
            // the job's own (as JobProcessing.timeout says).
            timeoutMs = (start.timeout ?? job.payload.timeout).inMilliseconds;
            jobName = job.payload.displayName;
            attempt = job.attempts;
            reservation = job.reservation;
            payload = job.payload;
            report();
          },
          // A job whose last worker the master killed past a timeout it
          // fails on: failed here, by its own application (failed_jobs, its
          // failed() hook, JobFailed), never by the master. Only a job
          // reserved before (attempts > 1) can be marked: a new one costs
          // no read.
          failBeforeRun: signals == null
              ? null
              : (job) async {
                  if (job.attempts <= 1) {
                    return null;
                  }
                  final error = await HorizonSignals.timedOutError(
                    signals,
                    job,
                  );
                  if (error != null) {
                    failing.add(job.payload.uuid);
                  }
                  return error;
                },
          // Whatever way the job left (processed, failed, released, deleted,
          // failed before it ran: not every way has an event), this worker
          // runs nothing now: an idle worker must not look busy, or the
          // master would kill it past a job that is over.
          // A marked job leaves `failing` whatever happened; its mark goes
          // only at JobFailed (above), once failed_jobs has its row.
          // Reported at once: a master that killed this worker before the
          // next heartbeat (at its stop deadline) would otherwise hand back
          // a job that is over, possibly reserved by another worker by then.
          onFinished: (job) {
            clear();
            failing.remove(job.payload.uuid);
            report();
          },
        ),
      ),
      onUncaughtError: (error, stackTrace) => booted.logger.error(
        'Uncaught asynchronous error in Horizon worker ${start.name}',
        error: error,
        stackTrace: stackTrace,
      ),
    );
    // The last word before Exited: what it processed in all.
    report();
  } catch (error, stackTrace) {
    code = Exited.failed;
    try {
      if (app == null) {
        // No application, so no logger: the master logs it.
        start.master.send(<Object?>['$error', '$stackTrace']);
      } else {
        app.logger.error(
          'Horizon worker ${start.name} failed',
          error: error,
          stackTrace: stackTrace,
        );
      }
    } catch (_) {
      stderr.writeln('Horizon worker ${start.name} failed: $error');
    }
  } finally {
    beat?.cancel();
    inbox.close();
    try {
      await app?.shutdown();
    } catch (_) {
      // Nothing more to release.
    }
  }
  Isolate.exit(start.master, Exited(start.name, code));
}
