import 'dart:convert';

import 'package:meta/meta.dart';

import '../database/query_executor.dart';
import 'drivers.dart';

/// The record of one failure in `failed_jobs`, as a worker and the master of
/// `daravel_horizon` write it.
@internal
final class FailureRecord {
  /// The failure of [payload] in [_provider]. A job that has not [ran] since
  /// an earlier record of it keeps the reason of that one.
  const FailureRecord(
    this._provider, {
    required this.connection,
    required this.queue,
    required this.payload,
    required this.exception,
    this.ran = true,
  });

  final FailedJobProvider _provider;

  /// The connection of the queue.
  final String connection;

  /// The queue the job failed on.
  final String queue;

  /// The job, as it was stored.
  final String payload;

  /// The error and its trace.
  final String exception;

  /// Whether the job ran, and [exception] is of that run.
  final bool ran;

  /// Records it; the id. Throws a [UniqueConstraintViolationException] when
  /// there is a record of the job already.
  Future<Object> log() => _provider.log(
    connection: connection,
    queue: queue,
    payload: payload,
    exception: exception,
  );

  /// The record there is of the job, or null.
  ///
  /// It is left when a worker died after it recorded the job and before it
  /// removed it, or whoever retried the job before it deleted the record.
  /// Refused for that one, the job would come back each time its reservation
  /// ends, for ever.
  Future<FailedJob?> earlier() async {
    Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } on FormatException {
      return null;
    }
    if (decoded case {'uuid': final String uuid}) {
      final found = await _provider.find(uuid);
      return found?.uuid == uuid ? found : null;
    }
    return null;
  }

  /// Records it in the place of [earlier]; the id of the record.
  ///
  /// In one step where the provider can: between two, a worker of 1.32 could
  /// remove the job because [earlier] is there, and nothing would be left of
  /// it if this process died. Those of this version remove it for a record of
  /// their own only.
  ///
  /// A new record also when only the reason of [earlier] is kept: whoever
  /// wrote that one takes it back by its id when it had lost the job, and a
  /// retry deletes it by its id once it has pushed the job.
  Future<Object> insteadOf(FailedJob earlier) async {
    final provider = _provider;
    final reason = ran ? exception : earlier.exception;
    if (provider is ReplacingFailedJobProvider) {
      return provider.replace(
        earlier.id,
        connection: connection,
        queue: queue,
        payload: payload,
        exception: reason,
      );
    }
    await provider.forget(earlier.id);
    return provider.log(
      connection: connection,
      queue: queue,
      payload: payload,
      exception: reason,
    );
  }

  /// [log], or [insteadOf] the record there is; the id. Null, with nothing
  /// recorded, when there is one and [owned] says that the job is another
  /// worker's by now.
  Future<Object?> write({Future<bool> Function()? owned}) async {
    for (var round = 1; ; round++) {
      try {
        return await log();
      } on UniqueConstraintViolationException {
        // Before the question: read after it, this may be what a worker that
        // took the job meanwhile has recorded, and removed the job for.
        final found = await earlier();
        if (owned != null && !await owned()) {
          return null;
        }
        if (found == null) {
          if (round == _rounds) {
            rethrow;
          }
          continue; // It went meanwhile.
        }
        try {
          return await insteadOf(found);
        } on UniqueConstraintViolationException {
          if (round == _rounds) {
            rethrow;
          }
        }
      }
    }
  }

  static const int _rounds = 3;

  /// Deletes the record [id], which [write] gave, when the job turned out to
  /// be another worker's, or gone, as it was to be removed: this failure is
  /// not the end of it. False when it stays, because [last]: the next
  /// reservation of the job ends it without running it ([exceedsTries]), for
  /// the reason that stands here. A worker of 1.32 counts on this very record
  /// then; those of this version write one of their own ([insteadOf]).
  Future<bool> takeBack(Object id, {required bool last}) async =>
      !last && await _provider.forget(id);

  /// Whether a job that is reserved for the time number [attempts] at [now]
  /// fails without running: past `retryUntil`, or more often than [maxTries]
  /// (0: any number) allows.
  static bool exceedsTries(
    JobPayload payload,
    int attempts,
    int maxTries,
    DateTime now,
  ) => switch (payload.retryUntil) {
    final int retryUntil => now.millisecondsSinceEpoch ~/ 1000 > retryUntil,
    null => maxTries > 0 && attempts > maxTries,
  };
}
