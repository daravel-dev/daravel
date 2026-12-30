import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:meta/meta.dart';

/// Commands to a running Horizon from another process (`horizon:pause`,
/// `horizon:continue`, `horizon:terminate`), through the cache store the
/// queue's `queue:restart` signal uses (`QueueManager.signalStore`). The
/// master reads the last command every second, and the ones before it when
/// it is a new one; each command carries the moment it was sent, so it runs
/// once.
abstract final class HorizonSignals {
  /// The key of Horizon [name] (`HORIZON_NAME`, `horizon` by default).
  static String key(String name) => 'horizon:$name:command';

  /// The key of the last commands sent to Horizon [name], oldest first:
  /// those sent between two readings, of which [key] has only the last.
  static String _recentKey(String name) => 'horizon:$name:commands';

  /// How many commands [_recentKey] keeps, and for how long: far more than
  /// come between two readings.
  static const int _recentCommands = 50;
  static const Duration _recentTtl = Duration(minutes: 5);

  /// The key of the mark on job [uuid]: its worker was killed past a
  /// timeout the job fails on. Not per Horizon: whichever worker reserves
  /// the job next, of any Horizon sharing the store, fails it.
  static String timedOutKey(String uuid) => 'horizon:timed-out:$uuid';

  /// Marks job [uuid], killed on [attempt] past [limit], to fail on its
  /// next reservation, for [ttl]. The master writes it, before it makes
  /// the job available again, so no reservation comes in between.
  static Future<void> markTimedOut(
    CacheRepository store,
    String uuid, {
    required int attempt,
    required Duration? limit,
    required Duration ttl,
  }) => store.store.put(
    timedOutKey(uuid),
    '$attempt|${limit?.inMilliseconds ?? ''}',
    ttl: ttl,
  );

  /// Removes the mark on job [uuid] (the job was no longer reserved, or
  /// was reserved again by another worker, so there is nothing to fail).
  static Future<bool> unmarkTimedOut(CacheRepository store, String uuid) =>
      store.store.forget(timedOutKey(uuid));

  /// The error to fail [job] with, when it is marked and was reserved after
  /// the attempt that timed out, or null. A mark of a later attempt than
  /// [job]'s (an older reservation, reported late) does not fail it.
  ///
  /// The mark stays: the worker removes it ([unmarkTimedOut]) once the job
  /// has failed, so a worker that dies before that leaves the job marked,
  /// and the next reservation fails it.
  static Future<TimeoutExceededException?> timedOutError(
    CacheRepository store,
    QueuedJob job,
  ) async {
    final uuid = job.payload.uuid;
    final value = await store.store.get(timedOutKey(uuid));
    if (value is! String) {
      return null;
    }
    final bar = value.indexOf('|');
    final attempt = int.tryParse(bar < 0 ? value : value.substring(0, bar));
    if (attempt == null || job.attempts <= attempt) {
      return null;
    }
    final ms = bar < 0 ? null : int.tryParse(value.substring(bar + 1));
    return TimeoutExceededException(
      job.payload.displayName,
      ms == null ? null : Duration(milliseconds: ms),
    );
  }

  /// Sends [command] (`pause`, `continue` or `terminate`) to Horizon
  /// [name]; false without a signal store.
  static Future<bool> send(
    CacheRepository? store,
    String name,
    String command,
  ) async {
    if (store == null) {
      return false;
    }
    Future<void> write({required bool alone}) async {
      final recent = alone
          ? const <(String, int)>[]
          : await _recent(store, name);
      // Later than the one before it, also when that one came from a
      // machine whose clock is ahead: the master takes only later ones. A
      // command line of another version writes that one under [key] alone.
      final before = [
        if (recent.isNotEmpty) recent.last.$2,
        if (!alone) ?(await read(store, name))?.$2,
      ];
      final at = before.fold(
        DateTime.now().microsecondsSinceEpoch,
        (at, last) => max(at, last + 1),
      );
      final from = max(0, recent.length + 1 - _recentCommands);
      // Strings, which every cache store keeps as they are.
      if (!alone) {
        await store.store.put(
          _recentKey(name),
          jsonEncode([
            for (final (command, at) in [...recent, (command, at)].skip(from))
              [command, at],
          ]),
          ttl: _recentTtl,
        );
      }
      // Last: the master looks at the others once this one is new.
      try {
        await store.store.forever(key(name), '$command|$at');
      } on Object {
        // The sender hears that it failed: the next command must not bring
        // this one along.
        if (!alone) {
          await store.store.put(
            _recentKey(name),
            jsonEncode([
              for (final (command, at) in recent) [command, at],
            ]),
            ttl: _recentTtl,
          );
        }
        rethrow;
      }
    }

    var locked = false;
    var written = false;
    try {
      await store
          .lock('horizon:$name:commands:lock', ttl: const Duration(seconds: 10))
          .block(const Duration(seconds: 3), () async {
            locked = true;
            await write(alone: false);
            written = true;
          });
    } on Object {
      if (locked) {
        // Written, and only the lock was not given back (it ends by
        // itself): once more would do the command twice.
        if (written) {
          return true;
        }
        rethrow;
      }
      // No lock (another command line was killed while it held it, a store
      // without a table for locks): rather a command that the next one can
      // hide than none. A store that is down fails this one too.
      await write(alone: true);
    }
    return true;
  }

  /// The commands sent to Horizon [name] later than [after] (the moment of
  /// one, as [read] gives it), oldest first.
  @internal
  static Future<List<(String, int)>> readSince(
    CacheRepository? store,
    String name,
    int after,
  ) async {
    final last = await read(store, name);
    if (store == null || last == null || last.$2 <= after) {
      return const [];
    }
    return [
      for (final signal in await _recent(store, name))
        if (signal.$2 > after && signal.$2 < last.$2) signal,
      last,
    ];
  }

  /// What [_recentKey] holds; empty when it cannot be read as commands.
  static Future<List<(String, int)>> _recent(
    CacheRepository store,
    String name,
  ) async {
    final raw = await store.store.get(_recentKey(name));
    if (raw is! String) {
      return const [];
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return const [];
    }
    return [
      if (decoded is List<Object?>)
        for (final entry in decoded)
          if (entry case [final String command, final int at]) (command, at),
    ];
  }

  /// The last command sent to Horizon [name] and when, or null.
  static Future<(String, int)?> read(
    CacheRepository? store,
    String name,
  ) async {
    final value = await store?.store.get(key(name));
    if (value is! String) {
      return null;
    }
    final bar = value.lastIndexOf('|');
    final at = bar < 0 ? null : int.tryParse(value.substring(bar + 1));
    return at == null ? null : (value.substring(0, bar), at);
  }

  /// How often a running master writes its state.
  static const Duration statusEvery = Duration(seconds: 5);

  /// The key of the state of Horizon [name].
  static String statusKey(String name) => 'horizon:$name:status';

  /// Writes [state] (from `HorizonMaster.status`) as JSON text.
  static Future<void> publishStatus(
    CacheRepository? store,
    String name,
    Map<String, Object?> state,
  ) async {
    await store?.store.forever(statusKey(name), jsonEncode(state));
  }

  /// The last state of Horizon [name]; its `state` is `inactive`, without
  /// supervisors, when the
  /// master has not written for three intervals (it is gone), when it
  /// never ran, or when what the store holds cannot be read as a state
  /// (another writer, a corrupted value): the commands reading it then
  /// report Horizon inactive instead of failing.
  ///
  /// `expired` is true when a master said last that it ran, or that it had
  /// workers, and has not written for that long: it was killed, or cannot
  /// reach the store. One that has stopped says so itself.
  static Future<Map<String, Object?>> status(
    CacheRepository? store,
    String name,
  ) async {
    final raw = await store?.store.get(statusKey(name));
    final state =
        _readable(raw) ??
        <String, Object?>{
          'state': 'inactive',
          'supervisors': <String, Object?>{},
        };
    final at = (state['at'] as num?)?.toInt() ?? 0;
    final age = DateTime.now().millisecondsSinceEpoch - at;
    if (age > statusEvery.inMilliseconds * 3) {
      if (raw != null &&
          (state['state'] != 'inactive' || workersIn(state) > 0)) {
        state['expired'] = true;
      }
      state['state'] = 'inactive';
      // Its workers went with it: they are isolates of its process.
      state['supervisors'] = <String, Object?>{};
    }
    return state;
  }

  /// How many workers [state] lists.
  @internal
  static int workersIn(Map<String, Object?> state) =>
      ((state['supervisors'] as Map<String, Object?>?) ?? {}).values.fold(
        0,
        (sum, workers) => sum + (workers! as List<Object?>).length,
      );

  /// [raw] as a state of the shape [publishStatus] writes (the fields the
  /// commands read, of their types), or null.
  static Map<String, Object?>? _readable(Object? raw) {
    if (raw is! String) {
      return null;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, Object?> ||
        decoded['at'] is! num? ||
        decoded['state'] is! String? ||
        decoded['supervisors'] is! Map<String, Object?>? ||
        decoded['timedOut'] is! List<Object?>?) {
      return null;
    }
    final supervisors = decoded['supervisors'] as Map<String, Object?>?;
    for (final workers in supervisors?.values ?? const <Object?>[]) {
      if (workers is! List<Object?> ||
          !workers.every((worker) => worker is Map<String, Object?>)) {
        return null;
      }
    }
    return decoded;
  }
}
