part of 'application.dart';

/// Rate limits counted in a [CacheStore] (`CACHE_LIMITER`, Laravel's
/// `cache.limiter`): with the `database` store, every machine sharing the
/// database shares the limits (scope `cluster`).
///
/// Laravel's cache algorithm: a `<key>:timer` entry holds the end of the
/// window and `<key>` the hits, both expiring with it. An attempt is refused
/// before it is counted, as in Laravel's middleware, so blocked requests are
/// not counted. Those that come in the same moment as the last one allowed
/// are, and stay so until the window ends.
///
/// It lives in the composition root because it joins the cache module and
/// the HTTP rate limiter, which may not import each other.
///
/// A [RateCounterStore] (daravel_redis) also counts [Limit.slidingWindow]
/// and [Limit.gcra], each under a key of its own.
///
/// All spellings of a key are one count. What is not written in the plain
/// one is counted once more (`<key>:others`), so that [clear] may forget the
/// count of all for the plain spelling: the others have no attempt more for
/// that. Another spelling that is cleared is counted by itself alone from
/// then on, until the window ends (`<key>:own`). So a key in its plain
/// spelling, as nearly every one is, costs an attempt nothing more.
///
/// While the cache store throws, the attempts are counted in [fallback], on
/// this server alone, and [onError] is told: an outage neither takes a page
/// down nor lifts a limit. [failClosed], or the limit's own
/// [Limit.failClosed], refuses them instead. Either way the result is
/// [RateLimitResult.degraded]. A counter the store cannot count in, because
/// what is there is no number, is counted there too, until its entry ends;
/// SQLite and the stores in memory and in files start it over instead. In both
/// cases [attempts], [availableIn] and [clear] use [fallback] as well, and
/// throw with [failClosed].
///
/// In a `DB.transaction` on the connection of a [DatabaseStore] every call
/// throws an error after which that transaction cannot go on
/// ([_endsTransaction]).
final class CacheRateLimitStore implements AlgorithmRateLimitStore {
  /// [store] is resolved on first use (the cache is built after the
  /// limiter at boot).
  CacheRateLimitStore(
    this._store, {
    this.prefix = 'rate_limiter:',
    this.onError,
    this.failClosed = false,
    RateLimitStore? fallback,
  }) : fallback = fallback ?? MemoryRateLimitStore();

  /// Counts while the cache store cannot: this isolate's memory by default,
  /// the coordinator (all isolates of the server) in an application. Its
  /// counts are its own, so the shared ones go on where they were
  /// afterwards.
  final RateLimitStore fallback;

  /// Called when the cache store fails while counting an attempt.
  final void Function(Object error)? onError;

  /// Whether every attempt the cache store cannot count is refused, for
  /// every limit, instead of counted in [fallback]. [Limit.failClosed] does
  /// it for one limit only.
  final bool failClosed;

  final CacheStore Function() _store;

  /// The key prefix of the counters.
  final String prefix;
  CacheStore? _resolved;

  /// The cache store holding them.
  CacheStore get store => _resolved ??= _store();

  @override
  StateScope get scope => store.scope;

  /// Whether a call made now is part of a transaction of the application. To
  /// be asked before the call, which may end it. The one around a
  /// refreshDatabase test does not count: the code under test did not open it.
  bool get _inTransaction {
    final CacheStore store;
    try {
      store = this.store;
    } on Exception {
      return false;
    }
    return store is DatabaseStore &&
        store.db.inTransactionOn(store.connection) &&
        store.db.applicationTransactionLevel(connection: store.connection) > 0;
  }

  /// Whether the transaction a call was part of ([_inTransaction]) is lost
  /// with [error], or to be started again. The error is that transaction's
  /// then, whatever [failClosed] says: counting on would leave the
  /// application with queries that are refused, or that run outside it, and
  /// `attempts:` starts it again only when it hears of the error.
  Future<bool> _endsTransaction(Object error) async {
    final store = _resolved;
    return store is DatabaseStore &&
        await store.db.endsTransaction(error, connection: store.connection);
  }

  static int get _nowMs => Clock.now().toUtc().millisecondsSinceEpoch;

  static int _int(Object? value) => switch (value) {
    final int value => value,
    final num value => value.toInt(),
    final String value => int.tryParse(value) ?? 0,
    _ => 0,
  };

  /// A store that cannot be read is an error, which [_ask] answers: a miss
  /// would say that nobody has used the limit. A damaged entry is a miss:
  /// what it counted is lost, the hits start over with the next attempt, and
  /// an error would leave the limit off until somebody removes the entry.
  static Future<Object?> _read(CacheStore store, String key) async {
    try {
      return await _strict(store, key);
    } on DamagedCacheEntryException {
      return null;
    }
  }

  static Future<Object?> _strict(CacheStore store, String key) =>
      store is StrictReadCacheStore ? store.getStrict(key) : store.get(key);

  /// The end of the window; a damaged one is lost, and the window starts
  /// again, since `add` leaves its entry alone.
  static Future<Object?> _windowEnd(
    CacheStore store,
    String key,
    Duration decay,
  ) async {
    try {
      return await _strict(store, key);
    } on DamagedCacheEntryException {
      final end = _nowMs + decay.inMilliseconds;
      await store.put(key, end, ttl: decay);
      return end;
    }
  }

  /// Where a [WindowCounterStore] keeps the window of [key]: a key of its
  /// own, since its value format differs from the two-key algorithm's.
  String _windowKey(String key) => '$prefix$key:window';

  /// The key that every spelling of [shared] but the plain one is counted
  /// under, beside [shared].
  static String _othersOf(String shared) => '$shared:others';

  /// Where it is noted that [key] was cleared and is counted by itself.
  String _ownCountKey(String key) => '$prefix$key:own';

  /// The keys that [key] is counted under: itself in the plain spelling;
  /// else that of all and that of the others, or its own alone since it was
  /// cleared.
  Future<List<String>> _countsOf(String key) async {
    if (!isSpelledKey(key) || await _read(store, _ownCountKey(key)) != null) {
      return [key];
    }
    final shared = sharedKey(key);
    return [shared, _othersOf(shared)];
  }

  /// Counts an attempt of [key] by [count] under each key it is counted
  /// under, unless one before refuses it. The answer is that of the count
  /// with the fewest attempts left.
  Future<RateLimitResult> _countEach(
    String key,
    Future<RateLimitResult> Function(String key) count,
  ) async {
    RateLimitResult? fewest;
    for (final counted in await _countsOf(key)) {
      final result = await count(counted);
      if (!result.allowed) {
        return result;
      }
      if (fewest == null || result.remaining < fewest.remaining) {
        fewest = result;
      }
    }
    return fewest!;
  }

  /// The higher of what [ask] says of each key that [key] is counted under.
  Future<int> _highest(String key, Future<int> Function(String key) ask) async {
    var highest = 0;
    for (final counted in await _countsOf(key)) {
      highest = max(highest, await ask(counted));
    }
    return highest;
  }

  @override
  Future<RateLimitResult> attempt(
    String key,
    int maxAttempts,
    Duration decay,
  ) => _guard(
    key,
    key,
    maxAttempts,
    decay,
    () => _countEach(key, (key) => _attempt(key, maxAttempts, decay)),
  );

  /// Keys whose counter the database could not read as a number (a value
  /// another writer stored under the key): reported once each ([_guard]).
  /// Bounded, oldest first.
  final Set<String> _unreadable = <String>{};

  /// Runs [count], and counts in [fallback] (or refuses, with [failClosed])
  /// when the cache store throws: a database or Redis blip must not turn
  /// every throttled route into a 500. The result is then
  /// [RateLimitResult.degraded], so a [Limit.failClosed] limit refuses it.
  ///
  /// A counter the database cannot convert to a number (PostgreSQL's
  /// `22P02`, MySQL's `1292`: something else is stored under the key) takes
  /// the same path, but [onError] hears of it once per key, not on every
  /// request. One that ends the transaction is thrown ([_endsTransaction]).
  Future<RateLimitResult> _guard(
    String key,
    String fallbackKey,
    int maxAttempts,
    Duration decay,
    Future<RateLimitResult> Function() count,
  ) async {
    final inTransaction = _inTransaction;
    try {
      final result = await count();
      // Counting again: a later unreadable value is reported again.
      _unreadable.remove(key);
      return result;
    } on Exception catch (error) {
      if (inTransaction && await _endsTransaction(error)) {
        rethrow;
      }
      if (!await _isUnreadableCounter(error, key) || _unreadable.add(key)) {
        if (_unreadable.length > 1000) {
          _unreadable.remove(_unreadable.first);
        }
        onError?.call(error);
      }
      return failClosed
          ? RateLimitResult.refusedUncounted(maxAttempts)
          : (await fallback.attempt(
              fallbackKey,
              maxAttempts,
              decay,
            )).asDegraded();
    }
  }

  /// Whether [error] is the database store refusing the counter of [key] as
  /// a number (a data exception), not the database failing. A window key
  /// longer than the `key` column (255 characters) makes a data exception
  /// too ("too long"), reported every time: it is not the counter's value.
  Future<bool> _isUnreadableCounter(Exception error, String key) async {
    final store = _resolved;
    return error is QueryException &&
        store is DatabaseStore &&
        _windowKey(key).runes.length <= 255 &&
        await store.db.isDataException(error, connection: store.connection);
  }

  Future<RateLimitResult> _attempt(
    String key,
    int maxAttempts,
    Duration decay,
  ) async {
    final store = this.store;
    if (store is WindowCounterStore) {
      // One round trip (the database store's single upsert).
      final hit = await store.hitWindow(_windowKey(key), maxAttempts, decay);
      return RateLimitResult(
        allowed: hit.allowed,
        limit: maxAttempts,
        remaining: hit.allowed ? maxAttempts - hit.hits : 0,
        resetAt: hit.resetAt,
        retryAfter: hit.allowed ? null : _until(hit.resetAt),
      );
    }
    final hitsKey = '$prefix$key';
    final timerKey = '$hitsKey:timer';
    await store.add(timerKey, _nowMs + decay.inMilliseconds, ttl: decay);
    if (_int(await _read(store, hitsKey)) >= maxAttempts) {
      return _refused(store, timerKey, maxAttempts, decay);
    }
    final added = await store.add(hitsKey, 0, ttl: decay);
    final hits = await store.increment(hitsKey);
    if (!added && hits == 1) {
      // Either the counter expired between add and increment (increment
      // then created it without a lifetime), or another request added it
      // and has not incremented yet. Laravel resets it to 1, which loses
      // that other request's hit; giving it a lifetime keeps the count.
      final store = this.store;
      if (store is TouchableCacheStore) {
        await store.touch(hitsKey, decay);
      } else {
        await store.put(hitsKey, 1, ttl: decay);
      }
    }
    if (hits > maxAttempts) {
      // Others took the last places since the count was read. Not paid back:
      // the window may have ended by now, and the next one would have a
      // place too many.
      return _refused(store, timerKey, maxAttempts, decay);
    }
    return RateLimitResult(
      allowed: true,
      limit: maxAttempts,
      remaining: maxAttempts - hits,
      resetAt: await _resetAt(store, timerKey, decay),
    );
  }

  static Future<RateLimitResult> _refused(
    CacheStore store,
    String timerKey,
    int maxAttempts,
    Duration decay,
  ) async {
    final resetAt = await _resetAt(store, timerKey, decay);
    return RateLimitResult(
      allowed: false,
      limit: maxAttempts,
      remaining: 0,
      resetAt: resetAt,
      retryAfter: _until(resetAt),
    );
  }

  static Future<DateTime> _resetAt(
    CacheStore store,
    String timerKey,
    Duration decay,
  ) async {
    final end = _int(await _windowEnd(store, timerKey, decay));
    return DateTime.fromMillisecondsSinceEpoch(
      end == 0 ? _nowMs + decay.inMilliseconds : end,
      isUtc: true,
    );
  }

  @override
  bool supports(RateLimitAlgorithm algorithm) =>
      algorithm == RateLimitAlgorithm.fixedWindow || store is RateCounterStore;

  @override
  Future<RateLimitResult> attemptWith(
    RateLimitAlgorithm algorithm,
    String key,
    int maxAttempts,
    Duration decay,
  ) => _guard(
    key,
    // Beside a fixed window of the same key, as in the store.
    _ownKey(key, algorithm),
    maxAttempts,
    decay,
    () => _countEach(
      key,
      (key) => _attemptWith(algorithm, key, maxAttempts, decay),
    ),
  );

  static String _ownKey(String key, RateLimitAlgorithm algorithm) =>
      algorithm == RateLimitAlgorithm.fixedWindow
      ? key
      : '${algorithm.name}:$key';

  Future<RateLimitResult> _attemptWith(
    RateLimitAlgorithm algorithm,
    String key,
    int maxAttempts,
    Duration decay,
  ) async {
    final store = this.store;
    if (store is! RateCounterStore ||
        algorithm == RateLimitAlgorithm.fixedWindow) {
      return _attempt(key, maxAttempts, decay);
    }
    final hit = algorithm == RateLimitAlgorithm.gcra
        ? await store.hitGcra('$prefix$key:gcra', maxAttempts, decay)
        : await store.hitSlidingWindow(
            '$prefix$key:sliding',
            maxAttempts,
            decay,
          );
    return RateLimitResult(
      allowed: hit.allowed,
      limit: maxAttempts,
      remaining: hit.remaining,
      resetAt: DateTime.fromMillisecondsSinceEpoch(
        _nowMs + hit.resetIn.inMilliseconds,
        isUtc: true,
      ),
      retryAfter: hit.allowed ? null : hit.retryAfter,
    );
  }

  static Duration _until(DateTime resetAt) {
    final left = resetAt.millisecondsSinceEpoch - _nowMs;
    return Duration(milliseconds: left > 0 ? left : 0);
  }

  /// What [ask] reads in the cache store, or [own] in [fallback] when it
  /// cannot be read there: [_guard] counts there meanwhile, so an outage does
  /// not lift a limit that is asked before it is counted. Throws instead when
  /// [failClosed], or when the error ends a transaction ([_endsTransaction]).
  /// A damaged counter is told by the attempts on it.
  Future<T> _ask<T>(Future<T> Function() ask, Future<T> Function() own) async {
    final inTransaction = _inTransaction;
    try {
      return await ask();
    } on Exception catch (error) {
      if (failClosed || inTransaction && await _endsTransaction(error)) {
        rethrow;
      }
      if (error is! DamagedCacheEntryException) {
        onError?.call(error);
      }
      return own();
    }
  }

  @override
  Future<int> attempts(String key, Duration decay) =>
      _ask(() => _highest(key, _attempts), () => fallback.attempts(key, decay));

  Future<int> _attempts(String key) async {
    final store = this.store;
    return store is WindowCounterStore
        ? (await store.currentWindow(_windowKey(key)))?.hits ?? 0
        : _int(await _read(store, '$prefix$key'));
  }

  @override
  Future<Duration> availableIn(String key, int maxAttempts, Duration decay) =>
      _ask(
        () async => Duration(
          milliseconds: await _highest(
            key,
            (key) async =>
                (await _availableIn(key, maxAttempts, decay)).inMilliseconds,
          ),
        ),
        () => fallback.availableIn(key, maxAttempts, decay),
      );

  Future<Duration> _availableIn(
    String key,
    int maxAttempts,
    Duration decay,
  ) async {
    final store = this.store;
    if (store is WindowCounterStore) {
      final window = await store.currentWindow(_windowKey(key));
      return window == null || window.hits < maxAttempts
          ? Duration.zero
          : _until(window.resetAt);
    }
    if (await _attempts(key) < maxAttempts) {
      return Duration.zero;
    }
    final resetAtMs = _int(await _windowEnd(store, '$prefix$key:timer', decay));
    return resetAtMs == 0
        ? Duration.zero
        : _until(DateTime.fromMillisecondsSinceEpoch(resetAtMs, isUtc: true));
  }

  /// When the window ends that is counted under [key], in milliseconds since
  /// the epoch; 0 without one.
  Future<int> _endOf(String key) async {
    final store = this.store;
    if (store is! WindowCounterStore) {
      return _int(await _read(store, '$prefix$key:timer'));
    }
    try {
      final window = await store.currentWindow(_windowKey(key));
      return window?.resetAt.millisecondsSinceEpoch ?? 0;
    } on DamagedCacheEntryException {
      return 0;
    }
  }

  /// Has [key] counted by itself from now on, for as long as attempts of it
  /// may be left in the counts it was part of.
  Future<void> _countByItself(String key) async {
    final shared = sharedKey(key);
    final left =
        max(await _endOf(shared), await _endOf(_othersOf(shared))) - _nowMs;
    final store = this.store;
    // What is counted by another algorithm does not say when it ends.
    if (left > 0 || store is RateCounterStore) {
      await store.put(
        _ownCountKey(key),
        1,
        ttl: left > 0 ? Duration(milliseconds: left) : const Duration(days: 1),
      );
    }
  }

  /// Forgets the attempts of [key]; those of the same window that were
  /// written in another way stay counted for whoever writes them so. While
  /// the cache store cannot be reached, [onError] is told and only what
  /// [fallback] counted is forgotten: the shared count stays until its
  /// window ends. Throws instead when [failClosed], or when the error ends a
  /// transaction ([_endsTransaction]).
  @override
  Future<void> clear(String key) async {
    final inTransaction = _inTransaction;
    _unreadable.remove(key);
    try {
      for (final algorithm in RateLimitAlgorithm.values) {
        await fallback.clear(_ownKey(key, algorithm));
      }
    } on CoordinatorException {
      // What counts in an outage must not fail while there is none.
    }
    try {
      final store = this.store;
      if (isSpelledKey(key)) {
        await _countByItself(key);
      }
      await store.forget('$prefix$key');
      await store.forget('$prefix$key:timer');
      final forget = store is CounterForgettingCacheStore
          ? store.forgetCounter
          : store.forget;
      await forget(_windowKey(key));
      await forget('$prefix$key:sliding');
      await forget('$prefix$key:gcra');
    } on Exception catch (error) {
      if (failClosed || inTransaction && await _endsTransaction(error)) {
        rethrow;
      }
      onError?.call(error);
    }
  }

  /// Not supported: the cache is shared with the application, so flushing it
  /// would drop everything; [clear] keys one by one.
  @override
  Future<void> flush() => throw UnsupportedError(
    'CacheRateLimitStore cannot flush a shared cache store; clear(key) '
    'each limit instead.',
  );
}
