/// The control protocol between the Horizon master and its worker isolates
/// (Blueprint #134 §3.4). Every message is `@pragma('vm:deeply-immutable')`
/// (final fields of strings, numbers, booleans and null), so it crosses
/// isolates by reference. A worker's `SendPort` travels on its own, first.
library;

import 'package:meta/meta.dart';

/// A message from the master to a worker.
sealed class WorkerCommand {}

/// Poll [queues] (comma separated, in priority order) from the next job on.
/// Never empty: a worker with nothing to do is sent [Pause].
@pragma('vm:deeply-immutable')
final class Assign implements WorkerCommand {
  /// Poll the comma-separated [queues].
  const Assign(this.queues);

  /// The queues, comma separated.
  final String queues;

  /// [queues] as a list.
  List<String> get list => [
    for (final q in queues.split(','))
      if (q.trim().isNotEmpty) q.trim(),
  ];
}

/// Take no new job until [Resume]; the running one finishes.
@pragma('vm:deeply-immutable')
final class Pause implements WorkerCommand {
  /// Stop taking jobs.
  const Pause();
}

/// Take jobs again after [Pause].
@pragma('vm:deeply-immutable')
final class Resume implements WorkerCommand {
  /// Take jobs again.
  const Resume();
}

/// Stop after the running job ([graceful]) and exit.
@pragma('vm:deeply-immutable')
final class Stop implements WorkerCommand {
  /// Stop the worker.
  const Stop({this.graceful = true});

  /// Whether the running job may finish first.
  final bool graceful;
}

/// A message from a worker to the master.
sealed class WorkerReport {}

/// The worker [worker] booted and polls.
@pragma('vm:deeply-immutable')
final class Ready implements WorkerReport {
  /// Worker [worker] is ready.
  const Ready(this.worker, {this.sessions = ''});

  /// The worker's name (`horizon-<plan>-<n>`).
  final String worker;

  /// The server sessions of its open database connections
  /// ([encodeSessions]).
  final String sessions;
}

/// Sent every heartbeat interval: what the worker has done and is doing.
/// The master keeps [jobId] and [queue] of a running job, to reclaim it
/// if the worker stops answering.
@pragma('vm:deeply-immutable')
final class Heartbeat implements WorkerReport {
  /// The state of [worker] now.
  const Heartbeat(
    this.worker, {
    required this.processed,
    this.jobId,
    this.jobUuid,
    this.queue,
    this.jobReservedAtMs,
    this.jobReservedUntilMs,
    this.jobRetryAfterMs,
    this.jobTimeoutMs,
    this.jobName,
    this.attempt,
    this.jobReservation,
    this.jobMaxTries,
    this.jobRetryUntil,
    this.jobMaxExceptions,
    this.jobFailsOnTimeout,
    this.sessions = '',
  });

  /// The worker's name.
  final String worker;

  /// Jobs it has finished.
  final int processed;

  /// The id in its queue of the job running now (as text), or null.
  final String? jobId;

  /// The UUID of the job running now.
  final String? jobUuid;

  /// The queue of the job running now.
  final String? queue;

  /// When the driver reserved that job (epoch milliseconds, wall clock):
  /// reported at once (`WorkerOptions.onReserved`), before the job is
  /// decoded or run. The master counts the job's limit from here, as the
  /// driver counts `retry_after`.
  final int? jobReservedAtMs;

  /// Until when the driver keeps that job from other workers (epoch
  /// milliseconds; `QueuedJob.reservedUntil`), or null when the driver
  /// does not say. The master kills a blocked worker a margin before it.
  final int? jobReservedUntilMs;

  /// The `retry_after` of the worker's queue driver (milliseconds), which
  /// [jobReservedUntilMs] was counted with: the master trusts that value
  /// only when its own connection says the same.
  final int? jobRetryAfterMs;

  /// How long that job may run (milliseconds): the timeout the processor
  /// enforces (the plan's, otherwise the job's own; `JobProcessing.timeout`), which the master uses as is.
  final int? jobTimeoutMs;

  /// That job's name (its display name when it has one).
  final String? jobName;

  /// That job's attempt, from 1.
  final int? attempt;

  /// What tells the worker's reservation of that job from every other one
  /// (`QueuedJob.reservation`), or null when the driver does not say.
  final String? jobReservation;

  // What the master decides the job's fate from after it killed this
  // worker past the timeout (`JobProcessor.failsAfterTimeout`): the job's
  // retry settings only, never its payload, whose data may be large or
  // private and has no business in the master.

  /// That job's `tries` (0: unlimited).
  final int? jobMaxTries;

  /// That job's `retryUntil` (epoch seconds), or null.
  final int? jobRetryUntil;

  /// That job's `maxExceptions`, or null.
  final int? jobMaxExceptions;

  /// Whether that job fails on a timeout (`failOnTimeout`).
  final bool? jobFailsOnTimeout;

  /// The server sessions of its open database connections
  /// ([encodeSessions]), for the master to end them after a kill.
  final String sessions;
}

/// The worker ended on its own with exit [code] (0, 1 for a restart the
/// worker asked for, 12 past the memory limit, [failed] when it could not
/// run).
@pragma('vm:deeply-immutable')
final class Exited implements WorkerReport {
  /// [worker] exited with [code].
  const Exited(this.worker, this.code);

  /// The code of a worker that could not run (its application did not
  /// build or boot, or its loop threw): EX_SOFTWARE.
  @internal
  static const int failed = 70;

  /// The worker's name.
  final String worker;

  /// Its exit code.
  final int code;
}

/// `DatabaseManager.openSessions()` as one string a deeply-immutable message
/// can carry: `pgsql=812,815;audit=901`. A `,`, `;`, `=` or `%` in a name or an
/// id is percent-encoded (a PostgreSQL id holds the application's name, which
/// may be any text).
String encodeSessions(Map<String, List<String>> sessions) => [
  for (final MapEntry(:key, :value) in sessions.entries)
    if (value.isNotEmpty) '${_escape(key)}=${value.map(_escape).join(',')}',
].join(';');

String _escape(String text) => text.replaceAllMapped(
  RegExp('[%,;=]'),
  (match) => '%${match[0]!.codeUnitAt(0).toRadixString(16)}',
);

String _unescape(String text) => text.replaceAllMapped(
  RegExp('%(25|2c|3b|3d)'),
  (match) => String.fromCharCode(int.parse(match[1]!, radix: 16)),
);

/// The sessions [encodeSessions] wrote, by connection name.
Map<String, List<String>> decodeSessions(String sessions) => {
  for (final part in sessions.split(';'))
    if (part.indexOf('=') case final at when at > 0)
      _unescape(part.substring(0, at)): [
        for (final id in part.substring(at + 1).split(','))
          if (id.isNotEmpty) _unescape(id),
      ],
};
