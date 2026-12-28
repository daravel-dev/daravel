import 'dart:async';
import 'dart:math';

import '../cache/cache.dart';
import '../cache/stores.dart';
import '../database/database_manager.dart';
import '../server/coordinator.dart';

/// Outcome of one [HealthCheck].
final class HealthResult {
  /// A passing check, with [meta] details.
  const HealthResult.ok([this.meta = const <String, Object?>{}])
    : ok = true,
      error = null;

  /// A failing check with [error].
  const HealthResult.failed(this.error, [this.meta = const <String, Object?>{}])
    : ok = false;

  /// Whether the check passed.
  final bool ok;

  /// Why it failed.
  final String? error;

  /// Details reported with the result.
  final Map<String, Object?> meta;
}

/// A readiness probe (`/up/ready`).
abstract interface class HealthCheck {
  /// The check's name in `/up/ready`.
  String get name;

  /// Runs the check.
  Future<HealthResult> check();
}

/// A [HealthCheck] of a service that can answer and be set up wrong all the
/// same: `dartisan doctor` asks for the [advice], `/up/ready` does not.
abstract interface class AdvisingHealthCheck implements HealthCheck {
  /// What to change about the service, each with a title for the list and
  /// what to do; empty when nothing is to be said. It may throw when the
  /// service does not tell.
  Future<List<({String title, String detail})>> advice();
}

/// A [HealthCheck] that says whether the application can serve without
/// what it checks. A check that does not implement this is critical.
///
/// A failing critical check fails `/up/ready`, so the load balancer sends
/// this instance nothing. That helps when another instance is better off. A
/// service all of them share fails for all of them at once: make its check
/// not critical when requests can be answered without it, and it is
/// reported (in the body, on /metrics, in the log) while the instances
/// stay in rotation.
abstract interface class LeveledHealthCheck implements HealthCheck {
  /// Whether a failure makes the instance not ready; asked at each run. A
  /// check that is not critical still does until it passed once in this
  /// server process, in any of its isolates: a server that never reached the service may be set up wrong,
  /// and a deployment waits for it.
  bool get critical;
}

/// Closure-based check (`HealthCheck.of('queue', () async => ...)`).
final class CallbackHealthCheck implements LeveledHealthCheck {
  /// A check named [name] running a callback.
  const CallbackHealthCheck(this.name, this._check, {this.critical = true});

  @override
  final String name;

  @override
  final bool critical;

  final FutureOr<HealthResult> Function() _check;

  @override
  Future<HealthResult> check() async => _check();
}

/// Runs `SELECT 1` on [connection].
final class DatabaseHealthCheck implements HealthCheck {
  /// Checks that [connection] answers a query.
  const DatabaseHealthCheck(this._db, {this.connection});

  final DatabaseManager Function() _db;

  /// The connection checked; the default one when null.
  final String? connection;

  @override
  String get name => connection == null ? 'database' : 'database.$connection';

  @override
  Future<HealthResult> check() async {
    await _db().select('SELECT 1', const <Object?>[], connection);
    return const HealthResult.ok();
  }
}

/// Writes, reads and deletes a probe key.
final class CacheHealthCheck implements LeveledHealthCheck {
  /// Checks that [store] can write and read a value. [critical] null goes
  /// by the store: one that every server shares and that reads as a miss
  /// while it is gone (Redis: [StateScope.cluster] and
  /// [StrictReadCacheStore]) is not, any other is.
  const CacheHealthCheck(this._cache, {this.store, this._critical = true});

  final CacheManager Function() _cache;
  final bool? _critical;

  @override
  bool get critical {
    if (_critical case final critical?) {
      return critical;
    }
    final checked = _cache().store(store).store;
    return checked.scope != StateScope.cluster ||
        checked is! StrictReadCacheStore;
  }

  /// The store checked; the default one when null.
  final String? store;

  @override
  String get name => store == null ? 'cache' : 'cache.$store';

  @override
  Future<HealthResult> check() async {
    final repository = _cache().store(store);
    // Random, not the time: servers that share the store and are asked at
    // the same moment (a balancer checks them all at once) had one key, and
    // the first to delete it failed the others.
    final random = Random.secure();
    final id = [
      for (var i = 0; i < 16; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
    final key = 'daravel:health:$id';
    await repository.put(key, 1, ttl: const Duration(seconds: 10));
    final value = await repository.get<int>(key);
    await repository.forget(key);
    return value == 1
        ? const HealthResult.ok()
        : const HealthResult.failed('Cache read-back mismatch.');
  }
}

/// Runs every check with a timeout and builds the `/up/ready` payload.
final class HealthChecker {
  /// Runs [checks], each limited to [timeout].
  HealthChecker(
    this.checks, {
    this.timeout = const Duration(seconds: 2),
    Duration? abandonAfter,
    this.coordinator,
  }) : abandonAfter = abandonAfter ?? defaultAbandonAfter(timeout);

  /// The default of [abandonAfter] for [timeout]: 30 timeouts, and at
  /// least a minute, past PostgreSQL's 30 s `query_timeout` and a pool
  /// wait, so a database check that ends at all ends before it.
  static Duration defaultAbandonAfter(Duration timeout) {
    final scaled = timeout * 30;
    const floor = Duration(minutes: 1);
    return scaled > floor ? scaled : floor;
  }

  /// How long a run that timed out keeps its check from starting again.
  /// Past it the run is given up on and the next probe starts the check
  /// anew: a check that never ends (a future nothing completes) would
  /// otherwise fail readiness until the process restarts.
  final Duration abandonAfter;

  /// The checks run.
  final List<HealthCheck> checks;

  /// Where the isolates of a server tell each other which checks that are
  /// not critical have passed once (the `process` cache); null: each
  /// isolate goes by its own runs.
  final CoordinatorChannel? coordinator;

  /// How long one check may take.
  final Duration timeout;

  /// The runs of checks that passed [timeout] and have not ended, with when
  /// they started. A timeout only stops waiting: the check goes on, and a
  /// `SELECT 1` on a database that does not answer holds its pool
  /// connection until the database's own timeout. Until such a run ends
  /// its check is not started again, so a probe every few seconds holds
  /// one connection, not one more each time (#165).
  final Map<HealthCheck, Stopwatch> _overdue =
      Map<HealthCheck, Stopwatch>.identity();

  /// The checks that are not critical and passed once.
  final Set<HealthCheck> _passed = Set<HealthCheck>.identity();

  /// Whether [check], which is not critical, passed once in this server.
  /// Asked of the coordinator only until this isolate knows: at its first
  /// pass, and at a failure before it. A probe is answered by any isolate,
  /// so one that was not probed before the outage, or was started during
  /// it, would fail the readiness that its siblings pass.
  Future<bool> _passedOnce(HealthCheck check, {required bool now}) async {
    if (_passed.contains(check)) {
      return true;
    }
    final channel = coordinator;
    if (now) {
      _passed.add(check);
    }
    if (channel == null) {
      return now;
    }
    final shared = ProcessStore(channel);
    final key = 'daravel:health:passed:${check.name}';
    try {
      if (now) {
        await shared.forever(key, true);
      } else if (await shared.get(key) == true) {
        _passed.add(check);
      }
    } on Exception {
      // Without the coordinator this isolate goes by itself.
    }
    return _passed.contains(check);
  }

  /// What each check answered in the last [run], by name; empty before the
  /// first.
  Map<String, ({bool ok, bool critical})> get last => _last;
  Map<String, ({bool ok, bool critical})> _last = const {};

  /// `{status: ok|degraded|failing, checks: {name: {ok, critical?, ms,
  /// error?}}}`: `degraded` when only checks that are not critical
  /// ([LeveledHealthCheck]) fail, which is healthy; they, and only they,
  /// carry `critical: false`. One that has never passed is critical here.
  Future<({bool healthy, Map<String, Object?> body})> run() async {
    final results = await Future.wait(checks.map(_run));
    var passed = true;
    var healthy = true;
    final last = <String, ({bool ok, bool critical})>{};
    for (final (i, (name, entry)) in results.indexed) {
      final check = checks[i];
      final ok = entry['ok'] == true;
      final critical = _isCritical(check) || !await _passedOnce(check, now: ok);
      if (!ok) {
        passed = false;
        healthy = healthy && !critical;
      }
      if (!critical) {
        entry['critical'] = false;
      }
      last[name] = (ok: ok, critical: critical);
    }
    _last = last;
    return (
      healthy: healthy,
      body: <String, Object?>{
        'status': switch ((passed, healthy)) {
          (true, _) => 'ok',
          (_, true) => 'degraded',
          _ => 'failing',
        },
        'checks': <String, Object?>{for (final r in results) r.$1: r.$2},
      },
    );
  }

  /// A level that cannot be told (it throws) is critical.
  static bool _isCritical(HealthCheck check) {
    if (check is! LeveledHealthCheck) {
      return true;
    }
    try {
      return check.critical;
    } on Object {
      return true;
    }
  }

  Future<(String, Map<String, Object?>)> _run(HealthCheck check) async {
    final stopwatch = Stopwatch()..start();
    HealthResult result;
    if (_overdue[check] case final since? when since.elapsed >= abandonAfter) {
      // Given up on: it may still end, but no longer holds the check back.
      _overdue.remove(check);
    }
    if (_overdue[check] case final since?) {
      result = HealthResult.failed(
        'Timed out, and still running ${since.elapsed.inMilliseconds}ms '
        'after it started: not started again until it ends.',
      );
      return _entry(check, stopwatch, result);
    }
    // A check that throws at once fails as one whose future fails.
    final running = Future.sync(check.check);
    try {
      result = await running.timeout(timeout);
    } on TimeoutException {
      _overdue[check] = stopwatch;
      // Ended, well or not: it may run again. Its result is dropped.
      running.whenComplete(() {
        if (identical(_overdue[check], stopwatch)) {
          _overdue.remove(check);
        }
      }).ignore();
      result = HealthResult.failed(
        'Timed out after ${timeout.inMilliseconds}ms.',
      );
    } catch (error) {
      result = HealthResult.failed('$error');
    }
    return _entry(check, stopwatch, result);
  }

  (String, Map<String, Object?>) _entry(
    HealthCheck check,
    Stopwatch stopwatch,
    HealthResult result,
  ) {
    return (
      check.name,
      <String, Object?>{
        'ok': result.ok,
        'ms': stopwatch.elapsedMicroseconds / 1000,
        if (result.error != null) 'error': result.error,
        ...result.meta,
      },
    );
  }
}
