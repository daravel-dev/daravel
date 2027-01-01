import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import '../foundation/clock.dart';

import 'package:meta/meta.dart';
import 'package:uuid/uuid.dart';

import '../database/database_manager.dart';
import '../database/orm/casts.dart';
import '../foundation/cancellation.dart';
import '../foundation/exceptions.dart';
import '../foundation/wait_marks.dart';
import '../logging/context.dart';
import '../logging/logger.dart';
import '../database/query/query_builder.dart';
import '../database/query_executor.dart';
import '../database/schema/blueprint.dart';
import '../database/schema/keeps_tables.dart';
import '../database/schema/migration.dart';
import '../database/schema/schema_builder.dart';
import '../server/coordinator.dart';
import 'job.dart';

/// [seconds] since the epoch, for a time that is only shown: 0, as when there
/// is none, when a [DateTime] cannot hold it, which would keep the job from
/// running and from failing.
int _shownMoment(num? seconds) =>
    // Not `abs()`: that of the least int is itself.
    seconds != null && seconds >= -8640000000000 && seconds <= 8640000000000
    ? seconds.toInt()
    : 0;

/// JSON envelope stored by every driver. Top-level keys mirror Laravel's
/// payload (`uuid`, `displayName`, `job`, `maxTries`, …); `data` holds the
/// Dart job's own JSON, so payloads are not cross-runtime (§4.4).
final class JobPayload {
  /// A payload; [JobPayload.forJob] builds one from a job.
  const JobPayload({
    required this.uuid,
    required this.jobName,
    required this.displayName,
    required this.data,
    required this.maxTries,
    required this.maxExceptions,
    required this.failOnTimeout,
    required this.backoffSeconds,
    required this.timeout,
    required this.pushedAt,
    this.retryUntil,
    this.uniqueKey,
    this.uniqueOwner,
    this.debounceOwner,
    this.tags = const <String>[],
    this.context,
  }) : _written = null;

  /// The job of another framework in [_written], a JSON object: only its names
  /// are read, and [encode] gives the text as it is.
  const JobPayload._foreign(
    String this._written, {
    required this.uuid,
    required this.jobName,
  }) : displayName = jobName,
       data = const {},
       maxTries = 0,
       maxExceptions = null,
       failOnTimeout = false,
       backoffSeconds = const [],
       timeout = const Duration(minutes: 1),
       pushedAt = 0,
       retryUntil = null,
       uniqueKey = null,
       uniqueOwner = null,
       debounceOwner = null,
       tags = const [],
       context = null;

  /// The seconds a job of Laravel's may be tried in, which [laravelRetry] adds.
  static const String _retryWindow = 'daravel:retryWindow';

  /// A failed job of Laravel's, [raw], to push again: every member stays as
  /// Laravel wrote it, but for what its `queue:retry` changes too
  /// (`RetryCommand`): `attempts` starts again, and so does a retry window
  /// whose length can be told (`createdAt`, from Laravel 12 on). That length
  /// goes with the job, for the next retry. Throws a [FormatException] when
  /// [raw] is no JSON object.
  @internal
  factory JobPayload.laravelRetry(String raw) {
    final json = jsonDecode(raw);
    if (json is! Map<String, Object?>) {
      throw const FormatException('The payload is no JSON object.');
    }
    final window = switch ((
      json[_retryWindow],
      json['retryUntil'],
      json['createdAt'],
    )) {
      (final int known, int(), _) => known,
      (_, final int until, final int created) => until - created,
      _ => null,
    };
    final changed = <String, Object?>{
      if (json['attempts'] != null) 'attempts': 0,
      if (window != null) ...{
        'retryUntil': Clock.now().millisecondsSinceEpoch ~/ 1000 + window,
        _retryWindow: window,
      },
    };
    return JobPayload._foreign(
      changed.isEmpty ? raw : jsonEncode({...json, ...changed}),
      uuid: '${json['uuid']}',
      jobName: '${json['job']}',
    );
  }

  /// The payload of [job], with its retry settings and a new UUID.
  factory JobPayload.forJob(
    Job job, {
    String? uuid,
    DateTime? now,
    String? uniqueKey,
    String? uniqueOwner,
    String? debounceOwner,
  }) {
    final pushed = (now ?? Clock.now().toUtc()).millisecondsSinceEpoch ~/ 1000;
    final retryUntil = job.retryUntil;
    return JobPayload(
      uuid: uuid ?? const Uuid().v4(),
      jobName: job.jobName,
      displayName: job.displayName,
      data: job.toJson(),
      maxTries: job.tries,
      maxExceptions: job.maxExceptions,
      failOnTimeout: job.failOnTimeout,
      backoffSeconds: [for (final d in job.backoff) d.inSeconds],
      timeout: job.timeout,
      pushedAt: pushed,
      retryUntil: retryUntil == null ? null : pushed + retryUntil.inSeconds,
      uniqueKey: uniqueKey,
      uniqueOwner: uniqueOwner,
      debounceOwner: debounceOwner,
      tags: List.unmodifiable(job.tags),
      // The dispatching request's Context travels with the job.
      context: Context.carried,
    );
  }

  /// A payload read back from its JSON.
  factory JobPayload.fromJson(Map<String, Object?> json) => JobPayload(
    uuid: json['uuid'] as String,
    jobName: json['job'] as String,
    displayName: json['displayName'] as String? ?? json['job'] as String,
    data: switch (json['data']) {
      // PHP writes an empty object so: Laravel's `queue:retry` stores the
      // payload again.
      [] => const {},
      final data => (data as Map<String, Object?>?) ?? const {},
    },
    maxTries: (json['maxTries'] as num?)?.toInt() ?? 1,
    maxExceptions: (json['maxExceptions'] as num?)?.toInt(),
    failOnTimeout: json['failOnTimeout'] as bool? ?? false,
    backoffSeconds: _backoff(json['backoff']),
    timeout: Duration(
      milliseconds: (((json['timeout'] as num?) ?? 60) * 1000).round(),
    ),
    pushedAt: _shownMoment(json['pushedAt'] as num?),
    retryUntil: (json['retryUntil'] as num?)?.toInt(),
    uniqueKey: json['uniqueKey'] as String?,
    uniqueOwner: json['uniqueOwner'] as String?,
    debounceOwner:
        (json['debounceDispatch'] ?? json['debounceOwner']) as String?,
    tags: [
      for (final tag in (json['tags'] as List<Object?>?) ?? const <Object?>[])
        if (tag is String) tag,
    ],
    context: switch (json['context']) {
      final Map<Object?, Object?> map => {
        for (final MapEntry(:key, :value) in map.entries) '$key': value,
      },
      _ => null,
    },
  );

  /// Backoff seconds as a list (Daravel), a number, or Laravel's
  /// comma-separated string (`"1,5,10"`).
  static List<int> _backoff(Object? value) => switch (value) {
    final List<Object?> list => [for (final e in list) (e! as num).toInt()],
    final num seconds => [seconds.toInt()],
    final String csv when csv.trim().isNotEmpty => [
      for (final part in csv.split(',')) int.tryParse(part.trim()) ?? 0,
    ],
    _ => const <int>[],
  };

  /// Parses the stored JSON string.
  factory JobPayload.decode(String raw) =>
      JobPayload.fromJson(jsonDecode(raw) as Map<String, Object?>);

  /// What another framework wrote, when the job is its own.
  final String? _written;

  /// A unique id of this dispatch, kept across retries.
  final String uuid;

  /// The registered job name, used to rebuild the job.
  final String jobName;

  /// The name shown in logs and `queue:failed`.
  final String displayName;

  /// The job's own data, from its `toJson`.
  final Map<String, Object?> data;

  /// How many times the job may be attempted.
  final int maxTries;

  /// How many exceptions the job may throw before it fails (null: no
  /// limit beyond [maxTries]).
  final int? maxExceptions;

  /// Whether a timeout fails the job at once instead of retrying it.
  final bool failOnTimeout;

  /// The waits between attempts, in seconds.
  final List<int> backoffSeconds;

  /// Handler timeout (stored as seconds, fractional for sub-second).
  final Duration timeout;

  /// Epoch seconds of the first push.
  final int pushedAt;

  /// Epoch seconds after which no retry happens (`null` = use maxTries).
  final int? retryUntil;

  /// Unique-job lock key to release after processing.
  final String? uniqueKey;

  /// Who holds the lock of [uniqueKey]: this dispatch. Null in a payload of
  /// 1.30 or earlier.
  final String? uniqueOwner;

  /// The dispatch this payload belongs to; see [Job.debounceFor].
  ///
  /// Written as `debounceDispatch`. The workers up to 1.30 read
  /// `debounceOwner` and drop the job unless the cache names it as the newest
  /// by then, which it may not yet: without that field they run it.
  final String? debounceOwner;

  /// Monitoring tags ([Job.tags]; Laravel Horizon's `tags` payload key).
  /// The dispatching scope's `Context` (visible and hidden entries).
  final Map<String, Object?>? context;

  /// Tags shown by monitoring tools.
  final List<String> tags;

  /// The payload as JSON, as stored in the `jobs` table.
  Map<String, Object?> toJson() => <String, Object?>{
    'uuid': uuid,
    'displayName': displayName,
    'job': jobName,
    'maxTries': maxTries,
    'maxExceptions': maxExceptions,
    'failOnTimeout': failOnTimeout,
    'backoff': backoffSeconds,
    'timeout': timeout.inMilliseconds / 1000,
    'retryUntil': retryUntil,
    'pushedAt': pushedAt,
    'uniqueKey': uniqueKey,
    if (uniqueOwner != null) 'uniqueOwner': uniqueOwner,
    'debounceDispatch': ?debounceOwner,
    'tags': tags,
    if (context != null) 'context': context,
    'data': data,
  };

  /// The payload as a JSON string.
  String encode() => _written ?? jsonEncode(toJson());
}

/// A reserved job handed to the worker.
/// A claimed row whose payload is Daravel-shaped but does not decode; [raw]
/// is what it held, for `failed_jobs`. The worker records it there first and
/// then calls [remove], so a record that fails leaves the row to be tried
/// again after `retry_after` instead of losing it.
final class CorruptPayloadException extends DaravelException {
  /// A job row whose payload cannot be read.
  CorruptPayloadException({
    required this.id,
    required this.queue,
    required this.raw,
    required this.cause,
    this.remove,
  }) : super(
         'Job $id on queue [$queue] has a payload that does not decode: $cause',
       );

  /// The job's id in its queue.
  final Object id;

  /// The queue it was read from.
  final String queue;

  /// The payload text as stored.
  final String raw;

  /// The parse error.
  final Object cause;

  /// Removes the row (while it is still this reservation); null when the
  /// driver removed it already.
  final Future<Object?> Function()? remove;
}

/// A job reserved from a queue, being processed.
final class QueuedJob {
  /// The reserved job [id] of [queue] carrying [payload].
  const QueuedJob({
    required this.id,
    required this.queue,
    required this.payload,
    required this.attempts,
    required this.raw,
    this.reservation,
    this.reservedUntil,
    this.attemptsExhausted = false,
  });

  /// Whether the driver cannot count another attempt: the database queue's
  /// `attempts` column stops at 255 (Laravel's `TINYINT UNSIGNED`). The
  /// worker fails such a job with [MaxAttemptsExceededException] without
  /// running it, also when its `tries` is 0 (unlimited).
  final bool attemptsExhausted;

  /// The job's id in its queue.
  final Object id;

  /// The queue it was reserved from.
  final String queue;

  /// The decoded payload.
  final JobPayload payload;

  /// Attempts including the current one.
  final int attempts;

  /// What tells this reservation from every other one of the job, also after
  /// the job left the queue and was queued again under the same [id] with its
  /// [attempts] starting anew: the Redis queue, whose ids are the uuids of the
  /// jobs. Null when [id] and [attempts] tell, as with the database queue,
  /// where a job that is queued again is a new row.
  final String? reservation;

  /// Stored JSON (for `failed_jobs`).
  final String raw;

  /// For a [ReservingQueueDriver]: the driver never hands this job to
  /// another worker before this moment, on the clock of the process that
  /// pops next (the reservation as the driver stored it, which may be
  /// coarser than [ReservingQueueDriver.retryAfter] suggests: the database
  /// queue counts whole seconds). `null` when the driver does not say.
  ///
  /// It is the reservation taken by the pop; a later
  /// [ReservingQueueDriver.touch] extends the stored reservation but not
  /// this value ([ExtendingQueueDriver.extend] returns the new end).
  final DateTime? reservedUntil;
}

/// A [QueueDriver] that keeps its jobs outside the application's
/// databases (Redis, this isolate's memory): reading it runs no query on
/// a database connection. Pulse's dashboard reads such a queue with its
/// deadline even inside a transaction of the application; another driver
/// it cannot tell from one that uses that transaction's connection.
abstract interface class NonDatabaseQueueDriver implements QueueDriver {}

/// A [QueueDriver] whose [clear] tells of the jobs with a unique lock that it
/// took away while they waited. The queue manager then gives the lock back:
/// nobody else would, and dispatches of that id were skipped until it ended.
/// The lock of a job that a worker has is that worker's to give back.
abstract interface class ClearedLocksQueueDriver implements QueueDriver {
  /// Called with each of those jobs, after it was deleted. Set by the queue
  /// manager.
  abstract Future<void> Function(JobPayload payload)? onCleared;
}

/// Queue backend (BLUEPRINT_V2 §7.9.1).
abstract interface class QueueDriver {
  /// The driver's own name, such as `database`. A job is recorded and
  /// announced under the name its connection was registered by
  /// (`ApplicationBuilder.withQueueDriver`), which may be another.
  String get name;

  /// Where the jobs live: one isolate, the process, or the cluster.
  StateScope get scope;

  /// Stores [payload]; returns the driver's job id.
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  });

  /// Reserves the next available job on [queue] (`null` when empty).
  Future<QueuedJob?> pop(String queue);

  /// Puts a reserved job back, available after [delay].
  Future<void> release(QueuedJob job, Duration delay);

  /// Removes [job] from the queue for good.
  Future<void> delete(QueuedJob job);

  /// The number of jobs waiting on [queue].
  Future<int> size(String queue);

  /// How long the oldest job that is ready to run on [queue] has been
  /// waiting (`null` when none is waiting). Used by queue dashboards and
  /// auto-scaling (Laravel Horizon's "wait time").
  Future<Duration?> oldestWait(String queue);

  /// Removes every job of [queue] and returns how many there were.
  Future<int> clear(String queue);
}

/// A driver that wakes an idle worker as soon as a job is pushed, instead
/// of the worker sleeping `--sleep` between empty polls.
abstract interface class WakeableQueueDriver implements QueueDriver {
  /// Completes when a job may be ready on one of [queues], or after
  /// [maxWait] at the latest.
  Future<void> waitForWork(List<String> queues, Duration maxWait);

  /// Releases what [waitForWork] holds (a listening connection) once the
  /// worker stops.
  Future<void> stopWaiting();
}

/// A driver that reserves a popped job for [retryAfter] (`retry_after`)
/// and hands it to another worker once that passes, taking it for
/// abandoned: the database and Redis queues.
///
/// The worker [touch]es the reservation of a running job every half
/// [retryAfter], so a job that runs longer than [retryAfter] is not run a
/// second time beside itself.
abstract interface class ReservingQueueDriver implements QueueDriver {
  /// How long a reservation lasts before the job runs again elsewhere.
  Duration get retryAfter;

  /// Extends [job]'s reservation to [retryAfter] from now; does nothing
  /// once the job is gone or reserved again by another worker.
  Future<void> touch(QueuedJob job);
}

/// A [ReservingQueueDriver] that says how far it extended a reservation,
/// so a supervisor watching a running job (`daravel_horizon`) can follow
/// it: the database and Redis queues.
abstract interface class ExtendingQueueDriver implements ReservingQueueDriver {
  /// Extends [job]'s reservation as [touch] does and returns until when the
  /// driver now keeps it from other workers, with the guarantee of
  /// [QueuedJob.reservedUntil]; null when nothing changed: the reservation
  /// is no longer this job's (gone, or reserved again by another worker),
  /// or it already ends there (the end told before stands).
  Future<DateTime?> extend(QueuedJob job);
}

/// A job waiting in a queue, as a dashboard lists it
/// ([BrowsableQueueDriver]). Reading it reserves nothing.
///
/// The fields come from the stored payload, read leniently: a job pushed by
/// a Laravel app sharing the queue is listed too, with its PHP handler as
/// [jobName].
final class QueuedJobView {
  /// A waiting job [id] of [queue].
  const QueuedJobView({
    required this.id,
    required this.uuid,
    required this.jobName,
    required this.displayName,
    required this.queue,
    required this.tags,
    required this.pushedAt,
    required this.availableAt,
    required this.attempts,
    required this.payload,
  });

  /// The view of the stored [payload] JSON of job [id] on [queue].
  factory QueuedJobView.fromStored({
    required Object id,
    required String queue,
    required String payload,
    required int attempts,
    required DateTime availableAt,
  }) {
    Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } on FormatException {
      decoded = null;
    }
    final json = decoded is Map<String, Object?>
        ? decoded
        : const <String, Object?>{};
    final job = json['job'];
    final jobName = job is String ? job : '';
    final display = json['displayName'];
    final pushedAt = json['pushedAt'];
    final pushed = _shownMoment(pushedAt is num ? pushedAt : null);
    return QueuedJobView(
      id: id,
      uuid: json['uuid'] is String ? json['uuid']! as String : '',
      jobName: jobName,
      displayName: display is String ? display : jobName,
      queue: queue,
      tags: [
        for (final tag
            in json['tags'] is List<Object?>
                ? json['tags']! as List<Object?>
                : const <Object?>[])
          if (tag is String) tag,
      ],
      pushedAt: pushed > 0
          ? DateTime.fromMillisecondsSinceEpoch(pushed * 1000, isUtc: true)
          : null,
      availableAt: availableAt,
      attempts: attempts,
      payload: payload,
    );
  }

  /// The job's id in its queue (what [ReclaimableQueueDriver.reclaim]
  /// takes).
  final Object id;

  /// The dispatch's UUID (empty when the payload has none).
  final String uuid;

  /// The registered job name.
  final String jobName;

  /// The name shown in dashboards.
  final String displayName;

  /// The queue it waits on.
  final String queue;

  /// Its monitoring tags ([Job.tags]).
  final List<String> tags;

  /// When it was first pushed (UTC), when the payload says.
  final DateTime? pushedAt;

  /// When it may run (UTC); later than now for a delayed job.
  final DateTime availableAt;

  /// How many times it was reserved so far.
  final int attempts;

  /// The stored payload JSON, unchanged.
  final String payload;

  /// The view as JSON, for dashboards.
  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'uuid': uuid,
    'name': jobName,
    'displayName': displayName,
    'queue': queue,
    'tags': tags,
    'pushedAt': pushedAt?.toIso8601String(),
    'availableAt': availableAt.toIso8601String(),
    'attempts': attempts,
    'payload': payload,
  };
}

/// A driver whose waiting jobs can be listed without reserving them, for
/// queue dashboards (`daravel_horizon`'s pending and delayed lists).
abstract interface class BrowsableQueueDriver implements QueueDriver {
  /// Jobs of [queue] ready to run, in the order they would be popped,
  /// skipping [offset] and returning at most [limit].
  Future<List<QueuedJobView>> pending(
    String queue, {
    int limit = 50,
    int offset = 0,
  });

  /// Jobs of [queue] waiting for their delay, soonest first.
  Future<List<QueuedJobView>> delayed(
    String queue, {
    int limit = 50,
    int offset = 0,
  });
}

/// A driver that can hand a reserved job back at once, without waiting
/// for `retry_after`: for a supervisor that knows the job's worker is gone
/// (`daravel_horizon` after a worker isolate stops answering). The job's
/// attempts are kept, so `tries` still counts the lost attempt.
///
/// Only for a job whose worker is gone: a worker still running it would
/// run it a second time beside the next one.
abstract interface class ReclaimableQueueDriver implements QueueDriver {
  /// Makes the reserved job [jobId] of [queue] available again; returns
  /// whether it was reserved (false when it finished or was never there).
  Future<bool> reclaim(String queue, Object jobId);
}

/// A [ReclaimableQueueDriver] that hands a job back only while it is still
/// the reservation the gone worker held: `attempts` grows with every
/// reservation (as [OwnershipQueueDriver] relies on), so the job's
/// `attempts` must still be the ones that worker reported.
///
/// [reclaim] matches the id only. A job that left the worker just before
/// it was killed (released, or failed with tries left) and that another
/// worker reserved since would be taken from that worker, and a third
/// worker could then run it beside the second. `daravel_horizon` uses
/// [reclaimReservation] when the driver has it.
abstract interface class AttemptReclaimableQueueDriver
    implements ReclaimableQueueDriver {
  /// Makes the reserved job [jobId] of [queue] available again, as
  /// [reclaim] does, only while its `attempts` are [attempts] (those of the
  /// reservation the gone worker held, its [QueuedJob.attempts]). Returns
  /// whether it did: false when the job finished, was never there, is
  /// waiting, or was reserved again since.
  Future<bool> reclaimReservation(
    String queue,
    Object jobId, {
    required int attempts,
  });
}

/// An [AttemptReclaimableQueueDriver] whose jobs keep their id when they are
/// queued again, with their `attempts` starting anew: the Redis queue. There
/// a [QueuedJob.reservation] tells the reservation of the gone worker from a
/// later one with as many attempts. `daravel_horizon` passes it on.
abstract interface class ReservationReclaimableQueueDriver
    implements AttemptReclaimableQueueDriver {
  /// As [AttemptReclaimableQueueDriver.reclaimReservation], and only while it
  /// is [reservation] that the job is reserved by, when it is given.
  @override
  Future<bool> reclaimReservation(
    String queue,
    Object jobId, {
    required int attempts,
    String? reservation,
  });
}

/// A queue that knows which reservation of a job is current: `attempts`
/// grows with every reservation, so a worker that ran past `retry_after`
/// (and lost its job to another worker) can tell. The worker asks before
/// it records the job as failed, so a job another worker still runs is
/// never recorded, hooked (`failed()`) or announced (`JobFailed`) by the
/// worker that lost it.
abstract interface class OwnershipQueueDriver implements QueueDriver {
  /// Whether [job] is still the current reservation (no other worker
  /// reserved it since).
  Future<bool> owns(QueuedJob job);

  /// [QueueDriver.delete], answering whether it removed the job: false when
  /// another worker reserved it since (and nothing was removed).
  Future<bool> deleteOwned(QueuedJob job);
}

/// What became of a reservation ([ReservationQueueDriver.reservationOf]).
enum ReservationState {
  /// The job is reserved by the worker that asks.
  held,

  /// The reservation ran out, and no other worker has reserved the job since.
  ended,

  /// Another worker has reserved the job since: it runs, or ran, there.
  lost,

  /// The job is not in the queue any more: it is done, or was cleared.
  gone,
}

/// An [OwnershipQueueDriver] that tells a job another worker took from one
/// that is not there any more, such as after a `clear`: the database and
/// Redis queues. The unique lock of the first is the other worker's to give
/// back; that of the second is given back by the worker that ran it.
abstract interface class ReservationQueueDriver
    implements OwnershipQueueDriver {
  /// What became of the reservation [job] is.
  Future<ReservationState> reservationOf(QueuedJob job);
}

/// Thrown by [QueueDriver.push] of a queue that keeps a job under its uuid
/// (Redis) for one that is in the queue still, after an attempt. The worker
/// that ran it may be about to remove it: taken for queued, a failed job that
/// is retried between its record and its removal would be lost. Its record in
/// `failed_jobs` stays, for a retry later.
final class JobStillQueuedException extends DaravelException {
  /// The job [uuid] is still in [queue].
  JobStillQueuedException(this.uuid, this.queue)
    : super(
        'The job [$uuid] is still in the queue [$queue]: the worker that ran '
        'it has not removed it yet, or it runs again. Retry it once it has '
        'left the queue.',
      );

  /// The uuid of the job.
  final String uuid;

  /// The queue it is in.
  final String queue;
}

/// Thrown for a failed job of Laravel's that this application cannot give back
/// to it: only a queue in the `jobs` table is one that both work. Its record
/// in `failed_jobs` stays, for Laravel's own `queue:retry`.
final class ForeignJobException extends DaravelException {
  /// The job [uuid] of Laravel's failed on [connection].
  ForeignJobException(this.uuid, this.connection)
    : super(
        'The job [$uuid] is Laravel\'s, and the queue connection '
        '[$connection] is not one that both applications work. Retry it with '
        '`php artisan queue:retry $uuid`.',
      );

  /// The uuid of the job.
  final String uuid;

  /// The connection it failed on.
  final String connection;
}

/// Clamps a page request to sane values.
(int, int) _page(int limit, int offset) =>
    (limit < 0 ? 0 : limit, offset < 0 ? 0 : offset);

/// Completes the first of [wake] and [maxWait].
Future<void> _within(Future<void> wake, Duration maxWait) {
  final done = Completer<void>();
  final timer = Timer(maxWait, () {
    if (!done.isCompleted) {
      done.complete();
    }
  });
  unawaited(
    wake.then((_) {
      timer.cancel();
      if (!done.isCompleted) {
        done.complete();
      }
    }),
  );
  return done.future;
}

final class _MemoryEntry {
  _MemoryEntry(this.id, this.queue, this.payload, this.availableAt);

  final int id;
  final String queue;
  final JobPayload payload;
  int availableAt;
  int attempts = 0;
  bool reserved = false;
}

/// In-memory queue (scope `isolate`): tests, and a worker in the isolate
/// that dispatches (`QueueWorker` run beside the code that pushes). Every
/// isolate has its own, so `serve` refuses it with several isolates or
/// `--embed-queue`, whose worker runs in an isolate of its own.
final class MemoryQueue
    implements
        WakeableQueueDriver,
        BrowsableQueueDriver,
        AttemptReclaimableQueueDriver,
        ClearedLocksQueueDriver,
        NonDatabaseQueueDriver {
  /// A queue in this isolate's memory; [clock] is for tests.
  MemoryQueue({DateTime Function()? clock}) : _clock = clock ?? _utcNow;

  final DateTime Function() _clock;

  @override
  Future<void> Function(JobPayload payload)? onCleared;

  final List<_MemoryEntry> _entries = <_MemoryEntry>[];
  int _nextId = 0;

  @override
  String get name => 'memory';

  @override
  StateScope get scope => StateScope.isolate;

  int get _now => _clock().millisecondsSinceEpoch;

  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) async {
    final id = ++_nextId;
    _entries.add(
      _MemoryEntry(id, queue, payload, _now + (delay?.inMilliseconds ?? 0)),
    );
    _wake(queue);
    return id;
  }

  final Map<String, List<Completer<void>>> _waiting = {};

  void _wake(String queue) {
    for (final waiter in _waiting.remove(queue) ?? const <Completer<void>>[]) {
      if (!waiter.isCompleted) {
        waiter.complete();
      }
    }
  }

  @override
  Future<void> waitForWork(List<String> queues, Duration maxWait) {
    final waiter = Completer<void>();
    for (final queue in queues) {
      (_waiting[queue] ??= []).add(waiter);
    }
    return _within(waiter.future, maxWait).whenComplete(() {
      for (final queue in queues) {
        _waiting[queue]?.remove(waiter);
      }
    });
  }

  /// Ends every wait, whose timer would keep the process alive: a worker beside
  /// the one that stops looks for a job once more, and waits again.
  @override
  Future<void> stopWaiting() async => [..._waiting.keys].forEach(_wake);

  @override
  Future<QueuedJob?> pop(String queue) async {
    final now = _now;
    for (final entry in _entries) {
      if (entry.queue == queue && !entry.reserved && entry.availableAt <= now) {
        entry
          ..reserved = true
          ..attempts += 1;
        return QueuedJob(
          id: entry.id,
          queue: queue,
          payload: entry.payload,
          attempts: entry.attempts,
          raw: entry.payload.encode(),
        );
      }
    }
    return null;
  }

  @override
  Future<void> release(QueuedJob job, Duration delay) async {
    for (final entry in _entries) {
      if (entry.id == job.id) {
        entry
          ..reserved = false
          ..availableAt = _now + delay.inMilliseconds;
      }
    }
  }

  @override
  Future<void> delete(QueuedJob job) async =>
      _entries.removeWhere((e) => e.id == job.id);

  @override
  Future<int> size(String queue) async =>
      _entries.where((e) => e.queue == queue).length;

  @override
  Future<Duration?> oldestWait(String queue) async {
    final now = _now;
    int? oldest;
    for (final entry in _entries) {
      if (entry.queue == queue &&
          !entry.reserved &&
          entry.availableAt <= now &&
          (oldest == null || entry.availableAt < oldest)) {
        oldest = entry.availableAt;
      }
    }
    return oldest == null ? null : Duration(milliseconds: now - oldest);
  }

  @override
  Future<int> clear(String queue) async {
    final cleared = _entries.where((e) => e.queue == queue).toList();
    _entries.removeWhere((e) => e.queue == queue);
    for (final _MemoryEntry(:payload, :reserved) in cleared) {
      if (!reserved && payload.uniqueOwner != null) {
        await onCleared?.call(payload);
      }
    }
    return cleared.length;
  }

  @override
  Future<List<QueuedJobView>> pending(
    String queue, {
    int limit = 50,
    int offset = 0,
  }) async {
    final now = _now;
    // pop takes the first match in insertion order.
    return _views(
      _entries.where(
        (e) => e.queue == queue && !e.reserved && e.availableAt <= now,
      ),
      limit,
      offset,
    );
  }

  @override
  Future<List<QueuedJobView>> delayed(
    String queue, {
    int limit = 50,
    int offset = 0,
  }) async {
    final now = _now;
    final waiting = [
      for (final e in _entries)
        if (e.queue == queue && !e.reserved && e.availableAt > now) e,
    ]..sort((a, b) => a.availableAt.compareTo(b.availableAt));
    return _views(waiting, limit, offset);
  }

  List<QueuedJobView> _views(
    Iterable<_MemoryEntry> entries,
    int limit,
    int offset,
  ) {
    final (take, skip) = _page(limit, offset);
    return [
      for (final e in entries.skip(skip).take(take))
        QueuedJobView.fromStored(
          id: e.id,
          queue: e.queue,
          payload: e.payload.encode(),
          attempts: e.attempts,
          availableAt: DateTime.fromMillisecondsSinceEpoch(
            e.availableAt,
            isUtc: true,
          ),
        ),
    ];
  }

  @override
  Future<bool> reclaim(String queue, Object jobId) async =>
      _reclaim(queue, jobId, null);

  /// [reclaim], only while the entry's `attempts` are [attempts].
  @override
  Future<bool> reclaimReservation(
    String queue,
    Object jobId, {
    required int attempts,
  }) async => _reclaim(queue, jobId, attempts);

  bool _reclaim(String queue, Object jobId, int? attempts) {
    for (final entry in _entries) {
      if (entry.id == jobId &&
          entry.queue == queue &&
          entry.reserved &&
          (attempts == null || entry.attempts == attempts)) {
        entry.reserved = false;
        _wake(queue);
        return true;
      }
    }
    return false;
  }

  static DateTime _utcNow() => Clock.now().toUtc();
}

/// Laravel-compatible `jobs` table (scope `cluster`). Reservation is an
/// optimistic `UPDATE … WHERE reserved_at IS NULL` (or the stale
/// `reserved_at` read) that also compares the `attempts` read and, for a
/// waiting row, `available_at <= now`, so two workers never hold the same
/// reservation, and a row released since the read is not claimed with
/// stale attempts or before its delay. Laravel reads the row inside a
/// transaction with a row lock where the database has one (`SKIP LOCKED`
/// where supported); on SQLite the transaction alone serialises it.
final class DatabaseQueue
    implements
        WakeableQueueDriver,
        ExtendingQueueDriver,
        BrowsableQueueDriver,
        AttemptReclaimableQueueDriver,
        ClearedLocksQueueDriver,
        ReservationQueueDriver {
  /// A queue in the [table] (`jobs`) of [db], shared with Laravel's
  /// database queue.
  DatabaseQueue(
    this.db, {
    this.table = 'jobs',
    this.connection,
    this.retryAfter = const Duration(seconds: 90),
    this.onForeignJob,
    this.listenRetry = const Duration(seconds: 30),
    this.isKnownJob,
    this.logger,
    DateTime Function()? clock,
  }) : _clock = clock ?? _utcNow;

  /// Whether a job name is registered in this application (the job
  /// registry's `has`): a registered name is always a Daravel job, whatever
  /// its `data` holds ([isForeignPayload]).
  final bool Function(String jobName)? isKnownJob;

  /// Told once per job when a worker that ran past `retry_after` finds its
  /// job taken by another worker ([delete], [release]), and of a row that
  /// cannot be claimed ([pop]).
  final Logger? logger;

  @override
  Future<void> Function(JobPayload payload)? onCleared;

  /// The database holding the jobs.
  final DatabaseManager db;

  /// The jobs table.
  final String table;

  /// The connection of the table; the default one when null.
  final String? connection;

  /// Reserved jobs older than this are considered abandoned and re-queued.
  @override
  final Duration retryAfter;

  /// How long after a `LISTEN` that failed or dropped (PostgreSQL) the
  /// next wait listens again; one that has no answer for as long has failed.
  final Duration listenRetry;

  /// Called once per foreign job (pushed by a Laravel app sharing the
  /// `jobs` table) that this worker skipped; see [isForeignPayload].
  final void Function(String queue, Object id, String handler)? onForeignJob;
  final DateTime Function() _clock;

  /// Per queue: every row this worker could take with an id up to the
  /// cursor's was foreign when it last looked, so [pop] reads past them
  /// without fetching them again ([_Cursor]).
  final Map<String, _Cursor> _cursors = <String, _Cursor>{};

  /// Per queue, the highest foreign id reported through [onForeignJob]:
  /// ids grow, so a row read again after a cursor reset is not reported
  /// twice. Ids that are not integers are remembered in
  /// [_reportedForeign] (bounded, oldest first).
  final Map<String, int> _reportedThrough = <String, int>{};
  final Set<Object> _reportedForeign = <Object>{};
  static const int _maxReportedForeign = 1000;

  /// Rows read by the first query of a poll; doubled (four times) after
  /// each batch that held only foreign rows, up to [_maxPollBatch].
  static const int _pollBatch = 16;
  static const int _maxPollBatch = 1000;

  /// Selects per [pop] while looking past foreign rows.
  static const int _maxPolls = 8;

  /// The queues whose last [pop] ended after [_maxPolls], below its cursor or
  /// behind it, with rows left that it had not looked at.
  final Set<String> _unseen = {};

  /// Whether the last [pop] of [queue] found nothing among the foreign rows it
  /// read, and there are more: the next one goes on behind them. The queue may
  /// hold a job for this worker all the same.
  @internal
  bool hasUnseen(String queue) => _unseen.contains(queue);

  /// Slack for clocks of other processes that write `available_at` and
  /// `reserved_at` ([_Cursor.since]).
  static const int _clockSlack = 5;

  /// `attempts` is a `TINYINT UNSIGNED` in Laravel's `jobs` table (MySQL
  /// refuses 256); a row that reached it is failed, not reserved again.
  /// There `attempts` no longer grows, so it no longer tells two
  /// reservations of that row apart as the ownership token; the row is
  /// failed on its next reservation anyway.
  @internal
  static const int maxAttempts = 255;

  /// Whether [raw] was pushed by Laravel rather than Daravel.
  ///
  /// Not a JSON object, or a `job` that is not a string, is foreign. A `job`
  /// that [isKnownJob] knows is Daravel's, whatever its name and its `data`
  /// hold. Otherwise a name with a `\` or `@` (a PHP handler such as
  /// `Illuminate\Queue\CallQueuedHandler@call`), and a `data` with
  /// `commandName`, or a string `command` (Laravel's serialized command), is
  /// foreign: an unregistered Daravel job with a string `command` field is
  /// therefore skipped as foreign, never popped; register it to have it run.
  /// Any other row is Daravel's.
  static bool isForeignPayload(
    String raw, {
    bool Function(String jobName)? isKnownJob,
  }) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return true;
    }
    if (decoded is! Map<String, Object?>) {
      return true;
    }
    final job = decoded['job'];
    if (job is! String) {
      return true;
    }
    if (isKnownJob != null && isKnownJob(job)) {
      return false;
    }
    if (job.contains(r'\') || job.contains('@')) {
      return true;
    }
    final data = decoded['data'];
    return data is Map<String, Object?> &&
        (data.containsKey('commandName') || data['command'] is String);
  }

  bool _isForeign(String raw) => isForeignPayload(raw, isKnownJob: isKnownJob);

  @override
  String get name => 'database';

  @override
  StateScope get scope => StateScope.cluster;

  int get _now => _clock().millisecondsSinceEpoch ~/ 1000;

  /// The time by the clock of this queue, which its reservations count on.
  @internal
  DateTime get time => _clock();

  /// The `available_at` of a job that waits for [delay] from now.
  ///
  /// It counts whole seconds. A [delay] with part of a second (the rest of a
  /// rate limit window) ends at the next whole one, never before it: a job
  /// taken again before its window ends loses a try each time.
  int _availableAt(Duration delay) =>
      delay <= Duration.zero || delay == Duration(seconds: delay.inSeconds)
      ? _now + delay.inSeconds
      : (_clock().add(delay).microsecondsSinceEpoch /
                Duration.microsecondsPerSecond)
            .ceil();

  QueryBuilder _query() => db.table(table, connection: connection);

  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
    // Nobody has to await a dispatch: the transaction it is made in waits.
  }) => db.holdOpen(
    () async {
      final now = _now;
      final id = await _query().insertGetId(<String, Object?>{
        'queue': queue,
        'payload': payload.encode(),
        'attempts': 0,
        'reserved_at': null,
        'available_at': _availableAt(delay ?? Duration.zero),
        'created_at': now,
      });
      // Wakes idle workers on every machine (PostgreSQL; sent at commit when
      // pushed inside a transaction). Delayed jobs wait for their time.
      if (delay == null || delay <= Duration.zero) {
        await _wake(queue);
      }
      return id!;
    },
    connection: connection,
    isPart: true,
  );

  /// Tells the workers of [queue]. Also in cancelled work: the job is there,
  /// and a dispatch that threw now would be made again by its caller.
  Future<void> _wake(String queue) => CancellationToken.uncancellable(
    () => db.notify(_channel, queue, connection),
  );

  /// The notification channel of this jobs table.
  String get _channel => 'daravel_queue_$table';

  StreamSubscription<String>? _notifications;
  final Map<String, List<Completer<void>>> _waiting = {};

  /// False once the database answered that it has no notifications.
  bool _notifiable = true;

  /// Whether a subscription is being opened, for all waits together.
  bool _subscribing = false;

  /// The waits that hear when that has ended, whatever came of it. One that is
  /// over takes itself out: with a server that is silent for a day, each wait
  /// would leave a listener behind on the same future.
  final Set<Completer<void>> _untilSubscribed = {};

  /// The ends of all waits, which [stopWaiting] brings about: a timer that is
  /// left would keep the process alive.
  final Set<Completer<void>> _untilOver = {};

  /// Counts [stopWaiting]: what was being opened before the last is not used.
  int _stops = 0;

  /// Until when the subscription being opened may take.
  Timer? _listenDeadline;

  /// No `LISTEN` before this (wall clock): set after one failed or dropped.
  DateTime? _listenAfter;

  /// Waits for a `NOTIFY` from a push on PostgreSQL, through one connection
  /// kept until [stopWaiting]; other databases sleep [maxWait], as before.
  /// A `LISTEN` that cannot be opened (the database is down) or that drops
  /// is tried again after [listenRetry]; meanwhile the wait is a sleep.
  @override
  Future<void> waitForWork(List<String> queues, Duration maxWait) async {
    // From here on: the server may take long to answer, or never do so.
    final over = Completer<void>();
    _untilOver.add(over);
    final timer = Timer(maxWait, () {
      _untilOver.remove(over);
      over.complete();
    });
    final waiter = Completer<void>();
    final subscribed = Completer<void>();
    try {
      _untilSubscribed.add(subscribed);
      if (!_subscribing) {
        _subscribing = true;
        final stops = _stops;
        unawaited(
          _subscribe().whenComplete(() {
            if (stops == _stops) {
              _subscribed();
            }
          }),
        );
      }
      await Future.any([subscribed.future, over.future]);
      if (_notifications == null) {
        return await over.future;
      }
      for (final queue in queues) {
        (_waiting[queue] ??= []).add(waiter);
      }
      await Future.any([waiter.future, over.future]);
    } finally {
      timer.cancel();
      _untilOver.remove(over);
      _untilSubscribed.remove(subscribed);
      for (final queue in queues) {
        _waiting[queue]?.remove(waiter);
      }
    }
  }

  void _subscribed() {
    _subscribing = false;
    for (final wait in _untilSubscribed) {
      wait.complete();
    }
    _untilSubscribed.clear();
  }

  /// How long the server has to answer; it is asked again after
  /// [listenRetry].
  Duration get _listenPatience =>
      listenRetry > Duration.zero ? listenRetry : const Duration(seconds: 30);

  Future<void> _subscribe() async {
    final stops = _stops;
    final after = _listenAfter;
    if (_notifications != null ||
        !_notifiable ||
        (after != null && DateTime.now().isBefore(after))) {
      return;
    }
    // Not `Future.timeout`, whose timer [stopWaiting] could not cancel: it
    // would keep the process of a worker that has stopped alive.
    final tooLate = Completer<Never>()..future.ignore();
    final deadline = _listenDeadline = Timer(
      _listenPatience,
      () => tooLate.completeError(TimeoutException('No answer to a LISTEN')),
    );
    try {
      // One that comes later is not listened to, and so holds no connection.
      final stream = await Future.any([
        db.notifications(_channel, connection: connection),
        tooLate.future,
      ]);
      if (stops != _stops) {
        return; // Nobody waits any more, and nobody would close it.
      }
      if (stream == null) {
        _notifiable = false;
        return;
      }
      _notifications = stream.listen(
        (queue) {
          for (final waiter
              in _waiting.remove(queue) ?? const <Completer<void>>[]) {
            if (!waiter.isCompleted) {
              waiter.complete();
            }
          }
        },
        // A dropped connection: sleep and poll, and listen again later.
        onError: (Object _) => unawaited(_dropNotifications(retry: true)),
        onDone: () => unawaited(_dropNotifications(retry: true)),
      );
      _listenAfter = null;
    } on Object {
      if (stops == _stops) {
        _listenAfter = DateTime.now().add(listenRetry);
      }
    } finally {
      deadline.cancel();
    }
  }

  Future<void> _dropNotifications({bool retry = false}) async {
    if (retry) {
      _listenAfter = DateTime.now().add(listenRetry);
    }
    final cancelled = _notifications?.cancel();
    _notifications = null;
    await cancelled;
  }

  @override
  Future<void> stopWaiting() async {
    _stops++;
    _listenDeadline?.cancel();
    _subscribed();
    for (final over in _untilOver) {
      over.complete();
    }
    _untilOver.clear();
    _listenAfter = null;
    _notifiable = true;
    await _dropNotifications();
  }

  /// Claims the next available Daravel job of [queue].
  ///
  /// Jobs pushed by a Laravel app sharing the table are skipped without being
  /// touched (no `reserved_at`, no `attempts` change), so Laravel's workers
  /// still process them normally.
  ///
  /// Foreign rows are read past with a cursor per queue: every row this
  /// worker could take up to the cursor was foreign when it looked. Rows
  /// below it that become available later (a delayed job falling due, a
  /// job released by any worker, a reservation that went stale) are found
  /// by a second, narrow query ([_Cursor]), read page by page; the cursor
  /// starts over every `retryAfter` as a safety net. A queue without
  /// foreign rows never moves it.
  ///
  /// The narrow query trusts other processes' clocks to within
  /// [_clockSlack] (5 s) of this one's: a job below the cursor whose
  /// `available_at` a clock further behind wrote may wait for the safety
  /// net, at most `retryAfter`. The cursor needs integer ids (`jobs.id` is
  /// an auto-increment in Laravel's schema); with other ids every poll reads
  /// from the start, as before, and foreign rows can hide Daravel jobs
  /// behind them again.
  @override
  Future<QueuedJob?> pop(String queue) async {
    final now = _now;
    final stale = now - retryAfter.inSeconds;
    var cursor = _cursors[queue];
    // Not halfway: a worker that looks seldom would never see the rest.
    if (!_unseen.remove(queue) &&
        cursor != null &&
        now - cursor.since >= retryAfter.inSeconds) {
      _cursors.remove(queue);
      cursor = null;
    }
    if (cursor != null) {
      // Below the cursor: only what became available since it was set,
      // a page at a time, so foreign rows in that window hide nothing.
      cursor.began ??= now;
      for (var page = 1; ; page++) {
        final since = cursor.seen;
        final rows = await _available(queue, now, stale)
            .where('id', '>', cursor.below)
            .where('id', '<=', cursor.through)
            .where((QueryBuilder q) {
              if (since == null) {
                q
                    .where('available_at', '>', cursor!.since - _clockSlack)
                    .whereNull('reserved_at', not: true, boolean: 'OR');
              } else {
                q
                    .where('available_at', '>', since)
                    .orWhere('reserved_at', '>', since - retryAfter.inSeconds);
              }
            })
            .orderBy('id')
            .limit(_maxPollBatch)
            .get();
        final (job, _) = await _claimFirst(queue, rows, now);
        if (job != null) {
          return job;
        }
        if (rows.length < _maxPollBatch) {
          cursor.below = 0;
          if (cursor.began == now) {
            cursor
              ..seen = null
              ..began = null;
            break;
          }
          // It took several looks. Once more for what fell due meanwhile, in
          // the part that they had read by then.
          cursor
            ..seen = cursor.began
            ..began = now;
        } else {
          cursor.below = rows.last['id']!;
        }
        if (page == _maxPolls) {
          _unseen.add(queue);
          break;
        }
      }
    }
    var batch = _pollBatch;
    for (var poll = 0; poll < _maxPolls; poll++) {
      final after = _cursors[queue]?.through;
      final query = _available(queue, now, stale);
      if (after != null) {
        query.where('id', '>', after);
      }
      final rows = await query.orderBy('id').limit(batch).get();
      final (job, foreignThrough) = await _claimFirst(queue, rows, now);
      if (foreignThrough is int) {
        // Every row read up to it was foreign: the next poll starts past
        // it. Integer ids only (see above).
        (_cursors[queue] ??= _Cursor(now)).through = foreignThrough;
      }
      if (job != null) {
        return job;
      }
      if (rows.length < batch) {
        return null;
      }
      if (foreignThrough == rows.last['id']) {
        batch = math.min(batch * 4, _maxPollBatch);
        if (poll == _maxPolls - 1 && foreignThrough is int) {
          _unseen.add(queue);
        }
      }
    }
    return null;
  }

  /// The rows of [queue] a worker may take at [now]: waiting and due, or
  /// reserved before [stale].
  QueryBuilder _available(String queue, int now, int stale) =>
      _query().where('queue', queue).where((QueryBuilder q) {
        q
            .where((QueryBuilder available) {
              available
                  .whereNull('reserved_at')
                  .where('available_at', '<=', now);
            })
            .orWhere('reserved_at', '<=', stale);
      });

  /// Claims the first Daravel row of [rows] (in id order); returns it, and
  /// the id through which every row read was foreign (null when the first
  /// row was not).
  ///
  /// A row whose claim fails with an error is passed over (logged once), so
  /// one bad row does not hold the queue; a second failure in a row is not
  /// the row's and is thrown.
  Future<(QueuedJob?, Object?)> _claimFirst(
    String queue,
    List<Map<String, Object?>> rows,
    int now,
  ) async {
    Object? foreignThrough;
    var prefix = true;
    Object? failedBefore;
    for (final row in rows) {
      final id = row['id']!;
      final raw = row['payload']! as String;
      if (_isForeign(raw)) {
        _reportForeign(queue, id, raw);
        if (prefix) {
          foreignThrough = id;
        }
        continue;
      }
      prefix = false;
      final attempts = (row['attempts'] as num).toInt();
      final exhausted = attempts >= maxAttempts;
      final previousReserved = row['reserved_at'];
      final int claimed;
      try {
        // The claim compares what this worker read (#766): a row another
        // worker reserved, ran and released since then (`release` keeps
        // `attempts`, clears `reserved_at` and sets `available_at`) has
        // other `attempts` or, at [maxAttempts] where they no longer
        // grow, an `available_at` not due yet when released with a delay;
        // it is passed over as one taken first. A stale reservation read
        // must still be the same one: its `reserved_at`, and its
        // `attempts` for a worker whose clock is behind that reserved the
        // row again at that same second.
        claimed = await _query()
            .where('id', id)
            .where('attempts', attempts)
            .where((QueryBuilder q) {
              if (previousReserved == null) {
                q.whereNull('reserved_at').where('available_at', '<=', now);
              } else {
                q.where('reserved_at', previousReserved);
              }
            })
            .update(<String, Object?>{
              'reserved_at': now,
              if (!exhausted) 'attempts': attempts + 1,
            });
      } on QueryException catch (error) {
        if (failedBefore != null) {
          rethrow;
        }
        failedBefore = error;
        _warnOnce(
          id,
          'Job $id on queue [$queue] cannot be reserved and was passed '
          'over: $error',
        );
        continue;
      }
      if (claimed != 1) {
        continue; // Another worker took it first.
      }
      final current = exhausted ? attempts : attempts + 1;
      final JobPayload payload;
      try {
        payload = JobPayload.decode(raw);
      } on Object catch (error) {
        // A Daravel-shaped row that does not decode (a field of the wrong
        // type, a payload written by another release): the row is claimed
        // and would otherwise be re-reserved after retry_after and crash
        // the next worker too, for ever. The worker records it in
        // failed_jobs and then removes it; when the record fails, the row
        // stays and is tried again after retry_after.
        throw CorruptPayloadException(
          id: id,
          queue: queue,
          raw: raw,
          cause: error,
          remove: () =>
              _query().where('id', id).where('attempts', current).delete(),
        );
      }
      return (
        QueuedJob(
          id: id,
          queue: queue,
          payload: payload,
          attempts: current,
          raw: raw,
          reservedUntil: _reservedUntil(now),
          attemptsExhausted: exhausted,
        ),
        foreignThrough,
      );
    }
    return (null, foreignThrough);
  }

  /// When a job reserved at [reservedAt] (`reserved_at`, whole seconds)
  /// can first be popped again.
  ///
  /// With r = [reservedAt] and R = `retryAfter.inSeconds` (whole seconds:
  /// a `retry_after` of 2.5 s counts as 2), [pop] at m milliseconds takes
  /// the job iff r <= floor(m / 1000) - R, that is floor(m / 1000) >= r + R,
  /// that is m >= 1000 * (r + R) (floor(x) >= k iff x >= k for a whole k).
  /// So the job is never handed out before 1000 * (r + R) ms and may be at
  /// that moment: between R - 1 and R seconds after the pop that reserved
  /// it, depending on where in its second the pop fell.
  DateTime _reservedUntil(int reservedAt) =>
      DateTime.fromMillisecondsSinceEpoch(
        (reservedAt + retryAfter.inSeconds) * 1000,
        isUtc: true,
      );

  void _reportForeign(String queue, Object id, String raw) {
    if (id is int) {
      if (id <= (_reportedThrough[queue] ?? 0)) {
        return;
      }
      _reportedThrough[queue] = id;
    } else {
      if (!_reportedForeign.add(id)) {
        return;
      }
      if (_reportedForeign.length > _maxReportedForeign) {
        _reportedForeign.remove(_reportedForeign.first);
      }
    }
    String handler;
    try {
      final decoded = jsonDecode(raw);
      handler = decoded is Map<String, Object?> ? '${decoded['job']}' : '?';
    } on FormatException {
      handler = '?';
    }
    onForeignJob?.call(queue, id, handler);
  }

  /// Job ids already warned about ([_warnOnce]); bounded, oldest first.
  final Set<Object> _warned = <Object>{};

  void _warnOnce(Object id, String message) {
    if (!_warned.add(id)) {
      return;
    }
    if (_warned.length > _maxReportedForeign) {
      _warned.remove(_warned.first);
    }
    logger?.warning(message, <String, Object?>{'job_id': id});
  }

  /// The row of [job] while no other worker reserved it since: `attempts`
  /// grows with every reservation, so a row another worker reserved after
  /// this one ran past `retry_after` does not match. A waiting row whose
  /// `attempts` match (one `daravel_horizon` quarantines after a reclaim)
  /// does.
  QueryBuilder _unchanged(QueuedJob job) =>
      _query().where('id', job.id).where('attempts', job.attempts);

  /// [_unchanged], and still reserved: what a release puts back.
  QueryBuilder _owned(QueuedJob job) =>
      _unchanged(job).whereNotNull('reserved_at');

  void _notOwner(QueuedJob job, String action) => _warnOnce(
    job.id,
    'Job ${job.id} on queue [${job.queue}] ran past retry_after: another '
    'worker took it, so its $action did nothing. Raise retry_after above '
    'the longest job.',
  );

  /// Moves `reserved_at` to now while the row is still this reservation:
  /// `attempts` grows with every reservation, so a row another worker took
  /// meanwhile is left alone.
  @override
  Future<void> touch(QueuedJob job) => extend(job);

  /// [touch], and the new reservation's end: `reserved_at` becomes now in
  /// whole seconds, so the job is kept until exactly 1000 * (now + R) ms,
  /// as for a pop ([_reservedUntil]). Within the second it was reserved or
  /// last extended, MySQL counts the row as unchanged and this returns
  /// null: the reservation's end did not move.
  @override
  Future<DateTime?> extend(QueuedJob job) async {
    final now = _now;
    final updated = await _query()
        .where('id', job.id)
        .where('attempts', job.attempts)
        .whereNotNull('reserved_at')
        .update(<String, Object?>{'reserved_at': now});
    return updated == 1 ? _reservedUntil(now) : null;
  }

  /// Puts [job] back after [delay], while it is still this worker's
  /// reservation ([_owned]); otherwise it does nothing and warns once.
  /// Stricter than Laravel, whose `deleteAndRelease` checks only that the
  /// row exists.
  @override
  Future<void> release(QueuedJob job, Duration delay) =>
      _whileReserved(() async {
        final updated = await _owned(job).update(<String, Object?>{
          'reserved_at': null,
          'available_at': _availableAt(delay),
        });
        if (updated == 0) {
          _notOwner(job, 'release');
        }
      });

  /// Removes [job] while no other worker reserved it since ([_unchanged]);
  /// otherwise it does nothing and warns once. Stricter than Laravel, whose
  /// `deleteReserved` checks only that the row exists.
  @override
  Future<void> delete(QueuedJob job) async {
    await deleteOwned(job);
  }

  @override
  Future<bool> deleteOwned(QueuedJob job) async {
    var removed = false;
    await _whileReserved(() async {
      removed = await _unchanged(job).delete() > 0;
    });
    if (!removed) {
      _notOwner(job, 'delete');
    }
    return removed;
  }

  @override
  Future<bool> owns(QueuedJob job) => _unchanged(job).exists();

  @override
  Future<ReservationState> reservationOf(QueuedJob job) async {
    final row = await _query()
        .select(['attempts', 'reserved_at'])
        .where('id', job.id)
        .first();
    return switch (row) {
      null => .gone,
      {'attempts': final num attempts} when attempts > job.attempts => .lost,
      {'attempts': final num attempts} when attempts < job.attempts => .gone,
      {'reserved_at': null} => .ended,
      _ => .held,
    };
  }

  /// Runs [body] (the delete or release of a job this worker ran) again
  /// after a transient error (a deadlock, SQLite busy or locked), for at
  /// most half of [retryAfter] counted from the first attempt of [body].
  /// Before, one such error after the job ran left its row reserved, and the
  /// job ran a second time once [retryAfter] passed: a "completed 301 of
  /// 300" with no worker killed (Horizon `master_test` on Windows, SQLite
  /// busy on the DELETE).
  ///
  /// The bound counts from here, not from the reservation (a [QueuedJob]
  /// does not carry its reservation time, and a running job's heartbeat
  /// moves it): a job that ran for most of [retryAfter] may be retried past
  /// its reservation, when another worker may already have reserved it
  /// again. That job then runs again, as it would have without the retry;
  /// beyond the bound it may run again too. Both are the queue's
  /// at-least-once guarantee, as in Laravel: jobs must be idempotent.
  ///
  /// Not in a transaction: a deadlock there has ended all of it, so every
  /// other try would fail too. Who opened it runs it again.
  Future<void> _whileReserved(Future<void> Function() body) async {
    if (db.inTransactionOn(connection)) {
      return body();
    }
    final watch = Stopwatch()..start();
    final limit = retryAfter ~/ 2;
    var wait = DatabaseManager.retryBaseDelay;
    while (true) {
      try {
        await body();
        return;
      } on Object catch (error) {
        if (watch.elapsed + wait >= limit ||
            !await db.isRetryable(error, connection: connection)) {
          rethrow;
        }
      }
      await Future<void>.delayed(wait);
      wait = DatabaseManager.retryDelay(wait, _retryRandom);
    }
  }

  static final math.Random _retryRandom = math.Random();

  @override
  Future<int> size(String queue) => _query().where('queue', queue).count();

  /// Measured from `available_at` of unreserved ready rows (Laravel's
  /// columns), so jobs pushed by either runtime count.
  @override
  Future<Duration?> oldestWait(String queue) async {
    final now = _now;
    final oldest = await _query()
        .where('queue', queue)
        .whereNull('reserved_at')
        .where('available_at', '<=', now)
        .min('available_at');
    return oldest == null
        ? null
        : Duration(seconds: now - (oldest as num).toInt());
  }

  /// Deletes the rows that [queue] has now, as Laravel's; those that wait and
  /// may have a unique lock a page at a time ([onCleared]). The lock of a job
  /// that a worker has is given back by that worker, when it is done.
  ///
  /// A job pushed meanwhile stays: its lock was never looked at.
  @override
  Future<int> clear(String queue) async {
    final last = await _query().where('queue', queue).max('id');
    if (last == null) {
      return 0;
    }
    QueryBuilder rows() =>
        _query().where('queue', queue).where('id', '<=', last);
    if (onCleared == null) {
      return rows().delete();
    }
    var cleared = 0;
    do {
      // By ranges of ids: with a limit alone, each page would go through the
      // ordinary jobs before its first unique one again.
      Object? after;
      do {
        QueryBuilder range() =>
            after == null ? rows() : rows().where('id', '>', after);
        final end = (await range()
            .select(['id'])
            .orderBy('id')
            .offset(_maxPollBatch - 1)
            .first())?['id'];
        cleared += await _clearWaiting(
          end == null ? range() : range().where('id', '<=', end),
        );
        after = end;
      } while (after != null);
      final stale = _now - retryAfter.inSeconds;
      cleared += await rows()
          .where(
            (QueryBuilder q) => q
                .where('payload', 'not like', _uniquePayload)
                .orWhere('reserved_at', '>', stale),
          )
          .delete();
      // What a worker released in between waits again, with its lock. The rows
      // as they are now: in a transaction of the caller, MySQL would show the
      // ones that others have deleted since it began, for ever.
    } while (await rows().select(['id']).lockForUpdate().first() != null);
    return cleared;
  }

  /// Which payloads may name the owner of a unique lock, whoever wrote them
  /// and with whatever white space; the decoded one says whether it does.
  static const String _uniquePayload = '%"uniqueOwner"%';

  /// Deletes those of [rows] that wait and may have a unique lock, and gives
  /// those locks back; how many rows there were. They are held from the read
  /// on: no worker takes one, and no other clear deletes it, that this one
  /// gives the lock of back.
  Future<int> _clearWaiting(QueryBuilder rows) => db.transaction(
    () async {
      final stale = _now - retryAfter.inSeconds;
      final page = await rows
          .clone()
          .select(['id', 'payload'])
          .where('payload', 'like', _uniquePayload)
          .where(
            (QueryBuilder q) =>
                q.whereNull('reserved_at').orWhere('reserved_at', '<=', stale),
          )
          .orderBy('id')
          .lockForUpdate()
          .get();
      if (page.isEmpty) {
        return 0;
      }
      await _query().whereIn('id', [
        for (final row in page) row['id'],
      ]).delete();
      await db.afterCommitOn(connection, () async {
        for (final row in page) {
          await _giveBackLock(row['payload']! as String);
        }
      });
      return page.length;
    },
    connection: connection,
    attempts: 3,
  );

  Future<void> _giveBackLock(String raw) async {
    final JobPayload payload;
    try {
      payload = JobPayload.decode(raw);
    } on Object {
      return; // Another release's, or Laravel's.
    }
    if (payload.uniqueKey != null && payload.uniqueOwner != null) {
      await onCleared?.call(payload);
    }
  }

  /// Unreserved rows whose `available_at` has come, by `available_at` and
  /// then `id`. Rows pushed by Laravel are listed as well.
  @override
  Future<List<QueuedJobView>> pending(
    String queue, {
    int limit = 50,
    int offset = 0,
  }) => _browse(queue, limit, offset, due: true);

  /// Unreserved rows whose `available_at` is still ahead, soonest first.
  @override
  Future<List<QueuedJobView>> delayed(
    String queue, {
    int limit = 50,
    int offset = 0,
  }) => _browse(queue, limit, offset, due: false);

  Future<List<QueuedJobView>> _browse(
    String queue,
    int limit,
    int offset, {
    required bool due,
  }) async {
    final (take, skip) = _page(limit, offset);
    if (take == 0) {
      return const [];
    }
    final rows = await _query()
        .where('queue', queue)
        .whereNull('reserved_at')
        .where('available_at', due ? '<=' : '>', _now)
        .orderBy('available_at')
        .orderBy('id')
        .offset(skip)
        .limit(take)
        .get();
    return [
      for (final row in rows)
        QueuedJobView.fromStored(
          id: row['id']!,
          queue: queue,
          payload: row['payload']! as String,
          attempts: (row['attempts'] as num).toInt(),
          availableAt: DateTime.fromMillisecondsSinceEpoch(
            (row['available_at']! as num).toInt() * 1000,
            isUtc: true,
          ),
        ),
    ];
  }

  /// Clears `reserved_at` of the row and makes it available now, as a
  /// release without delay sets `available_at` (Laravel's meaning: when the
  /// job may run), so a [pop] past foreign rows finds it below its cursor;
  /// `attempts` stays.
  @override
  Future<bool> reclaim(String queue, Object jobId) => _reclaim(queue, jobId);

  /// [reclaim], only while the row's `attempts` are [attempts]: a row
  /// another worker reserved since (`attempts` + 1) is left alone. At 255
  /// `attempts` no longer grows ([maxAttempts]), so there a later
  /// reservation also matches; that row is failed at its next reservation
  /// anyway.
  @override
  Future<bool> reclaimReservation(
    String queue,
    Object jobId, {
    required int attempts,
  }) => _reclaim(queue, jobId, attempts: attempts);

  Future<bool> _reclaim(String queue, Object jobId, {int? attempts}) async {
    var rows = _query()
        .where('id', jobId)
        .where('queue', queue)
        .whereNotNull('reserved_at');
    if (attempts != null) {
      rows = rows.where('attempts', attempts);
    }
    final reclaimed = await rows.update(<String, Object?>{
      'reserved_at': null,
      'available_at': _now,
    });
    if (reclaimed > 0) {
      await _wake(queue);
    }
    return reclaimed > 0;
  }

  static DateTime _utcNow() => Clock.now().toUtc();
}

/// Runs jobs inline at push time (dev/test). [processor] is wired by the
/// queue manager.
final class SyncQueue implements NonDatabaseQueueDriver {
  /// A queue that runs each job as soon as it is pushed.
  SyncQueue();

  /// Processes a payload immediately; set by `QueueManager`.
  Future<void> Function(JobPayload payload, String queue)? processor;

  int _pushed = 0;

  @override
  String get name => 'sync';

  @override
  StateScope get scope => StateScope.isolate;

  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) async {
    final id = ++_pushed;
    final run = processor;
    if (run == null) {
      throw StateError('SyncQueue has no processor attached.');
    }
    // The job would run in work that was given up. Refused here, not failed:
    // like a query, it did not start.
    CancellationToken.current?.throwIfCancelled();
    final mark = WaitMark.enter(WaitKind.syncJob, payload.displayName);
    try {
      await run(payload, queue);
    } finally {
      mark?.leave();
    }
    return id;
  }

  @override
  Future<QueuedJob?> pop(String queue) async => null;

  @override
  Future<void> release(QueuedJob job, Duration delay) async {}

  @override
  Future<void> delete(QueuedJob job) async {}

  @override
  Future<int> size(String queue) async => 0;

  @override
  Future<Duration?> oldestWait(String queue) async => null;

  @override
  Future<int> clear(String queue) async => 0;
}

/// A row of `failed_jobs`.
final class FailedJob {
  /// A failed job, as stored in `failed_jobs`.
  const FailedJob({
    required this.id,
    required this.uuid,
    required this.connection,
    required this.queue,
    required this.payload,
    required this.exception,
    required this.failedAt,
  });

  /// The row id.
  final Object id;

  /// The job's UUID, used by `queue:retry`. Where the table has none for it, as
  /// Laravel's driver `database` of failed jobs leaves it, the row id, by which
  /// it is retried and forgotten too.
  final String uuid;

  /// The queue connection it ran on.
  final String connection;

  /// The queue it ran on.
  final String queue;

  /// The payload JSON, to retry it.
  final String payload;

  /// The exception and its trace.
  final String exception;

  /// When it failed.
  final DateTime failedAt;

  /// The failed job as JSON.
  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'uuid': uuid,
    'connection': connection,
    'queue': queue,
    'failed_at': failedAt.toIso8601String(),
    'exception': exception.split('\n').first,
  };
}

/// The uuid a failed job is recorded with: the payload's own, or a new one
/// when the payload has none to give. The payload may be the very one that
/// could not be decoded (the reason the job failed): not JSON (`{{{`),
/// JSON that is not an object (`[1, 2, 3]`), empty, or an object without a
/// text `uuid`. Each is still recorded, never lost.
String _failedJobUuid(String payload) {
  try {
    if (jsonDecode(payload) case {'uuid': final String uuid}
        when uuid.isNotEmpty) {
      return uuid;
    }
  } on FormatException {
    // Not JSON: the reason it failed.
  }
  return const Uuid().v4();
}

/// Storage for failed jobs (Laravel `FailedJobProviderInterface`).
abstract interface class FailedJobProvider {
  /// Records a failed job and returns its id.
  Future<Object> log({
    required String connection,
    required String queue,
    required String payload,
    required String exception,
  });

  /// Every failed job, newest first.
  Future<List<FailedJob>> all();

  /// The failed job [id] (a row id or UUID), or null. A text that is the UUID
  /// of one and the row id of another is the UUID.
  Future<FailedJob?> find(Object id);

  /// Deletes the failed job [id], the one [find] answers; returns whether it
  /// existed.
  Future<bool> forget(Object id);

  /// Deletes every failed job and returns how many there were.
  Future<int> flush();

  /// Deletes entries older than [olderThan]; returns the count.
  Future<int> prune(Duration olderThan);
}

/// A [FailedJobProvider] that can put a record in the place of an earlier one
/// in one step. Optional: with a provider that refuses a second record for a
/// uuid ([UniqueConstraintViolationException]) and cannot do this, the earlier
/// record of a job that fails again is deleted before the new one is written.
abstract interface class ReplacingFailedJobProvider
    implements FailedJobProvider {
  /// Deletes the failed job with the row id [id], when it is there still, and
  /// records one as [log] does; both or neither. Returns the new id.
  ///
  /// It must not delete the record of the same job under another id: that one
  /// is another worker's, and the call throws as [log] does.
  Future<Object> replace(
    Object id, {
    required String connection,
    required String queue,
    required String payload,
    required String exception,
  });
}

/// A [FailedJobProvider] that reads its failed jobs a page at a time, by
/// their integer row ids, so retrying all of them (`queue:retry all`,
/// Horizon's retry-all) never holds every payload at once. Optional, as
/// Laravel's `ids()` is (`method_exists`): a provider without it is read
/// with [FailedJobProvider.all].
abstract interface class FailedJobPages {
  /// The largest id now (of [queue] when given), or null when none.
  Future<int?> lastId({String? queue});

  /// Up to [limit] failed jobs (of [queue] when given) whose id is above
  /// [after] and at most [upTo], by id.
  Future<List<FailedJob>> page({
    required int after,
    required int upTo,
    int limit = 500,
    String? queue,
  });

  /// How many failed jobs (of [queue] when given) have an id above [after]
  /// and at most [upTo].
  Future<int> countBetween({
    required int after,
    required int upTo,
    String? queue,
  });
}

/// In-memory failed job list (sync/memory connections, tests).
final class MemoryFailedJobProvider
    implements ReplacingFailedJobProvider, FailedJobPages {
  final List<FailedJob> _jobs = <FailedJob>[];
  int _nextId = 0;

  Iterable<FailedJob> _between(int after, int upTo, String? queue) =>
      _jobs.where((job) {
        final id = job.id as int;
        return id > after &&
            id <= upTo &&
            (queue == null || job.queue == queue);
      });

  @override
  Future<int?> lastId({String? queue}) async {
    int? last;
    for (final job in _jobs) {
      if (queue == null || job.queue == queue) {
        last = job.id as int;
      }
    }
    return last;
  }

  @override
  Future<List<FailedJob>> page({
    required int after,
    required int upTo,
    int limit = 500,
    String? queue,
  }) async => _between(after, upTo, queue).take(limit).toList();

  @override
  Future<int> countBetween({
    required int after,
    required int upTo,
    String? queue,
  }) async => _between(after, upTo, queue).length;

  @override
  Future<Object> log({
    required String connection,
    required String queue,
    required String payload,
    required String exception,
  }) async {
    final id = ++_nextId;
    _jobs.add(
      FailedJob(
        id: id,
        uuid: _failedJobUuid(payload),
        connection: connection,
        queue: queue,
        payload: payload,
        exception: exception,
        failedAt: Clock.now().toUtc(),
      ),
    );
    return id;
  }

  @override
  Future<Object> replace(
    Object id, {
    required String connection,
    required String queue,
    required String payload,
    required String exception,
  }) {
    _jobs.removeWhere((job) => job.id == id);
    return log(
      connection: connection,
      queue: queue,
      payload: payload,
      exception: exception,
    );
  }

  @override
  Future<List<FailedJob>> all() async => List<FailedJob>.unmodifiable(_jobs);

  @override
  Future<FailedJob?> find(Object id) async =>
      _jobs.where((job) => job.uuid == id).firstOrNull ??
      _jobs.where((job) => '${job.id}' == '$id').firstOrNull;

  @override
  Future<bool> forget(Object id) async => _jobs.remove(await find(id));

  @override
  Future<int> flush() async {
    final count = _jobs.length;
    _jobs.clear();
    return count;
  }

  @override
  Future<int> prune(Duration olderThan) async {
    final cutoff = Clock.now().toUtc().subtract(olderThan);
    final before = _jobs.length;
    _jobs.removeWhere((j) => j.failedAt.isBefore(cutoff));
    return before - _jobs.length;
  }
}

/// Laravel-compatible `failed_jobs` table.
final class DatabaseFailedJobProvider
    implements ReplacingFailedJobProvider, FailedJobPages {
  /// Failed jobs in the [table] (`failed_jobs`) of [db]; [prune] deletes
  /// [pruneChunkSize] rows at a time.
  DatabaseFailedJobProvider(
    this.db, {
    this.table = 'failed_jobs',
    this.connection,
    this.pruneChunkSize = 1000,
  }) {
    _checkChunkSize(pruneChunkSize);
  }

  /// The database holding the failed jobs.
  final DatabaseManager db;

  /// The failed jobs table.
  final String table;

  /// The connection of the table; the default one when null.
  final String? connection;

  /// How many rows each `DELETE` of [prune] removes at most (Laravel's
  /// `limit(1000)`), from 1 to 10000; any other value throws an
  /// [ArgumentError].
  final int pruneChunkSize;

  QueryBuilder _query() => db.table(table, connection: connection);

  @override
  Future<Object> log({
    required String connection,
    required String queue,
    required String payload,
    required String exception,
  }) async {
    final id = await _query().insertGetId(<String, Object?>{
      'uuid': _failedJobUuid(payload),
      'connection': connection,
      'queue': queue,
      'payload': payload,
      'exception': exception,
      'failed_at': Clock.now().toUtc(),
    });
    return id!;
  }

  /// In one transaction.
  @override
  Future<Object> replace(
    Object id, {
    required String connection,
    required String queue,
    required String payload,
    required String exception,
  }) => db.transaction(
    () async {
      await _query().where('id', id).delete();
      return log(
        connection: connection,
        queue: queue,
        payload: payload,
        exception: exception,
      );
    },
    connection: this.connection,
    attempts: 3,
  );

  @override
  Future<List<FailedJob>> all() async =>
      (await _query().orderBy('id', 'desc').get()).map(_fromRow).toList();

  QueryBuilder _between(int after, int upTo, String? queue) {
    final query = _query().where('id', '>', after).where('id', '<=', upTo);
    if (queue != null) {
      query.where('queue', queue);
    }
    return query;
  }

  @override
  Future<int?> lastId({String? queue}) async {
    final query = _query();
    if (queue != null) {
      query.where('queue', queue);
    }
    return switch (await query.max('id')) {
      null => null,
      final num id => id.toInt(),
      final Object id => int.parse('$id'),
    };
  }

  @override
  Future<List<FailedJob>> page({
    required int after,
    required int upTo,
    int limit = 500,
    String? queue,
  }) async => (await _between(
    after,
    upTo,
    queue,
  ).orderBy('id').limit(limit).get()).map(_fromRow).toList();

  @override
  Future<int> countBetween({
    required int after,
    required int upTo,
    String? queue,
  }) => _between(after, upTo, queue).count();

  @override
  Future<FailedJob?> find(Object id) async => switch (await _named(id)) {
    final row? => _fromRow(row),
    null => null,
  };

  /// What a text names is deleted by its row id: two that forget one record
  /// at once do not reach the record that has this text as its row id.
  @override
  Future<bool> forget(Object id) async {
    final rowId = id is int ? id : (await _named(id))?['id'];
    return rowId != null && await _query().where('id', rowId).delete() > 0;
  }

  /// The row of the failed job that [id] names: an `int` is a row id. A text
  /// is a `uuid` (Laravel's `DatabaseUuidFailedJobProvider` looks up only
  /// that), or else a row id when an `int` writes it back exactly (`'12'`;
  /// not `'012'`, `'+12'`, `' 12'` or a value past 64 bits). Any other value
  /// is never compared with the integer `id` column, where a database would
  /// reject it or read its leading digits.
  ///
  /// One query for both, so that they are of the same moment.
  Future<Map<String, Object?>?> _named(Object id) async {
    final rowId = _failedJobRowId(id);
    if (id is int) {
      return _query().where('id', rowId).first();
    }
    final query = _query().where('uuid', '$id');
    if (rowId == null) {
      return query.first();
    }
    final rows = await query.orWhere('id', rowId).get();
    // One with another id is here for its uuid.
    return rows.where((row) => row['id'] != rowId).firstOrNull ??
        rows.firstOrNull;
  }

  @override
  Future<int> flush() => _query().delete();

  /// Deletes the failed jobs whose `failed_at` is before now (`Clock`)
  /// less [olderThan], [pruneChunkSize] rows at a time, as Laravel's
  /// `DatabaseUuidFailedJobProvider::prune`; returns how many there were.
  @override
  Future<int> prune(Duration olderThan) {
    final before = Clock.now().toUtc().subtract(olderThan);
    return _deleteInChunks(
      () => _query().where('failed_at', '<', before),
      pruneChunkSize,
    );
  }

  static FailedJob _fromRow(Map<String, Object?> row) => FailedJob(
    id: row['id']!,
    uuid: row['uuid'] as String? ?? '${row['id']}',
    connection: row['connection'] as String,
    queue: row['queue'] as String,
    payload: row['payload'] as String,
    exception: row['exception'] as String,
    failedAt: _parse(row['failed_at']) ?? Clock.now().toUtc(),
  );

  // Text without a zone (MySQL's `Y-m-d H:i:s`) is UTC, as written.
  static DateTime? _parse(Object? value) => switch (value) {
    DateTime() => value.toUtc(),
    _ => parseDateTime(value)?.toUtc(),
  };
}

/// Laravel's `job_batches` table (`DatabaseBatchRepository`), for pruning:
/// `dartisan queue:prune-batches` calls [prune], [pruneUnfinished] and
/// [pruneCancelled], with the columns and comparisons of Laravel's methods
/// of those names. The timestamps are Unix seconds, as Laravel writes
/// them. Daravel does not dispatch batches itself; the table is kept so a
/// database can be shared with, or taken over from, a Laravel application.
///
/// The application's container holds one on the default connection
/// (`App.make<DatabaseBatchRepository>()`); bind another for a different
/// table or connection.
final class DatabaseBatchRepository {
  /// The batches in the [table] (`job_batches`) of [db], deleted
  /// [pruneChunkSize] rows at a time.
  DatabaseBatchRepository(
    this.db, {
    this.table = 'job_batches',
    this.connection,
    this.pruneChunkSize = 1000,
  }) {
    _checkChunkSize(pruneChunkSize);
  }

  /// The database holding the batches.
  final DatabaseManager db;

  /// The batches table.
  final String table;

  /// The connection of the table; the default one when null.
  final String? connection;

  /// How many rows each `DELETE` of a prune removes at most (Laravel's
  /// `limit(1000)`), from 1 to 10000; any other value throws an
  /// [ArgumentError].
  final int pruneChunkSize;

  QueryBuilder _query() => db.table(table, connection: connection);

  /// Deletes the finished batches whose `finished_at` is before [before];
  /// returns how many there were.
  Future<int> prune(DateTime before) {
    final seconds = _unixSeconds(before);
    return _deleteInChunks(
      () => _query()
          .whereNotNull('finished_at')
          .where('finished_at', '<', seconds),
      pruneChunkSize,
    );
  }

  /// Deletes the unfinished batches (no `finished_at`, cancelled ones
  /// included) created before [before]; returns how many there were.
  Future<int> pruneUnfinished(DateTime before) {
    final seconds = _unixSeconds(before);
    return _deleteInChunks(
      () => _query().whereNull('finished_at').where('created_at', '<', seconds),
      pruneChunkSize,
    );
  }

  /// Deletes the cancelled batches (`cancelled_at` set, finished or not)
  /// created before [before]: Laravel compares `created_at`, not
  /// `cancelled_at`. Returns how many there were.
  Future<int> pruneCancelled(DateTime before) {
    final seconds = _unixSeconds(before);
    return _deleteInChunks(
      () => _query()
          .whereNotNull('cancelled_at')
          .where('created_at', '<', seconds),
      pruneChunkSize,
    );
  }

  /// `$before->getTimestamp()`: whole seconds, rounded down.
  static int _unixSeconds(DateTime before) =>
      (before.microsecondsSinceEpoch / Duration.microsecondsPerSecond).floor();
}

/// The largest `pruneChunkSize`: each chunk binds that many ids, and
/// SQLite refuses a statement with more than 32766 bindings, PostgreSQL
/// and MySQL one with more than 65535.
const int _maxPruneChunkSize = 10000;

void _checkChunkSize(int size) {
  if (size < 1 || size > _maxPruneChunkSize) {
    throw ArgumentError.value(
      size,
      'pruneChunkSize',
      'must be from 1 to $_maxPruneChunkSize',
    );
  }
}

/// Deletes the rows of [query] [chunkSize] at a time, as Laravel's prune
/// methods loop over `limit(1000)->delete()` until one deletes nothing, so
/// a large table is never held under one long lock. Each round reads the
/// `id` of up to [chunkSize] matching rows and deletes those that still
/// match, in a statement of its own. Returns how many rows were deleted.
Future<int> _deleteInChunks(
  QueryBuilder Function() query,
  int chunkSize,
) async {
  var total = 0;
  while (true) {
    final ids = await query().limit(chunkSize).pluck('id') as List<Object?>;
    if (ids.isEmpty) {
      return total;
    }
    final deleted = await query().whereIn('id', ids).delete();
    if (deleted == 0) {
      return total;
    }
    total += deleted;
  }
}

/// Creates `jobs`, `job_batches` and `failed_jobs` with Laravel 11's schema
/// and migration name. Those that are there are kept: up to Laravel 10 its
/// migrations of them have other names. A `failed_jobs` of Laravel 7 or older
/// has no `uuid`; `migrate` then prints the statement that adds it.
final class CreateJobsTable extends Migration implements KeepsTables {
  /// The migration creating `jobs` and `failed_jobs`, as Laravel's.
  const CreateJobsTable();

  @override
  String get name => '0001_01_01_000002_create_jobs_table';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.createIfNotExists('jobs', _defineJobs);
    await schema.createIfNotExists('job_batches', (table) {
      table.string('id').primary();
      table.string('name');
      table.integer('total_jobs');
      table.integer('pending_jobs');
      table.integer('failed_jobs');
      table.longText('failed_job_ids');
      table.mediumText('options').nullable();
      table.integer('cancelled_at').nullable();
      table.integer('created_at');
      table.integer('finished_at').nullable();
    });
    await schema.createIfNotExists('failed_jobs', _defineFailedJobs);
  }

  static void _defineJobs(Blueprint table) {
    table.id();
    table.string('queue').index();
    table.longText('payload');
    table.tinyInteger('attempts').unsigned();
    table.unsignedInteger('reserved_at').nullable();
    table.unsignedInteger('available_at');
    table.unsignedInteger('created_at');
  }

  static void _defineFailedJobs(Blueprint table) {
    table.id();
    table.string('uuid').unique();
    table.text('connection');
    table.text('queue');
    table.longText('payload');
    table.longText('exception');
    table.timestamp('failed_at').useCurrent();
  }

  /// Of `job_batches` only what [DatabaseBatchRepository] goes by.
  @internal
  @override
  Future<List<String>> lacking(SchemaBuilder schema) async => [
    ...await schema.lacking('jobs', _defineJobs),
    ...await schema.lacking('job_batches', (table) {
      table.integer('cancelled_at').nullable();
      table.integer('created_at');
      table.integer('finished_at').nullable();
    }),
    ...await schema.lacking('failed_jobs', _defineFailedJobs),
  ];

  /// Drops those without rows that no migration of Laravel's is recorded to
  /// have made: [up] keeps the ones it finds. Its migration of `jobs` makes all
  /// three since Laravel 11.
  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropUnlessFilled('failed_jobs', by: name, madeWith: 'jobs');
    await schema.dropUnlessFilled('job_batches', by: name, madeWith: 'jobs');
    await schema.dropUnlessFilled('jobs', by: name);
  }
}

/// Where [DatabaseQueue.pop] resumes on a queue with foreign rows: every
/// row a worker could take with an id up to [through] was foreign when it
/// last looked. A row below it becomes available later only by a delayed
/// `available_at` falling due, a release (which sets `available_at` to the
/// time of the release or later) or a reservation going stale, so a narrow
/// query for `available_at` after [since] (less a slack for other
/// processes' clocks) or a stale `reserved_at` finds it. Pushes always get
/// ids above [through].
final class _Cursor {
  _Cursor(this.since);

  /// When the cursor was first set (seconds, the queue's clock).
  final int since;

  /// The id through which the rows read were foreign.
  Object through = 0;

  /// Where the look at what became available below [through] goes on: the last
  /// one ended among foreign rows. From the start when 0.
  Object below = 0;

  /// When that look began (seconds, the queue's clock); null when none is
  /// under way.
  int? began;

  /// What that look asks for became available after this moment, which another
  /// one has read already; null for all since the cursor was set.
  int? seen;
}

/// [id] as a row id of `failed_jobs`: an `int`, or a string an `int`
/// writes back exactly (no sign, no leading zero, no space, within 64
/// bits); otherwise null.
int? _failedJobRowId(Object id) => switch (id) {
  final int value => value,
  final String text => switch (int.tryParse(text)) {
    final int value when value >= 0 && '$value' == text => value,
    _ => null,
  },
  _ => null,
};
