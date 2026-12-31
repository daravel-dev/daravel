import 'dart:async';

import 'package:meta/meta.dart';

import '../foundation/clock.dart';
import '../foundation/container.dart';
import '../foundation/detached.dart';
import '../foundation/plain_spelling.dart';
import '../foundation/process_clock.dart';
import '../foundation/shared_result.dart';
import '../foundation/text_digest.dart';

import '../server/coordinator.dart';
import 'http_exceptions.dart';
import 'middleware.dart';
import 'middleware_chain.dart';
import 'request.dart';
import 'response.dart';
import 'throttled.dart';

/// Builds the 429 response for a limit (`Limit.response`).
typedef ThrottleResponseBuilder = Response Function(
  Request request,
  Map<String, String> headers,
);

/// How a [Limit] counts attempts.
enum RateLimitAlgorithm {
  /// Laravel's: a window that starts with its first hit and resets at once,
  /// so up to twice the limit can pass around a reset.
  fixedWindow,

  /// The current window plus the previous one, weighted by how much of it
  /// is still within the decay: no burst at the reset.
  slidingWindow,

  /// Generic cell rate algorithm: the limit spread evenly over the decay
  /// (one attempt every decay / maxAttempts), with a burst of the whole
  /// limit after a quiet period.
  gcra,
}

/// A rate limit (Laravel `Illuminate\Cache\RateLimiting\Limit`).
final class Limit {
  /// At most [maxAttempts] per [decay], counted per [key] (the request's
  /// address by default).
  const Limit({
    required this.maxAttempts,
    required this.decay,
    this.key,
    this.responseBuilder,
    this.algorithm = RateLimitAlgorithm.fixedWindow,
    this.failClosed = false,
  });

  /// [maxAttempts] per [seconds] seconds.
  factory Limit.perSecond(int maxAttempts, [int seconds = 1]) => Limit(
    maxAttempts: maxAttempts,
    decay: Duration(seconds: seconds),
  );

  /// [maxAttempts] per [minutes] minutes: `Limit.perMinute(60)`.
  factory Limit.perMinute(int maxAttempts, [int minutes = 1]) => Limit(
    maxAttempts: maxAttempts,
    decay: Duration(minutes: minutes),
  );

  /// [maxAttempts] per [hours] hours.
  factory Limit.perHour(int maxAttempts, [int hours = 1]) => Limit(
    maxAttempts: maxAttempts,
    decay: Duration(hours: hours),
  );

  /// [maxAttempts] per [days] days.
  factory Limit.perDay(int maxAttempts, [int days = 1]) => Limit(
    maxAttempts: maxAttempts,
    decay: Duration(days: days),
  );

  /// No limit at all.
  const Limit.none()
    : maxAttempts = -1,
      decay = Duration.zero,
      key = null,
      responseBuilder = null,
      algorithm = RateLimitAlgorithm.fixedWindow,
      failClosed = false;

  /// The attempts allowed per window; negative for no limit.
  final int maxAttempts;

  /// The length of the window.
  final Duration decay;

  /// Segment key (user id, email+ip, …); defaults to the request signature.
  final Object? key;

  /// Builds the 429 response instead of the default one.
  final ThrottleResponseBuilder? responseBuilder;

  /// How attempts are counted: [RateLimitAlgorithm.fixedWindow] unless
  /// [slidingWindow] or [gcra] says otherwise. A store without that
  /// algorithm (an [AlgorithmRateLimitStore]) counts a fixed window.
  final RateLimitAlgorithm algorithm;

  /// Whether a request is refused (429) when the store cannot count it. By
  /// default the server then counts it by itself (ADR-003): the limit holds
  /// per server, or per isolate while the coordinator does not answer, and
  /// an outage takes no page down. A limit that must not be exceeded by a
  /// single attempt over all servers together fails closed, and with it
  /// everybody is refused until the store is back.
  final bool failClosed;

  /// Whether this is [Limit.none].
  bool get isUnlimited => maxAttempts < 0;

  /// The same limit counted per [key]: `Limit.perMinute(5).by(email)`.
  Limit by(Object key) => Limit(
    maxAttempts: maxAttempts,
    decay: decay,
    key: key,
    responseBuilder: responseBuilder,
    algorithm: algorithm,
    failClosed: failClosed,
  );

  /// The same limit answering 429 with [builder]'s response.
  Limit response(ThrottleResponseBuilder builder) => Limit(
    maxAttempts: maxAttempts,
    decay: decay,
    key: key,
    responseBuilder: builder,
    algorithm: algorithm,
    failClosed: failClosed,
  );

  /// The same limit refusing requests the store cannot count
  /// ([failClosed]): `Limit.perMinute(5).by(email).failsClosed()`.
  Limit failsClosed() => Limit(
    maxAttempts: maxAttempts,
    decay: decay,
    key: key,
    responseBuilder: responseBuilder,
    algorithm: algorithm,
    failClosed: true,
  );

  /// Counts with [RateLimitAlgorithm.slidingWindow] (`CACHE_LIMITER=redis`
  /// with daravel_redis).
  Limit slidingWindow() => _counting(RateLimitAlgorithm.slidingWindow);

  /// Counts with [RateLimitAlgorithm.gcra] (`CACHE_LIMITER=redis` with
  /// daravel_redis).
  Limit gcra() => _counting(RateLimitAlgorithm.gcra);

  Limit _counting(RateLimitAlgorithm algorithm) => Limit(
    maxAttempts: maxAttempts,
    decay: decay,
    key: key,
    responseBuilder: responseBuilder,
    algorithm: algorithm,
    failClosed: failClosed,
  );
}

/// Resolves the limit(s) for a request: a [Limit], a `List<Limit>` or
/// `null` (no limit).
typedef LimitResolver = FutureOr<Object?> Function(Request request);

/// Outcome of [RateLimitStore.attempt].
final class RateLimitResult {
  /// Whether the attempt was [allowed], under [limit] with [remaining]
  /// left.
  const RateLimitResult({
    required this.allowed,
    required this.limit,
    required this.remaining,
    required this.resetAt,
    this.retryAfter,
    this.degraded = false,
  });

  /// An attempt refused because the store could not count it (a store or
  /// limit that fails closed): [degraded], told to retry after
  /// [ProcessRateLimitStore.failClosedRetryAfter].
  factory RateLimitResult.refusedUncounted(int maxAttempts) {
    const retry = ProcessRateLimitStore.failClosedRetryAfter;
    return RateLimitResult(
      allowed: false,
      limit: maxAttempts,
      remaining: 0,
      resetAt: Clock.now().toUtc().add(retry),
      retryAfter: retry,
      degraded: true,
    );
  }

  /// This result, [degraded]: counted by a store that stands in for the one
  /// that could not.
  RateLimitResult asDegraded() => RateLimitResult(
    allowed: allowed,
    limit: limit,
    remaining: remaining,
    resetAt: resetAt,
    retryAfter: retryAfter,
    degraded: true,
  );

  /// Whether the attempt was counted.
  final bool allowed;

  /// Whether the store could not reach its counters (a coordinator error or
  /// timeout, a cache that is gone), so this attempt was counted on this
  /// server only, or refused by a store that fails closed.
  /// [RateLimiter.attempt] with `failClosed` refuses such an attempt.
  final bool degraded;

  /// The attempts allowed per window.
  final int limit;

  /// The attempts left in the window.
  final int remaining;

  /// When the current window resets.
  final DateTime resetAt;

  /// How long to wait before the next attempt succeeds (when blocked).
  final Duration? retryAfter;
}

/// Backing store of attempt counters (ADR-003 scopes). A [RateLimiter]
/// gives it [RateLimiter.storeKey] of each key, never the key itself.
///
/// What it is given for a key that is not in its plain spelling has a `~`
/// and 40 characters more behind that, which tell how the key was written.
/// What stands before the `~` is one count for all spellings, and [clear]
/// forgets of it what was written as its key is. A store that takes the
/// whole text for its key counts each spelling by itself.
abstract interface class RateLimitStore {
  /// Where the counters live: one isolate, the process, or the cluster.
  StateScope get scope;

  /// Records an attempt for [key] when under the limit.
  Future<RateLimitResult> attempt(String key, int maxAttempts, Duration decay);

  /// Attempts counted in the current window.
  Future<int> attempts(String key, Duration decay);

  /// Time until an attempt is possible again (zero when not limited).
  Future<Duration> availableIn(String key, int maxAttempts, Duration decay);

  /// Forgets the attempts of [key], and none that were written in another
  /// way.
  Future<void> clear(String key);

  /// Forgets every attempt.
  Future<void> flush();
}

/// A [RateLimitStore] that also counts with other algorithms than the
/// fixed window ([Limit.slidingWindow], [Limit.gcra]).
abstract interface class AlgorithmRateLimitStore implements RateLimitStore {
  /// Whether [algorithm] is counted as itself (else as a fixed window).
  bool supports(RateLimitAlgorithm algorithm);

  /// Records an attempt for [key] under [algorithm] when under the limit.
  Future<RateLimitResult> attemptWith(
    RateLimitAlgorithm algorithm,
    String key,
    int maxAttempts,
    Duration decay,
  );
}

/// Fixed-window counter of one key: Laravel's `RateLimiter` model (a hit
/// counter plus the time its window resets, started by the first hit).
final class _Bucket {
  _Bucket(this.endsAt, this.resetAtMs, this.generation);

  /// What it has counted, of every spelling but those in [_own].
  int hits = 0;

  /// Whether [hits] has attempts whose key was in its plain spelling.
  bool _plain = false;

  /// The one other spelling that [hits] has attempts of; empty for several.
  String? _spelling;

  /// The counts of those spellings that were cleared while [hits] had
  /// attempts of others: each goes on by itself until the window ends.
  Map<String, _Bucket>? _own;

  /// The count that the attempts of [key] are part of.
  _Bucket of(String key) => _own?[key] ?? this;

  /// Counts [count] attempts of [key].
  void add(String key, int count) {
    hits += count;
    if (!isSpelledKey(key)) {
      _plain = true;
    } else if (_spelling != key) {
      _spelling = _spelling == null ? key : '';
    }
  }

  /// Whether nothing would be forgotten with it but attempts of [key].
  bool isOnlyOf(String key) =>
      _own == null &&
      (isSpelledKey(key)
          ? !_plain && (_spelling == null || _spelling == key)
          : _spelling == null);

  /// How much it has counted, in steps that double: 0, 1, 2 to 3, 4 to 7...
  int get step {
    var all = hits;
    for (final own in _own?.values ?? const <_Bucket>[]) {
      all += own.hits;
    }
    return all.bitLength;
  }

  /// One more than the highest [step].
  static const int steps = 65;

  /// When the window ends, in microseconds of the store's own time
  /// ([MemoryRateLimitStore._now]).
  final int endsAt;

  /// The same as a date, for people and headers: epoch milliseconds, as the
  /// system's time was when the window started.
  final int resetAtMs;

  /// Tells this window from every other one of the store, also from one of
  /// the same key that started in the same millisecond (a [clear] in
  /// between): hits leased from one are given back to that one only.
  final int generation;
}

/// Grant of [MemoryRateLimitStore.acquireSync]: how many of the requested
/// hits were recorded and the window they belong to. Deeply immutable, so
/// the coordinator's answer to a lease crosses back without a copy.
@pragma('vm:deeply-immutable')
final class RateLimitGrant implements CoordinatorMessage {
  /// A grant of [granted] hits, [hits] in the window resetting at
  /// [resetAtMs].
  const RateLimitGrant({
    required this.granted,
    required this.hits,
    required this.resetAtMs,
  }) : _endsAt = null,
       _generation = null;

  const RateLimitGrant._(
    this.granted,
    this.hits,
    this.resetAtMs,
    this._endsAt,
    this._generation,
  );

  /// Hits recorded (0 when the key is exhausted).
  final int granted;

  /// Hits in the window after this grant.
  final int hits;

  /// Epoch milliseconds when the window resets.
  final int resetAtMs;

  /// When the window ends on the [ProcessClock], which the worker reads as
  /// the coordinator does: no hit of this grant may be spent from then on.
  /// Null for a grant of another service, which has only [resetAtMs].
  final int? _endsAt;

  /// The window's [_Bucket.generation].
  final int? _generation;

  /// [_endsAt], or [resetAtMs] by the system's time.
  int get _end =>
      _endsAt ??
      ProcessClock.now + resetAtMs * 1000 - Clock.now().microsecondsSinceEpoch;
}

/// Fixed-window counters in this isolate's memory, like Laravel's
/// `RateLimiter` (hits + reset time per key): O(1) time and two integers per
/// key, whatever the limit.
final class MemoryRateLimitStore implements RateLimitStore {
  /// A store keeping [maxKeys] open windows; [onLiveEviction] is told the
  /// first time that one goes before it is over. [clock] is for tests.
  MemoryRateLimitStore({
    this._clock,
    this.maxKeys = defaultMaxKeys,
    this._onLiveEviction,
  });

  final DateTime Function()? _clock;

  /// Now, in microseconds since the epoch: the [ProcessClock], so that a
  /// change of the system's time neither ends a window nor makes it longer;
  /// the test's time when a test gives one or has faked [Clock].
  int _now() {
    final clock = _clock;
    if (clock != null) {
      return clock().microsecondsSinceEpoch;
    }
    return Clock.isFaked
        ? Clock.now().microsecondsSinceEpoch
        : ProcessClock.sinceEpoch(ProcessClock.now);
  }

  /// The milliseconds from [now] to [end], a begun one counted whole: who
  /// waits that long does not come too early.
  static Duration _left(int end, int now) =>
      Duration(milliseconds: (end - now + 999) ~/ 1000);

  /// The most open windows kept. Once there are a sixteenth more keys than
  /// that, the windows that are over go; only when more than [maxKeys] are
  /// left do open ones go too, down to that number: those that have counted
  /// the fewest hits first (in steps that double: 0, 1, 2 to 3, 4 to 7...),
  /// and of equal ones the least recently touched. So keys with one hit each,
  /// however many, drive out none with several, unless those alone are
  /// [maxKeys]. What a window that goes has counted is forgotten: the next
  /// attempt of its key is the first again.
  final int maxKeys;

  /// [maxKeys] unless it is given.
  static const int defaultMaxKeys = 100000;

  /// Called once, the first time that a window goes before it is over.
  void Function()? _onLiveEviction;
  final Map<String, _Bucket> _buckets = <String, _Bucket>{};

  /// The [_Bucket.generation] of the last window started.
  int _generations = 0;

  @override
  StateScope get scope => StateScope.isolate;

  /// The number of keys held.
  int get size => _buckets.length;

  /// Synchronous variant (used by the coordinator service). [cost] counts
  /// several hits at once; the attempt is all-or-nothing.
  RateLimitResult attemptSync(
    String key,
    int maxAttempts,
    Duration decay, {
    int cost = 1,
  }) {
    final now = _now();
    final bucket = _bucket(key, decay, now);
    final resetAt = DateTime.fromMillisecondsSinceEpoch(
      bucket.resetAtMs,
      isUtc: true,
    );
    if (bucket.hits + cost > maxAttempts) {
      return RateLimitResult(
        allowed: false,
        limit: maxAttempts,
        remaining: 0,
        resetAt: resetAt,
        retryAfter: _left(bucket.endsAt, now),
      );
    }
    bucket.add(key, cost);
    return RateLimitResult(
      allowed: true,
      limit: maxAttempts,
      remaining: maxAttempts - bucket.hits,
      resetAt: resetAt,
    );
  }

  /// Records up to [want] hits (fewer when the window is nearly full); used
  /// by workers to lease a batch of hits in one coordinator round trip.
  RateLimitGrant acquireSync(
    String key,
    int maxAttempts,
    Duration decay,
    int want,
  ) {
    final now = _now();
    final bucket = _bucket(key, decay, now);
    final free = maxAttempts - bucket.hits;
    final granted = free <= 0 ? 0 : (want < free ? want : free);
    if (granted > 0) {
      bucket.add(key, granted);
    }
    return RateLimitGrant._(
      granted,
      bucket.hits,
      bucket.resetAtMs,
      // A test's time stands still or jumps; the worker's does not.
      _clock == null && !Clock.isFaked
          ? ProcessClock.fromEpoch(bucket.endsAt)
          : ProcessClock.now + bucket.endsAt - now,
      bucket.generation,
    );
  }

  /// Gives back [count] unused leased hits of the window ending at
  /// [resetAtMs] (ignored once that window is over).
  /// Returns the hits left in the window.
  int releaseSync(String key, int count, int resetAtMs) =>
      _giveBack(key, count, resetAtMs, null);

  /// [releaseSync] to the window of [generation], when the caller knows it.
  int _giveBack(String key, int count, int resetAtMs, int? generation) {
    final shared = _buckets[sharedKey(key)];
    // Leased before [key] was cleared, maybe: from the count of all then.
    for (final bucket in [shared?.of(key), shared]) {
      if (bucket != null &&
          (generation == null
              ? bucket.resetAtMs == resetAtMs
              : bucket.generation == generation)) {
        bucket.hits = bucket.hits > count ? bucket.hits - count : 0;
        return bucket.hits;
      }
    }
    return 0;
  }

  /// The attempts of [key] in the current window.
  int attemptsSync(String key, Duration decay) {
    final bucket = _buckets[sharedKey(key)]?.of(key);
    return bucket == null || _now() >= bucket.endsAt ? 0 : bucket.hits;
  }

  /// The time until [key] may try again.
  Duration availableInSync(String key, int maxAttempts, Duration decay) {
    final bucket = _buckets[sharedKey(key)]?.of(key);
    final now = _now();
    if (bucket == null || now >= bucket.endsAt || bucket.hits < maxAttempts) {
      return Duration.zero;
    }
    return _left(bucket.endsAt, now);
  }

  @override
  Future<RateLimitResult> attempt(
    String key,
    int maxAttempts,
    Duration decay,
  ) async => attemptSync(key, maxAttempts, decay);

  @override
  Future<int> attempts(String key, Duration decay) async =>
      attemptsSync(key, decay);

  @override
  Future<Duration> availableIn(
    String key,
    int maxAttempts,
    Duration decay,
  ) async => availableInSync(key, maxAttempts, decay);

  @override
  Future<void> clear(String key) async => _forget(key);

  void _forget(String key) {
    final shared = sharedKey(key);
    final bucket = _buckets[shared];
    if (bucket == null) {
      return;
    }
    if (bucket.isOnlyOf(key) || _now() >= bucket.endsAt) {
      _buckets.remove(shared);
      return;
    }
    (bucket._own ??= {})[key] = _Bucket(
      bucket.endsAt,
      bucket.resetAtMs,
      ++_generations,
    );
  }

  @override
  Future<void> flush() async => _buckets.clear();

  /// The count that [key] is part of, starting a new window when the
  /// previous one expired; keeps keys in least-recently-used order for
  /// eviction.
  _Bucket _bucket(String key, Duration decay, int now) {
    final shared = sharedKey(key);
    var bucket = _buckets.remove(shared);
    if (bucket == null || now >= bucket.endsAt) {
      final date = _clock == null
          ? Clock.now().millisecondsSinceEpoch
          : now ~/ 1000;
      bucket = _Bucket(
        now + decay.inMilliseconds * 1000,
        date + decay.inMilliseconds,
        ++_generations,
      );
    }
    _buckets[shared] = bucket;
    if (_buckets.length > maxKeys + maxKeys ~/ 16) {
      _makeRoom(bucket, now);
    }
    return bucket.of(key);
  }

  /// Takes windows away until there are no more than [maxKeys], in the order
  /// that [maxKeys] tells; never [latest], the one that is asked for. Not
  /// before a sixteenth too many are there, so that the look at all of them is
  /// paid for by as many new keys.
  void _makeRoom(_Bucket latest, int now) {
    final going = List<int>.filled(_Bucket.steps, 0);
    _buckets.removeWhere((_, bucket) {
      if (identical(bucket, latest)) {
        return false;
      }
      if (now >= bucket.endsAt) {
        return true;
      }
      going[bucket.step]++;
      return false;
    });
    var over = _buckets.length - maxKeys;
    if (over <= 0) {
      return;
    }
    // How many go of each step: all of the lowest, the oldest of the last.
    for (var step = 0; step < going.length; step++) {
      if (going[step] > over) {
        going[step] = over;
      }
      over -= going[step];
    }
    _buckets.removeWhere(
      (_, bucket) => !identical(bucket, latest) && going[bucket.step]-- > 0,
    );
    _onLiveEviction?.call();
    _onLiveEviction = null;
  }
}

/// One call to [RateLimitService], as [ProcessRateLimitStore] sends it
/// through [TypedCoordinatorChannel.callTyped] (ADR-031): deeply
/// immutable, so it crosses to the coordinator isolate by reference where
/// the map of [toArgs] is copied entry by entry. [op] is an operation of
/// [RateLimitService.handle]; the fields an operation does not read are 0.
@pragma('vm:deeply-immutable')
final class RateLimitMessage implements ExpiringCoordinatorMessage {
  /// A call of [op] for [key].
  const RateLimitMessage(
    this.op,
    this.key, {
    this.max = 0,
    this.decayMs = 0,
    this.want = 0,
    this.count = 0,
    this.resetAt = 0,
  }) : _generation = null;

  /// Gives [count] hits back to the window of a grant.
  const RateLimitMessage._release(
    this.key, {
    required this.count,
    required this.resetAt,
    required this._generation,
  }) : op = 'release',
       max = 0,
       decayMs = 0,
       want = 0;

  /// `attempt`, `acquire`, `release`, `attempts`, `availableIn`, `clear` or
  /// `flush`.
  final String op;

  /// The limited key.
  final String key;

  /// The most attempts in a window.
  final int max;

  /// The window, in milliseconds.
  final int decayMs;

  /// The hits an `acquire` asks for.
  final int want;

  /// The unused hits a `release` gives back.
  final int count;

  /// Epoch milliseconds when the window of a `release` ends.
  final int resetAt;

  /// Which window of the key a `release` is for ([RateLimitGrant]); null
  /// when only [resetAt] says.
  final int? _generation;

  /// Counting and reading calls expire with the worker's wait: an attempt
  /// or a lease the worker already let through uncounted (or refused) is
  /// not counted later. A `release`, `clear` or `flush` never expires.
  @override
  bool get expiresWithCall => switch (op) {
    'attempt' || 'acquire' || 'attempts' || 'availableIn' => true,
    _ => false,
  };

  /// The same call as the arguments of [RateLimitService.handle], for a
  /// channel that is not a [TypedCoordinatorChannel].
  Map<String, Object?> toArgs() => <String, Object?>{
    'key': key,
    'max': max,
    'decay': decayMs,
    'want': want,
    'count': count,
    'resetAt': resetAt,
    'generation': ?_generation,
  };
}

/// Coordinator service exposing a [MemoryRateLimitStore] to every worker.
/// Workers send it [RateLimitMessage]s; [handle] answers the same
/// operations given as maps.
final class RateLimitService
    with PrioritizedService
    implements TypedCoordinatorService<RateLimitMessage> {
  /// Critical: answered at once even when the coordinator is behind.
  @override
  CoordinatorPriority get priority => CoordinatorPriority.critical;

  /// A service over [store], or a new memory store.
  RateLimitService([MemoryRateLimitStore? store])
    : store = store ?? MemoryRateLimitStore();

  /// The coordinator service name.
  static const String serviceName = 'rateLimiter';

  /// The counters every worker shares.
  final MemoryRateLimitStore store;

  @override
  String get name => serviceName;

  @override
  Object? handle(String op, Map<String, Object?> args) {
    final key = args['key'] as String;
    final decay = Duration(milliseconds: args['decay'] as int? ?? 0);
    final max = args['max'] as int? ?? 0;
    return switch (op) {
      'attempt' => store.attemptSync(key, max, decay),
      'acquire' => store.acquireSync(key, max, decay, args['want'] as int),
      'release' => store._giveBack(
        key,
        args['count'] as int,
        args['resetAt'] as int,
        args['generation'] as int?,
      ),
      'attempts' => store.attemptsSync(key, decay),
      'availableIn' => store.availableInSync(key, max, decay).inMilliseconds,
      'clear' => store.clear(key),
      'flush' => store.flush(),
      _ => throw CoordinatorException('Unknown rateLimiter op [$op].'),
    };
  }

  @override
  Object? handleTyped(RateLimitMessage message) {
    final key = message.key;
    final max = message.max;
    return switch (message.op) {
      'attempt' => store.attemptSync(
        key,
        max,
        Duration(milliseconds: message.decayMs),
      ),
      'acquire' => store.acquireSync(
        key,
        max,
        Duration(milliseconds: message.decayMs),
        message.want,
      ),
      'release' => store._giveBack(
        key,
        message.count,
        message.resetAt,
        message._generation,
      ),
      'attempts' => store.attemptsSync(
        key,
        Duration(milliseconds: message.decayMs),
      ),
      'availableIn' =>
        store
            .availableInSync(key, max, Duration(milliseconds: message.decayMs))
            .inMilliseconds,
      'clear' => store.clear(key),
      'flush' => store.flush(),
      final op => throw CoordinatorException('Unknown rateLimiter op [$op].'),
    };
  }

  @override
  Map<String, Object?> stats() => <String, Object?>{'keys': store.size};
}

/// Hits a worker leased from the coordinator for one key.
final class _Lease {
  _Lease(this.tokens, this.limit, this.grant, this.expiresAt);

  int tokens;
  final int limit;

  /// What the coordinator granted: the hits it counts after this lease (the
  /// leased ones included), and the window they are of.
  final RateLimitGrant grant;

  /// When unused tokens go back ([ProcessClock]): at the end of the window
  /// at the latest, since the next one counts from zero without them.
  final int expiresAt;
}

/// What came of a lease request: whether the answer came before its window
/// was over, and the refusal when no hit was left.
typedef _Answered = ({bool inTime, RateLimitResult? refused});

/// Process-wide counters via the coordinator. An attempt the coordinator
/// cannot count (an error, a timeout) is counted in this isolate's memory and
/// [onError] is notified, so an overloaded coordinator neither takes the site
/// down nor lifts a limit (§5.2); [failClosed] refuses it instead. Either way
/// the result is [RateLimitResult.degraded], so a [Limit.failClosed] limit
/// refuses it too. [attempts], [availableIn] and [clear] use this isolate's
/// memory as well then, and throw with [failClosed].
///
/// Across isolates, hot keys with generous limits are served from local
/// leases: a worker takes a batch of hits in one round trip and spends them
/// in memory. The batch starts at 1, doubles while leases are used up within
/// [leaseTtl] and resets when they are not; unused hits are released back,
/// so the limit is never exceeded nor under-delivered. Keys with fewer than
/// [leaseThreshold] attempts (login limits) always go to the coordinator. A
/// worker that saw a key blocked answers `429` locally for up to
/// [blockedCacheTtl] instead of asking again.
///
/// Concurrent attempts on one key share a single lease request: while one
/// is in flight the others wait for it and spend its hits, and the next
/// request asks for as many hits as there are waiters (up to [maxLease]).
/// A timer retires expired leases every [leaseTtl], so a worker that goes
/// quiet gives its unused hits back. A lease whose answer arrives after
/// [timeout] is given back as soon as it arrives.
final class ProcessRateLimitStore implements RateLimitStore {
  /// Counters held by the coordinator through [channel], waiting at most
  /// [timeout] for an answer.
  ProcessRateLimitStore(
    this.channel, {
    this.timeout = const Duration(milliseconds: 50),
    this.onError,
    this.leaseThreshold = 32,
    this.maxLease = 16,
    this.leaseTtl = const Duration(milliseconds: 200),
    this.blockedCacheTtl = const Duration(milliseconds: 100),
    this.maxKeys = 10000,
    this.failClosed = false,
  });

  /// The channel to the coordinator.
  final CoordinatorChannel channel;

  /// How long to wait for the coordinator before counting a request in this
  /// isolate (or refusing it, when [failClosed]).
  final Duration timeout;

  /// Called when the coordinator fails or times out.
  final void Function(Object error)? onError;

  /// Whether every attempt the coordinator cannot count is refused, for
  /// every limit, instead of counted in this isolate. [Limit.failClosed]
  /// does it for one limit only.
  final bool failClosed;

  /// What the coordinator could not count.
  late final MemoryRateLimitStore _own = MemoryRateLimitStore(maxKeys: maxKeys);

  /// How long a refused attempt is told to wait when the coordinator could
  /// not count it ([failClosed]).
  static const Duration failClosedRetryAfter = Duration(seconds: 1);

  /// Smallest `maxAttempts` served from leases.
  final int leaseThreshold;

  /// Largest batch leased at once.
  final int maxLease;

  /// Lifetime of a lease before unused hits are released.
  final Duration leaseTtl;

  /// How long a worker remembers that a key is blocked.
  final Duration blockedCacheTtl;

  /// Keys this worker keeps state for (leases, blocks, batch sizes) before
  /// the expired ones are swept. Every key the worker ever limited (one per
  /// client IP, say) used to stay until it was asked for again.
  final int maxKeys;

  final Map<String, _Lease> _leases = <String, _Lease>{};
  final Map<String, int> _batch = <String, int>{};
  final Map<String, (int, RateLimitResult)> _blocked =
      <String, (int, RateLimitResult)>{};

  /// The lease request in flight per key (single flight). [clear] and
  /// [flush] take it away: what it answers is of the count that is gone.
  final Map<String, SharedResult<_Answered>> _acquiring =
      <String, SharedResult<_Answered>>{};

  /// Attempts waiting for the lease request of their key.
  final Map<String, int> _waiting = <String, int>{};

  /// Retires expired leases and blocks every [leaseTtl] while there are
  /// any, detached from the request whose lease starts it (Review #149).
  Detached<Timer>? _reaper;

  /// How long a lease request may still be answered after [timeout], so
  /// that a late grant is given back instead of lost.
  static const Duration lateGrantTimeout = Duration(seconds: 5);

  /// Keys with state on this worker.
  int get trackedKeys =>
      {..._leases.keys, ..._batch.keys, ..._blocked.keys}.length;

  /// Drops what has expired once [maxKeys] is reached: leases past their
  /// lifetime (their unused hits go back to the coordinator) and blocks
  /// past theirs. Batch sizes have no expiry: the map is kept in order of
  /// last use and its older half goes when it is full, so a hot key
  /// (refreshed at every lease) keeps its size and a key seen once does
  /// not.
  void _sweep(int now) {
    if (_leases.length >= maxKeys) {
      for (final entry in _leases.entries.toList()) {
        if (now >= entry.value.expiresAt) {
          _retire(entry.key, entry.value, usedUp: false);
        }
      }
    }
    if (_blocked.length >= maxKeys) {
      _blocked.removeWhere((_, blocked) => now >= blocked.$1);
    }
    if (_batch.length >= maxKeys) {
      for (final key in _batch.keys.take(_batch.length ~/ 2).toList()) {
        _batch.remove(key);
      }
    }
  }

  @override
  StateScope get scope => StateScope.process;

  /// Sends [message] typed, or as a map to a channel that is only a
  /// [CoordinatorChannel].
  ///
  /// The coordinator does it within [timeout] or not at all; a longer [wait]
  /// is for the answer.
  Future<Object?> _call(RateLimitMessage message, {Duration? wait}) {
    final target = channel;
    // Always asked, whatever the coordinator's state: a rate limit is
    // critical, served at once in every state, and with the bulk credit
    // window (K1b) it no longer waits behind a flood. Failing it here when
    // the coordinator said "saturated" turned limits off on a merely busy
    // host (Blueprint #141 §6.6); only its own [timeout] applies the
    // limit's failure policy now, as before K1.
    wait ??= target.isRemote ? timeout : const Duration(seconds: 5);
    if (target is RemoteCoordinatorChannel) {
      return target.callExpiring(
        RateLimitService.serviceName,
        '',
        message,
        timeout: wait,
        expires: timeout,
      );
    }
    return target is TypedCoordinatorChannel
        ? target.callTyped(RateLimitService.serviceName, message, timeout: wait)
        : target.call(
            RateLimitService.serviceName,
            message.op,
            message.toArgs(),
            timeout: wait,
          );
  }

  @override
  Future<RateLimitResult> attempt(
    String key,
    int maxAttempts,
    Duration decay,
  ) async {
    try {
      if (!channel.isRemote || maxAttempts < leaseThreshold) {
        return await _direct(key, maxAttempts, decay);
      }
      return await _leased(key, maxAttempts, decay);
    } on CoordinatorException catch (error) {
      return _uncounted(error, key, maxAttempts, decay);
    }
  }

  /// [attempt] where the coordinator is in this isolate; null elsewhere.
  RateLimitResult? _attemptHere(String key, int maxAttempts, Duration decay) {
    final target = channel;
    if (target is! LocalCoordinatorChannel) {
      return null;
    }
    try {
      return target.callHere(
        RateLimitService.serviceName,
        RateLimitMessage(
          'attempt',
          key,
          max: maxAttempts,
          decayMs: decay.inMilliseconds,
        ),
      ) as RateLimitResult;
    } on CoordinatorException catch (error) {
      return _uncounted(error, key, maxAttempts, decay);
    }
  }

  /// What becomes of an attempt that the coordinator did not count.
  RateLimitResult _uncounted(
    CoordinatorException error,
    String key,
    int maxAttempts,
    Duration decay,
  ) {
    onError?.call(error);
    return failClosed
        ? RateLimitResult.refusedUncounted(maxAttempts)
        : _own.attemptSync(key, maxAttempts, decay).asDegraded();
  }

  /// One attempt counted by the coordinator itself.
  Future<RateLimitResult> _direct(
    String key,
    int maxAttempts,
    Duration decay,
  ) async => await _call(
    RateLimitMessage(
      'attempt',
      key,
      max: maxAttempts,
      decayMs: decay.inMilliseconds,
    ),
  ) as RateLimitResult;

  Future<RateLimitResult> _leased(
    String key,
    int maxAttempts,
    Duration decay,
  ) async {
    var tooLate = false;
    // Whether the coordinator has just answered this attempt: what it
    // granted is spent then even if the lease is over by now, and what it
    // refused is refused even if nobody remembers it ([leaseTtl] and
    // [blockedCacheTtl] are for the attempts after this one). Asking again
    // would be for ever.
    var answered = false;
    while (true) {
      final now = ProcessClock.now;
      final blocked = _blocked[key];
      if (blocked != null) {
        if (now >= blocked.$1) {
          _blocked.remove(key);
        } else if (blocked.$2.limit == maxAttempts) {
          return blocked.$2;
        }
      }
      final lease = _leases[key];
      if (lease != null) {
        if (now >= (answered ? lease.grant._end : lease.expiresAt) ||
            lease.limit != maxAttempts) {
          _retire(key, lease, usedUp: false);
        } else if (lease.tokens > 0) {
          lease.tokens--;
          return RateLimitResult(
            allowed: true,
            limit: maxAttempts,
            remaining: maxAttempts - lease.grant.hits + lease.tokens,
            resetAt: DateTime.fromMillisecondsSinceEpoch(
              lease.grant.resetAtMs,
              isUtc: true,
            ),
          );
        } else {
          _retire(key, lease, usedUp: true);
        }
      }
      // Not before a hit is spent: it may give back thousands of leases,
      // and the time read above has to hold for the hit.
      _sweep(now);
      if (decay < const Duration(milliseconds: 1)) {
        // A window of no length has nothing to lease: every lease of it
        // would be over as it came.
        return _direct(key, maxAttempts, decay);
      }
      // Single flight: concurrent misses wait for the request in flight
      // and spend its lease, instead of each leasing (and overwriting) its
      // own batch.
      final _Answered answer;
      final inFlight = _acquiring[key];
      if (inFlight != null) {
        _waiting[key] = (_waiting[key] ?? 0) + 1;
        try {
          // Its error, if any, raised here in this caller's zone: the
          // attempts of other requests wait on it too.
          answer = await inFlight.value;
        } finally {
          final left = (_waiting[key] ?? 1) - 1;
          if (left > 0) {
            _waiting[key] = left;
          } else {
            _waiting.remove(key);
          }
        }
      } else {
        answer = await _request(key, maxAttempts, decay);
      }
      final refused = answer.refused;
      if (refused != null && refused.limit == maxAttempts) {
        return refused;
      }
      answered = answer.inTime;
      if (!answer.inTime) {
        // The window was over when the answer came, so the next answer is of
        // a new one. That one over too: a window shorter than the way to the
        // coordinator, for which no answer comes in time.
        if (tooLate) {
          throw CoordinatorTimeoutException(
            RateLimitService.serviceName,
            timeout,
          );
        }
        tooLate = true;
      }
    }
  }

  /// Asks for a lease of [key], for every attempt that comes for it
  /// meanwhile; whether the answer came before the window it is of was over.
  Future<_Answered> _request(
    String key,
    int maxAttempts,
    Duration decay,
  ) async {
    // Shared with the concurrent misses of other requests, so it never
    // fails as a future (an error would not reach a request waiting from
    // another zone, which would hang instead of failing open).
    late final SharedResult<_Answered> acquiring;
    acquiring = SharedResult<_Answered>(
      () => _acquire(
        key,
        maxAttempts,
        decay,
        () => identical(_acquiring[key], acquiring),
      ),
    );
    _acquiring[key] = acquiring;
    try {
      return await acquiring.value;
    } finally {
      if (identical(_acquiring[key], acquiring)) {
        _acquiring.remove(key);
      }
    }
  }

  /// The answer of [pending] within [timeout]. An isolate that stood still for
  /// that long may have it in its queue, behind the timer: one more turn of
  /// the event loop takes in what has come.
  Future<Object?> _inTime(Future<Object?> pending) async {
    try {
      return await pending.timeout(timeout);
    } on TimeoutException {
      return pending.timeout(Duration.zero);
    }
  }

  /// Leases hits of [key] from the coordinator: as many as the batch size
  /// or the attempts waiting for them, whichever is larger, up to
  /// [maxLease]. Stores the lease, or the block when none is left, unless
  /// the key was cleared meanwhile (not [wanted] any more) or the window is
  /// over; not in time for the latter.
  Future<_Answered> _acquire(
    String key,
    int maxAttempts,
    Duration decay,
    bool Function() wanted,
  ) async {
    final batch = _batch[key] ?? 1;
    final demand = 1 + (_waiting[key] ?? 0);
    final want = demand > batch ? demand : batch;
    final pending = _call(
      RateLimitMessage(
        'acquire',
        key,
        max: maxAttempts,
        decayMs: decay.inMilliseconds,
        want: want > maxLease ? maxLease : want,
      ),
      wait: lateGrantTimeout,
    );
    final RateLimitGrant grant;
    try {
      grant = await _inTime(pending) as RateLimitGrant;
    } on TimeoutException {
      // The request goes through uncounted (or refused, failing closed).
      // The coordinator grants nothing any more, but it may have done so
      // already: those hits go back as soon as the late answer arrives
      // instead of being lost.
      unawaited(
        pending.then<void>((Object? late) {
          if (late is RateLimitGrant && late.granted > 0) {
            _release(key, late.granted, late);
          }
        }, onError: (Object _) {}),
      );
      throw CoordinatorTimeoutException(RateLimitService.serviceName, timeout);
    }
    final now = ProcessClock.now;
    final left = grant._end - now;
    if (!wanted()) {
      // Of the count that a clear() of this worker has ended: the attempts
      // ask again. The coordinator takes the hits back where the count is
      // still that one.
      _release(key, grant.granted, grant);
      return (inTime: true, refused: null);
    }
    if (left <= 0) {
      return (inTime: false, refused: null);
    }
    if (grant.granted == 0) {
      final result = RateLimitResult(
        allowed: false,
        limit: maxAttempts,
        remaining: 0,
        resetAt: DateTime.fromMillisecondsSinceEpoch(
          grant.resetAtMs,
          isUtc: true,
        ),
        retryAfter: MemoryRateLimitStore._left(left, 0),
      );
      final ttl = blockedCacheTtl.inMicroseconds;
      _blocked[key] = (now + (left < ttl ? left : ttl), result);
      _batch.remove(key);
      _startReaper();
      return (inTime: true, refused: result);
    }
    final replaced = _leases[key];
    if (replaced != null) {
      // Not expected with one request in flight per key, but a lease with
      // hits left must never be dropped without giving them back.
      _retire(key, replaced, usedUp: false);
    }
    final ttl = leaseTtl.inMicroseconds;
    _leases[key] = _Lease(
      grant.granted,
      maxAttempts,
      grant,
      now + (left < ttl ? left : ttl),
    );
    _startReaper();
    return (inTime: true, refused: null);
  }

  /// Starts the timer that retires expired leases and blocks.
  void _startReaper() => _reaper ??= runDetached(
    () => Timer.periodic(leaseTtl, (_) => retireExpired()),
    name: 'rate limit lease reaper',
  );

  /// Gives back the unused hits of every expired lease and forgets expired
  /// blocks. A timer calls it every [leaseTtl] while this worker holds
  /// either, so a worker that goes quiet does not keep part of a window.
  void retireExpired() {
    final now = ProcessClock.now;
    for (final entry in _leases.entries.toList()) {
      if (now >= entry.value.expiresAt) {
        _retire(entry.key, entry.value, usedUp: false);
      }
    }
    _blocked.removeWhere((_, blocked) => now >= blocked.$1);
    if (_leases.isEmpty && _blocked.isEmpty) {
      _reaper?.cancel().ignore();
      _reaper = null;
    }
  }

  /// Retires [lease]: returns unused hits and adapts the next batch size
  /// (doubles when the lease was used up in time, back to 1 otherwise).
  void _retire(String key, _Lease lease, {required bool usedUp}) {
    if (identical(_leases[key], lease)) {
      _leases.remove(key);
    }
    final current = _batch.remove(key) ?? 1;
    if (usedUp) {
      // Re-inserted: the most recently used key is last (see _sweep).
      _batch[key] = current * 2 > maxLease ? maxLease : current * 2;
      return;
    }
    if (lease.tokens > 0) {
      _release(key, lease.tokens, lease.grant);
      lease.tokens = 0;
    }
  }

  /// Gives [count] hits of [grant] back.
  void _release(String key, int count, RateLimitGrant grant) {
    if (count == 0) {
      return;
    }
    unawaited(
      _call(
        RateLimitMessage._release(
          key,
          count: count,
          resetAt: grant.resetAtMs,
          generation: grant._generation,
        ),
      ).then<void>((_) {}, onError: (Object error) => onError?.call(error)),
    );
  }

  /// Asks the coordinator, or [own] when it does not answer: [attempt] counts
  /// there meanwhile. Throws instead when [failClosed].
  Future<int> _ask(
    RateLimitMessage message,
    int Function() own, {
    int Function(int answer)? answered,
  }) async {
    try {
      final answer = await _call(message) as int;
      return answered == null ? answer : answered(answer);
    } on CoordinatorException catch (error) {
      if (failClosed) {
        rethrow;
      }
      onError?.call(error);
      return own();
    }
  }

  @override
  Future<int> attempts(String key, Duration decay) {
    final lease = _leases[key];
    return _ask(
      RateLimitMessage('attempts', key, decayMs: decay.inMilliseconds),
      () => _own.attemptsSync(key, decay),
      answered: (counted) {
        final spent = counted - _unspent(key, lease);
        return spent < 0 ? 0 : spent;
      },
    );
  }

  /// The hits of [key] that the coordinator counts as made, and this worker
  /// still holds: no attempt yet. Those another worker holds stay counted
  /// until it spends them or gives them back ([leaseTtl]). [asked] is the
  /// lease there was when the coordinator was asked: of a later one nobody
  /// knows whether the answer counts it, and too many attempts are better
  /// than too few.
  int _unspent(String key, _Lease? asked) =>
      asked == null ||
          !identical(asked, _leases[key]) ||
          ProcessClock.now >= asked.grant._end
      ? 0
      : asked.tokens;

  @override
  Future<Duration> availableIn(
    String key,
    int maxAttempts,
    Duration decay,
  ) async {
    return Duration(
      milliseconds: await _ask(
        RateLimitMessage(
          'availableIn',
          key,
          max: maxAttempts,
          decayMs: decay.inMilliseconds,
        ),
        () => _own.availableInSync(key, maxAttempts, decay).inMilliseconds,
        // The next attempt spends one of them, if it is of the same limit:
        // also of a lease that came after the coordinator was asked.
        answered: (left) {
          final lease = _leases[key];
          return lease?.limit == maxAttempts && _unspent(key, lease) > 0
              ? 0
              : left;
        },
      ),
    );
  }

  /// Forgets the attempts of [key]. When the coordinator does not answer in
  /// time, [onError] is told and only what this isolate counted is surely
  /// forgotten: the coordinator's count may stay until its window ends.
  /// Throws instead when [failClosed].
  @override
  Future<void> clear(String key) async {
    if (_leases[key] case final lease?) {
      // Other spellings may go on in its window: without what is not spent.
      _retire(key, lease, usedUp: false);
    }
    _batch.remove(key);
    _blocked.remove(key);
    _acquiring.remove(key);
    _own._forget(key);
    try {
      await _call(RateLimitMessage('clear', key));
    } on CoordinatorException catch (error) {
      if (failClosed) {
        rethrow;
      }
      onError?.call(error);
    }
  }

  @override
  Future<void> flush() {
    _leases.clear();
    _batch.clear();
    _blocked.clear();
    _acquiring.clear();
    _own._buckets.clear();
    return _call(const RateLimitMessage('flush', ''));
  }
}

/// Named limiters + counters (Laravel `RateLimiter`; BLUEPRINT_V2 §7.7).
final class RateLimiter {
  /// A limiter counting in [store] (memory by default).
  RateLimiter({RateLimitStore? store})
    : store = store ?? MemoryRateLimitStore();

  /// Where the attempts are counted, each key under its [storeKey].
  final RateLimitStore store;
  final Map<String, LimitResolver> _limiters = <String, LimitResolver>{};

  /// What all spellings of [key] are counted under: the SHA-1 of its plain
  /// one in hex, 40 characters however long [key] is. A key often comes from
  /// the request (`Limit.by('$email|${request.ip}')`), so the client would
  /// choose how much memory it holds; Laravel's `ThrottleRequests` hashes
  /// its keys too. Every method of the limiter takes the key as written and
  /// hashes it the same way, so `clear('login:$email|$ip')` still reaches
  /// the counter the `login` limiter of the throttle middleware keeps.
  ///
  /// Keys that differ only in case, accents and other marks, wide and narrow
  /// forms, blanks around their parts, zeros or a plus before a number or in
  /// what is not seen are one: `Ana@x.io` counts as `ana@x.io`, whom a
  /// database may find by both.
  static String storeKey(String key) => _hash(plainSpelling(key));

  static String _hash(String text) => sha1Hex(text);

  /// What [store] is given for [key]: its [storeKey], and how it was written
  /// when that is not the plain spelling.
  static String _keyOf(String key) {
    final plain = plainSpelling(key);
    final shared = _hash(plain);
    return plain == key ? shared : spelledKey(shared, _hash(key));
  }

  /// Registers a named limiter (`RateLimiter::for('api', fn)`).
  void define(String name, LimitResolver resolver) =>
      _limiters[name] = resolver;

  /// The limiter registered as [name], or null.
  LimitResolver? limiter(String name) => _limiters[name];

  /// The names of the registered limiters (read only; `dartisan
  /// names:sync` writes `RateLimiters.*` from them).
  Iterable<String> get names => _limiters.keys;

  /// Whether a limiter is registered as [name].
  bool hasLimiter(String name) => _limiters.containsKey(name);

  /// Resolves the limits of named limiter [name] for [request].
  Future<List<Limit>> limitsFor(String name, Request request) async =>
      _limitsFor(name, request);

  /// [limitsFor], at once when the resolver answers at once.
  FutureOr<List<Limit>> _limitsFor(String name, Request request) {
    final resolver = _limiters[name];
    if (resolver == null) {
      throw StateError(
        'Rate limiter [$name] is not defined. Register it with '
        "RateLimiter.define('$name', (request) => Limit.perMinute(60)).",
      );
    }
    final resolved = resolver(request);
    return resolved is Future<Object?>
        ? resolved.then((resolved) => _limitsIn(name, resolved))
        : _limitsIn(name, resolved);
  }

  static List<Limit> _limitsIn(String name, Object? resolved) =>
      switch (resolved) {
        null => const <Limit>[],
        Limit() => <Limit>[resolved],
        List<Object?>() => resolved.cast<Limit>(),
        _ => throw StateError(
          'Rate limiter [$name] must return a Limit, a List<Limit> or null.',
        ),
      };

  /// Records an attempt; [algorithm] counts it as [Limit.slidingWindow] or
  /// [Limit.gcra] where the store can, else as a fixed window. With
  /// [failClosed], an attempt the store could not count
  /// ([RateLimitResult.degraded]) is refused.
  Future<RateLimitResult> attempt(
    String key,
    int maxAttempts,
    Duration decay, {
    RateLimitAlgorithm algorithm = RateLimitAlgorithm.fixedWindow,
    bool failClosed = false,
  }) async => _attempt(key, maxAttempts, decay, algorithm, failClosed);

  /// [attempt], at once where the store counts in this isolate.
  FutureOr<RateLimitResult> _attempt(
    String key,
    int maxAttempts,
    Duration decay,
    RateLimitAlgorithm algorithm,
    bool failClosed,
  ) {
    final store = this.store;
    final stored = _keyOf(key);
    final result = switch (store) {
      ProcessRateLimitStore() => store._attemptHere(stored, maxAttempts, decay),
      MemoryRateLimitStore() => store.attemptSync(stored, maxAttempts, decay),
      _ => null,
    };
    if (result != null) {
      return failClosed && result.degraded
          ? RateLimitResult.refusedUncounted(maxAttempts)
          : result;
    }
    return _attemptIn(store, stored, maxAttempts, decay, algorithm, failClosed);
  }

  static Future<RateLimitResult> _attemptIn(
    RateLimitStore store,
    String stored,
    int maxAttempts,
    Duration decay,
    RateLimitAlgorithm algorithm,
    bool failClosed,
  ) async {
    final result =
        algorithm != RateLimitAlgorithm.fixedWindow &&
            store is AlgorithmRateLimitStore &&
            store.supports(algorithm)
        ? await store.attemptWith(algorithm, stored, maxAttempts, decay)
        : await store.attempt(stored, maxAttempts, decay);
    return failClosed && result.degraded
        ? RateLimitResult.refusedUncounted(maxAttempts)
        : result;
  }

  /// The attempts of [key] in the current window. While the store cannot be
  /// reached, this, [tooManyAttempts], [remaining] and [availableIn] read what
  /// this server counted by itself, as [attempt] does; a store that fails
  /// closed throws.
  Future<int> attempts(String key, Duration decay) =>
      store.attempts(_keyOf(key), decay);

  /// Whether [key] reached [maxAttempts].
  Future<bool> tooManyAttempts(
    String key,
    int maxAttempts,
    Duration decay,
  ) async => await attempts(key, decay) >= maxAttempts;

  /// The attempts [key] has left.
  Future<int> remaining(String key, int maxAttempts, Duration decay) async {
    final left = maxAttempts - await attempts(key, decay);
    return left < 0 ? 0 : left;
  }

  /// The time until [key] may try again.
  Future<Duration> availableIn(String key, int maxAttempts, Duration decay) =>
      store.availableIn(_keyOf(key), maxAttempts, decay);

  /// Forgets the attempts of [key] (after a successful login, say). While
  /// the store cannot be reached this does not throw, unless the store fails
  /// closed: the count there then stays until its window ends.
  ///
  /// Attempts of the same window whose key was written in another way
  /// ([storeKey]) stay counted for whoever writes it so: with `Ana@x.io`,
  /// who has signed in, `ana@x.io` is not let off, who may be another
  /// person.
  Future<void> clear(String key) => store.clear(_keyOf(key));

  /// Forgets every attempt.
  Future<void> flush() => store.flush();
}

/// 429 with `Retry-After` and `X-RateLimit-*` headers.
final class ThrottleRequestsException extends HttpException {
  /// A 429 with the throttle headers.
  const ThrottleRequestsException({
    String message = 'Too Many Attempts.',
    super.headers,
  }) : super(429, message);
}

/// `throttle:60,1` (max attempts, decay minutes) or `throttle:api`
/// (named limiter). Adds `X-RateLimit-Limit`/`X-RateLimit-Remaining` to
/// responses and answers 429 with `Retry-After` when exceeded.
final class ThrottleMiddleware
    implements PrioritizedMiddleware, MiddlewareStep {
  @override
  MiddlewarePriority get priority => MiddlewarePriority.throttle;

  /// [maxAttempts] per [decay], or the limiter named [limiterName].
  const ThrottleMiddleware({
    this.maxAttempts = 60,
    this.decay = const Duration(minutes: 1),
    this.limiterName,
    this.prefix = '',
    this.limiter,
    this.userKeyResolver,
    this.failClosed = false,
  });

  /// Parses alias parameters (`['60', '1']` or `['api']`).
  factory ThrottleMiddleware.fromParams(
    List<String> params, {
    RateLimiter? limiter,
    FutureOr<Object?> Function(Request request)? userKeyResolver,
  }) {
    if (params.isEmpty) {
      return ThrottleMiddleware(
        limiter: limiter,
        userKeyResolver: userKeyResolver,
      );
    }
    final max = int.tryParse(params.first);
    if (max == null) {
      return ThrottleMiddleware(
        limiterName: params.first,
        limiter: limiter,
        userKeyResolver: userKeyResolver,
      );
    }
    final minutes = params.length > 1 ? double.tryParse(params[1]) ?? 1 : 1;
    return ThrottleMiddleware(
      maxAttempts: max,
      decay: Duration(milliseconds: (minutes * 60000).round()),
      limiter: limiter,
      userKeyResolver: userKeyResolver,
    );
  }

  /// The attempts allowed per window, without a named limiter.
  final int maxAttempts;

  /// The window, without a named limiter.
  final Duration decay;

  /// The named limiter applied, when there is one.
  final String? limiterName;

  /// Key prefix separating independent throttles sharing a resolver.
  final String prefix;

  /// The limiter counting. Null uses the application's (the [RateLimiter]
  /// of the container: its store and named limiters), or, outside an
  /// application, one in this isolate's memory.
  final RateLimiter? limiter;

  /// Returns the authenticated user's id (or `null` for guests) so limits
  /// follow the user instead of the IP.
  final FutureOr<Object?> Function(Request request)? userKeyResolver;

  /// Whether every limit of this middleware fails closed (as
  /// [Limit.failClosed]): a request the store cannot count gets the 429.
  final bool failClosed;

  @override
  Future<Response> handle(Request request, Next next) =>
      runStep(this, request, next);

  /// Counts [request]: at once where its limits, their keys and the counters
  /// are there at once, as with the counters in this isolate.
  @internal
  @override
  FutureOr<Response?> before(Request request) {
    final limiter =
        this.limiter ??
        Container.current.tryMake<RateLimiter>() ??
        _defaultLimiter;
    final name = limiterName;
    final limits = name == null
        ? <Limit>[Limit(maxAttempts: maxAttempts, decay: decay)]
        : limiter._limitsFor(name, request);
    return limits is Future<List<Limit>>
        ? limits.then((limits) => _count(request, limiter, limits, 0, null))
        : _count(request, limiter, limits, 0, null);
  }

  /// The headers of the strictest limit that [before] counted.
  @internal
  @override
  Response after(Request request, Response response) {
    // The last one of this middleware: one that stands behind it may have
    // counted too, and its way back may have failed.
    var counted = throttledOf[request];
    while (counted != null && !identical(counted.by, this)) {
      counted = counted.outer;
    }
    if (counted == null) {
      return response;
    }
    throttledOf[request] = counted.outer;
    if (counted.limit == null) {
      return response;
    }
    final own = response.isOwn
        ? response
        : response.withOwnHeaders(response.headers.copy());
    own.headers
      ..setOwn('x-ratelimit-limit', '${counted.limit}')
      ..setOwn('x-ratelimit-remaining', '${counted.remaining}');
    return own;
  }

  /// Counts the attempt under [limits], from the one at [from] on; [strictest]
  /// is the result with the fewest attempts left of those in front of it. The
  /// refusal, or null to go on.
  FutureOr<Response?> _count(
    Request request,
    RateLimiter limiter,
    List<Limit> limits,
    int from,
    RateLimitResult? strictest,
  ) {
    var least = strictest;
    for (var at = from; at < limits.length; at++) {
      final limit = limits[at];
      if (limit.isUnlimited) {
        continue;
      }
      final FutureOr<String> signature = switch (limit.key) {
        final key? => '$key',
        null => _signature(request),
      };
      final FutureOr<RateLimitResult> result = signature is String
          ? _attempt(limiter, limits, limit, signature)
          : signature.then(
              (signature) => _attempt(limiter, limits, limit, signature),
            );
      if (result is! RateLimitResult) {
        final before = least;
        return result.then(
          (result) =>
              _refusal(request, limit, result) ??
              _count(
                request,
                limiter,
                limits,
                at + 1,
                _stricter(before, result),
              ),
        );
      }
      final refusal = _refusal(request, limit, result);
      if (refusal != null) {
        return refusal;
      }
      least = _stricter(least, result);
    }
    throttledOf[request] = Throttled(
      this,
      least?.limit,
      least?.remaining,
      throttledOf[request],
    );
    return null;
  }

  static RateLimitResult _stricter(
    RateLimitResult? least,
    RateLimitResult result,
  ) => least == null || result.remaining < least.remaining ? result : least;

  FutureOr<RateLimitResult> _attempt(
    RateLimiter limiter,
    List<Limit> limits,
    Limit limit,
    String signature,
  ) {
    // Two limits with one key would share its counter: a request would
    // count twice, in a window as long as the first one's. As Laravel's
    // `Limit::fallbackKey`, which `RateLimiter::limiter` gives them. One
    // without a key always, for another may name what it counts under.
    final own =
        limits.length > 1 && (limit.key == null || _sharesKey(limit, limits))
        ? '$signature:attempts:${limit.maxAttempts}'
              ':decay:${limit.decay.inMilliseconds}'
        : signature;
    return limiter._attempt(
      '$prefix${limiterName ?? ''}:$own',
      limit.maxAttempts,
      limit.decay,
      limit.algorithm,
      failClosed || limit.failClosed,
    );
  }

  /// The answer to an attempt over [limit]: null when it is not, and thrown
  /// where the limit has no response of its own.
  static Response? _refusal(
    Request request,
    Limit limit,
    RateLimitResult result,
  ) {
    if (result.allowed) {
      return null;
    }
    final retry = result.retryAfter ?? Duration.zero;
    final seconds = (retry.inMilliseconds / 1000).ceil();
    final blocked = <String, String>{
      'retry-after': '$seconds',
      'x-ratelimit-limit': '${result.limit}',
      'x-ratelimit-remaining': '0',
      'x-ratelimit-reset': '${result.resetAt.millisecondsSinceEpoch ~/ 1000}',
    };
    final builder = limit.responseBuilder;
    if (builder != null) {
      return builder(request, blocked);
    }
    throw ThrottleRequestsException(headers: blocked);
  }

  static bool _sharesKey(Limit limit, List<Limit> limits) => limits
      .where((other) => _keyOf(other) == _keyOf(limit))
      .skip(1)
      .isNotEmpty;

  /// In its plain spelling: all others are counted with it.
  static String _keyOf(Limit limit) => plainSpelling('${limit.key ?? ''}');

  /// The key of a limit without its own: the user's id when
  /// [userKeyResolver] finds one, else the matched route's domain and the
  /// client address, as Laravel's `ThrottleRequests::resolveRequestSignature`
  /// (`$route->getDomain().'|'.$request->ip()`; the [RateLimiter] hashes
  /// the whole key, [RateLimiter.storeKey]). Never the
  /// request's `Host` header, which the client chooses: one client sending
  /// a different `Host` per request would get a bucket per value. Every
  /// route under one `throttle:` limit and domain shares the client's
  /// bucket, as in Laravel; give a route its own with a named limiter.
  FutureOr<String> _signature(Request request) {
    final user = userKeyResolver?.call(request);
    return user is Future<Object?>
        ? user.then((user) => _signatureOf(user, request))
        : _signatureOf(user, request);
  }

  static String _signatureOf(Object? user, Request request) => user != null
      ? 'user:$user'
      : '${request.route?.domainPattern?.source ?? ''}|${request.ip}';

  static final RateLimiter _defaultLimiter = RateLimiter();
}
