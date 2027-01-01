import 'dart:async';
import 'dart:isolate';
import 'dart:math';

import '../foundation/clock.dart';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../database/database_manager.dart';
import '../database/schema/blueprint.dart';
import '../database/schema/keeps_tables.dart';
import '../database/schema/migration.dart';
import '../database/schema/schema_builder.dart';
import '../foundation/config.dart';
import '../foundation/cancellation.dart';
import '../foundation/env.dart';
import '../foundation/container.dart';
import '../foundation/exceptions.dart';
import '../foundation/lock_extensions.dart';
import '../foundation/shared_result.dart';
import '../foundation/wait_marks.dart';
import '../server/coordinator.dart';
import 'stores.dart';
import 'tags.dart';

/// Backing store contract (BLUEPRINT_V2 §7.7). Values must be
/// JSON-serializable for the file/database stores.
abstract interface class CacheStore {
  /// Where the values live: one isolate, the process, or the cluster.
  StateScope get scope;

  /// The value of [key], or null.
  Future<Object?> get(String key);

  /// The values of [keys], null for the missing ones.
  Future<Map<String, Object?>> many(List<String> keys);

  /// Stores [value] for [ttl] (`null` = forever).
  Future<void> put(String key, Object? value, {Duration? ttl});

  /// Stores every entry of [values], for [ttl] or forever.
  Future<void> putMany(Map<String, Object?> values, {Duration? ttl});

  /// Stores only when [key] is absent (atomic per store scope).
  Future<bool> add(String key, Object? value, {Duration? ttl});

  /// Adds [by] to the integer under [key] and returns the new value.
  Future<int> increment(String key, [int by = 1]);

  /// Subtracts [by] from the integer under [key] and returns the new value.
  Future<int> decrement(String key, [int by = 1]);

  /// Stores [value] under [key] with no expiry.
  Future<void> forever(String key, Object? value);

  /// Removes [key]; returns whether it existed.
  Future<bool> forget(String key);

  /// Removes every value.
  Future<void> flush();

  /// Takes the lock [name] for [owner] during [ttl]; returns whether it
  /// was free.
  Future<bool> acquireLock(String name, String owner, Duration ttl);

  /// Releases the lock [name] if [owner] holds it; returns whether it did.
  Future<bool> releaseLock(String name, String owner);

  /// Releases the lock [name] whoever holds it.
  Future<void> forceReleaseLock(String name);

  /// The owner of the lock [name], or null when it is free.
  Future<String?> lockOwner(String name);
}

/// A store of [StateScope.process] whose values and locks the other processes
/// of this machine share, and that keeps them when the process ends: files on
/// its disk (the `file` store). `APP_PROCESSES` above 1 then accepts it, and
/// `APP_CLUSTERED=true` does not. It adds no member; a store that wraps such a
/// store implements it too.
abstract interface class MachineCacheStore implements CacheStore {}

/// A store that can change how long a key lives without rewriting its value
/// (Laravel's `Cache::touch`), so a concurrent `increment` is never lost.
abstract interface class TouchableCacheStore implements CacheStore {
  /// Makes [key] expire [ttl] from now; `false` when [key] is missing.
  Future<bool> touch(String key, Duration ttl);
}

/// A store that can write a value only where it still holds one, in one step
/// (Redis `SET ... XX`), so that a [CacheStore.forget] at the same moment is
/// not undone. [CacheRepository.replace] of a store without it asks first
/// and writes then.
abstract interface class ReplacingCacheStore implements CacheStore {
  /// Stores [value] under [key] for [ttl], or forever, if [key] holds a
  /// value; `false`, and nothing stored, when it is missing or expired.
  Future<bool> replace(String key, Object? value, {Duration? ttl});
}

/// A store that can say that it could not be read. `get` and `many` of a
/// store may take an error for a miss, so that a page is computed rather
/// than refused while the cache is gone (daravel_redis's stores, the `file`
/// store); a caller for whom a miss decides something (a revoked token, a
/// session) must not. A store whose `get` and `many` throw such an error
/// need not implement this: [CacheRepository.getStrict] reads it as it is.
///
/// A store that wraps another passes these on to the store it wraps, or a
/// strict read through it is no stricter than [CacheStore.get].
abstract interface class StrictReadCacheStore implements CacheStore {
  /// [get], throwing when the store could not be read: null only when it
  /// holds no value for [key].
  Future<Object?> getStrict(String key);

  /// [many], throwing when the store could not be read.
  Future<Map<String, Object?>> manyStrict(List<String> keys);
}

/// What [StrictReadCacheStore.getStrict] throws for an entry that is there
/// and cannot be understood: a file of the `file` store that a power loss
/// left empty or cut off. Unlike an outage it does not pass: the value is
/// lost, and the entry stays until a write or `forget` replaces it, or until
/// its time to live ends where that can still be read. `get` takes it for a
/// miss.
///
/// Whoever reads strictly decides what it means. A revocation or a used
/// nonce was there, so the answer is not "never seen"; a lost session is one
/// that ended.
final class DamagedCacheEntryException implements Exception {
  /// The entry kept at [location] is damaged.
  const DamagedCacheEntryException(this.location);

  /// Where the store keeps the entry (the path of its file). Not the key,
  /// which may be a secret, such as the id of a session.
  final String location;

  @override
  String toString() =>
      'DamagedCacheEntryException: the cache entry $location is damaged '
      '(empty, cut off or not one of this store)';
}

/// What a store throws, from [StrictReadCacheStore.getStrict], a write or a
/// lock, when it cannot be reached or says that it cannot serve now
/// (daravel_redis's `RedisConnectionException` and
/// `RedisUnavailableException`, the [CoordinatorOverloaded] and
/// [CoordinatorTimeoutException] of the `process` store), as opposed to one
/// that refused what it was asked. [CacheRepository.remember] and [CacheRepository.flexible] then
/// compute without the store; a store of your own gets the same by throwing
/// an exception that implements this.
abstract interface class CacheUnreachableException implements Exception {}

/// A store whose `flush()` keeps its locks (Laravel's `ArrayStore` and
/// `DatabaseStore` flush keep theirs): [flushLocks] releases every lock,
/// whoever holds it.
abstract interface class LockFlushingCacheStore implements CacheStore {
  /// Releases every lock of the store.
  Future<void> flushLocks();
}

/// A store whose locks their owner can extend (#565): [refreshLock] checks
/// the owner and sets the new end in one step, so a lock that expired, or
/// that another owner took meanwhile, is never extended. Laravel's locks
/// have no such call. Every store of the framework has it ([Lock.refresh]
/// uses it); a store of another package may not.
abstract interface class LockRefreshingCacheStore implements CacheStore {
  /// Makes the lock [name] last [ttl] from now when [owner] holds it and
  /// it has not expired; returns whether it did. A free lock stays free.
  Future<bool> refreshLock(String name, String owner, Duration ttl);
}

/// A store holding expired entries until they are read (files, rows):
/// [pruneExpired] deletes them, and the expired locks.
abstract interface class PrunableCacheStore implements CacheStore {
  /// Deletes the expired values and locks; returns how many it deleted.
  Future<int> pruneExpired();
}

/// A store that counts fixed-window hits in one atomic step, for rate limits
/// over the network (`CACHE_LIMITER=database`): one round trip per attempt
/// instead of a read-modify-write sequence.
abstract interface class WindowCounterStore implements CacheStore {
  /// Counts a hit on [key] unless [maxHits] were already counted in its
  /// window, which [window] starts when [key] has none. `allowed` says
  /// whether this hit was counted; `hits` never exceeds [maxHits].
  Future<({bool allowed, int hits, DateTime resetAt})> hitWindow(
    String key,
    int maxHits,
    Duration window,
  );

  /// Hits counted in the current window of [key], or null without one. A
  /// [DamagedCacheEntryException] when what is there is no number and
  /// [hitWindow] fails on it; null when [hitWindow] starts it over.
  Future<({int hits, DateTime resetAt})?> currentWindow(String key);
}

/// A store that counts rate limits as a sliding window or with the generic
/// cell rate algorithm, in one atomic step on the server's clock
/// (daravel_redis). `resetIn` is how long until the key holds no hits;
/// `retryAfter` how long until a refused hit would be counted.
abstract interface class RateCounterStore implements CacheStore {
  /// Counts a hit of [key] in a sliding window of [maxHits] per [window].
  Future<({bool allowed, int remaining, Duration resetIn, Duration retryAfter})>
  hitSlidingWindow(String key, int maxHits, Duration window);

  /// Counts a hit of [key] with the generic cell rate algorithm.
  Future<({bool allowed, int remaining, Duration resetIn, Duration retryAfter})>
  hitGcra(String key, int maxHits, Duration window);
}

/// A store that counts rate limits apart from its values (the `tiered` store
/// of daravel_redis), so that `forget` does not reach them: [forgetCounter]
/// does, for what [WindowCounterStore] and [RateCounterStore] count.
abstract interface class CounterForgettingCacheStore implements CacheStore {
  /// Deletes the count of [key], and leaves the value under [key] alone.
  Future<void> forgetCounter(String key);
}

/// Raised by [Lock.block] when the lock cannot be obtained in time.
final class LockTimeoutException extends DaravelException {
  /// The lock [name] could not be taken within [timeout].
  LockTimeoutException(String name, Duration timeout)
    : super(
        'Could not acquire lock [$name] within ${timeout.inMilliseconds}ms.',
      );
}

/// [CacheRepository.flexible] found a value under its key that is not of the
/// type it was asked for: told to [CacheRepository.onRefreshError], once per
/// type and isolate, never thrown.
final class CacheTypeException extends DaravelException {
  /// [found] is stored under [key], and [wanted] was asked for.
  CacheTypeException(String key, Type found, Type wanted)
    : super(
        'Cache.flexible found a $found under [$key] and was asked for a '
        '$wanted, so its callback runs on every call. A store that keeps '
        'JSON (redis, file, database) gives a collection back without its '
        'types: ask for List<Object?> or Map<String, Object?> and cast what '
        'you get.',
      );
}

/// An atomic lock (Laravel `Cache::lock`). Semantics are **fail-closed**:
/// a coordinator error surfaces as an exception instead of a false "got it".
final class Lock {
  /// A lock named [name] held for [ttl] by [owner] (a random id by default).
  Lock(
    this._store,
    this.name, {
    this.ttl = const Duration(seconds: 10),
    String? owner,
  }) : owner = owner ?? _randomOwner();

  final CacheStore _store;

  /// The lock's name.
  final String name;

  /// How long the lock lasts unless released.
  final Duration ttl;

  /// Who holds it; pass the same owner to release it from another process.
  final String owner;

  /// Tries once; with [callback], runs it while holding the lock and
  /// releases afterwards.
  Future<bool> get([FutureOr<void> Function()? callback]) async {
    if (!await acquire()) {
      return false;
    }
    if (callback != null) {
      await _releasedAfter(callback);
    }
    return true;
  }

  /// Runs [callback] under the lock, and releases that. When both fail it is
  /// the error of [callback] that the caller gets: a store that is gone is
  /// often why, and the lock ends with its [ttl].
  Future<T> _releasedAfter<T>(FutureOr<T> Function() callback) async {
    final T result;
    try {
      result = await callback();
    } on Object {
      try {
        await release();
      } on Object {
        // See above.
      }
      rethrow;
    }
    await release();
    return result;
  }

  /// Waits up to [timeout] (polling every [interval], and a last time as
  /// [timeout] ends) then runs [callback]. The last try begins late, and may
  /// still take the lock, when the isolate is busy as [timeout] ends.
  /// A try the coordinator did not answer in time counts as not acquired
  /// (the store has released whatever it may have taken), so a stalled
  /// coordinator ends in [LockTimeoutException] like a held lock.
  ///
  /// Under a [CancellationToken] that is cancelled, the wait ends within
  /// about 10 ms with [OperationCancelledException], and the lock
  /// is not taken: one acquired as the token was cancelled is given back.
  /// A [callback] already running is left to finish.
  Future<T> block<T>(
    Duration timeout,
    FutureOr<T> Function() callback, {
    Duration interval = const Duration(milliseconds: 100),
  }) async {
    final mark = WaitMark.enter(WaitKind.lock, name);
    try {
      await _acquireWithin(timeout, interval);
    } finally {
      mark?.leave();
    }
    return _releasedAfter(callback);
  }

  /// The wait of [block]: returns once the lock is held.
  Future<void> _acquireWithin(Duration timeout, Duration interval) async {
    final token = CancellationToken.current;
    // A Stopwatch: the wait is wall time, and neither a frozen `Clock` nor
    // a system clock change may stretch or cut it.
    final waited = Stopwatch()..start();
    while (true) {
      token?.throwIfCancelled();
      if (await _tryAcquire()) {
        if (token != null && token.isCancelled) {
          try {
            await release();
          } on Object {
            // The cancel is what the caller must see; the lock expires
            // with its TTL.
          }
          token.throwIfCancelled();
        }
        return;
      }
      final left = timeout - waited.elapsed;
      if (left <= Duration.zero) {
        throw LockTimeoutException(name, timeout);
      }
      await _pause(left < interval ? left : interval, token);
    }
  }

  /// How often a wait under a token looks at it.
  static const Duration _cancelPoll = Duration(milliseconds: 10);

  /// Sleeps [interval], or under [token] until it is cancelled, whichever
  /// comes first.
  static Future<void> _pause(
    Duration interval,
    CancellationToken? token,
  ) async {
    if (token == null) {
      return Future<void>.delayed(interval);
    }
    final slept = Stopwatch()..start();
    while (!token.isCancelled && slept.elapsed < interval) {
      final left = interval - slept.elapsed;
      await Future<void>.delayed(left < _cancelPoll ? left : _cancelPoll);
    }
  }

  /// Takes the lock if it is free; returns whether it did. Under a
  /// [CancellationToken] already cancelled it throws
  /// [OperationCancelledException] instead.
  Future<bool> acquire() async {
    CancellationToken.current?.throwIfCancelled();
    // Cancelled half-way, a store that needs several queries would leave a
    // lock behind that nobody knows of.
    return CancellationToken.uncancellable(
      () => _store.acquireLock(name, owner, ttl),
    );
  }

  Future<bool> _tryAcquire() async {
    try {
      return await acquire();
    } on CoordinatorTimeoutException {
      return false;
    }
  }

  /// Releases only when this instance owns the lock. Work that was
  /// cancelled still gives its locks back.
  Future<bool> release() =>
      CancellationToken.uncancellable(() => _store.releaseLock(name, owner));

  /// Makes the lock last [ttl] (the lock's own [ttl] unless given) from
  /// now, when [owner] still holds it; returns whether it did. The owner
  /// check and the new end are one step in the store, so a lock that
  /// expired or that another owner took is never extended: false says the
  /// work it guards is no longer protected.
  ///
  /// A time of zero or less is an [ArgumentError], and the lock stays as
  /// it was: a refresh never frees a lock (that is [release]), whereas
  /// [acquire] with such a [ttl] takes a lock that is free at once. A
  /// store that does not implement [LockRefreshingCacheStore] (one of
  /// another package) throws an [UnsupportedError].
  Future<bool> refresh([Duration? ttl]) async {
    final time = ttl ?? this.ttl;
    if (time <= Duration.zero) {
      throw ArgumentError.value(
        time,
        'ttl',
        'A lock is refreshed for a time longer than zero.',
      );
    }
    final store = _store;
    if (store is! LockRefreshingCacheStore) {
      throw UnsupportedError(
        'The ${store.runtimeType} cache store cannot refresh a lock: it does '
        'not implement LockRefreshingCacheStore.',
      );
    }
    return store.refreshLock(name, owner, time);
  }

  /// Releases the lock whoever holds it.
  Future<void> forceRelease() =>
      CancellationToken.uncancellable(() => _store.forceReleaseLock(name));

  /// The current owner, or null when the lock is free.
  Future<String?> currentOwner() => _store.lockOwner(name);

  static String _randomOwner() {
    const alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final random = Random.secure();
    return String.fromCharCodes(
      List<int>.generate(
        16,
        (_) => alphabet.codeUnitAt(random.nextInt(alphabet.length)),
      ),
    );
  }
}

/// `CACHE_*` configuration (`config/cache.php` parity).
final class CacheConfig implements ConfigSection {
  /// Cache settings; usually from `.env` ([CacheConfig.fromEnv]).
  const CacheConfig({
    this.defaultStore = 'process',
    this.prefix = 'daravel_cache_',
    this.path = 'storage/framework/cache',
    this.table = 'cache',
    this.lockTable = 'cache_locks',
    this.maxEntries = 10000,
    this.processMaxEntries = 10000,
    this.jwtDenylistMaxEntries = 100000,
    this.processL1Ttl = Duration.zero,
    this.limiter,
  });

  /// The settings in `CACHE_*`.
  factory CacheConfig.fromEnv(Env env) {
    final appName = env.string('APP_NAME', 'daravel');
    int entries(String name, int fallback, {int least = 0}) {
      final value = env.integer(name, fallback);
      if (value < least) {
        throw ConfigException('$name must be $least or more, got $value.');
      }
      return value;
    }

    return CacheConfig(
      // `array` as it is: [CacheManager.store] knows whether a store of that
      // name is registered.
      defaultStore: env.string('CACHE_STORE', 'process'),
      prefix: env.string(
        'CACHE_PREFIX',
        '${appName.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '_')}_cache_',
      ),
      path: env.string('CACHE_PATH', 'storage/framework/cache'),
      table: env.string('CACHE_TABLE', 'cache'),
      lockTable: env.string('CACHE_LOCK_TABLE', 'cache_locks'),
      maxEntries: entries('CACHE_MAX_ENTRIES', 10000),
      processMaxEntries: entries('CACHE_PROCESS_MAX_ENTRIES', 10000),
      // With 0 a revoked token would be good again at once.
      jwtDenylistMaxEntries: entries(
        'JWT_DENYLIST_MAX_ENTRIES',
        100000,
        least: 1,
      ),
      processL1Ttl: env.duration('CACHE_PROCESS_L1_TTL', Duration.zero),
      limiter: switch (env.string('CACHE_LIMITER', '')) {
        '' => null,
        final store => store,
      },
    );
  }

  /// `process` (the default) | `memory` | `file` | `database`.
  /// `CACHE_STORE=array` (Laravel's in-memory store, common in
  /// `phpunit.xml`) reads as `memory`.
  ///
  /// `process` is on the coordinator every application has: the
  /// supervisor's in a server of several isolates, shared by them, and the
  /// application's own otherwise (a server of one isolate, a console
  /// command, a test, a `queue:work` process), where it lives as long as
  /// that process. A JSON-shaped value crosses to it as JSON, so every
  /// read gets a fresh object; any other value (a typed collection, a
  /// `DateTime`) crosses as the object, copied between isolates, its type
  /// kept ([ProcessStore.isJsonShaped]). `CACHE_STORE=memory` keeps values
  /// in each isolate, as the default did before 1.30.
  final String defaultStore;

  /// The prefix of every key (`CACHE_PREFIX`).
  final String prefix;

  /// The directory of the file store (`CACHE_PATH`).
  final String path;

  /// The table of the database store (`cache`).
  final String table;

  /// The locks table of the database store (`cache_locks`).
  final String lockTable;

  /// The most entries the memory store keeps.
  final int maxEntries;

  /// Entries the `process` store keeps for the whole server
  /// (`CACHE_PROCESS_MAX_ENTRIES`, 10 000); the least recently used go
  /// first, silently. Raise it when the store holds many keys that must
  /// not be lost before they expire (revoked tokens, counters per client),
  /// or move those to a persistent store.
  final int processMaxEntries;

  /// Revoked JWT ids kept for the whole server when the cache store is in
  /// memory (`JWT_DENYLIST_MAX_ENTRIES`, 100 000), in a store of their own
  /// that application keys cannot evict; size it from the token lifetime
  /// times the revocations per second.
  final int jwtDenylistMaxEntries;

  /// How long each worker isolate may reuse a value read from the `process`
  /// store before asking the coordinator again (`CACHE_PROCESS_L1_TTL`, e.g.
  /// `250ms`). Zero (the default) disables the near cache.
  final Duration processL1Ttl;

  /// The cache store rate limits count in (`CACHE_LIMITER`, Laravel's
  /// `cache.limiter`), e.g. `database` to share them between machines.
  /// Null keeps the default: the coordinator, shared by this machine's
  /// isolates.
  final String? limiter;

  @override
  String get key => 'cache';

  @override
  Map<String, Object?> toMap() => <String, Object?>{
    'default': defaultStore,
    'limiter': limiter,
    'prefix': prefix,
    'stores': {
      'memory': {'driver': 'memory', 'max_entries': maxEntries},
      'process': {
        'driver': 'process',
        'max_entries': processMaxEntries,
        'jwt_denylist_max_entries': jwtDenylistMaxEntries,
        'l1_ttl': processL1Ttl.inMilliseconds,
      },
      'file': {'driver': 'file', 'path': path},
      'database': {
        'driver': 'database',
        'table': table,
        'lock_table': lockTable,
      },
    },
  };
}

/// A store that shapes the key prefix its repository applies, as Laravel's
/// stores own their prefix: `RedisStore::setPrefix` appended `:` to a
/// non-empty prefix up to Laravel 10 and keeps it as given from 11.
abstract interface class CachePrefixShaping {
  /// The prefix put before every key (and lock name), from `CACHE_PREFIX`.
  String shapePrefix(String prefix);
}

/// A store wrapped with a key prefix and the high-level API
/// (`remember`, `flexible`, `lock`, …).
final class CacheRepository {
  /// A repository over [store], prefixing every key with [prefix] (as the
  /// store shapes it, when it is [CachePrefixShaping]).
  CacheRepository(
    CacheStore store, {
    String prefix = '',
    CacheStore? lockStore,
    String? lockPrefix,
    void Function(String key, Object error, StackTrace stack)? onRefreshError,
    Duration refreshBackoff = const Duration(seconds: 5),
    CacheStats? stats,
    String? name,
  }) : this.wired(
         store,
         prefix: prefix,
         lockStore: lockStore,
         lockPrefix: lockPrefix,
         onRefreshError: onRefreshError,
         refreshBackoff: refreshBackoff,
         stats: stats,
         name: name,
       );

  /// [CacheRepository], with what the framework wires in: the [events] its
  /// reads dispatch to, and the tags of a repository made by [tags]. Not
  /// public API.
  @internal
  CacheRepository.wired(
    this.store, {
    String prefix = '',
    this.lockStore,
    this._lockPrefix,
    this.onRefreshError,
    this.refreshBackoff = const Duration(seconds: 5),
    CacheStats? stats,
    this.name,
    this.events,
    this._tagNames = const [],
    this._taggedOn,
  }) : prefix = switch (store) {
         final CachePrefixShaping shaping => shaping.shapePrefix(prefix),
         _ => prefix,
       },
       stats = stats ?? CacheStats();

  /// The reads, writes and forgets of this repository, which
  /// `cache_operations_total` on /metrics shows by store (#689). A tagged
  /// repository ([tags]) counts in its store's.
  final CacheStats stats;

  /// The store's name in the cache configuration, as [CacheHit] and
  /// [CacheMissed] report it; null for a repository made by hand.
  final String? name;

  /// Where reads dispatch [CacheHit] and [CacheMissed] (Laravel's events
  /// of the same names), only while one is listened to: otherwise a read
  /// pays one comparison of [CacheEventSink.revision]. The framework's own
  /// wiring ([CacheManager] sets it), not public API.
  @internal
  final CacheEventSink? events;

  /// The tags of a repository made by [tags], as the events report them.
  final List<String> _tagNames;

  /// For a repository made by [tags]: the store under its tagged one, and
  /// what sets its keys apart there. An application calls `Cache.tags` for
  /// each use, and each call makes a tagged store of its own, so what the
  /// calls share in this isolate ([_shareMiss]) is kept with this one.
  final (CacheStore store, String namespace)? _taggedOn;

  int _eventsRevision = -1;
  bool _hitListened = false;
  bool _missListened = false;

  /// Receives the error of a background [flexible] refresh, with the key
  /// (the application logs it as a warning). The caller already has the
  /// stale value, so the error is not thrown anywhere; without this
  /// handler it is dropped. A [CacheTypeException] comes here too.
  final void Function(String key, Object error, StackTrace stack)?
  onRefreshError;

  /// How long a failed background [flexible] refresh keeps its guard, so a
  /// failing loader runs at most once per backoff instead of on every
  /// stale hit. [Duration.zero] releases it at once.
  final Duration refreshBackoff;

  /// Per isolate and store: the [remember] computations in flight, so N
  /// concurrent misses of a key in one isolate share one.
  ///
  /// Each holds a [SharedResult]: concurrent misses come from different
  /// requests, and a failing loader must reach all of them (as a future
  /// failing in one request's zone, it would hang the others).
  static final Expando<Map<String, _Miss>> _remembering =
      Expando<Map<String, _Miss>>('remember');

  /// The same for the misses of [flexible], apart: the two store a value in
  /// different shapes, so one cannot take the other's.
  static final Expando<Map<String, _Miss>> _flexing =
      Expando<Map<String, _Miss>>('flexible miss');

  /// Per isolate and store: the keys whose [flexible] refresh is running
  /// in this isolate, which skips the lock round trip for them, and for how
  /// long it has.
  static final Expando<Map<String, Stopwatch>> _refreshing =
      Expando<Map<String, Stopwatch>>('flexible');

  /// How long the lock of a [flexible] refresh lasts, unless extended.
  static const Duration _refreshLock = Duration(seconds: 30);

  /// Replaces the longest time a [flexible] refresh keeps others from its
  /// key, in tests.
  @visibleForTesting
  static Duration? debugRefreshLimit;

  /// The store holding the values.
  final CacheStore store;

  /// The key prefix.
  final String prefix;

  /// Store used for stampede locks when [store] cannot lock atomically
  /// across isolates (defaults to [store]).
  final CacheStore? lockStore;

  /// What lock names get before them, when not [prefix] (a tagged
  /// repository's locks are not tagged).
  final String? _lockPrefix;

  /// The store's scope.
  StateScope get scope => store.scope;

  /// Whether the processes of this machine share the values, and with [locks]
  /// the locks, or with [instances] every instance of the application does.
  @internal
  bool isShared({required bool instances, bool locks = false}) =>
      [store, if (locks) ?lockStore].every(
        (store) =>
            store.scope == StateScope.cluster ||
            !instances &&
                store.scope == StateScope.process &&
                store is MachineCacheStore,
      );

  /// This cache without the near copy a store keeps in each isolate (the
  /// `process` store with `CACHE_PROCESS_L1_TTL`): every read asks the
  /// store that holds the value, so a write or a forget of another isolate
  /// is seen at once. Sessions of the `cache` driver read through it. On
  /// a tagged repository ([tags]) the tags' ids are read past it too, so a
  /// flush of the tags elsewhere is seen at once; the order of `tags` and
  /// `withoutNearCache` does not matter. The repository itself when its
  /// store keeps no near copy.
  CacheRepository withoutNearCache() {
    final CacheStore direct;
    switch (store) {
      case final ProcessStore store when store.l1Ttl != null:
        direct = store.withoutNearCache();
      case TagSetCacheStore(
            store: final ProcessStore inner,
            :final names,
            prefix: final tagPrefix,
          )
          when inner.l1Ttl != null:
        direct = TagSetCacheStore(
          inner.withoutNearCache(),
          names,
          prefix: tagPrefix,
        );
      default:
        return this;
    }
    return CacheRepository(
      direct,
      prefix: prefix,
      lockStore: lockStore,
      lockPrefix: _lockPrefix,
      onRefreshError: onRefreshError,
      refreshBackoff: refreshBackoff,
    );
  }

  String _key(String key) => '$prefix$key';

  /// This cache with its entries tagged [names] (Laravel's `Cache::tags`):
  /// `flush()` on it forgets only what those tags hold. Reads use the same
  /// tags, in the same order. [UnsupportedError] on stores that cannot tag
  /// (`file`, `database`), as Laravel's `BadMethodCallException`.
  CacheRepository tags(List<String> names) {
    final store = this.store;
    if (store is! TaggableCacheStore) {
      throw UnsupportedError('This cache store does not support tagging.');
    }
    return CacheRepository.wired(
      store.tags(names, prefix: prefix),
      lockStore: lockStore ?? store,
      lockPrefix: _lockPrefix ?? prefix,
      onRefreshError: onRefreshError,
      refreshBackoff: refreshBackoff,
      stats: stats,
      name: name,
      events: events,
      tagNames: names,
      taggedOn: (store, '$prefix\x00${names.join('\x00')}\x00'),
    );
  }

  /// The value of [key], or [fallback] when missing.
  @pragma('vm:prefer-inline')
  Future<T?> get<T>(String key, [T? fallback]) =>
      _listened ? _getHeard(key, fallback) : _get(key, fallback);

  /// A read nobody listens to: a body of its own, which keeps nothing
  /// across its `await` for an event, so that a hit allocates and costs
  /// what it did before it was counted (#689; inlined [get] included).
  Future<T?> _get<T>(String key, T? fallback) async {
    final value = _getHere(key) ?? await store.get(_key(key));
    _counted(value);
    return value is T ? value : fallback;
  }

  /// The value of [key] when the store has it in this isolate
  /// ([ProcessStore.getHere]); null says nothing.
  Object? _getHere(String key) {
    final store = this.store;
    return store is ProcessStore ? store.getHere(_key(key)) : null;
  }

  Future<T?> _getHeard<T>(String key, T? fallback) async {
    final value = _getHere(key) ?? await store.get(_key(key));
    if (_counted(value)) {
      await _dispatchRead(key, value);
    }
    return value is T ? value : fallback;
  }

  /// Whether [events] listens to [CacheHit] or [CacheMissed]: asked of it
  /// again only once its [CacheEventSink.revision] changed.
  @pragma('vm:prefer-inline')
  bool get _listened {
    final events = this.events;
    if (events != null && events.revision != _eventsRevision) {
      _eventsRevision = events.revision;
      _hitListened = events.hitsListened;
      _missListened = events.missesListened;
    }
    return _hitListened || _missListened;
  }

  /// [value], read from the store, counted as a hit or a miss; whether
  /// [events] wants to hear of it ([_dispatchRead]).
  bool _counted(Object? value) {
    _listened;
    if (value == null) {
      stats._misses++;
      return _missListened;
    }
    stats._hits++;
    return _hitListened;
  }

  /// Tells [events] of a read, not before the call that reads has given its
  /// future, wherever the value was: a listener may want that very read.
  Future<void> _dispatchRead(String key, Object? value) async {
    await null;
    await events!.dispatch(
      value == null
          ? CacheMissed(name, key, tags: _tagNames)
          : CacheHit(name, key, value, tags: _tagNames),
    );
  }

  /// A read of the repository's own (a re-check under a lock), not counted.
  Future<T?> _recheck<T>(String key) async {
    final (:value, down: _) = await _probe(key);
    return value is T ? value : null;
  }

  /// The read of [remember] and [flexible]: as [get], a store that cannot
  /// be read is a miss, and `down` says that it cannot be reached.
  Future<({Object? value, bool down})> _probe(String key) async {
    final full = _key(key);
    final store = this.store;
    Object? value;
    var down = false;
    if (store is StrictReadCacheStore) {
      try {
        value = await store.getStrict(full);
      } on CacheUnreachableException {
        down = true;
      } on Exception {
        value = await store.get(full); // What the store makes of it.
      }
    } else {
      try {
        value = await store.get(full);
      } on CacheUnreachableException {
        down = true;
      }
    }
    return (value: value, down: down);
  }

  /// Stores what [remember] or [flexible] computed; a store that is gone
  /// by now keeps nothing, and the caller has its value.
  Future<void> _keep(String key, Object? value, Duration? ttl) async {
    try {
      await put(key, value, ttl: ttl);
    } on CacheUnreachableException {
      // The next call computes again.
    }
  }

  /// Whether [key] holds a value.
  @pragma('vm:prefer-inline')
  Future<bool> has(String key) => _listened ? _hasHeard(key) : _has(key);

  Future<bool> _has(String key) async {
    final value = await store.get(_key(key));
    _counted(value);
    return value != null;
  }

  Future<bool> _hasHeard(String key) async {
    final value = await store.get(_key(key));
    if (_counted(value)) {
      await _dispatchRead(key, value);
    }
    return value != null;
  }

  /// Whether [key] holds nothing.
  Future<bool> missing(String key) async => !(await has(key));

  /// The values of [keys], null for the missing ones.
  Future<Map<String, Object?>> many(List<String> keys) async =>
      _found(keys, await store.many(keys.map(_key).toList()));

  /// What the store answered for [keys], under their own names, counted.
  Future<Map<String, Object?>> _found(
    List<String> keys,
    Map<String, Object?> raw,
  ) async {
    final values = <String, Object?>{for (final k in keys) k: raw[_key(k)]};
    for (final MapEntry(:key, :value) in values.entries) {
      if (_counted(value)) {
        await _dispatchRead(key, value);
      }
    }
    return values;
  }

  /// [get] for a caller that must not take a cache that is gone for a
  /// missing key (a revocation, a session): an error of the store is thrown
  /// where [get] of a store that fails open (Redis, files) is a miss. Null
  /// or [fallback] only when the store holds no value of type [T]. See
  /// [StrictReadCacheStore].
  Future<T?> getStrict<T>(String key, [T? fallback]) async {
    final store = this.store;
    final value = store is StrictReadCacheStore
        ? await store.getStrict(_key(key))
        : await store.get(_key(key));
    if (_counted(value)) {
      await _dispatchRead(key, value);
    }
    return value is T ? value : fallback;
  }

  /// [getStrict], for who must not take a value that cannot be understood for
  /// none: a row of the `database` store that holds no value of ours is a
  /// [DamagedCacheEntryException] here. For [getStrict] it is a miss, since
  /// Laravel can share the table. [foreign] is given the text of such a row
  /// first: what it returns is the value, null none.
  @internal
  Future<Object?> getIntact(
    String key, {
    Object? Function(String text)? foreign,
    bool lock = false,
  }) async {
    final store = this.store;
    if (store is! DatabaseStore) {
      return getStrict<Object>(key);
    }
    final value = await store.getIntact(
      _key(key),
      foreign: foreign,
      lock: lock,
    );
    if (_counted(value)) {
      await _dispatchRead(key, value);
    }
    return value;
  }

  /// [many], as strict as [getStrict].
  Future<Map<String, Object?>> manyStrict(List<String> keys) async {
    final store = this.store;
    final full = keys.map(_key).toList();
    return _found(
      keys,
      store is StrictReadCacheStore
          ? await store.manyStrict(full)
          : await store.many(full),
    );
  }

  /// Stores [value] under [key], for [ttl] or forever.
  Future<void> put(String key, Object? value, {Duration? ttl}) async {
    await store.put(_key(key), value, ttl: ttl);
    stats._writes++;
  }

  /// Stores every entry of [values].
  Future<void> putMany(Map<String, Object?> values, {Duration? ttl}) async {
    await store.putMany(<String, Object?>{
      for (final e in values.entries) _key(e.key): e.value,
    }, ttl: ttl);
    stats._writes += values.length;
  }

  /// Stores [value] only when [key] is missing; returns whether it did.
  Future<bool> add(String key, Object? value, {Duration? ttl}) async {
    final added = await store.add(_key(key), value, ttl: ttl);
    if (added) {
      stats._writes++;
    }
    return added;
  }

  /// Stores [value] only when [key] holds one already, the opposite of
  /// [add]; returns whether it did. What was forgotten meanwhile stays
  /// forgotten: see [ReplacingCacheStore].
  Future<bool> replace(String key, Object? value, {Duration? ttl}) async {
    final target = store;
    final bool replaced;
    if (target is ReplacingCacheStore) {
      replaced = await target.replace(_key(key), value, ttl: ttl);
    } else {
      // Not in one step: a forget can slip in between. Read strictly: a
      // store that is gone has not lost the key.
      final held = target is StrictReadCacheStore
          ? await target.getStrict(_key(key))
          : await target.get(_key(key));
      replaced = held != null;
      if (replaced) {
        await target.put(_key(key), value, ttl: ttl);
      }
    }
    if (replaced) {
      stats._writes++;
    }
    return replaced;
  }

  /// Adds [by] to the integer under [key].
  Future<int> increment(String key, [int by = 1]) =>
      store.increment(_key(key), by);

  /// Raises the counter [key] and answers what it is then: more than any call
  /// before it got, and more than [above]. A missing counter begins at
  /// [start], and lives for [ttl].
  @internal
  Future<int> raise(
    String key,
    int start, {
    required Duration ttl,
    int above = 0,
  }) async {
    if (store case final DatabaseStore store) {
      final floor = start > above ? start : above + 1;
      return store.raise(_key(key), floor, ttl: ttl);
    }
    await add(key, start, ttl: ttl);
    var next = await increment(key);
    if (next == 1) {
      // It ended between the two: the new one has no end and no start.
      await touch(key, ttl);
      next = await increment(key, start);
    }
    return next > above ? next : await increment(key, above + 1 - next);
  }

  /// Stores [value] under [key], which held [current] (null: nothing) when it
  /// was read, and answers whether it did: false when the `database` store
  /// holds another value by now. The other stores do not look.
  @internal
  Future<bool> putOver(
    String key,
    Object? current,
    Object? value, {
    required Duration ttl,
  }) async {
    if (store case final DatabaseStore store) {
      return store.putOver(_key(key), current, value, ttl: ttl);
    }
    await put(key, value, ttl: ttl);
    return true;
  }

  /// Subtracts [by] from the integer under [key].
  Future<int> decrement(String key, [int by = 1]) =>
      store.decrement(_key(key), by);

  /// Stores [value] under [key] with no expiry.
  Future<void> forever(String key, Object? value) async {
    await store.forever(_key(key), value);
    stats._writes++;
  }

  /// Removes [key]; returns whether it existed.
  Future<bool> forget(String key) async {
    final forgotten = await store.forget(_key(key));
    if (forgotten) {
      stats._forgets++;
    }
    return forgotten;
  }

  /// Laravel's `Cache::touch()`: a new [ttl] for [key], keeping its value.
  /// `false` when it is missing, and a [ttl] of zero or less forgets it.
  Future<bool> touch(String key, Duration ttl) async {
    if (ttl <= Duration.zero) {
      return forget(key);
    }
    final target = store;
    if (target is TouchableCacheStore) {
      return target.touch(_key(key), ttl);
    }
    // A store without an atomic touch: another writer can slip in between.
    final value = await target.get(_key(key));
    if (value == null) {
      return false;
    }
    await target.put(_key(key), value, ttl: ttl);
    return true;
  }

  /// Returns and removes the value.
  Future<T?> pull<T>(String key, [T? fallback]) async {
    final value = await get<T>(key, fallback);
    await forget(key);
    return value;
  }

  /// Removes every value of the store. Locks stay (Laravel's `ArrayStore`
  /// and `DatabaseStore` keep them too), so `cache:clear` does not hand a
  /// held lock to a second holder; [flushLocks] releases them.
  Future<void> flush() => store.flush();

  /// Releases every lock of the store (or of the store its locks live in),
  /// whoever holds them. A store that cannot ([supportsFlushingLocks]; one of
  /// another package) throws an [UnsupportedError], as Laravel's repository
  /// throws a `BadMethodCallException`.
  Future<void> flushLocks() async {
    final target = lockStore ?? store;
    if (target is! LockFlushingCacheStore) {
      throw UnsupportedError(
        'The ${target.runtimeType} cache store cannot release its locks: it '
        'does not implement LockFlushingCacheStore.',
      );
    }
    await target.flushLocks();
  }

  /// Whether [flushLocks] can release the locks: whether the store that
  /// holds them is a [LockFlushingCacheStore]. Every store of the framework
  /// is.
  bool get supportsFlushingLocks =>
      (lockStore ?? store) is LockFlushingCacheStore;

  /// Deletes the expired values and locks a store holds until they are
  /// read (the `database` and `file` stores, `cache:prune-expired`);
  /// returns how many it deleted. Stores that expire entries themselves
  /// return 0.
  Future<int> pruneExpired() async {
    var pruned = 0;
    final values = store;
    if (values is PrunableCacheStore) {
      pruned += await values.pruneExpired();
    }
    final locks = lockStore;
    if (locks is PrunableCacheStore && !identical(locks, values)) {
      pruned += await locks.pruneExpired();
    }
    return pruned;
  }

  /// Gets or computes-and-stores. Computation is guarded by a per-key lock
  /// so only one caller recomputes (stampede protection); others wait and
  /// read the fresh value.
  ///
  /// Concurrent misses of a key in one isolate share one computation (one
  /// lock round trip, not one per caller). Callers in other isolates or
  /// processes poll the value, every 10 ms at first and up to every 100 ms,
  /// with jitter, and take the lock over when its holder released it
  /// without storing a value; after [lockTimeout] they throw
  /// [LockTimeoutException].
  ///
  /// The lock is taken for [lockTimeout] and extended while [compute] runs
  /// (up to 30 times that long, so one that never ends does not keep the
  /// key for good), so a slow [compute] is not started a second time. Two
  /// cases remain where it can be: a [compute] that keeps its isolate busy
  /// without a pause for longer than [lockTimeout], and a lock store that
  /// is no [LockRefreshingCacheStore]. One that never ends holds up the
  /// callers of its isolate as long: give what it waits for a timeout of
  /// its own. Give [lockTimeout] the time
  /// [compute] needs: a caller that waits longer throws.
  ///
  /// A caller that waited for the computation of another in its isolate gets
  /// a copy of the value, with its types, so what one changes the others do
  /// not see. Only a store that hands out the object it keeps (`memory`,
  /// `process` in its own isolate with a value that is not JSON-shaped)
  /// gives them that object, as [get] does then, and a value that cannot be
  /// sent to another isolate is not copied either.
  ///
  /// A caller inside `DB.transaction` computes a missing value for itself,
  /// without the lock, and stores it: the one it would wait for may need the
  /// connection its transaction holds.
  ///
  /// While the store cannot be reached ([CacheUnreachableException]), the
  /// value is computed without the lock and is not stored: once at a time
  /// per isolate, and at the same time in several.
  Future<T> remember<T>(
    String key,
    Duration? ttl,
    FutureOr<T> Function() compute, {
    Duration lockTimeout = const Duration(seconds: 10),
  }) async {
    final here = _getHere(key);
    final (value: cached, :down) = here != null
        ? (value: here, down: false)
        : await _probe(key);
    if (_counted(cached)) {
      await _dispatchRead(key, cached);
    }
    if (cached case final T hit when hit != null) {
      return hit;
    }
    if (_inTransaction) {
      final value = await compute();
      if (!down) {
        await _keep(key, value, ttl);
      }
      return value;
    }
    return _shareMiss<T>(
      _remembering,
      key,
      lockTimeout,
      () async => down
          ? await compute()
          : await _rememberMiss<T>(key, ttl, compute, lockTimeout),
    );
  }

  /// Whether the caller is inside `DB.transaction`, and so computes a missing
  /// value for itself, without a lock. Whoever computes may be waiting for
  /// the connection of this caller's transaction: with a pool full of them,
  /// all would only time out. And what it computes for others would fail
  /// them when its transaction is cancelled.
  static bool get _inTransaction =>
      Zone.current[DatabaseManager.depthKey] != null;

  /// What [miss] computes, or the same computation of [key] already running
  /// in this isolate ([_Miss]), unless it has run for longer than its lock
  /// is held at most.
  Future<T> _shareMiss<T>(
    Expando<Map<String, _Miss>> misses,
    String key,
    Duration lockTimeout,
    Future<T> Function() miss,
  ) async {
    final (store, namespace) = _taggedOn ?? (this.store, prefix);
    final full = '$namespace$key';
    final inFlight = misses[store] ??= <String, _Miss>{};
    while (true) {
      final shared = inFlight[full];
      if (shared == null || !shared.isOpen) {
        break;
      }
      final Object? value;
      try {
        value = await shared.join();
      } on Object {
        // The caller that computed has ended meanwhile, and what it computes
        // may need its scope: that says nothing about the value. One of
        // those that waited computes it now, for the others too, unless it
        // has ended as well.
        if (shared.outlivedItsScope && !(Scope.current?.disposed ?? false)) {
          continue;
        }
        rethrow;
      }
      if (value is T) {
        return value;
      }
      break;
    }
    late final _Miss mine;
    mine = _Miss(
      miss,
      // Zero is no wait for others, not a computation without a bound.
      limit:
          (lockTimeout > Duration.zero ? lockTimeout : _defaultLockTimeout) *
          _maxExtension,
      keepsObject: (value) => _keepsObject(store, value),
      onEnd: () {
        if (identical(inFlight[full], mine)) {
          inFlight.remove(full);
        }
      },
    );
    inFlight[full] = mine;
    return await mine.value as T;
  }

  /// Whether a read of [store] in this isolate gives the very object that
  /// was stored, [value], and not one of its own to each caller: a store in
  /// the isolate's memory, and the `process` store whose coordinator is in
  /// this isolate, with a value that does not cross to it as JSON.
  static bool _keepsObject(CacheStore store, Object? value) =>
      store.scope == StateScope.isolate ||
      store is ProcessStore &&
          !store.channel.isRemote &&
          !ProcessStore.isJsonShaped(value);

  /// [usable] says whether a value found meanwhile will do (any, unless
  /// given).
  Future<T> _rememberMiss<T>(
    String key,
    Duration? ttl,
    FutureOr<T> Function() compute,
    Duration lockTimeout, {
    bool Function(T value)? usable,
  }) async {
    final guard = _lock('remember:$key', lockTimeout);
    // Wall time, not `Clock`: a frozen clock must not make waiting endless.
    final waited = Stopwatch()..start();
    var interval = 10;
    while (true) {
      final bool acquired;
      try {
        acquired = await guard.acquire();
      } on CacheUnreachableException {
        // Nobody can get the lock (one who has it may be computing beside
        // this caller). The values may be on another server than the locks,
        // so what is computed is still offered to them.
        final value = await compute();
        await _keep(key, value, ttl);
        return value;
      }
      if (acquired) {
        final extending = _extend(guard);
        try {
          final again = await _recheck<T>(key);
          if (again != null && (usable == null || usable(again))) {
            return again;
          }
          final value = await compute();
          await _keep(key, value, ttl);
          return value;
        } finally {
          extending?.cancel();
          try {
            await guard.release();
          } on Object {
            // The value is there, or its own error: neither is this one.
            unawaited(_releaseLater(guard));
          }
        }
      }
      if (waited.elapsed >= lockTimeout) {
        throw LockTimeoutException(guard.name, lockTimeout);
      }
      // Jitter, so the waiters of many isolates do not poll in step.
      await Future<void>.delayed(
        Duration(
          milliseconds: interval ~/ 2 + _jitter.nextInt(interval ~/ 2 + 1),
        ),
      );
      interval = min(interval * 2, 100);
      final value = await _recheck<T>(key);
      if (value != null && (usable == null || usable(value))) {
        return value;
      }
    }
  }

  /// Gives [guard] back once its store answers again: every caller of the
  /// key would wait for the end of a lock that guards nothing. Until that
  /// end, after which there is nothing to give back; the store checks the
  /// owner, so a lock another caller took meanwhile stays.
  static Future<void> _releaseLater(Lock guard) async {
    final waited = Stopwatch()..start();
    for (
      var wait = 100;
      waited.elapsed < guard.ttl;
      wait = min(wait * 2, 1000)
    ) {
      await Future<void>.delayed(Duration(milliseconds: wait));
      try {
        await guard.release();
        return;
      } on CacheUnreachableException {
        // Not yet.
      } on Object {
        return; // Closed meanwhile: it ends with its time to live.
      }
    }
  }

  static const Duration _defaultLockTimeout = Duration(seconds: 10);

  /// How many times its TTL a lock is held at most by [_extend].
  static const int _maxExtension = 30;

  /// Extends [guard], just taken, until the timer is cancelled: three times
  /// per TTL, so one refresh that fails or is late does not lose it. Null
  /// when its store cannot. Safe against a lock lost meanwhile (this isolate
  /// stood still): a refresh checks the owner in the same step and never
  /// takes a lock back, and one that arrives after the release finds none.
  static Timer? _extend(Lock guard) {
    final every = guard.ttl ~/ 3;
    if (guard._store is! LockRefreshingCacheStore ||
        every < const Duration(milliseconds: 1)) {
      return null;
    }
    // Wall time, as the wait for the lock.
    final held = Stopwatch()..start();
    var asking = false;
    return LockExtensions.periodic(every, (timer) async {
      if (held.elapsed >= guard.ttl * _maxExtension) {
        timer.cancel();
        return;
      }
      if (asking) {
        return;
      }
      asking = true;
      try {
        if (!await guard.refresh()) {
          timer.cancel();
        }
      } on Object {
        // The store did not answer: the next turn asks again, and the lock
        // expires as it would have.
      } finally {
        asking = false;
      }
    });
  }

  static final Random _jitter = Random();

  /// The value of [key], or [compute]'s result stored forever.
  Future<T> rememberForever<T>(String key, FutureOr<T> Function() compute) =>
      remember<T>(key, null, compute);

  /// Stale-while-revalidate (Laravel 11 `Cache::flexible`): fresh for
  /// `fresh`, served stale and refreshed in the background until `stale`,
  /// recomputed inline afterwards.
  ///
  /// With nothing stored, or a value past `stale`, one caller computes and
  /// the others wait for its value, as in [remember]: the same lock,
  /// [lockTimeout], errors and copies. Unlike there, a null is a value: it
  /// is stored and served.
  ///
  /// A stored value that is not a [T] is computed again on every call, by
  /// every caller for itself, and [onRefreshError] gets a
  /// [CacheTypeException]: a typed collection
  /// (`List<Map<String, Object?>>`) on a store that keeps JSON.
  ///
  /// The background refresh runs once at a time per key (a lock across
  /// isolates, and no lock call at all while this isolate already refreshes
  /// it). Its error goes to [onRefreshError], never to the zone (where it
  /// would end a script or an isolate), and the key is not refreshed again
  /// for [refreshBackoff], so a failing loader is not run on every stale
  /// hit. What it computed is dropped when it finds the key forgotten or
  /// written meanwhile, by a caller that came after `stale` for one: that is
  /// newer. It looks before it stores, in two steps: it still writes last
  /// over a change that falls between them, and stores a key that was
  /// forgotten when the value ran out (`stale`) while it computed.
  /// While the store cannot be reached, the value is computed as [remember]
  /// does then.
  Future<T> flexible<T>(
    String key,
    (Duration fresh, Duration stale) window,
    FutureOr<T> Function() compute, {
    Duration lockTimeout = const Duration(seconds: 10),
  }) async {
    final (fresh, stale) = window;
    final (value: raw, :down) = await _probe(key);
    if (_counted(raw)) {
      // The value, not the map that keeps it with the time it was made.
      await _dispatchRead(key, raw is Map<String, Object?> ? raw['v'] : raw);
    }
    final age = _flexibleAge<T>(raw);
    if (age != null && age < stale) {
      if (age >= fresh) {
        _scheduleRefresh(key, window, compute, _madeAt(raw));
      }
      return (raw! as Map<String, Object?>)['v'] as T;
    }
    if (_inTransaction) {
      final value = await compute();
      if (!down) {
        await _keep(key, <String, Object?>{
          'v': value,
          'c': Clock.now().toUtc().millisecondsSinceEpoch,
        }, stale);
      }
      return value;
    }
    return _shareMiss<T>(_flexing, key, lockTimeout, () async {
      if (down) {
        return compute();
      }
      Future<Map<String, Object?>> make() async => <String, Object?>{
        'v': await compute(),
        'c': Clock.now().toUtc().millisecondsSinceEpoch,
      };
      Map<String, Object?> entry;
      try {
        entry = await _rememberMiss<Map<String, Object?>>(
          key,
          stale,
          make,
          lockTimeout,
          usable: (entry) {
            final value = entry['v'];
            if (value is! T && entry['c'] is int) {
              throw CacheTypeException(key, value.runtimeType, T);
            }
            final age = _flexibleAge<T>(entry);
            return age != null && age < stale;
          },
        );
      } on CacheTypeException catch (error, stack) {
        // No caller can use what another stores: to wait in turn for it
        // would only end in a LockTimeoutException.
        if (_mistyped.add(T)) {
          _reportRefreshError(key, error, stack);
        }
        entry = await make();
        await _keep(key, entry, stale);
      }
      return entry['v'] as T;
    });
  }

  /// The types a [CacheTypeException] was reported for in this isolate.
  static final Set<Type> _mistyped = <Type>{};

  /// How long ago [flexible] stored [raw], or null when it is not an entry
  /// of its with a [T].
  static Duration? _flexibleAge<T>(Object? raw) =>
      raw is Map<String, Object?> && raw['v'] is T && raw['c'] is int
      ? Duration(
          milliseconds:
              Clock.now().toUtc().millisecondsSinceEpoch - (raw['c']! as int),
        )
      : null;

  /// When [flexible] stored [raw]; null when it is no entry of its.
  static Object? _madeAt(Object? raw) =>
      raw is Map<String, Object?> ? raw['c'] : null;

  /// Refreshes the entry that was made at [made].
  void _scheduleRefresh<T>(
    String key,
    (Duration fresh, Duration stale) window,
    FutureOr<T> Function() compute,
    Object? made,
  ) {
    final (store, namespace) = _taggedOn ?? (this.store, prefix);
    final refreshing = _refreshing[store] ??= <String, Stopwatch>{};
    final full = '$namespace$key';
    final running = refreshing[full];
    if (running != null &&
        running.elapsed < (debugRefreshLimit ?? _refreshLock * _maxExtension)) {
      return; // Already refreshing in this isolate.
    }
    // The first, or one that may never end: its lock is no longer extended
    // either, so it is for the lock to say whose turn it is.
    final mine = refreshing[full] = Stopwatch()..start();
    // No part of a transaction the caller is in: that one would end without
    // waiting for it, or roll back over a transaction [compute] still runs.
    // Nor cancelled with the caller, which got its value already. In this
    // order: the zone outside the transaction has the caller's token again.
    DatabaseManager.outsideTransactions.run(
      () => unawaited(
        CancellationToken.uncancellable(
          () => _refresh(key, window.$2, compute, made),
        ).whenComplete(() {
          if (identical(refreshing[full], mine)) {
            refreshing.remove(full);
          }
        }),
      ),
    );
  }

  /// Never throws: every error goes to [onRefreshError].
  Future<void> _refresh<T>(
    String key,
    Duration stale,
    FutureOr<T> Function() compute,
    Object? made,
  ) async {
    final guard = lock('flexible:$key', ttl: _refreshLock);
    try {
      if (!await guard.acquire()) {
        return;
      }
    } catch (error, stack) {
      _reportRefreshError(key, error, stack);
      return;
    }
    final extending = _extend(guard);
    var failed = false;
    try {
      // Refreshed, written or forgotten between the caller's read and the
      // lock, or it ran out: then it is for the next caller, as in Laravel.
      final before = await store.get(_key(key));
      if (_madeAt(before) != made) {
        return;
      }
      final value = await compute();
      final now = await store.get(_key(key));
      final mayStore = now == null
          // Not there: it has run out, or somebody has forgotten it.
          ? (_flexibleAge<T>(before) ?? stale) >= stale
          : _madeAt(now) == made;
      if (!mayStore) {
        return;
      }
      await store.put(_key(key), <String, Object?>{
        'v': value,
        'c': Clock.now().toUtc().millisecondsSinceEpoch,
      }, ttl: stale);
      stats._writes++;
    } catch (error, stack) {
      failed = true;
      _reportRefreshError(key, error, stack);
    } finally {
      extending?.cancel();
      try {
        if (failed && refreshBackoff > Duration.zero) {
          // Taken again by its owner: the guard now ends after the backoff.
          await Lock(
            lockStore ?? store,
            guard.name,
            ttl: refreshBackoff,
            owner: guard.owner,
          ).acquire();
        } else {
          await guard.release();
        }
      } catch (error, stack) {
        _reportRefreshError(key, error, stack);
      }
    }
  }

  void _reportRefreshError(String key, Object error, StackTrace stack) {
    try {
      onRefreshError?.call(key, error, stack);
    } catch (_) {
      // A failing handler must not turn into an uncaught error either.
    }
  }

  /// An atomic lock named [name], for [ttl]. [Duration.zero] is a lock that is
  /// held until it is released, as Laravel's of 0 seconds: 365 days here, as
  /// for a unique job, so that one left behind ends.
  Lock lock(
    String name, {
    Duration ttl = const Duration(seconds: 10),
    String? owner,
  }) => _lock(
    name,
    ttl == Duration.zero ? const Duration(days: 365) : ttl,
    owner: owner,
  );

  Lock _lock(String name, Duration ttl, {String? owner}) => Lock(
    lockStore ?? store,
    '${_lockPrefix ?? prefix}$name',
    ttl: ttl,
    owner: owner,
  );
}

/// One computation of a missing value, and what the callers that wait for it
/// get: each an object of its own, as a read of the store would give, so
/// that what one request changes is not in the answer of another.
///
/// A copy, not a read of the store: the store may be gone, or have dropped
/// the value, and one that keeps JSON gives back other types than were
/// computed (a `List<dynamic>` for a `List<Map<String, Object?>>`).
final class _Miss {
  /// Starts [compute] now. [keepsObject] says of its value that the store
  /// hands out that very object, which the callers then share as well;
  /// [onEnd] runs when nobody may [join] any more.
  _Miss(
    Future<Object?> Function() compute, {
    required this.limit,
    required bool Function(Object? value) keepsObject,
    required void Function() onEnd,
  }) {
    final scope = Scope.current;
    _result = SharedResult<Object?>(() async {
      try {
        final value = await compute();
        // Now, before the first caller has the value and changes it.
        if (_waiting > 0 && !_isImmutable(value) && !keepsObject(value)) {
          _untouched = await _copy(value);
        }
        return value;
      } on Object {
        // Now: a caller whose work failed ends too, before others look.
        outlivedItsScope = scope?.disposed ?? false;
        rethrow;
      } finally {
        onEnd();
      }
    });
  }

  /// Whether it failed after the request, job or command of the caller that
  /// computes had ended.
  bool outlivedItsScope = false;

  /// For how long others may join.
  final Duration limit;
  final Stopwatch _running = Stopwatch()..start();
  late final SharedResult<Object?> _result;

  /// The callers that joined and have no value yet.
  int _waiting = 0;

  /// A copy of the value that no caller has, to make theirs from; null when
  /// they share the value itself.
  Object? _untouched;

  /// Completes when the caller before has its copy.
  Future<void> _turn = Future<void>.value();

  /// Whether a caller may still [join]: one that never ends would hold up
  /// every later caller for good.
  bool get isOpen => _running.elapsed < limit;

  /// The value, for the caller that started it.
  Future<Object?> get value => _result.value;

  /// The value, for a caller that came meanwhile.
  Future<Object?> join() async {
    _waiting++;
    final value = await _result.value;
    final untouched = _untouched;
    if (untouched == null) {
      return value;
    }
    // One after the other: a hundred copies of a large value at once would
    // hold up everything else in the isolate.
    final before = _turn;
    final done = Completer<void>();
    _turn = done.future;
    await before;
    try {
      // The last one needs no copy: nobody makes another from this one.
      return --_waiting == 0 ? untouched : await _copy(untouched) ?? value;
    } finally {
      done.complete();
    }
  }

  static bool _isImmutable(Object? value) =>
      value == null || value is String || value is num || value is bool;

  /// [value] copied as a message to another isolate is, to any depth and
  /// with every type kept: what the `process` store does to a value of a
  /// server with several isolates. About 14 ms for 1 MB of small rows,
  /// against 25 ms to decode them from JSON (Dart 3.14 AOT, measured). Null
  /// for one that cannot be sent (it holds a socket, a port).
  static Future<Object?> _copy(Object? value) {
    final copy = Completer<Object?>();
    final port = RawReceivePort();
    port.handler = (Object? message) {
      port.close();
      copy.complete(message);
    };
    try {
      port.sendPort.send(value);
    } on ArgumentError {
      port.close();
      copy.complete();
    }
    return copy.future;
  }
}

/// A cache event (Laravel's `Illuminate\Cache\Events\CacheEvent`): the
/// store's name ([CacheRepository.name]), the key as the application gave
/// it (without the prefix) and the tags of a tagged read.
sealed class CacheEvent {
  const CacheEvent(this.storeName, this.key, {this.tags = const []});

  /// The store's name in the cache configuration, null for a repository
  /// made by hand.
  final String? storeName;

  /// The key read.
  final String key;

  /// The tags of the repository that read it.
  final List<String> tags;
}

/// A read found [value] under [key] (Laravel's `CacheHit`).
final class CacheHit extends CacheEvent {
  /// [key] of [storeName] held [value].
  const CacheHit(super.storeName, super.key, this.value, {super.tags});

  /// The value read.
  final Object value;
}

/// A read found nothing under [key] (Laravel's `CacheMissed`).
final class CacheMissed extends CacheEvent {
  /// [key] of [storeName] held nothing.
  const CacheMissed(super.storeName, super.key, {super.tags});
}

/// Where a repository's reads dispatch [CacheHit] and [CacheMissed]
/// ([CacheRepository.events]): the application's event dispatcher, seen
/// through `EventDispatcherCacheSink`. The framework's own wiring, not
/// public API: listen to the events on the dispatcher instead.
@internal
abstract interface class CacheEventSink {
  /// Changes whenever [hitsListened] or [missesListened] may have: a read
  /// asks them again only then, and otherwise pays this comparison.
  int get revision;

  /// Whether a [CacheHit] would be heard.
  bool get hitsListened;

  /// Whether a [CacheMissed] would be heard.
  bool get missesListened;

  /// Dispatches [event] to its listeners.
  Future<void> dispatch(CacheEvent event);
}

/// The operations of a cache repository, counted in plain fields so that
/// a hit costs an increment and nothing else (#689): reads that found a
/// value ([hits]) or none ([misses]), keys written ([writes]: `put`, each
/// key of `putMany`, `forever`, an `add` that wrote, the write of a
/// `remember` or `flexible` that missed) and keys forgotten ([forgets]).
/// Laravel counts the same through its `CacheHit`, `CacheMissed`,
/// `KeyWritten` and `KeyForgotten` events.
final class CacheStats {
  /// Counts of zero.
  CacheStats();

  // Counted by the repositories of this library only: read-only to
  // everyone else.
  int _hits = 0;
  int _misses = 0;
  int _writes = 0;
  int _forgets = 0;

  /// Reads that found a value.
  int get hits => _hits;

  /// Reads that found none.
  int get misses => _misses;

  /// Keys written.
  int get writes => _writes;

  /// Keys forgotten (`forget` of a key that was there).
  int get forgets => _forgets;
}

/// Holds named stores (Laravel `CacheManager`).
final class CacheManager {
  /// A manager of the stores in [config], prefixing keys with [prefix].
  CacheManager({required this.config, required this.prefix});

  /// Builds the standard stores from configuration.
  factory CacheManager.fromConfig(
    CacheConfig config, {
    required String basePath,
    required DatabaseManager Function() database,
    required CoordinatorChannel channel,
  }) {
    final manager = CacheManager(config: config, prefix: config.prefix);
    final process = ProcessStore(
      channel,
      l1Ttl: config.processL1Ttl > Duration.zero ? config.processL1Ttl : null,
    );
    manager
      ..extend('memory', () => MemoryStore(maxEntries: config.maxEntries))
      ..extend('process', () => process)
      ..extend(
        'file',
        // Locks in two layers: the coordinator between this process's
        // isolates, the lock file between processes sharing the directory.
        () => FileStore(
          p.isAbsolute(config.path)
              ? config.path
              : p.join(basePath, config.path),
          isolateLocks: process,
        ),
      )
      ..extend(
        'database',
        () => DatabaseStore(
          database(),
          table: config.table,
          lockTable: config.lockTable,
        ),
      );
    return manager;
  }

  /// The cache settings.
  final CacheConfig config;

  /// The key prefix.
  final String prefix;
  final Map<String, ({CacheStore Function() factory, CacheStore? lockStore})>
  _factories = {};
  final Map<String, CacheRepository> _stores = <String, CacheRepository>{};

  /// Receives the errors of background `flexible()` refreshes of every
  /// store resolved after it is set (see [CacheRepository.onRefreshError]).
  void Function(String key, Object error, StackTrace stack)? onRefreshError;

  /// Where the stores resolved from now on dispatch [CacheHit] and
  /// [CacheMissed] (the application sets its event dispatcher's). The
  /// framework's own wiring, not public API.
  @internal
  CacheEventSink? events;

  /// Registers a store factory under [name]. [lockStore] overrides where
  /// its locks live (file stores delegate to the process store). A store
  /// built before under [name] is not used again by [store].
  void extend(
    String name,
    CacheStore Function() factory, {
    CacheStore? lockStore,
  }) {
    _factories[name] = (factory: factory, lockStore: lockStore);
    _stores.remove(name);
  }

  /// The names of the configured stores.
  Iterable<String> get storeNames => _factories.keys;

  /// Laravel's `array` store, an alias of `memory` unless a store of that
  /// name is registered with [extend].
  static const String arrayStore = 'array';

  /// The store named [name] (default: `CACHE_STORE`). `array` is the
  /// `memory` store ([arrayStore]).
  CacheRepository store([String? name]) {
    var resolved = name ?? config.defaultStore;
    if (resolved == arrayStore && !_factories.containsKey(arrayStore)) {
      resolved = 'memory';
    }
    final existing = _stores[resolved];
    if (existing != null) {
      return existing;
    }
    final entry = _factories[resolved];
    if (entry == null) {
      throw ConfigException(
        'Cache store [$resolved] is not defined (available: '
        '${_factories.keys.join(', ')}).',
      );
    }
    return _stores[resolved] = CacheRepository.wired(
      entry.factory(),
      prefix: prefix,
      lockStore: entry.lockStore,
      onRefreshError: onRefreshError,
      name: resolved,
      events: events,
    );
  }

  /// The operation counts of every store resolved so far, by name
  /// (`cache_operations_total` on /metrics).
  Map<String, CacheStats> get statistics => <String, CacheStats>{
    for (final entry in _stores.entries) entry.key: entry.value.stats,
  };

  /// Flushes every instantiated store.
  Future<void> flushAll() async {
    for (final repository in _stores.values) {
      await repository.flush();
    }
  }
}

/// Creates Laravel's `cache` and `cache_locks` tables (the schema and the
/// migration name of its own `cache.stub`, `expiration` a big integer since
/// Laravel 12.55). Those that are there are kept: up to Laravel 10 its
/// migration of them has another name.
final class CreateCacheTable extends Migration implements KeepsTables {
  /// The migration creating `cache` and `cache_locks`, as Laravel's.
  const CreateCacheTable();

  @override
  String get name => '0001_01_01_000001_create_cache_table';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.createIfNotExists('cache', _define);
    await schema.createIfNotExists('cache_locks', _defineLocks);
  }

  static void _define(Blueprint table) {
    table.string('key').primary();
    table.mediumText('value');
    table.bigInteger('expiration').index();
  }

  static void _defineLocks(Blueprint table) {
    table.string('key').primary();
    table.string('owner');
    table.bigInteger('expiration').index();
  }

  @internal
  @override
  Future<List<String>> lacking(SchemaBuilder schema) async => [
    ...await schema.lacking('cache', _define),
    ...await schema.lacking('cache_locks', _defineLocks),
  ];

  /// As [CreateJobsTable] does.
  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropUnlessFilled('cache', by: name);
    await schema.dropUnlessFilled('cache_locks', by: name, madeWith: 'cache');
  }
}
