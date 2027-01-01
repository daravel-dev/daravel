import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../foundation/cancellation.dart';
import '../foundation/clock.dart';
import '../foundation/container.dart';
import '../foundation/directory_listing.dart';
import '../foundation/file_mutex.dart';
import '../foundation/process_clock.dart';
import '../foundation/shared_result.dart';

import 'package:crypto/crypto.dart' as crypto;
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../database/database_manager.dart';
import '../database/query/query_builder.dart';
import '../database/query/query_grammar.dart';
import '../database/query_executor.dart';
import '../logging/logger.dart';
import '../server/coordinator.dart';
import '../server/coordinator_ops.dart';
import 'cache.dart';
import 'tags.dart';

final class _Entry {
  _Entry(this.key, this.value, this.expiresAt);
  final String key;
  Object? value;
  int? expiresAt;

  /// Its place in [_Dues], or -1 when it is not there.
  int place = -1;

  /// Whether [MemoryStore._oldest] has it and it was not used since.
  bool isOldest = false;
}

/// Entries that expire, the soonest [first]: a binary heap in which each
/// knows its place, so that one is moved or taken out where it is. What a
/// heap that does not know them keeps of entries that are gone or were given
/// more time comes to its head together, and one put then has them all to
/// pass or evicts an entry that is still good.
final class _Dues {
  List<_Entry> _heap = [];

  bool get isNotEmpty => _heap.isNotEmpty;
  _Entry get first => _heap.first;

  /// Those of [entries] that expire.
  _Dues.of(Iterable<_Entry> entries) {
    for (final entry in entries) {
      if (entry.expiresAt != null) {
        entry.place = _heap.length;
        _heap.add(entry);
      }
    }
    _order();
  }

  /// Adds [entry], or moves it after its time has changed.
  void put(_Entry entry) {
    if (entry.place < 0) {
      entry.place = _heap.length;
      _heap.add(entry);
    }
    _settle(entry);
  }

  void remove(_Entry entry) {
    final place = entry.place;
    if (place < 0) {
      return;
    }
    entry.place = -1;
    final last = _heap.removeLast();
    if (!identical(last, entry)) {
      last.place = place;
      _settle(last);
    }
  }

  /// Whether more than [count] have expired by [now]. It looks at those and
  /// what lies right below them, and moves none.
  bool haveExpired(int now, {required int count}) {
    final open = [0];
    var found = 0;
    while (open.isNotEmpty) {
      final place = open.removeLast();
      if (place >= _heap.length || _heap[place].expiresAt! > now) {
        continue;
      }
      if (++found > count) {
        return true;
      }
      open
        ..add(2 * place + 1)
        ..add(2 * place + 2);
    }
    return false;
  }

  /// Takes out all that have expired by [now], in one walk.
  void removeExpired(int now) {
    final kept = <_Entry>[];
    for (final entry in _heap) {
      if (entry.expiresAt! > now) {
        entry.place = kept.length;
        kept.add(entry);
      } else {
        entry.place = -1;
      }
    }
    _heap = kept;
    _order();
  }

  void _order() {
    for (var i = _heap.length ~/ 2 - 1; i >= 0; i--) {
      _sink(_heap[i]);
    }
  }

  /// Puts [entry] up or down from its place to where its time belongs.
  void _settle(_Entry entry) {
    final at = entry.expiresAt!;
    var place = entry.place;
    while (place > 0) {
      final above = _heap[(place - 1) >> 1];
      if (above.expiresAt! <= at) {
        break;
      }
      _heap[place] = above;
      final next = above.place;
      above.place = place;
      place = next;
    }
    _heap[place] = entry;
    entry.place = place;
    _sink(entry);
  }

  void _sink(_Entry entry) {
    final at = entry.expiresAt!;
    var place = entry.place;
    while (true) {
      var below = 2 * place + 1;
      if (below >= _heap.length) {
        break;
      }
      if (below + 1 < _heap.length &&
          _heap[below + 1].expiresAt! < _heap[below].expiresAt!) {
        below++;
      }
      final sooner = _heap[below];
      if (sooner.expiresAt! >= at) {
        break;
      }
      _heap[place] = sooner;
      sooner.place = place;
      place = below;
    }
    _heap[place] = entry;
    entry.place = place;
  }
}

/// Bounded LRU store in this isolate's memory (scope `isolate`).
///
/// At capacity, expired entries go first, and only when there is none the
/// least recently used. Locks are apart from the values: [flush] keeps them,
/// [flushLocks] releases them.
final class MemoryStore
    implements
        TouchableCacheStore,
        ReplacingCacheStore,
        TaggableCacheStore,
        LockFlushingCacheStore,
        LockRefreshingCacheStore,
        PrunableCacheStore {
  /// A store keeping at most [maxEntries] values; [clock] is for tests.
  MemoryStore({
    this.maxEntries = 10000,
    DateTime Function()? clock,
    this.onLiveEviction,
  }) : _clock = clock ?? _utcNow,
       _lockSweepAt = maxEntries;

  /// The most values kept before the least recently used are dropped.
  final int maxEntries;

  /// The entries that expire, from the moment that the store is full: one
  /// that never is keeps none.
  _Dues? _dues;

  /// The lock count at which the next new lock sweeps the expired ones.
  int _lockSweepAt;

  /// How many times expired locks were swept (tests: the sweep is
  /// amortised, not run on every acquire once many locks are live).
  int get lockSweeps => _lockSweeps;
  int _lockSweeps = 0;

  /// Called with the key of each entry evicted before it expired (the
  /// store was full of live entries): such a value is lost early.
  final void Function(String key)? onLiveEviction;

  /// How many entries were evicted before they expired.
  int get liveEvictions => _liveEvictions;
  int _liveEvictions = 0;
  final DateTime Function() _clock;
  final LinkedHashMap<String, _Entry> _entries =
      LinkedHashMap<String, _Entry>();

  /// Keys of the entries to evict next, the first one last. Many are taken at
  /// a time: the first key of a [LinkedHashMap] is found only past the places
  /// of all those removed before it, as many as the store has entries.
  List<String> _oldest = const [];
  final Map<String, ({String owner, int expiresAt})> _locks = {};

  @override
  StateScope get scope => StateScope.isolate;

  @override
  TaggedCacheStore tags(List<String> names, {String prefix = ''}) =>
      TagSetCacheStore(this, names, prefix: prefix);

  /// The number of values held.
  int get size => _entries.length;

  int get _now => _clock().millisecondsSinceEpoch;

  /// [_now] for the locks: by the [ProcessClock], so that a change of the
  /// system's time neither hands a held lock to a second owner nor keeps one
  /// for longer; the test's time when a test gives one or has faked [Clock].
  int get _lockNow => !identical(_clock, _utcNow) || Clock.isFaked
      ? _now
      : ProcessClock.sinceEpoch(ProcessClock.now) ~/ 1000;

  _Entry? _live(String key) {
    final entry = _entries.remove(key);
    if (entry == null) {
      return null;
    }
    final exp = entry.expiresAt;
    if (exp != null && exp <= _now) {
      _dues?.remove(entry);
      return null;
    }
    _entries[key] = entry; // most recently used
    entry.isOldest = false;
    return entry;
  }

  @override
  Future<bool> touch(String key, Duration ttl) async {
    final entry = _live(key);
    if (entry == null) {
      return false;
    }
    entry.expiresAt = _now + ttl.inMilliseconds;
    _dues?.put(entry);
    return true;
  }

  void _store(String key, Object? value, Duration? ttl) {
    _remove(key);
    final entry = _entries[key] = _Entry(
      key,
      value,
      ttl == null ? null : _now + ttl.inMilliseconds,
    );
    if (ttl != null) {
      _dues?.put(entry);
    }
    if (_entries.length <= maxEntries) {
      return;
    }
    _removeDue();
    while (_entries.length > maxEntries) {
      final key = _leastRecentlyUsed();
      _remove(key);
      _liveEvictions++;
      onLiveEviction?.call(key);
    }
  }

  bool _remove(String key) {
    final entry = _entries.remove(key);
    if (entry == null) {
      return false;
    }
    _dues?.remove(entry);
    return true;
  }

  String _leastRecentlyUsed() {
    while (_oldest.isNotEmpty) {
      final key = _oldest.removeLast();
      if (_entries[key]?.isOldest ?? false) {
        return key;
      }
    }
    final oldest = <String>[];
    for (final MapEntry(:key, value: entry) in _entries.entries.take(256)) {
      entry.isOldest = true;
      oldest.add(key);
    }
    _oldest = oldest.reversed.toList();
    return _oldest.removeLast();
  }

  /// Removes expired entries until there is room, or none is left; a few more
  /// than that, but never all at once when many have expired together.
  void _removeDue() {
    final dues = _dues ??= _Dues.of(_entries.values);
    final now = _now;
    for (
      var removed = 0;
      dues.isNotEmpty &&
          dues.first.expiresAt! <= now &&
          (_entries.length > maxEntries || removed < 16);
      removed++
    ) {
      _removeFirst(dues);
    }
  }

  /// Takes the first out of [dues] whatever the map has under its key: a
  /// clock that threw may have left it there alone, or beside a new one.
  void _removeFirst(_Dues dues) {
    final entry = dues.first;
    dues.remove(entry);
    if (identical(_entries[entry.key], entry)) {
      _entries.remove(entry.key);
    }
  }

  int _removeExpiredEntries() {
    final now = _now;
    final before = _entries.length;
    final dues = _dues;
    if (dues != null) {
      // One by one, many take longer than a walk over all.
      if (!dues.haveExpired(now, count: before >> 3)) {
        while (dues.isNotEmpty && dues.first.expiresAt! <= now) {
          _removeFirst(dues);
        }
        return before - _entries.length;
      }
      dues.removeExpired(now);
    }
    _entries.removeWhere((_, entry) {
      final exp = entry.expiresAt;
      return exp != null && exp <= now;
    });
    return before - _entries.length;
  }

  @override
  Future<Object?> get(String key) async => _live(key)?.value;

  @override
  Future<Map<String, Object?>> many(List<String> keys) async =>
      <String, Object?>{for (final k in keys) k: _live(k)?.value};

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async =>
      _store(key, value, ttl);

  @override
  Future<void> putMany(Map<String, Object?> values, {Duration? ttl}) async {
    for (final e in values.entries) {
      _store(e.key, e.value, ttl);
    }
  }

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) async {
    if (_live(key) != null) {
      return false;
    }
    _store(key, value, ttl);
    return true;
  }

  @override
  Future<bool> replace(String key, Object? value, {Duration? ttl}) async {
    if (_live(key) == null) {
      return false;
    }
    _store(key, value, ttl);
    return true;
  }

  @override
  Future<int> increment(String key, [int by = 1]) async {
    final entry = _live(key);
    final current = entry?.value;
    final next = (current is num ? current.toInt() : 0) + by;
    if (entry == null) {
      _store(key, next, null);
    } else {
      entry.value = next;
    }
    return next;
  }

  @override
  Future<int> decrement(String key, [int by = 1]) => increment(key, -by);

  @override
  Future<void> forever(String key, Object? value) async =>
      _store(key, value, null);

  @override
  Future<bool> forget(String key) async => _remove(key);

  /// Removes every value; locks stay (see [flushLocks]).
  @override
  Future<void> flush() async {
    _entries.clear();
    _oldest = const [];
    _dues = null;
  }

  @override
  Future<void> flushLocks() async => _locks.clear();

  @override
  Future<int> pruneExpired() async {
    final now = _lockNow;
    final locks = _locks.length;
    _locks.removeWhere((_, lock) => lock.expiresAt <= now);
    return _removeExpiredEntries() + locks - _locks.length;
  }

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async =>
      acquireLockSync(name, owner, ttl);

  /// Locks held or expired but not yet forgotten (see [acquireLockSync]).
  int get lockCount => _locks.length;

  /// Takes the lock [name] for [owner] during [ttl], synchronously.
  bool acquireLockSync(String name, String owner, Duration ttl) {
    final existing = _locks[name];
    if (existing != null &&
        existing.expiresAt > _lockNow &&
        existing.owner != owner) {
      return false;
    }
    if (existing == null && _locks.length >= _lockSweepAt) {
      // A lock that expires without a release (its holder crashed) stayed
      // for ever: with one name per order or user the map only grew. Expired
      // ones are swept once there are as many as cache entries may be, and
      // the next sweep waits until the map doubled: with that many live
      // locks a sweep on every new name made each acquire O(n).
      final now = _lockNow;
      _locks.removeWhere((_, lock) => lock.expiresAt <= now);
      _lockSweeps++;
      _lockSweepAt = max(maxEntries, _locks.length * 2);
    }
    _locks[name] = (owner: owner, expiresAt: _lockNow + ttl.inMilliseconds);
    return true;
  }

  @override
  Future<bool> refreshLock(String name, String owner, Duration ttl) async =>
      refreshLockSync(name, owner, ttl);

  /// Makes the lock [name] last [ttl] from now if [owner] holds it and it
  /// has not expired, synchronously.
  bool refreshLockSync(String name, String owner, Duration ttl) {
    final existing = _locks[name];
    final now = _lockNow;
    if (existing == null ||
        existing.owner != owner ||
        existing.expiresAt <= now) {
      return false;
    }
    _locks[name] = (owner: owner, expiresAt: now + ttl.inMilliseconds);
    return true;
  }

  @override
  Future<bool> releaseLock(String name, String owner) async =>
      releaseLockSync(name, owner);

  /// Releases the lock [name] if [owner] holds it, synchronously.
  bool releaseLockSync(String name, String owner) {
    final existing = _locks[name];
    if (existing == null || existing.owner != owner) {
      return false;
    }
    _locks.remove(name);
    return true;
  }

  @override
  Future<void> forceReleaseLock(String name) async => _locks.remove(name);

  @override
  Future<String?> lockOwner(String name) async => lockOwnerSync(name);

  /// The owner of the lock [name], synchronously.
  String? lockOwnerSync(String name) {
    final existing = _locks[name];
    if (existing == null || existing.expiresAt <= _lockNow) {
      return null;
    }
    return existing.owner;
  }

  /// The value of [key] and the milliseconds it has left (null when it
  /// does not expire), or null when there is none: what
  /// [ProcessStore]'s near cache needs to keep a copy no longer than the
  /// value itself.
  List<Object?>? _withTtl(String key) {
    final entry = _live(key);
    if (entry == null) {
      return null;
    }
    final expiresAt = entry.expiresAt;
    return <Object?>[entry.value, expiresAt == null ? null : expiresAt - _now];
  }

  static DateTime _utcNow() => Clock.now().toUtc();
}

/// Coordinator service exposing a [MemoryStore] to every worker
/// (`process`-scope cache and locks). Values arrive in the wire form of
/// [ProcessStore.encodeWire] (JSON strings for JSON-shaped values, the
/// objects themselves for typed ones) and are kept as they are: this
/// isolate never decodes them.
final class ProcessCacheService
    with PrioritizedService
    implements TypedCoordinatorService<LockMessage> {
  /// The JWT denylist and every lock call are critical; the cache is
  /// normal (Blueprint #141, K1).
  @override
  CoordinatorPriority get priority => name == jwtDenylistServiceName
      ? CoordinatorPriority.critical
      : CoordinatorPriority.normal;

  /// A [CacheFlushLocks] too: put off, it would be overtaken by an
  /// acquisition that came after it, and release that lock.
  @override
  CoordinatorPriority priorityFor(String op, Object args) =>
      args is LockMessage ||
          LockOp.names.contains(op) ||
          op == CacheFlushLocks.op
      ? CoordinatorPriority.critical
      : priority;

  /// A service over [store], or a new memory store.
  ProcessCacheService([MemoryStore? store, this.name = serviceName])
    : store = store ?? MemoryStore();

  /// The coordinator service name.
  static const String serviceName = 'processCache';

  /// The service of revoked JWT ids (`createStandardCoordinator`): a store
  /// of its own, so application cache pressure cannot evict them.
  static const String jwtDenylistServiceName = 'jwtDenylist';

  /// The values every worker shares.
  final MemoryStore store;

  /// The name it is registered under: [serviceName] unless another one
  /// was given.
  @override
  final String name;

  @override
  Future<Object?> handle(String op, Map<String, Object?> args) async {
    final call =
        CacheOp.decode(op, args) ??
        (throw CoordinatorException('Unknown processCache op [$op].'));
    switch (call) {
      case CacheGet(:final key):
        return store.get(key);
      case CacheGetWithTtl(:final key):
        return store._withTtl(key);
      case CacheMany(:final keys):
        return store.many(keys);
      case CacheManyWithTtl(:final keys):
        return <String, Object?>{for (final k in keys) k: store._withTtl(k)};
      case CachePut(:final key, :final value, :final ttlMs):
        await store.put(key, value, ttl: _duration(ttlMs));
        return null;
      case CachePutMany(:final values, :final ttlMs):
        await store.putMany(values, ttl: _duration(ttlMs));
        return null;
      case CacheAdd(:final key, :final value, :final ttlMs):
        return store.add(key, value, ttl: _duration(ttlMs));
      case CacheReplace(:final key, :final value, :final ttlMs):
        return store.replace(key, value, ttl: _duration(ttlMs));
      case CacheIncrement(:final key, :final by):
        return store.increment(key, by);
      case CacheTouch(:final key, :final ttlMs):
        return store.touch(key, Duration(milliseconds: ttlMs));
      case CacheForget(:final key):
        return store.forget(key);
      case CacheFlush():
        await store.flush();
        return null;
      case CacheFlushLocks():
        await store.flushLocks();
        return null;
      case CachePruneExpired():
        return store.pruneExpired();
      case ForceReleaseLock(:final key):
        await store.forceReleaseLock(key);
        return null;
      case final LockOp lock:
        return _lock(lock);
    }
  }

  static Duration? _duration(int? ms) =>
      ms == null ? null : Duration(milliseconds: ms);

  /// The lock operations, as [ProcessStore] sends them ([LockMessage]);
  /// [handle] answers them as maps too.
  @override
  Object? handleTyped(LockMessage message) => _lock(
    LockOp.of(message) ??
        (throw CoordinatorException(
          'Unknown processCache lock op [${message.op}].',
        )),
  );

  /// Answers [call] without awaiting anything: a force release as well
  /// ([_forceRelease]).
  Object? _lock(LockOp call) => switch (call) {
    AcquireLock(:final key, :final owner, :final ttlMs) =>
      store.acquireLockSync(key, owner, Duration(milliseconds: ttlMs)),
    RefreshLock(:final key, :final owner, :final ttlMs) =>
      store.refreshLockSync(key, owner, Duration(milliseconds: ttlMs)),
    ReleaseLock(:final key, :final owner) => store.releaseLockSync(key, owner),
    ForceReleaseLock(:final key) => _forceRelease(key),
    LockOwner(:final key) => store.lockOwnerSync(key),
  };

  /// [MemoryStore.forceReleaseLock] removes the lock before its first
  /// await, so the answer needs no Future.
  Null _forceRelease(String key) {
    unawaited(store.forceReleaseLock(key));
    return null;
  }

  @override
  Map<String, Object?> stats() => <String, Object?>{
    'entries': store.size,
    'live_evictions': store.liveEvictions,
  };
}

/// One lock call to [ProcessCacheService], as [ProcessStore] sends it
/// through [TypedCoordinatorChannel.callTyped] (ADR-031): deeply immutable,
/// so it crosses to the coordinator isolate by reference where the map of
/// [toArgs] is copied entry by entry. Other cache operations stay maps.
@pragma('vm:deeply-immutable')
final class LockMessage implements ExpiringCoordinatorMessage {
  /// A call of [op] on the lock [key].
  const LockMessage(this.op, this.key, {this.owner, this.ttlMs = 0});

  /// `acquireLock`, `refreshLock`, `releaseLock`, `forceReleaseLock` or
  /// `lockOwner`.
  final String op;

  /// The lock's name.
  final String key;

  /// Who takes, refreshes or releases the lock (`acquireLock`,
  /// `refreshLock`, `releaseLock`).
  final String? owner;

  /// How long an `acquireLock` or a `refreshLock` holds the lock, in
  /// milliseconds.
  final int ttlMs;

  /// An acquisition, a refresh or an owner lookup the caller gave up on is
  /// dropped (a lock taken or extended for a caller told it failed would
  /// stay until its TTL); a release never is.
  @override
  bool get expiresWithCall =>
      op == AcquireLock.op || op == RefreshLock.op || op == LockOwner.op;

  /// The same call as the arguments of [ProcessCacheService.handle], for a
  /// channel that is not a [TypedCoordinatorChannel].
  Map<String, Object?> toArgs() => <String, Object?>{
    'key': key,
    if (owner != null) 'owner': owner,
    if (op == AcquireLock.op || op == RefreshLock.op) 'ttl': ttlMs,
  };
}

/// Process-wide cache and locks via the coordinator (scope `process`).
/// Lock calls are **fail-closed**: coordinator errors propagate.
///
/// With [l1Ttl], each isolate keeps the values it reads for that long (up to
/// [l1MaxEntries]) and answers repeated reads without a coordinator round
/// trip; its own writes update or drop them at once, while writes from
/// other isolates show up within [l1Ttl]. Misses, counters and locks always
/// go to the coordinator.
///
/// A JSON-shaped value ([isJsonShaped]: strings, and maps and lists exactly
/// as `jsonDecode` builds them) crosses to the coordinator as one JSON
/// string (ADR-031): the VM shares a string between the isolates of a
/// process instead of copying it, while a map or list is serialized by the
/// sender, which for a read is the coordinator's single event loop (9 ms
/// per MB, measured). Numbers, booleans and null cross as they are, so
/// `increment` keeps working on a stored number. Any other value crosses
/// as the object it is, copied between isolates with its type: a typed
/// collection (`Map<String, int>`, `List<String>`) used to take the JSON
/// path too and came back as `Map<String, dynamic>`, which `get<T>` and
/// `remember<T>` silently missed. Correctness over the gain: such a value
/// pays the copy on every read from another isolate, and a JSON-shaped
/// one pays, on every write, the walk that tells them apart (7 ms per MB
/// against 16 ms to encode it, Dart 3.14 AOT, measured). The near cache keeps the wire string and
/// decodes it per read, so every caller gets a fresh JSON-shaped object;
/// an object is kept as it is, as the memory store keeps it.
final class ProcessStore
    implements
        TaggableCacheStore,
        TouchableCacheStore,
        ReplacingCacheStore,
        LockFlushingCacheStore,
        LockRefreshingCacheStore,
        PrunableCacheStore {
  /// Values held by the coordinator through [channel], with an optional
  /// per-isolate copy kept for [l1Ttl].
  ProcessStore(
    this.channel, {
    this.timeout = const Duration(seconds: 1),
    this.l1Ttl,
    this.l1MaxEntries = 1000,
    this.service = ProcessCacheService.serviceName,
  });

  /// The coordinator service holding the values: the `process` cache, or
  /// another [ProcessCacheService] (the JWT denylist's).
  final String service;

  /// The channel to the coordinator.
  final CoordinatorChannel channel;

  /// How long to wait for the coordinator.
  final Duration timeout;

  /// How long a value read is reused in this isolate; null for never.
  final Duration? l1Ttl;

  /// The most values the per-isolate copy keeps.
  final int l1MaxEntries;

  /// Near cache: key → (value, expiry on [_l1Clock] in microseconds). A
  /// monotonic clock: staleness is wall time, not `Clock` (tests may freeze
  /// domain time).
  final Map<String, (Object?, int)> _l1 = <String, (Object?, int)>{};
  final Stopwatch _l1Clock = Stopwatch()..start();

  @override
  StateScope get scope => StateScope.process;

  @override
  TaggedCacheStore tags(List<String> names, {String prefix = ''}) =>
      TagSetCacheStore(this, names, prefix: prefix);

  Future<Object?> _call(CacheOp call, {bool? expires}) {
    final target = channel;
    // Not on the JWT denylist: a revocation that comes late still counts.
    return target is RemoteCoordinatorChannel &&
            service == ProcessCacheService.serviceName &&
            (expires ?? call.expiresWithCall)
        ? target.callExpiring(
            service,
            call.name,
            call.toArgs(),
            timeout: timeout,
          )
        : target.call(service, call.name, call.toArgs(), timeout: timeout);
  }

  Object? _l1Read(String key) {
    final entry = _l1[key];
    if (entry == null) {
      return null;
    }
    if (entry.$2 <= _l1Clock.elapsedMicroseconds) {
      _l1.remove(key);
      return null;
    }
    return decodeWire(entry.$1);
  }

  /// Keeps the wire form of a value (a string, a number...) for [l1Ttl],
  /// or for [left] when the value itself expires sooner, both counted from
  /// [since] (on [_l1Clock], when the call went): the coordinator counted
  /// [left] at some time after that, so the near cache never serves a
  /// value the coordinator has already forgotten, however late its answer
  /// was handled.
  void _l1Write(String key, Object? wire, int since, [Duration? left]) {
    var ttl = l1Ttl;
    _l1.remove(key);
    if (ttl == null || wire == null) {
      return;
    }
    if (left != null && left < ttl) {
      ttl = left;
    }
    final expires = since + ttl.inMicroseconds;
    if (expires <= _l1Clock.elapsedMicroseconds) {
      return;
    }
    if (_l1.length >= l1MaxEntries) {
      _l1.remove(_l1.keys.first); // Oldest first (insertion order).
    }
    _l1[key] = (wire, expires);
  }

  /// Per key, while calls on it wait for the coordinator in this isolate
  /// (only with a near cache): how many wait, and how many writes started.
  /// An answer is kept in the near cache only when no write of the key
  /// started after its call did: the coordinator answers in order, so a
  /// put answered before a touch, a forget or another write that started
  /// later would otherwise put back what they changed.
  final Map<String, (int, int)> _calls = <String, (int, int)>{};

  /// How many keys have calls waiting for the coordinator in this isolate
  /// (with a near cache): 0 once every call is answered.
  @visibleForTesting
  int get keysWaiting => _calls.length;

  /// Starts a call on [key], a write when [write]; returns the
  /// generation to give [_settle]. Without a near cache, 0 and nothing
  /// kept.
  int _start(String key, {required bool write}) {
    if (l1Ttl == null) {
      return 0;
    }
    final (waiting, writes) = _calls[key] ?? (0, 0);
    final generation = write ? writes + 1 : writes;
    _calls[key] = (waiting + 1, generation);
    return generation;
  }

  /// Ends the call on [key] started at [generation]; whether its answer
  /// may go to the near cache (no write of the key started since).
  bool _settle(String key, int generation) {
    final calls = _calls[key];
    if (calls == null) {
      return l1Ttl != null;
    }
    final (waiting, writes) = calls;
    if (waiting <= 1) {
      _calls.remove(key);
    } else {
      _calls[key] = (waiting - 1, writes);
    }
    return writes == generation;
  }

  /// Runs [call], a write of [key] when [write], and keeps what [keep]
  /// makes of its answer (given when the call went) in the near cache
  /// unless a later write of the key started meanwhile. A write drops the
  /// near copy before it starts.
  Future<Object?> _keyed(
    String key,
    Future<Object?> Function() call, {
    required bool write,
    void Function(Object? answer, int since)? keep,
  }) async {
    if (write) {
      _l1.remove(key);
    }
    final since = _l1Clock.elapsedMicroseconds;
    final generation = _start(key, write: write);
    Object? answer;
    var settled = false;
    try {
      answer = await call();
    } finally {
      settled = _settle(key, generation);
    }
    if (settled && keep != null) {
      keep(answer, since);
    }
    return answer;
  }

  /// This store without its near cache, on the same channel and service:
  /// every read asks the coordinator. This store itself when it keeps no
  /// near copy ([l1Ttl] null). See [CacheRepository.withoutNearCache].
  ProcessStore withoutNearCache() => l1Ttl == null
      ? this
      : ProcessStore(channel, timeout: timeout, service: service);

  /// The form in which [value] crosses to the coordinator: numbers,
  /// booleans and null as they are; a JSON-shaped value ([isJsonShaped]) as
  /// a JSON string (shared between isolates, not copied); anything else as
  /// the object itself (copied between isolates, its type kept). Exposed
  /// for tests and benchmarks.
  static Object? encodeWire(Object? value) {
    switch (value) {
      case null || num() || bool():
        return value;
      default:
        if (!isJsonShaped(value)) {
          return value;
        }
        try {
          return jsonEncode(value);
        } on JsonUnsupportedObjectError {
          return value; // Not expected: isJsonShaped took it.
        }
    }
  }

  /// Whether [value] crosses to the coordinator as JSON: whether
  /// `jsonDecode(jsonEncode(value))` builds back what `is` checks, and so
  /// `get<T>` and `remember<T>`, see as the same. That is a string, a
  /// boolean, null, an integer or a finite double, or a tree holding only
  /// those of maps and lists of exactly the runtime types `jsonDecode` and
  /// the ordinary literals `<String, dynamic>{}`, `<String, Object?>{}`,
  /// `<dynamic>[]` and `<Object?>[]` build (`Object?` and `dynamic` are one
  /// type to `is`). An allowlist, checked without calling the collection:
  /// anything else is not, and crosses as the object, its type and
  /// meaning kept. So is a typed collection (`Map<String, int>`,
  /// `List<String>`), a constant map, a `HashMap`, a map that compares
  /// keys by identity or in its own way, a cast adapter, a `Delegating*`
  /// wrapper or a class of your own, NaN and infinity. The VM reports
  /// every `List<dynamic>` as that type, so a fixed-length or unmodifiable
  /// one crosses as JSON and is read back growable.
  ///
  /// Neither is a tree that reaches one collection twice (JSON would make
  /// two copies of it; as the object, both places stay one object, and a
  /// small graph that doubles at each level costs no more than its size),
  /// nested more than [_jsonDepth] deep, or of more than
  /// [jsonShapedValues] values.
  ///
  /// One walk, stopping at the first value that is not: about 7 ms for a
  /// 1 MB document against 13 ms to encode it (Dart 3.14 AOT, measured;
  /// remembering the collections walked is 2 ms of that).
  static bool isJsonShaped(Object? value) => switch (value) {
    null || String() || int() || bool() => true,
    final double number => number.isFinite,
    Map() || List() => _JsonShapeWalk().shaped(value, 0),
    _ => false,
  };

  static const int _jsonDepth = 512;

  /// The most values (collections and what they hold, the root counted)
  /// [isJsonShaped] visits: a larger tree crosses as the object.
  static const int jsonShapedValues = 1 << 20;

  /// The value a wire form from [encodeWire] stands for: a string is JSON
  /// and decodes to a fresh object; anything else is returned as it is.
  static Object? decodeWire(Object? wire) =>
      wire is String ? jsonDecode(wire) : wire;

  /// The value of [key] where the coordinator that holds it is in this
  /// isolate and there is no near copy to look at first: its own, as [get]
  /// gives it. Null for none, and elsewhere: [get] knows then.
  @internal
  Object? getHere(String key) {
    final target = channel;
    if (target is! LocalCoordinatorChannel || l1Ttl != null) {
      return null;
    }
    final holder = target.coordinator.service(service);
    if (holder is! ProcessCacheService) {
      return null;
    }
    final wire = holder.store._live(key)?.value;
    if (wire == null) {
      return null;
    }
    target.answeredHere();
    return decodeWire(wire);
  }

  @override
  Future<Object?> get(String key) async {
    if (l1Ttl == null) {
      return decodeWire(await _call(CacheGet(key)));
    }
    final cached = _l1Read(key);
    if (cached != null) {
      return cached;
    }
    final entry = await _keyed(
      key,
      () => _call(CacheGetWithTtl(key)),
      write: false,
      keep: (entry, since) => _l1Entry(key, entry, since),
    );
    return decodeWire(entry is List<Object?> ? entry[0] : null);
  }

  /// Keeps an answer of `getWithTtl` (the value and the milliseconds it
  /// has left, or null) to a call that went at [since] in the near cache
  /// and returns its wire form.
  Object? _l1Entry(String key, Object? entry, int since) {
    if (entry is! List<Object?>) {
      _l1.remove(key);
      return null;
    }
    final wire = entry[0];
    final leftMs = entry[1] as int?;
    _l1Write(
      key,
      wire,
      since,
      leftMs == null ? null : Duration(milliseconds: leftMs),
    );
    return wire;
  }

  @override
  Future<Map<String, Object?>> many(List<String> keys) async {
    final Map<String, Object?> wires;
    if (l1Ttl == null) {
      wires = (await _call(CacheMany(keys)))! as Map<String, Object?>;
    } else {
      // Each key once: a key named twice is waited for once.
      final unique = keys.toSet();
      final since = _l1Clock.elapsedMicroseconds;
      final generations = {
        for (final key in unique) key: _start(key, write: false),
      };
      // Keys a write started on while the call waited: not kept.
      final overtaken = <String>{};
      final Map<String, Object?> entries;
      try {
        entries =
            (await _call(CacheManyWithTtl(unique.toList())))!
                as Map<String, Object?>;
      } finally {
        generations.forEach((key, generation) {
          if (!_settle(key, generation)) {
            overtaken.add(key);
          }
        });
      }
      wires = <String, Object?>{
        for (final MapEntry(:key, :value) in entries.entries)
          key: overtaken.contains(key)
              ? (value is List<Object?> ? value[0] : null)
              : _l1Entry(key, value, since),
      };
    }
    return <String, Object?>{
      for (final MapEntry(:key, :value) in wires.entries)
        key: decodeWire(value),
    };
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      _put(key, value, ttl);

  /// [put], done however late the coordinator comes to it, as a [forget] is
  /// ([CacheOp.expiresWithCall]): for a value that takes something out of
  /// use, the new id of a flushed tag or a revoked token id.
  @internal
  Future<void> putHoweverLate(String key, Object? value, {Duration? ttl}) =>
      _put(key, value, ttl, expires: false);

  Future<void> _put(
    String key,
    Object? value,
    Duration? ttl, {
    bool? expires,
  }) async {
    final wire = encodeWire(value);
    await _keyed(
      key,
      () => _call(
        CachePut(key, wire, ttlMs: ttl?.inMilliseconds),
        expires: expires,
      ),
      write: true,
      keep: (_, since) => _l1Write(key, wire, since, ttl),
    );
  }

  @override
  Future<void> putMany(Map<String, Object?> values, {Duration? ttl}) async {
    final wires = <String, Object?>{
      for (final MapEntry(:key, :value) in values.entries)
        key: encodeWire(value),
    };
    // The keys of wires: equal keys that an identity map tells apart are
    // one key there, as at the coordinator.
    wires.keys.forEach(_l1.remove);
    final since = _l1Clock.elapsedMicroseconds;
    final generations = {
      for (final key in wires.keys) key: _start(key, write: true),
    };
    final kept = <String>[];
    try {
      await _call(CachePutMany(wires, ttlMs: ttl?.inMilliseconds));
    } finally {
      generations.forEach((key, generation) {
        if (_settle(key, generation)) {
          kept.add(key);
        }
      });
    }
    for (final key in kept) {
      _l1Write(key, wires[key], since, ttl);
    }
  }

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) async =>
      await _keyed(
        key,
        () =>
            _call(CacheAdd(key, encodeWire(value), ttlMs: ttl?.inMilliseconds)),
        write: true,
      ) as bool;

  @override
  Future<bool> replace(String key, Object? value, {Duration? ttl}) async =>
      await _keyed(
        key,
        () => _call(
          CacheReplace(key, encodeWire(value), ttlMs: ttl?.inMilliseconds),
        ),
        write: true,
      ) as bool;

  @override
  Future<int> increment(String key, [int by = 1]) async =>
      await _keyed(key, () => _call(CacheIncrement(key, by)), write: true)
          as int;

  @override
  Future<int> decrement(String key, [int by = 1]) => increment(key, -by);

  /// One coordinator call: no other writer slips in between a read and a
  /// write. The near copy is dropped, so it never outlives a shorter
  /// expiry.
  @override
  Future<bool> touch(String key, Duration ttl) async => await _keyed(
    key,
    () => _call(CacheTouch(key, ttlMs: ttl.inMilliseconds)),
    write: true,
  ) as bool;

  @override
  Future<void> forever(String key, Object? value) => put(key, value);

  @override
  Future<bool> forget(String key) async =>
      await _keyed(key, () => _call(CacheForget(key)), write: true) as bool;

  @override
  Future<void> flush() async {
    _l1.clear();
    // What calls waiting now answer is from before the flush: not kept.
    _calls.updateAll((_, calls) => (calls.$1, calls.$2 + 1));
    await _call(const CacheFlush());
  }

  @override
  Future<void> flushLocks() => _call(const CacheFlushLocks());

  @override
  Future<int> pruneExpired() async =>
      await _call(const CachePruneExpired()) as int;

  /// Sends a lock call typed, or as a map to a channel that is only a
  /// [CoordinatorChannel].
  Future<Object?> _lock(LockMessage message, {Duration? wait}) {
    final target = channel;
    return target is TypedCoordinatorChannel
        ? target.callTyped(service, message, timeout: wait ?? timeout)
        : target.call(
            service,
            message.op,
            message.toArgs(),
            timeout: wait ?? timeout,
          );
  }

  /// How long the release sent after a timed-out [acquireLock] may take.
  static const Duration lostAcquireReleaseTimeout = Duration(seconds: 30);

  /// Takes the lock, or throws when the coordinator does not answer.
  ///
  /// When the answer times out the coordinator may still have given the
  /// lock to [owner], which nobody would then release before [ttl] ends: a
  /// release for [owner] follows at once (the coordinator answers a worker's
  /// messages in order, so it comes after the acquire, and it is a no-op
  /// when the lock is someone else's) before the timeout is rethrown.
  ///
  /// An answer that takes as long as [ttl] says nothing any more: the lock
  /// ran out meanwhile, and another owner may have it. It is false then, by
  /// this isolate's own measure of the time since the call, and released the
  /// same way.
  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    final sent = ProcessClock.now;
    final bool taken;
    try {
      taken = await _lock(
        LockMessage(
          AcquireLock.op,
          name,
          owner: owner,
          ttlMs: ttl.inMilliseconds,
        ),
      ) as bool;
    } on CoordinatorTimeoutException {
      _releaseLost(name, owner);
      rethrow;
    }
    if (taken && _ranOut(ttl, sent)) {
      _releaseLost(name, owner);
      return false;
    }
    return taken;
  }

  /// Whether a lock held for [ttl] by a call that went at [sent] may be over:
  /// the coordinator counts from later than that. Never for a lock asked for
  /// no time, which is over at once and is taken all the same ([Lock]).
  static bool _ranOut(Duration ttl, int sent) =>
      ttl > Duration.zero && ProcessClock.now - sent >= ttl.inMicroseconds;

  void _releaseLost(String name, String owner) => unawaited(
    _lock(
      LockMessage(ReleaseLock.op, name, owner: owner),
      wait: lostAcquireReleaseTimeout,
    ).then<void>((_) {}, onError: (Object _) {}),
  );

  /// Refreshes the lock in the coordinator, or throws when it does not
  /// answer (a refresh it would do late is dropped). An answer that takes as
  /// long as [ttl] is false, as for [acquireLock].
  ///
  /// Nothing is released when the answer does not come: the lock may have
  /// been extended, but it is [owner]'s, who releases it as ever.
  @override
  Future<bool> refreshLock(String name, String owner, Duration ttl) async {
    final sent = ProcessClock.now;
    final refreshed = await _lock(
      LockMessage(
        RefreshLock.op,
        name,
        owner: owner,
        ttlMs: ttl.inMilliseconds,
      ),
    ) as bool;
    return refreshed && !_ranOut(ttl, sent);
  }

  @override
  Future<bool> releaseLock(String name, String owner) async =>
      await _lock(LockMessage(ReleaseLock.op, name, owner: owner)) as bool;

  @override
  Future<void> forceReleaseLock(String name) =>
      _lock(LockMessage(ForceReleaseLock.op, name));

  @override
  Future<String?> lockOwner(String name) async =>
      await _lock(LockMessage(LockOwner.op, name)) as String?;
}

/// JSON files under a directory, which the processes of the machine share
/// ([MachineCacheStore]). Writes go to a temp file then `rename` (atomic on
/// POSIX and NTFS). `add`, `increment`, `decrement` and `touch` hold an OS lock
/// per key, so one caller at a time reads and writes it, whichever isolate or
/// process it is in. A lock is a file in `locks/`, taken and released under the
/// same kind of mutex, so two of them never both hold it.
///
/// An expired entry is deleted when read, by [pruneExpired]
/// (`dartisan cache:prune-expired`), and by a background prune that a write
/// starts at most once per [pruneInterval]. [flush] keeps the locks.
final class FileStore
    implements
        MachineCacheStore,
        TouchableCacheStore,
        ReplacingCacheStore,
        LockFlushingCacheStore,
        LockRefreshingCacheStore,
        PrunableCacheStore,
        StrictReadCacheStore,
        WindowCounterStore {
  /// A store of one file per key in [directory].
  FileStore(
    this.directory, {
    this.pruneInterval = const Duration(hours: 1),
    this.isolateLocks,
  });

  /// The directory holding the files.
  final String directory;

  /// Where a lock is held between the isolates of this process (the
  /// `process` store, through the coordinator), before its lock file is
  /// taken for other processes. A lock is held only when both layers took it,
  /// with the same owner and time to live; when the lock file refuses or
  /// fails, the first layer is released again. Without it (a [FileStore] made
  /// by hand) the lock file alone guards, between isolates too.
  final CacheStore? isolateLocks;

  /// How often a write starts a background [pruneExpired] (measured with
  /// `Clock`); null: never, prune with `cache:prune-expired` instead.
  final Duration? pruneInterval;

  /// When the last background prune started (`Clock`, milliseconds).
  int? _lastPrune;

  /// The last background prune started, running or done (tests await it).
  Future<int>? get pruning => _lastRun;
  Future<int>? _lastRun;

  /// The background prune running, if any (one at a time).
  Future<int>? _pruning;

  /// A lock file that is empty or unreadable this long after its last
  /// change is taken as abandoned; younger, as held (a process of an older
  /// version may be writing it).
  static const Duration lockGrace = Duration(seconds: 2);

  @override
  StateScope get scope => StateScope.process;

  static String _hash(String text) =>
      crypto.sha1.convert(utf8.encode(text)).toString();

  String _path(String key) => _hashPath(_hash(key));

  String _hashPath(String hash) =>
      p.join(directory, hash.substring(0, 2), '$hash.json');

  String _lockPath(String name) =>
      p.join(_locksDirectory, '${_hash(name)}.lock');

  String get _locksDirectory => p.join(directory, _locksName);

  /// The subdirectories that are not entries: kept by [flush].
  static const String _locksName = 'locks';
  static const String _mutexName = 'mutex';

  /// The names of the subdirectories that hold entries ([_hashPath]), in upper
  /// case too: where the file system takes both for one, it may have been there
  /// before.
  static final RegExp _entryDirectory = RegExp(r'^[0-9a-fA-F]{2}$');

  /// The lock file of [_inTurn], beside the mutexes of the keys.
  static const String _turnsName = 'forget.lock';

  /// Runs [body] holding the OS mutex of the lock [name] (apart from the
  /// mutex of a key of the same name).
  Future<T> _lockExclusive<T>(String name, Future<T> Function() body) =>
      _exclusiveHash('l${_hash(name)}', body);

  static int get _now => Clock.now().toUtc().millisecondsSinceEpoch;

  /// The live entry of [key]; null for none and for one that cannot be read.
  Future<Map<String, Object?>?> _read(String key) async {
    final file = File(_path(key));
    if (!await file.exists()) {
      return null;
    }
    try {
      return await _entry(file);
    } on DamagedCacheEntryException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  /// The live entry in [file]; null for one that expired. An expired one is
  /// deleted here, unless the caller holds the mutex of its key ([exclusive]):
  /// it writes the key anew, or leaves the file to the next read or prune. A
  /// file that holds no entry is a [DamagedCacheEntryException], unless it
  /// still tells that its time to live ended.
  Future<Map<String, Object?>?> _entry(
    File file, {
    bool exclusive = false,
  }) async {
    final (:entry, :expiresAt) = _decode(await file.readAsBytes());
    if (expiresAt != null && expiresAt <= _now) {
      if (!exclusive) {
        await _dropExpired(file);
      }
      return null;
    }
    return entry ?? (throw DamagedCacheEntryException(file.path));
  }

  /// What the [bytes] of an entry's file say: the entry, null when it is
  /// damaged, and when it ends, null for never and for a damaged one that
  /// does not tell.
  static ({Map<String, Object?>? entry, int? expiresAt}) _decode(
    Uint8List bytes,
  ) {
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is Map<String, Object?> && decoded.containsKey('v')) {
        final exp = decoded['e'];
        if (exp is int?) {
          return (entry: decoded, expiresAt: exp);
        }
      }
    } on FormatException {
      // Damaged: below.
    }
    // The end comes first in the file, so one that was cut off often has it.
    // With the comma: without, the number may be cut too.
    final head = latin1.decode(
      Uint8List.sublistView(bytes, 0, min(bytes.length, 32)),
    );
    final end = _entryEnd.firstMatch(head)?.group(1);
    return (entry: null, expiresAt: end == null ? null : int.tryParse(end));
  }

  static final RegExp _entryEnd = RegExp(r'^\{"e":(\d+),');

  /// Deletes the entry in [file] if it is still an expired one: since it was
  /// read, a new one may have been put there. A key in use at this moment is
  /// left alone, so a read never waits for a writer.
  Future<void> _dropExpired(File file) async {
    try {
      await _pruneEntry(file, timeout: Duration.zero);
    } on FileSystemException {
      // Expired all the same; the next prune takes it.
    }
  }

  /// Writes are atomic across processes: the payload goes to a temporary
  /// file of its own (process, isolate and call are all in its name) that
  /// then replaces the entry by a rename, so a reader sees the old file or
  /// the new one, never a partial write (Laravel writes with `LOCK_EX`).
  /// When another process removed the directory in between (a `flush`), the
  /// write is made again.
  ///
  /// Writes of one key in this isolate go one at a time, and the writes
  /// queued behind a running one collapse into the newest, which completes
  /// them all: on Windows a rename over a file another rename is replacing
  /// fails, so N concurrent writes of a key retried against each other with
  /// a backoff (200 of them timed a test out on a CI runner). Other
  /// processes are still met by the retry in [_replace]. The temporary file
  /// is not flushed to disk first: a cache entry may be lost to a power
  /// failure, as with Laravel's `file_put_contents`, and an fsync per write
  /// made every write several times slower on Windows. With [durable] (see
  /// [putDurably]) it is.
  Future<void> _write(
    String key,
    Object? value,
    Duration? ttl, {
    bool durable = false,
  }) {
    final payload = _payload(value, ttl);
    _maybePrune();
    final state = _writing[key];
    if (state == null) {
      return _startWrite(key, payload, _KeyWrites(), durable: durable);
    }
    state
      ..nextPayload = payload
      // The newest payload completes the writes it replaced, a durable one
      // among them.
      ..nextDurable = state.nextDurable || durable;
    return (state.next ??= Completer<SharedResult<void>>()).future.then(
      (write) => write.value,
    );
  }

  static String _payload(Object? value, Duration? ttl) =>
      jsonEncode(<String, Object?>{
        'e': ttl == null ? null : _now + ttl.inMilliseconds,
        'v': value,
      });

  Future<void> _startWrite(
    String key,
    String payload,
    _KeyWrites state, {
    required bool durable,
  }) {
    _writing[key] = state;
    final write = _writePayload(key, payload, durable: durable);
    write.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
      final next = state.next;
      final nextPayload = state.nextPayload;
      final nextDurable = state.nextDurable;
      state
        ..next = null
        ..nextPayload = null
        ..nextDurable = false;
      if (next == null || nextPayload == null) {
        _writing.remove(key);
        return;
      }
      // Not as a future that can fail: the callers are requests, each in an
      // error zone of its own, where that error would never arrive.
      next.complete(
        SharedResult(
          () => _startWrite(key, nextPayload, state, durable: nextDurable),
        ),
      );
    }).ignore();
    return write;
  }

  /// Starts a background [pruneExpired] when [pruneInterval] passed since
  /// the last one (the first write starts the interval). Its errors are
  /// dropped: the next one tries again.
  void _maybePrune() {
    final interval = pruneInterval;
    if (interval == null || _pruning != null) {
      return;
    }
    final now = _now;
    final last = _lastPrune;
    if (last == null) {
      _lastPrune = now;
      return;
    }
    if (now - last < interval.inMilliseconds) {
      return;
    }
    _lastPrune = now;
    final run = pruneExpired().catchError((Object _) => 0);
    _pruning = run;
    _lastRun = run;
    run.whenComplete(() {
      if (identical(_pruning, run)) {
        _pruning = null;
      }
    }).ignore();
  }

  /// The write running per key in this isolate (see [_write]).
  final Map<String, _KeyWrites> _writing = <String, _KeyWrites>{};

  /// In the turn of its key ([_inTurn]): who deletes an expired entry has read
  /// the file before, and must not take this one for it.
  Future<void> _writePayload(
    String key,
    String payload, {
    required bool durable,
  }) => _inTurn(
    _hash(key),
    () => _writeFile(key, payload, durable: durable),
    sharing: true,
  );

  Future<void> _writeFile(
    String key,
    String payload, {
    bool durable = false,
  }) async {
    final file = File(_path(key));
    for (var attempt = 1; ; attempt++) {
      final temp = File('${file.path}.${_tempSuffix()}.tmp');
      try {
        await file.parent.create(recursive: true);
        await temp.writeAsString(payload, flush: durable);
        await _replace(temp, file);
        if (durable) {
          await _flushRename(file);
        }
        return;
      } on FileSystemException {
        await _discard(temp);
        await _removeDirectory(file.path);
        if (attempt >= _attempts) {
          rethrow;
        }
      }
    }
  }

  /// Has the rename that made [file] reach the disk: the file is synced once
  /// more, which writes the journal of the file system up to the rename
  /// (Dart cannot sync a directory). Windows syncs only a file that is open
  /// for writing, which another process would find in its way, and NTFS
  /// keeps the rename in its own log.
  static Future<void> _flushRename(File file) async {
    if (Platform.isWindows) {
      return;
    }
    final RandomAccessFile handle;
    try {
      handle = await file.open();
    } on PathNotFoundException {
      return; // Forgotten meanwhile.
    }
    try {
      await handle.flush();
    } finally {
      await handle.close();
    }
  }

  /// Removes a directory that stands where the file at [path] belongs:
  /// nothing of this store makes one there, and no write could replace it.
  static Future<void> _removeDirectory(String path) async {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.directory) {
      // Out of the way first: a recursive delete also takes a file, and
      // another process may have put its entry there meanwhile.
      final aside = await Directory(path).rename('$path.${_tempSuffix()}.old');
      await aside.delete(recursive: true);
    }
  }

  /// Renames [temp] over [target]. Windows refuses the rename for a moment
  /// (`ERROR_ACCESS_DENIED` or `ERROR_SHARING_VIOLATION`) while another
  /// writer is replacing the same entry or a reader has it open, so there it
  /// is tried again with a backoff, keeping the temporary file. Any other
  /// failure, or a temporary file a `flush` removed, goes to the caller.
  static Future<void> _replace(File temp, File target) async {
    // A Stopwatch, not Clock.now(): a test that freezes the clock still
    // gives up.
    final waited = Stopwatch()..start();
    for (var wait = 1; ; wait = min(wait * 2, 20)) {
      try {
        await debugRenameFile(temp, target.path);
        return;
      } on FileSystemException catch (e) {
        final code = e.osError?.errorCode;
        if (!Platform.isWindows ||
            (code != 5 && code != 32) ||
            waited.elapsed > _replaceTimeout ||
            await Directory(target.path).exists() ||
            !await temp.exists()) {
          rethrow;
        }
      }
      await Future<void>.delayed(Duration(milliseconds: wait));
    }
  }

  static const Duration _replaceTimeout = Duration(seconds: 5);

  static const int _attempts = 5;
  static final Random _random = Random();
  static int _tempSequence = 0;

  static String _tempSuffix() =>
      '${pid}_${_random.nextInt(1 << 32).toRadixString(16)}_'
      '${_tempSequence++}';

  /// The last read-modify-write update queued per mutex in this isolate.
  final Map<String, _MutexCall> _queued = <String, _MutexCall>{};

  /// Runs [body] holding the key's mutex: an exclusive OS lock on a file in
  /// `<directory>/mutex` keeps the other isolates of this process and other
  /// processes out, with or without a coordinator, and the system gives it up
  /// when its holder dies. The calls of this isolate queue before it, so one
  /// of them at a time polls for the lock. A [body] must not take another
  /// mutex.
  Future<T> _exclusive<T>(String key, Future<T> Function() body) =>
      _exclusiveHash(_hash(key), body);

  /// [_exclusive] by the mutex name: the sha1 of a key, or `l` and the sha1
  /// of a lock name.
  ///
  /// Where the system gives no mutex (see [oneAtATime]) this is an error, or
  /// with [orWithout] runs [body] all the same.
  ///
  /// Every path takes what it needs in one order, so none waits in a circle: a
  /// place among the [_mostOpen], the mutex, then the turn ([_inTurn]). Who
  /// has a mutex asks for no other one, and who has a turn for neither a place
  /// nor a mutex nor another turn, so a turn always comes to its end: [forget],
  /// [add], [touch], [increment] and [hitWindow] take all three, the locks the
  /// first two, and [put], [replace] and the deletes of expired entries the
  /// turn alone. The prune that a write starts is waited for by nobody.
  Future<T> _exclusiveHash<T>(
    String hash,
    Future<T> Function() body, {
    bool orWithout = false,
  }) async {
    final previous = _queued[hash];
    final call = _MutexCall(previous?.turn ?? Stopwatch());
    _queued[hash] = call;
    try {
      if (previous != null) {
        await previous.done.future;
      }
      if (_open < _mostOpen) {
        _open++;
      } else {
        final place = Completer<void>();
        _placesWanted.add(place);
        await place.future; // Of one that has closed its own.
      }
      try {
        return await _locked(hash, body, call.turn, orWithout: orWithout);
      } finally {
        if (_placesWanted.isEmpty) {
          _open--;
        } else {
          _placesWanted.removeFirst().complete();
        }
      }
    } finally {
      call.done.complete();
      if (identical(_queued[hash], call)) {
        _queued.remove(hash);
      }
    }
  }

  /// How many mutexes an isolate has open at most, beside the lock files of
  /// [_queues]: a process of macOS may have 256 files open unless told
  /// otherwise.
  static const int _mostOpen = 32;
  static int _open = 0;

  /// The calls that wait until one of those open is closed.
  static final ListQueue<Completer<void>> _placesWanted = ListQueue();

  static const Duration _lockTimeout = Duration(seconds: 30);

  /// How long the calls queued in one isolate hold a mutex one after the
  /// other before they let those of other isolates and processes have it.
  static const Duration _turn = Duration(milliseconds: 5);

  /// How many files hold the mutexes: a fixed set, each made when it is first
  /// needed and never deleted, since a process that has a deleted one open
  /// would hold a mutex that nobody else sees. One file would do ([FileMutex]
  /// gives each key bytes of its own in it), but where the system locks whole
  /// files only, all keys would wait for one another.
  static const int _mutexFiles = 1024;

  File _mutexFile(int slot) {
    final name = (slot % _mutexFiles).toRadixString(16).padLeft(3, '0');
    return File(p.join(directory, _mutexName, '$name.lock'));
  }

  Future<T> _locked<T>(
    String hash,
    Future<T> Function() body,
    Stopwatch turn, {
    required bool orWithout,
  }) async {
    final slot = FileMutex.slotOf(hash);
    final file = _mutexFile(slot);
    FileMutex? mutex;
    try {
      var held = false;
      try {
        mutex = await FileMutex.open(file, slot: slot);
        if (!turn.isRunning || turn.elapsed > _turn || !await mutex.tryLock()) {
          held = !await mutex.lock(_lockTimeout);
          turn
            ..reset()
            ..start();
        }
      } on FileSystemException {
        if (!orWithout) {
          rethrow;
        }
      }
      if (held) {
        throw FileSystemException(
          'The lock file was held for ${_lockTimeout.inSeconds} seconds',
          file.path,
        );
      }
      return await body();
    } finally {
      await mutex?.close();
    }
  }

  /// Deletes a file; replaced in tests by one that fails as Windows does
  /// while another handle has the file open.
  @visibleForTesting
  static Future<void> Function(File file) debugDeleteFile = _deleteFile;

  static Future<void> _deleteFile(File file) => file.delete();

  /// Renames a file; replaced in tests by one that takes its time.
  @visibleForTesting
  static Future<void> Function(File file, String path) debugRenameFile =
      _renameFile;

  static Future<void> _renameFile(File file, String path) => file.rename(path);

  /// Treats this system as Windows for the busy-file retries, in tests.
  @visibleForTesting
  static bool debugTreatAsWindows = false;

  /// Deletes [file]. One already gone is not an error. On Windows a file
  /// another handle has open (a reader in another isolate or process)
  /// cannot be deleted for that moment: the delete is tried again, as
  /// [_replace] does, and an error past [_replaceTimeout]. Taken for "already
  /// gone", it let `forget` answer true and leave the entry (#617). So is any
  /// other failure (a folder that has become read-only, a disk that fails),
  /// at once: the file is still there, and with it a lock or a session.
  ///
  /// Whether this call deleted [file]. Of several at the same moment more
  /// than one can on Windows and macOS: [forget] makes them one at a time.
  static Future<bool> _delete(File file) async {
    final waited = Stopwatch()..start();
    for (var wait = 1; ; wait = min(wait * 2, 20)) {
      try {
        await debugDeleteFile(file);
        return true;
      } on PathNotFoundException {
        return false;
      } on FileSystemException catch (error) {
        if (!_busy(error) || waited.elapsed > _replaceTimeout) {
          rethrow;
        }
      }
      await Future<void>.delayed(Duration(milliseconds: wait));
    }
  }

  /// [_delete] of a temporary file whose write failed: one that cannot be
  /// deleted either is left to [pruneExpired], and the caller sees why the
  /// write did.
  static Future<void> _discard(File temp) async {
    try {
      await _delete(temp);
    } on FileSystemException {
      // See above.
    }
  }

  /// Whether [error] is Windows refusing a file another handle has open
  /// (`ERROR_ACCESS_DENIED`, 5, or `ERROR_SHARING_VIOLATION`, 32), which
  /// passes once that handle is closed.
  static bool _busy(FileSystemException error) {
    final code = error.osError?.errorCode;
    return (Platform.isWindows || debugTreatAsWindows) &&
        (code == 5 || code == 32);
  }

  /// The last call of [oneAtATime] in this isolate, per lock file and queue.
  static final Map<(String, int?), Future<void>> _turns = {};

  /// How many queues the keys of one lock file have in an isolate, and so
  /// how often it has the file open at most: a thousand calls at once must not
  /// take every descriptor of the process.
  static const int _queues = 64;

  /// Runs [body] while no other call for the same [lock] file and [key] does,
  /// in this isolate, another one or another process; an error when its turn
  /// has not come [timeout] after the call. Calls that are [shared] keep the
  /// others out, but not each other in another isolate or process, where a
  /// wait takes a millisecond. Also for the session files of
  /// `daravel_session`.
  ///
  /// The calls of this isolate queue first, so one of them at a time has the
  /// file open for each of the [_queues]; a [body] must not wait for another
  /// call. A [FileMutex], not the lock of a [RandomAccessFile]: except on
  /// Windows that one belongs to the process, and its isolates share it.
  ///
  /// Where the lock file cannot be opened (another user made it, a read-only
  /// directory) or the file system knows no locks, [body] runs all the same,
  /// apart from the calls of this isolate alone: a logout that several
  /// requests take for theirs is better than one that never succeeds. The log
  /// says so once ([_warnNoLock]).
  @internal
  static Future<T> oneAtATime<T>(
    File lock,
    Future<T> Function() body, {
    String? key,
    int? slot,
    bool shared = false,
    Duration timeout = _lockTimeout,
  }) async {
    final waited = Stopwatch()..start();
    FileSystemException tooLong() => FileSystemException(
      'The lock file was held for longer than $timeout',
      lock.path,
    );
    slot ??= key == null ? null : FileMutex.slotOf(key);
    final place = (lock.path, slot == null ? null : slot % _queues);
    final previous = _turns[place];
    final done = Completer<void>();
    final turn = _turns[place] = done.future;
    void leave() {
      done.complete();
      if (identical(_turns[place], turn)) {
        unawaited(_turns.remove(place));
      }
    }

    if (previous != null) {
      try {
        await previous.timeout(timeout);
      } on TimeoutException {
        // The next one waits for the one before this one instead.
        unawaited(previous.whenComplete(leave));
        throw tooLong();
      }
    }
    try {
      FileMutex? mutex;
      try {
        var held = false;
        try {
          mutex = await FileMutex.open(lock, slot: slot);
          final left = timeout - waited.elapsed;
          held = !await (shared
              ? mutex.lockShared(left)
              : mutex.lockAlone(left));
        } on FileSystemException catch (error) {
          // No lock to be had here, now or later: see above.
          unawaited(
            CancellationToken.uncancellable(() => _warnNoLock(lock, error)),
          );
        }
        if (held) {
          throw tooLong();
        }
        return await body();
      } finally {
        await mutex?.close();
      }
    } finally {
      leave();
    }
  }

  /// The lock files of [_warnNoLock] in this isolate.
  static final Set<String> _warned = {};

  /// Logs that [lock] cannot be used, because of [error], and what to do: once
  /// for each process, whose isolates ask the coordinator which of them is the
  /// first. Never fails, and nobody waits for it.
  static Future<void> _warnNoLock(File lock, FileSystemException error) async {
    if (_warned.contains(lock.path)) {
      return;
    }
    try {
      final container = Container.currentOrNull;
      final logger = container?.tryMake<Logger>();
      if (container == null || logger == null) {
        return; // Nowhere to say it yet.
      }
      _warned.add(lock.path);
      if (container.tryMake<CoordinatorChannel>() case final channel?) {
        try {
          final first = await ProcessStore(channel)
              .add('daravel:no-file-lock:${lock.path}', true);
          if (!first) {
            return;
          }
        } on Exception {
          // Without the coordinator each isolate says it.
        }
      }
      logger.warning(
        'The lock file ${lock.path} cannot be used '
        '(${error.message}: ${error.osError}). Calls for one key or session '
        'in this directory take turns only within each isolate until it can. '
        'Run all processes that use the directory as one user, and give that '
        'user the file, or delete it. If that is so already, the system '
        'refuses file locks there: allow them (`k` in an AppArmor profile), '
        'or use another directory.',
      );
    } on Object {
      // A logger that fails: the call goes on all the same.
    }
  }

  /// Runs [body], which deletes the entry of the key that [hash] is the sha1
  /// of, while nothing else deletes or replaces it, in this isolate, another
  /// one or another process; [sharing], one that writes over the entry, while
  /// nothing deletes it.
  ///
  /// All keys share one lock file, in which each has bytes of its own
  /// ([FileMutex.slotOf]: the start of its sha1). Who needs the mutex of the
  /// key ([_exclusive]) too takes that first. The system gives a turn up when
  /// its process ends; what was being written then is a temporary file that
  /// [pruneExpired] takes.
  Future<T> _inTurn<T>(
    String hash,
    Future<T> Function() body, {
    bool sharing = false,
    Duration timeout = _lockTimeout,
  }) => oneAtATime(
    File(p.join(directory, _mutexName, _turnsName)),
    body,
    slot: int.parse(hash.substring(0, 8), radix: 16),
    shared: sharing,
    timeout: timeout,
  );

  @override
  Future<Object?> get(String key) async => (await _read(key))?['v'];

  /// [get], but a file that is there and cannot be read (no permission, no
  /// file descriptor left, a share that is gone) is an error, and one that
  /// holds no entry a [DamagedCacheEntryException]. One that Windows refuses
  /// for the moment another process replaces it is tried again, as [_delete]
  /// does.
  @override
  Future<Object?> getStrict(String key) async => (await _readStrict(key))?['v'];

  /// [_read] for what is written back: an entry that cannot be read is not
  /// a missing one, whose count would start over. A damaged one is a
  /// [DamagedCacheEntryException]. [exclusive]: the caller holds the mutex of
  /// [key].
  Future<Map<String, Object?>?> _readStrict(
    String key, {
    bool exclusive = false,
  }) async {
    final file = File(_path(key));
    final waited = Stopwatch()..start();
    for (var wait = 1; ; wait = min(wait * 2, 20)) {
      try {
        return await _entry(file, exclusive: exclusive);
      } on PathNotFoundException {
        return null;
      } on FileSystemException catch (error) {
        if (!_busy(error) || waited.elapsed > _replaceTimeout) {
          rethrow;
        }
      }
      await Future<void>.delayed(Duration(milliseconds: wait));
    }
  }

  @override
  Future<Map<String, Object?>> manyStrict(List<String> keys) async =>
      <String, Object?>{for (final k in keys) k: await getStrict(k)};

  /// [_readStrict] for `touch` and `increment`, which hold the mutex of [key]
  /// and need the value: a damaged entry has none any more, so there is
  /// nothing to renew, and a count starts over instead of failing for good.
  Future<Map<String, Object?>?> _readUndamaged(String key) async {
    try {
      return await _readStrict(key, exclusive: true);
    } on DamagedCacheEntryException {
      return null;
    }
  }

  /// Runs [body], which looks at the entry of [key] and by that writes it anew
  /// ([_rewrite]), while nobody else does ([_exclusive]) and nothing deletes
  /// the entry between the two ([_inTurn]): one that ran out and was pruned
  /// after the look would come back, though a [forget] has said since that it
  /// is not there.
  Future<T> _rewriting<T>(String key, Future<T> Function() body) =>
      _exclusive(key, () => _inTurn(_hash(key), body, sharing: true));

  /// Writes the entry of [key] for one that has its turn. Not by [_write],
  /// which may wait for one that waits for this turn.
  Future<void> _rewrite(String key, Object? value, Duration? ttl) {
    _maybePrune();
    return _writeFile(key, _payload(value, ttl));
  }

  @override
  Future<bool> touch(String key, Duration ttl) => _rewriting(key, () async {
    final entry = await _readUndamaged(key);
    if (entry == null) {
      return false;
    }
    await _rewrite(key, entry['v'], ttl);
    return true;
  });

  @override
  Future<Map<String, Object?>> many(List<String> keys) async =>
      <String, Object?>{for (final k in keys) k: await get(k)};

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      _write(key, value, ttl);

  /// [put], on the disk when it returns: for an entry whose loss would
  /// admit something (`CacheJwtDenylist` revokes with it). A power failure
  /// right after a [put] can take the entry back or leave its file empty.
  /// Waits for the disk (`fsync`), so it is no replacement for [put].
  Future<void> putDurably(String key, Object? value, {Duration? ttl}) =>
      _write(key, value, ttl, durable: true);

  @override
  Future<void> putMany(Map<String, Object?> values, {Duration? ttl}) async {
    for (final e in values.entries) {
      await _write(e.key, e.value, ttl);
    }
  }

  /// Atomic across processes and the isolates of each, like Laravel's
  /// `FileStore::add` under an exclusive lock.
  ///
  /// A damaged entry was there, so it is not a key never seen (a nonce that
  /// was used must not pass once more). When it ends is often lost with it;
  /// callers add a key with the same [ttl] each time, so one whose file is
  /// older than [ttl] counts as expired; without a [ttl] it stays until a
  /// [put] or a [forget].
  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) =>
      _exclusive(key, () async {
        try {
          if (await _readStrict(key, exclusive: true) != null) {
            return false;
          }
        } on DamagedCacheEntryException {
          if (ttl == null || !await _olderThan(File(_path(key)), ttl)) {
            return false;
          }
        }
        await _write(key, value, ttl);
        return true;
      });

  /// A [put] after a look, and no [forget] comes between the two
  /// ([_inTurn]). As with [put], a [touch] or an [increment] at the same
  /// moment may write the value it read before.
  @override
  Future<bool> replace(String key, Object? value, {Duration? ttl}) async {
    // One that is not there needs no turn, and makes no lock file.
    if (await _typeOf(_path(key)) == FileSystemEntityType.notFound) {
      return false;
    }
    return _inTurn(_hash(key), () async {
      if (await _readStrict(key, exclusive: true) == null) {
        return false;
      }
      await _rewrite(key, value, ttl);
      return true;
    }, sharing: true);
  }

  /// Atomic across processes and the isolates of each: no increment is
  /// lost to one made at the same time.
  @override
  Future<int> increment(String key, [int by = 1]) => _rewriting(key, () async {
    final current = await _readUndamaged(key);
    final value = current?['v'];
    final next = (value is num ? value.toInt() : 0) + by;
    final exp = current?['e'] as int?;
    await _rewrite(
      key,
      next,
      exp == null ? null : Duration(milliseconds: exp - _now),
    );
    return next;
  });

  @override
  Future<int> decrement(String key, [int by = 1]) => increment(key, -by);

  /// Atomic across processes and the isolates of each, and in one write: the
  /// entry holds the hits, and its expiration is the end of the window, so a
  /// process killed at any moment leaves no count without an end. What is no
  /// count with an end starts over, a damaged entry too.
  @override
  Future<({bool allowed, int hits, DateTime resetAt})> hitWindow(
    String key,
    int maxHits,
    Duration window,
  ) async {
    if (maxHits <= 0) {
      return (
        allowed: false,
        hits: 0,
        resetAt: _time(_now + window.inMilliseconds),
      );
    }
    return _rewriting(key, () async {
      final open = _window(await _readUndamaged(key));
      if (open != null && open.hits >= maxHits) {
        return (allowed: false, hits: maxHits, resetAt: open.resetAt);
      }
      final hits = (open?.hits ?? 0) + 1;
      final now = _now;
      final end =
          open?.resetAt.millisecondsSinceEpoch ?? now + window.inMilliseconds;
      await _rewrite(key, hits, Duration(milliseconds: end - now));
      return (allowed: true, hits: hits, resetAt: _time(end));
    });
  }

  @override
  Future<({int hits, DateTime resetAt})?> currentWindow(String key) async {
    try {
      return _window(await _readStrict(key));
    } on DamagedCacheEntryException {
      return null; // The next hit starts over: [hitWindow].
    }
  }

  /// The window that [entry] counts, or null when it is none.
  static ({int hits, DateTime resetAt})? _window(Map<String, Object?>? entry) =>
      switch (entry) {
        {'e': final int end, 'v': final int hits} => (
          hits: hits,
          resetAt: _time(end),
        ),
        _ => null,
      };

  static DateTime _time(int milliseconds) =>
      DateTime.fromMillisecondsSinceEpoch(milliseconds, isUtc: true);

  @override
  Future<void> forever(String key, Object? value) => _write(key, value, null);

  /// What is at [path], a link itself and not what it leads to. The system
  /// calls everything not found that it cannot look at (a folder without
  /// permission, a share that is gone): that is an error here, and nothing is
  /// there only where there is no such file or folder. One that can be opened
  /// all the same is looked at again, and so is one that Windows refuses for
  /// the moment, as in [_delete].
  static Future<FileSystemEntityType> _typeOf(String path) async {
    final waited = Stopwatch()..start();
    for (var wait = 1; ; wait = min(wait * 2, 20)) {
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type != FileSystemEntityType.notFound) {
        return type;
      }
      try {
        // Says why; [File.length] does not always, on Windows.
        await (await File(path).open()).close();
        // It has come since, or could not be looked at before.
        if (waited.elapsed > _replaceTimeout) {
          return FileSystemEntityType.file;
        }
      } on FileSystemException catch (error) {
        final code = error.osError?.errorCode;
        // No such file; no such path on Windows, not a directory elsewhere.
        if (code == 2 || code == (Platform.isWindows ? 3 : 20)) {
          return type;
        }
        if (!_busy(error) || waited.elapsed > _replaceTimeout) {
          rethrow;
        }
      }
      await Future<void>.delayed(Duration(milliseconds: wait));
    }
  }

  /// Of several at the same moment one alone answers true ([_inTurn]). A
  /// [touch], an [increment], an [add] or a [hitWindow] that has read the
  /// value writes it before it is deleted, not after: they hold the mutex of
  /// the key ([_exclusive]), and so does this, where there is one to be had: a
  /// logout must not fail for want of it.
  @override
  Future<bool> forget(String key) async {
    final path = _path(key);
    // Whatever is there: a link that leads nowhere does not "exist".
    switch (await _typeOf(path)) {
      case FileSystemEntityType.notFound:
        return false;
      case FileSystemEntityType.directory:
        await _removeDirectory(path);
      case FileSystemEntityType.link:
        try {
          await Link(path).delete();
        } on PathNotFoundException {
          return false;
        }
      default:
        final hash = _hash(key);
        return _exclusiveHash(
          hash,
          () => _inTurn(hash, () => _delete(File(path))),
          orWithout: true,
        );
    }
    return true;
  }

  /// Removes every value; the locks stay (see [flushLocks]), and so do the
  /// mutex files and whatever this store did not make: [directory] may hold
  /// more, all of the application when `CACHE_PATH` is empty, and that one a
  /// `db` or a `fe`. Another process can write into the directory while it is
  /// flushed: what appeared meanwhile is deleted in a few more passes.
  @override
  Future<void> flush() async {
    final dir = Directory(directory);
    for (var attempt = 1; attempt <= _attempts; attempt++) {
      try {
        if (!await dir.exists()) {
          return;
        }
        var deleted = false;
        await for (final entity in listDirectory(dir, followLinks: false)) {
          if (entity is! Directory ||
              !_entryDirectory.hasMatch(p.basename(entity.path))) {
            continue;
          }
          deleted = await _flushEntries(entity) || deleted;
        }
        if (!deleted) {
          return;
        }
      } on FileSystemException {
        if (attempt >= _attempts) {
          rethrow;
        }
      }
    }
  }

  /// Deletes the entries in [dir], a directory of two hexadecimal digits, and
  /// [dir] itself, in one call, when it holds nothing else; whether it deleted
  /// any. Only the names are read before: most of the time goes to the deletes.
  static Future<bool> _flushEntries(Directory dir) async {
    final digits = p.basename(dir.path).toLowerCase();
    final entries = <FileSystemEntity>[];
    var others = false;
    await for (final entity in listDirectory(dir, followLinks: false)) {
      final name = p.basename(entity.path);
      if (name.startsWith(digits) && _entryName.hasMatch(name)) {
        entries.add(entity);
      } else {
        others = true;
      }
    }
    if (!others) {
      await dir.delete(recursive: true);
      return true;
    }
    for (final entry in entries) {
      try {
        await entry.delete(recursive: true);
      } on PathNotFoundException {
        // Another process deleted it, or renamed what it was writing.
      }
    }
    return entries.isNotEmpty;
  }

  /// Deletes every lock file, and frees the [isolateLocks] layer of each
  /// (the lock file holds the name), so a holder in this process is not
  /// left with a coordinator lock nobody else can take until its time to
  /// live. A flush in another process frees that process's layer only;
  /// this one's expire with their time to live.
  @override
  Future<void> flushLocks() async {
    final dir = Directory(_locksDirectory);
    final first = isolateLocks;
    if (first != null && await dir.exists()) {
      try {
        await for (final entry in listDirectory(dir)) {
          if (entry is! File || !entry.path.endsWith('.lock')) {
            continue;
          }
          try {
            final decoded = jsonDecode(await entry.readAsString());
            if (decoded is Map<String, Object?> && decoded['n'] is String) {
              await first.forceReleaseLock(decoded['n']! as String);
            }
          } on FormatException {
            // Not a lock this version wrote: its file goes below.
          } on FileSystemException {
            // Gone meanwhile.
          }
        }
      } on FileSystemException {
        // The directory went meanwhile (another flush).
      }
    }
    for (var attempt = 1; await dir.exists(); attempt++) {
      try {
        await dir.delete(recursive: true);
      } on FileSystemException {
        if (attempt >= _attempts) {
          rethrow;
        }
      }
    }
  }

  /// Deletes the expired entries (a damaged one too when its file still
  /// tells that it ended), the expired (or abandoned) lock files and
  /// the temporary files of writes that died more than an hour ago; returns
  /// how many files it deleted. The mutex files stay ([_mutexFiles]), and so
  /// does a file whose name is none of this store's.
  @override
  Future<int> pruneExpired() async {
    final dir = Directory(directory);
    final List<FileSystemEntity> top;
    try {
      if (!await dir.exists()) {
        return 0;
      }
      top = await listDirectory(dir, followLinks: false).toList();
    } on FileSystemException {
      return 0;
    }
    var pruned = 0;
    for (final sub in top.whereType<Directory>()) {
      final name = p.basename(sub.path);
      if (name == _mutexName) {
        continue;
      }
      final locks = name == _locksName;
      final List<FileSystemEntity> files;
      try {
        files = await listDirectory(sub, followLinks: false).toList();
      } on FileSystemException {
        continue;
      }
      for (final file in files.whereType<File>()) {
        final base = p.basename(file.path);
        if (!_ours.hasMatch(base)) {
          continue;
        }
        try {
          if (base.endsWith('.tmp')) {
            if (await _olderThan(file, const Duration(hours: 1))) {
              await _delete(file);
              pruned++;
            }
          } else if (locks && base.endsWith('.lock')) {
            final mutex = 'l${p.basenameWithoutExtension(base)}';
            if (await _exclusiveHash(mutex, () => _pruneLock(file))) {
              pruned++;
            }
          } else if (!locks && base.endsWith('.json')) {
            // Without the turn first: most entries have not expired.
            if (_expired(await file.readAsBytes()) && await _pruneEntry(file)) {
              pruned++;
            }
          }
        } on FileSystemException {
          // Gone or busy: the next prune gets it.
        }
      }
    }
    return pruned;
  }

  /// The names of the files that this store makes for its entries and locks,
  /// and while it writes them ([_tempSuffix]): whoever made another knows what
  /// it is for.
  static final RegExp _ours = RegExp(
    r'^[0-9a-f]{40}\.(json|lock)(\.\d+_[0-9a-f_]+\.tmp)?$',
  );

  /// The names in a directory of entries: an entry, one being written, and what
  /// was moved out of its way ([_removeDirectory]).
  static final RegExp _entryName = RegExp(
    r'^[0-9a-f]{40}\.json(\.\d+_[0-9a-f_]+\.(tmp|old))?$',
  );

  /// Deletes the entry in [file] if it expired; whether it did. In the turn of
  /// its key, in which nobody writes over it.
  Future<bool> _pruneEntry(File file, {Duration timeout = _lockTimeout}) =>
      _inTurn(
        p.basenameWithoutExtension(file.path),
        () async => _expired(await file.readAsBytes()) && await _delete(file),
        timeout: timeout,
      );

  static bool _expired(Uint8List entry) {
    final exp = _decode(entry).expiresAt;
    return exp != null && exp <= _now;
  }

  Future<bool> _pruneLock(File file) async {
    final current = await _readLock(file);
    if (current != null && current.expiresAt > _now) {
      return false;
    }
    if (!await file.exists()) {
      return false;
    }
    await _delete(file);
    return true;
  }

  /// Whether [file] last changed more than [age] ago (wall time: file
  /// times are).
  static Future<bool> _olderThan(File file, Duration age) async {
    final stat = await file.stat();
    return stat.type != FileSystemEntityType.notFound &&
        DateTime.now().difference(stat.modified) > age;
  }

  /// Takes [isolateLocks] first, then the lock file; held only when both
  /// took it. When the lock file refuses (another process holds it) or
  /// fails, the first layer is released again, so it never stays held by
  /// itself until its time to live. Taking a lock again with the same
  /// [owner] extends both layers.
  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    final first = isolateLocks;
    if (first != null && !await first.acquireLock(name, owner, ttl)) {
      return false;
    }
    final bool taken;
    try {
      taken = await _acquireFileLock(name, owner, ttl);
    } on Object {
      await _releaseFirst(first, name, owner);
      rethrow;
    }
    if (!taken) {
      await _releaseFirst(first, name, owner);
    }
    return taken;
  }

  /// Releases the [isolateLocks] layer after the lock file refused or
  /// failed; an error doing so is left to its time to live.
  static Future<void> _releaseFirst(
    CacheStore? first,
    String name,
    String owner,
  ) async {
    if (first == null) {
      return;
    }
    try {
      await first.releaseLock(name, owner);
    } on Object {
      // Expires with its time to live.
    }
  }

  /// The lock file: taken under the lock's OS mutex, which the release
  /// holds too, and written whole by a rename: another process never sees
  /// a half-written lock file, and never takes a lock between this one's
  /// check and write.
  Future<bool> _acquireFileLock(String name, String owner, Duration ttl) =>
      _lockExclusive(name, () async {
        final file = File(_lockPath(name));
        final current = await _readLock(file);
        if (current != null &&
            current.owner != owner &&
            current.expiresAt > _now) {
          return false;
        }
        return _writeLockFile(file, name, owner, ttl);
      });

  /// Writes the lock file of [name] for [owner], ending [ttl] from now:
  /// whole, by a rename. Under the lock's mutex. False when the write took as
  /// long as [ttl], so that the lock is over already, as in
  /// [ProcessStore.acquireLock]; its file is one that anybody may replace.
  Future<bool> _writeLockFile(
    File file,
    String name,
    String owner,
    Duration ttl,
  ) async {
    final from = ProcessClock.now;
    final end = _now + ttl.inMilliseconds;
    final payload = jsonEncode({
      'o': owner,
      'e': end,
      // The name, so flushLocks can free the coordinator layer too.
      'n': name,
    });
    for (var attempt = 1; ; attempt++) {
      final temp = File('${file.path}.${_tempSuffix()}.tmp');
      try {
        await file.parent.create(recursive: true);
        await temp.writeAsString(payload);
        await _replace(temp, file);
        // The clock may have been set meanwhile, and the next caller goes by it.
        return ttl <= Duration.zero ||
            !ProcessStore._ranOut(ttl, from) && end > _now;
      } on FileSystemException {
        await _discard(temp);
        if (attempt >= _attempts) {
          rethrow;
        }
      }
    }
  }

  /// Refreshes [isolateLocks] first, then the lock file, as
  /// [acquireLock] takes them; refreshed only when both were [owner]'s and
  /// live. When the lock file is not (another process took it after it
  /// expired, or freed it by force), the first layer is released again,
  /// so it does not keep the isolates of this process out for nobody. When
  /// the lock file could not be read or written, neither is released: [owner]
  /// can try again. The first layer has its new end already then, so it may
  /// outlast the file. One that cannot refresh (a store of another package) is
  /// an [UnsupportedError].
  @override
  Future<bool> refreshLock(String name, String owner, Duration ttl) async {
    final first = isolateLocks;
    if (first != null) {
      if (first is! LockRefreshingCacheStore) {
        throw UnsupportedError(
          'The ${first.runtimeType} store of the isolates cannot refresh a '
          'lock: it does not implement LockRefreshingCacheStore.',
        );
      }
      if (!await first.refreshLock(name, owner, ttl)) {
        return false;
      }
    }
    final refreshed = await _refreshFileLock(name, owner, ttl);
    if (!refreshed) {
      await _releaseFirst(first, name, owner);
    }
    return refreshed;
  }

  /// Compare-and-extend under the lock's mutex: only a live lock file of
  /// [owner] gets the new end.
  Future<bool> _refreshFileLock(String name, String owner, Duration ttl) =>
      _lockExclusive(name, () async {
        final file = File(_lockPath(name));
        final current = await _readLock(file);
        if (current == null ||
            current.owner != owner ||
            current.expiresAt <= _now) {
          return false;
        }
        return _writeLockFile(file, name, owner, ttl);
      });

  /// The lock in [file], or null when there is none. A file that is empty
  /// or not a lock counts as held (by nobody) for [lockGrace] after its
  /// last change, since a process of an older version may be writing it,
  /// and as free afterwards.
  ///
  /// One that is there and cannot be read (no permission, no file descriptor
  /// left, a share that is gone) is an error, never a free lock: its holder
  /// may be at work. One that Windows refuses for the moment another process
  /// replaces it is tried again, as [_delete] does.
  Future<({String owner, int expiresAt})?> _readLock(File file) async {
    final waited = Stopwatch()..start();
    for (var wait = 1; ; wait = min(wait * 2, 20)) {
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map<String, Object?> && decoded['o'] is String) {
          return (
            owner: decoded['o']! as String,
            expiresAt: decoded['e'] as int? ?? 0,
          );
        }
        break;
      } on FormatException {
        break; // Not a lock: below.
      } on PathNotFoundException {
        return null;
      } on FileSystemException catch (error) {
        if (!_busy(error) || waited.elapsed > _replaceTimeout) {
          rethrow;
        }
      }
      await Future<void>.delayed(Duration(milliseconds: wait));
    }
    try {
      if (await _olderThan(file, lockGrace)) {
        return null;
      }
    } on FileSystemException {
      return null;
    }
    return (owner: '', expiresAt: _now + lockGrace.inMilliseconds);
  }

  /// Releases the lock file, then [isolateLocks]; whether the lock file was
  /// [owner]'s (the layer other processes see).
  @override
  Future<bool> releaseLock(String name, String owner) async {
    final released = await _releaseFileLock(name, owner);
    await isolateLocks?.releaseLock(name, owner);
    return released;
  }

  /// Compare-and-delete under the lock's mutex: an expired lock that
  /// another owner took meanwhile is not deleted by the previous one.
  Future<bool> _releaseFileLock(String name, String owner) =>
      _lockExclusive(name, () async {
        final file = File(_lockPath(name));
        final current = await _readLock(file);
        if (current == null || current.owner != owner) {
          return false;
        }
        await _delete(file);
        return true;
      });

  @override
  Future<void> forceReleaseLock(String name) async {
    await _lockExclusive(name, () => _delete(File(_lockPath(name))));
    await isolateLocks?.forceReleaseLock(name);
  }

  @override
  Future<String?> lockOwner(String name) async {
    final current = await _readLock(File(_lockPath(name)));
    if (current == null || current.owner.isEmpty || current.expiresAt <= _now) {
      return null;
    }
    return current.owner;
  }
}

/// Laravel-compatible `cache` / `cache_locks` tables (scope `cluster`).
///
/// A row is deleted when read after it expired, by [pruneExpired]
/// (`dartisan cache:prune-expired`), and by a lottery: [pruneLottery]
/// `(2, 100)` deletes the expired rows of `cache` after 2 in 100 `put`s and
/// rate-limit hits, and those of `cache_locks` after 2 in 100 lock
/// acquisitions (Laravel's `DatabaseLock` lottery), outside transactions.
/// [flush] keeps the locks, as Laravel's does.
final class DatabaseStore
    implements
        TouchableCacheStore,
        ReplacingCacheStore,
        WindowCounterStore,
        LockFlushingCacheStore,
        LockRefreshingCacheStore,
        PrunableCacheStore {
  /// A store in the [table] (`cache`) of [db], shared with Laravel's
  /// database cache.
  DatabaseStore(
    this.db, {
    this.table = 'cache',
    this.lockTable = 'cache_locks',
    this.connection,
    this.pruneLottery = (2, 100),
    Random? random,
  }) : _random = random ?? Random() {
    DatabaseManager.mayRepeatWritesTo({table, lockTable});
  }

  /// The odds `(hits, outOf)` that a write prunes the expired rows of its
  /// table; `(0, 1)` never does.
  final (int, int) pruneLottery;
  final Random _random;

  bool _winsLottery() {
    final (hits, outOf) = pruneLottery;
    return hits > 0 &&
        outOf > 0 &&
        _random.nextInt(outOf) < hits &&
        // A failed statement aborts a PostgreSQL transaction: never risk
        // the application's transaction for housekeeping.
        !db.inTransactionOn(connection);
  }

  /// Deletes the expired rows of [from] when the lottery says so; a
  /// failure is left to the next prune.
  Future<void> _lotteryPrune(String from) async {
    if (!_winsLottery()) {
      return;
    }
    try {
      await _deleteExpired(from);
    } catch (_) {
      // Housekeeping only: the write itself succeeded.
    }
  }

  Future<int> _deleteExpired(String from) => _again(
    () => db
        .table(from, connection: connection)
        .where('expiration', '<=', _now)
        .delete(),
  );

  /// Runs [write], one statement or one transaction of this store's own, again
  /// when the database has undone it for another writer (a deadlock, which
  /// InnoDB finds between two inserts of one key as well): whoever takes a
  /// lock or counts a hit has no part in that. Ten times at most, and none
  /// after [_againFor], where the wait for a lock was what ended it.
  ///
  /// Not in a transaction of the application: the deadlock has ended all of
  /// that one, and who opened it runs it again.
  Future<T> _again<T>(Future<T> Function() write) async {
    if (db.inTransactionOn(connection)) {
      return write();
    }
    final watch = Stopwatch()..start();
    var wait = DatabaseManager.retryBaseDelay;
    for (var attempt = 1; ; attempt++) {
      try {
        return await write();
      } on Object catch (error) {
        if (attempt == 10 ||
            watch.elapsed >= _againFor ||
            !await db.isRetryable(error, connection: connection)) {
          rethrow;
        }
      }
      await Future<void>.delayed(wait);
      wait = DatabaseManager.retryDelay(wait, _againRandom);
    }
  }

  static const Duration _againFor = Duration(seconds: 3);

  // Not [_random], which a test may hand in for the lottery.
  static final Random _againRandom = Random();

  @override
  Future<int> pruneExpired() async =>
      await _deleteExpired(table) + await _deleteExpired(lockTable);

  @override
  Future<void> flushLocks() async {
    await _again(() => db.table(lockTable, connection: connection).delete());
  }

  /// The database holding the values.
  final DatabaseManager db;

  /// The cache table.
  final String table;

  /// The locks table.
  final String lockTable;

  /// The connection of the tables; the default one when null.
  final String? connection;

  /// Laravel's `DatabaseStore::forever` puts the value for ten years
  /// (315 360 000 s): a relative time that fits the `integer` column its
  /// `cache` table had before 12.55 on MySQL and MariaDB, where a far-future
  /// constant would overflow (2038).
  static const int foreverTtlSeconds = 315360000;

  /// The `expiration` written by [forever] right now: ten years from now,
  /// or the last second a 32-bit column holds (2038-01-19), which is nearer from
  /// 2028-01-22 on. Once that second has come it would be an entry expired
  /// already: ten years again then, which only a wider column holds, and
  /// a narrow one refuses.
  static int get foreverExpiration {
    final now = _now;
    final end = now + foreverTtlSeconds;
    return now < _maxExpiration ? min(end, _maxExpiration) : end;
  }

  /// The largest value of a 32-bit `integer` column.
  static const int _maxExpiration = 0x7fffffff;

  @override
  StateScope get scope => StateScope.cluster;

  static int get _now => Clock.now().toUtc().millisecondsSinceEpoch ~/ 1000;

  int _expiration(Duration? ttl) => ttl == null
      ? foreverExpiration
      : _now + (ttl.inMilliseconds / 1000).ceil();

  /// The first whole second in which a lock of [ttl] from now is over. Rounded
  /// up, unlike [_expiration] and Laravel's own: from the second that has begun
  /// a lock would end up to one second before its owner's work may, and
  /// another would hold it as well.
  static int _lockEnd(Duration ttl) => ttl <= Duration.zero
      ? _now
      : (Clock.now().toUtc().add(ttl).microsecondsSinceEpoch / 1000000).ceil();

  Future<Map<String, Object?>?> _row(String key, {bool lock = false}) async {
    final query = db.table(table, connection: connection).where('key', key);
    final row = await (lock ? query.lockForUpdate() : query).first();
    if (row == null) {
      return null;
    }
    final exp = (row['expiration'] as num?)?.toInt() ?? 0;
    final now = _now;
    if (exp <= now) {
      // Only while it is still expired: another writer may have stored a
      // new value under the key since it was read.
      await _again(
        () => db
            .table(table, connection: connection)
            .where('key', key)
            .where('expiration', '<=', now)
            .delete(),
      );
      return null;
    }
    return row;
  }

  /// A value this store wrote, or null. Laravel can share the table: its
  /// `serialize()` text and plain integers are misses here, not errors.
  static Object? _decode(Object? raw) {
    if (raw is! String) {
      return null;
    }
    try {
      return switch (jsonDecode(raw)) {
        final Map<String, Object?> entry => entry['v'],
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }

  static String _encode(Object? value) =>
      jsonEncode(<String, Object?>{'v': value});

  @override
  Future<Object?> get(String key) async => _decode((await _row(key))?['value']);

  /// See [CacheRepository.getIntact].
  @internal
  Future<Object?> getIntact(
    String key, {
    Object? Function(String text)? foreign,
    bool lock = false,
  }) async {
    final row = await _row(key, lock: lock);
    if (row == null) {
      return null;
    }
    final raw = row['value'];
    return _decode(raw) ??
        (raw is String ? foreign?.call(raw) : null) ??
        (throw DamagedCacheEntryException('in the table [$table]'));
  }

  @override
  Future<Map<String, Object?>> many(List<String> keys) async {
    if (keys.length < 2) {
      return {for (final key in keys) key: await get(key)};
    }
    QueryBuilder matching(Iterable<String> names) =>
        db.table(table, connection: connection).whereIn('key', names);

    // Preserve request order and include misses. Bound both the number of
    // bindings and the raw values waiting to be decoded.
    final result = <String, Object?>{for (final key in keys) key: null};
    final unique = result.keys.toList();
    const size = 50;
    for (var i = 0; i < unique.length; i += size) {
      final pending = unique.getRange(i, min(i + size, unique.length)).toSet();
      final rows = await matching(pending).get();
      if (rows.isEmpty) {
        continue;
      }
      final now = _now;
      final expired = <String>[];
      for (final row in rows) {
        final key = row['key']! as String;
        if (!pending.remove(key)) {
          continue;
        }
        final expiration = (row['expiration'] as num?)?.toInt() ?? 0;
        if (expiration <= now) {
          expired.add(key);
        } else {
          result[key] = _decode(row['value']);
        }
      }
      if (expired.isNotEmpty) {
        // Keep any value refreshed since the read, as in _row.
        await _again(
          () => matching(expired).where('expiration', '<=', now).delete(),
        );
      }
      // A collation can match several spellings to one stored key. Only
      // resolve the remaining names individually if the database still
      // finds a match for one of them.
      if (pending.isNotEmpty && await matching(pending).exists()) {
        for (final key in pending) {
          result[key] = await get(key);
        }
      }
    }
    return result;
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async {
    _checkKey(key, table);
    await _again(
      () => db
          .table(table, connection: connection)
          .upsert(
            <String, Object?>{
              'key': key,
              'value': _encode(value),
              'expiration': _expiration(ttl),
            },
            const ['key'],
          ),
    );
    await _lotteryPrune(table);
  }

  @override
  Future<void> putMany(Map<String, Object?> values, {Duration? ttl}) async {
    // All of them or none: before the first is written.
    for (final key in values.keys) {
      _checkKey(key, table);
    }
    for (final e in values.entries) {
      await put(e.key, e.value, ttl: ttl);
    }
  }

  /// Whether the `key` column takes [key] as it is. SQLite goes by no length;
  /// PostgreSQL has no text with U+0000.
  @internal
  bool canHold(String key) => switch (db.dialectOf(connection)) {
    .sqlite => true,
    .postgres => key.runes.length <= _maxKeyLength && !key.contains('\u0000'),
    _ => key.runes.length <= _maxKeyLength,
  };

  /// [put] that keeps the end of the row it finds when that is the later one,
  /// for a [key] that [canHold] admits.
  @internal
  Future<void> putAtLeast(
    String key,
    Object? value, {
    required Duration? ttl,
  }) async {
    final executor = await db.executor(connection);
    final grammar = QueryGrammar.forDialect(executor.dialect);
    final insert = grammar.compileUpsert(
      table,
      [
        {'key': key, 'value': _encode(value), 'expiration': _expiration(ttl)},
      ],
      const ['key'],
      const ['value'],
    );
    final end = grammar.wrap('expiration');
    final later = executor.dialect == .sqlite ? 'MAX' : 'GREATEST';
    await _again(
      () => executor.execute(
        '${insert.sql}, $end = $later(${grammar.wrap('$table.expiration')}, '
        '${grammar.excludedValue('expiration')})',
        insert.bindings,
      ),
    );
    await _lotteryPrune(table);
  }

  /// Whether there is a row that has not ended under one of [keys], whatever
  /// its value: one that is damaged was written as well.
  @internal
  Future<bool> hasAny(List<String> keys) async {
    // The question for a key that PostgreSQL cannot have is an error. One
    // that is only long is asked for: the column may have been widened.
    final possible = db.dialectOf(connection) == .postgres
        ? [
            for (final key in keys)
              if (!key.contains('\u0000')) key,
          ]
        : keys;
    return possible.isNotEmpty &&
        await db
            .table(table, connection: connection)
            .whereIn('key', possible)
            .where('expiration', '>', _now)
            .exists();
  }

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) async {
    for (var attempt = 1; ; attempt++) {
      if (await _insertNew(table, <String, Object?>{
        'key': key,
        'value': _encode(value),
        'expiration': _expiration(ttl),
      })) {
        return true;
      }
      // Not the value, which may be large.
      final row = await _afterWrite(
        db
            .table(table, connection: connection)
            .select(['expiration'])
            .where('key', key),
      );
      if (row != null) {
        if (((row['expiration'] as num?)?.toInt() ?? 0) > _now) {
          return false;
        }
        final updated = await _again(
          () => db
              .table(table, connection: connection)
              .where('key', key)
              .where('expiration', '<=', _now)
              .update(<String, Object?>{
                'value': _encode(value),
                'expiration': _expiration(ttl),
              }),
        );
        if (updated > 0) {
          return true;
        }
      }
      // Pruned or forgotten since the insert, so there is no value; or
      // another took it over, which the insert finds.
      if (attempt == 3) {
        return false;
      }
    }
  }

  /// One UPDATE, whose count of rows is the answer. MySQL and MariaDB count
  /// the rows it changed, not those it found: none is a missing key, or the
  /// same value in the same second, so they look which. When the row found
  /// holds something else, another request wrote between the two
  /// statements: only a locked row can then be answered for.
  @override
  Future<bool> replace(String key, Object? value, {Duration? ttl}) async {
    final now = _now;
    final written = <String, Object?>{
      'value': _encode(value),
      'expiration': _expiration(ttl),
    };
    QueryBuilder held() => db
        .table(table, connection: connection)
        .where('key', key)
        .where('expiration', '>', now);

    if (await _again(() => held().update(written)) > 0) {
      return true;
    }
    if (!db.dialectOf(connection).isMySqlFamily) {
      return false;
    }
    Future<bool> replaceLocked() async {
      if (await held().select(['expiration']).lockForUpdate().first() == null) {
        return false;
      }
      await held().update(written);
      return true;
    }

    // The UPDATE holds the row until the application's transaction ends. A
    // plain read may show an older row there, the locking one does not.
    if (db.inTransactionOn(connection)) {
      return replaceLocked();
    }
    final row = await held().first();
    if (row == null) {
      return false;
    }
    if (row['value'] == written['value'] &&
        row['expiration'] == written['expiration']) {
      return true;
    }
    return _again(() => db.transaction(replaceLocked, connection: connection));
  }

  /// The longest key the `cache` and `cache_locks` tables hold (Laravel's
  /// `string('key')`, 255 characters).
  static const int _maxKeyLength = 255;

  /// Inserts [row] into [into]: true, or false when a row with its key
  /// exists. Only a unique violation means that; any other error (a key
  /// longer than the column, a missing table) is thrown, never read as
  /// "taken". Inside a transaction on [connection] the insert runs in a
  /// savepoint, so the violation does not abort the caller's transaction
  /// (PostgreSQL refuses every later statement of an aborted one).
  Future<bool> _insertNew(String into, Map<String, Object?> row) async {
    _checkKey(row['key']! as String, into);
    Future<void> insert() => db.table(into, connection: connection).insert(row);
    try {
      if (db.inTransactionOn(connection)) {
        // One statement: a transaction whose body returns without awaiting
        // it (a dispatch taking its lock) waits for it.
        return await db.holdOpen(
          () async {
            try {
              await db.transaction(insert, connection: connection);
              return true;
            } on UniqueConstraintViolationException {
              return false; // An answer, no failure of the transaction.
            }
          },
          connection: connection,
          isPart: true,
        );
      }
      await _again(insert);
      return true;
    } on UniqueConstraintViolationException {
      return false;
    }
  }

  /// Refuses a [key] longer than the column of [into] holds: PostgreSQL
  /// would refuse it with an error read as "taken" before, and MySQL without
  /// a strict mode, or with `INSERT IGNORE` (`insertOrIgnore`), would cut it
  /// to 255 characters and store it under another key.
  static void _checkKey(String key, String into) {
    if (key.runes.length > _maxKeyLength) {
      throw ArgumentError.value(
        key,
        'key',
        'is ${key.runes.length} characters; the [$into] table holds at '
            'most $_maxKeyLength',
      );
    }
  }

  /// Changes only the expiration, so a concurrent `increment` is kept. An
  /// entry that has this very end already is found too, as in [refreshLock].
  @override
  Future<bool> touch(String key, Duration ttl) async {
    final now = _now;
    final expiration = _expiration(ttl);
    QueryBuilder held() => db
        .table(table, connection: connection)
        .where('key', key)
        .where('expiration', '>', now);
    return await _again(
              () => held().update(<String, Object?>{'expiration': expiration}),
            ) >
            0 ||
        await _afterWrite(
              held().select(['expiration']).where('expiration', expiration),
            ) !=
            null;
  }

  /// Atomic across connections, processes and machines: a compare-and-swap
  /// (`UPDATE ... WHERE value = <read value>`) retried when another writer
  /// got in first. A read-then-write, even in a transaction, loses updates
  /// under READ COMMITTED, and a row lock would deadlock SQLite's deferred
  /// transactions across isolates.
  @override
  Future<int> increment(String key, [int by = 1]) async {
    _checkKey(key, table);
    for (var attempt = 1; ; attempt++) {
      // A transaction of MySQL reads the row as it was at its first read, but
      // changes it as it is now: after a lost race only a locking read shows
      // the value to count on from.
      final row = await _row(
        key,
        lock: attempt > 1 && db.inTransactionOn(connection),
      );
      if (row == null) {
        final inserted = await _again(
          () => db.table(table, connection: connection).insertOrIgnore(
            <String, Object?>{
              'key': key,
              'value': _encode(by),
              'expiration': foreverExpiration,
            },
          ),
        );
        if (inserted > 0) {
          return by;
        }
      } else {
        final current = _counter(_decode(row['value']));
        if (current == null) {
          // As Laravel's DatabaseStore, which answers false: the value is
          // left alone, here with an error, since the result is an int.
          throw StateError(
            'Cache value of [$key] is not a number this store wrote; '
            'increment and decrement leave it unchanged.',
          );
        }
        final next = current + by;
        final swapped = await _again(
          () => db
              .table(table, connection: connection)
              .where('key', key)
              .where('value', row['value'])
              .update(<String, Object?>{'value': _encode(next)}),
        );
        if (swapped > 0) {
          return next;
        }
      }
      if (attempt >= 1000) {
        throw StateError('Cache increment of [$key] kept losing races.');
      }
    }
  }

  @override
  Future<int> decrement(String key, [int by = 1]) => increment(key, -by);

  /// Raises the counter [key] by one, or to [floor] when that is more, and
  /// answers what it is then. A missing one begins at [floor].
  ///
  /// The first statement writes, as [put] does, and so takes the lock that
  /// it needs at once: transactions that raise one counter wait for each
  /// other. [add] and [increment] in a transaction do not: on MySQL the
  /// refused insert leaves a shared lock, and two that hold one, and both
  /// want to write, are a deadlock.
  @internal
  Future<int> raise(String key, int floor, {required Duration ttl}) async {
    _checkKey(key, table);
    final executor = await db.executor(connection);
    final grammar = QueryGrammar.forDialect(executor.dialect);
    final insert = grammar.compileUpsert(
      table,
      [
        {'key': key, 'value': '$floor', 'expiration': _expiration(ttl)},
      ],
      const ['key'],
      const ['expiration'],
    );
    final value = grammar.wrap('value');
    final now = grammar.wrap('$table.value');
    final least = grammar.excludedValue('value');
    switch (executor.dialect) {
      case SqlDialect.postgres:
        final rows = await _again(
          () => executor.select(
            '${insert.sql}, $value = '
            'GREATEST(CAST($now AS BIGINT) + 1, CAST($least AS BIGINT)) '
            'RETURNING $value',
            insert.bindings,
          ),
        );
        return int.parse('${rows.single['value']}');
      case SqlDialect.mysql || SqlDialect.mariadb:
        // The one value MySQL answers a write with. None: it was inserted.
        final raised = await _again(
          () => executor.insertGetId(
            '${insert.sql}, $value = '
            'LAST_INSERT_ID(GREATEST(CAST($now AS SIGNED) + 1, '
            'CAST($least AS SIGNED)))',
            insert.bindings,
          ),
        );
        return raised as int? ?? floor;
      case SqlDialect.sqlite:
        Future<int> raised() async {
          final executor = await db.executor(connection);
          await executor.execute(
            '${insert.sql}, $value = '
            'MAX(CAST($now AS INTEGER) + 1, CAST($least AS INTEGER))',
            insert.bindings,
          );
          final row = await db
              .table(table, connection: connection)
              .where('key', key)
              .first();
          return int.parse('${row!['value']}');
        }
        return db.inTransactionOn(connection)
            ? raised()
            : _again(() => db.transaction(raised, connection: connection));
    }
  }

  /// Stores [value] under [key] where [current] is what it holds (null:
  /// nothing), and answers whether it did. In a transaction it always does:
  /// that may read an older value than the one it would write over.
  @internal
  Future<bool> putOver(
    String key,
    Object? current,
    Object? value, {
    required Duration ttl,
  }) async {
    if (db.inTransactionOn(connection)) {
      await put(key, value, ttl: ttl);
      return true;
    }
    if (current == null) {
      return add(key, value, ttl: ttl);
    }
    return await _again(
          () => db
              .table(table, connection: connection)
              .where('key', key)
              .where('value', _encode(current))
              .update(<String, Object?>{
                'value': _encode(value),
                'expiration': _expiration(ttl),
              }),
        ) >
        0;
  }

  /// A stored value as a counter: a whole number, or a string of decimal
  /// digits, that fits in an int; otherwise null. Narrower than PHP's
  /// `is_numeric` (which takes `3.7` and `1e3`): a counter is whole. A value
  /// this store did not write (Laravel's `serialize()` text, which reads as
  /// null) is not one.
  static int? _counter(Object? value) => switch (value) {
    final int number => number,
    // A whole number that fits; not NaN, an infinity or 3.7.
    final double number
        when number.isFinite &&
            number == number.truncateToDouble() &&
            number.abs() < 9.2e18 =>
      number.toInt(),
    // Decimal digits only: not `0x10`, `1e3`, `3.7` or `NaN`, and null
    // when they do not fit in an int.
    final String text when _digits.hasMatch(text) => int.tryParse(text.trim()),
    _ => null,
  };

  static final RegExp _digits = RegExp(r'^\s*[+-]?\d+\s*$');

  /// One upsert per hit: the row holds the hits as plain digits and the end
  /// of the window as its expiration. A blocked hit makes the hits negative,
  /// so the statement's result alone says whether this hit
  /// counted; `RETURNING` reads it back in the same statement (MySQL, which
  /// has none, reads it in the same transaction, where the row stays locked).
  /// The hits stay what they are, whatever [maxHits] the next call has.
  @override
  Future<({bool allowed, int hits, DateTime resetAt})> hitWindow(
    String key,
    int maxHits,
    Duration window,
  ) async {
    final now = _now;
    final end = _expiration(window);
    if (maxHits <= 0) {
      return (allowed: false, hits: 0, resetAt: _time(end));
    }
    final grammar = db.grammarFor(connection);
    final dialect = db.dialectOf(connection);
    final (number, text) = switch (dialect) {
      .postgres => ('BIGINT', 'TEXT'),
      .mysql || .mariadb => ('SIGNED', 'CHAR'),
      .sqlite => ('INTEGER', 'TEXT'),
    };
    final t = grammar.wrap(table);
    final k = grammar.wrap('key');
    final v = grammar.wrap('value');
    final e = grammar.wrap('expiration');
    final oldValue = grammar.wrap('$table.value');
    final oldEnd = grammar.wrap('$table.expiration');
    final hits = 'ABS(CAST($oldValue AS $number))';
    // SQLite casts any text (to 0, or its leading digits), where the others
    // refuse the statement: what is no number starts over, as an ended row.
    final ended = dialect == .sqlite
        ? "($oldEnd <= ? OR $oldValue GLOB '*[^0-9-]*')"
        : '$oldEnd <= ?';
    // MySQL assigns left to right: the value reads the old expiration
    // before the expiration is assigned, as in the other dialects.
    final sets =
        "$v = CASE WHEN $ended THEN '1' "
        'WHEN $hits < ? THEN CAST($hits + 1 AS $text) '
        'ELSE CAST(-$hits AS $text) END, '
        '$e = CASE WHEN $ended THEN ? ELSE $oldEnd END';
    final insert = "INSERT INTO $t ($k, $v, $e) VALUES (?, '1', ?)";
    final upsert = dialect.isMySqlFamily
        ? '$insert ON DUPLICATE KEY UPDATE $sets'
        : '$insert ON CONFLICT ($k) DO UPDATE SET $sets';
    final bindings = <Object?>[key, end, now, maxHits, now, end];
    final List<Map<String, Object?>> rows;
    if (grammar.supportsReturning) {
      rows = await _again(
        () => db.select('$upsert RETURNING $v, $e', bindings, connection),
      );
    } else {
      rows = await _again(
        () => db.transaction(() async {
          await db.statement(upsert, bindings, connection);
          return db.select('SELECT $v, $e FROM $t WHERE $k = ?', <Object?>[
            key,
          ], connection);
        }, connection: connection),
      );
    }
    await _lotteryPrune(table);
    final count = int.parse('${rows.single['value']}');
    return (
      allowed: count > 0,
      hits: min(count.abs(), maxHits),
      resetAt: _time((rows.single['expiration']! as num).toInt()),
    );
  }

  @override
  Future<({int hits, DateTime resetAt})?> currentWindow(String key) async {
    final row = await db
        .table(table, connection: connection)
        .where('key', key)
        .where('expiration', '>', _now)
        .first();
    if (row == null) {
      return null;
    }
    final hits = _counter(row['value']);
    if (hits == null) {
      if (db.dialectOf(connection) == .sqlite) {
        return null; // The next hit starts over in the row: [hitWindow].
      }
      throw DamagedCacheEntryException('in the table [$table]');
    }
    return (
      hits: hits.abs(),
      resetAt: _time((row['expiration']! as num).toInt()),
    );
  }

  static DateTime _time(int seconds) =>
      DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);

  @override
  Future<void> forever(String key, Object? value) => put(key, value);

  @override
  Future<bool> forget(String key) async =>
      await _again(
        () =>
            db.table(table, connection: connection).where('key', key).delete(),
      ) >
      0;

  @override
  Future<void> flush() async {
    // Laravel's DatabaseStore::flush deletes the cache table only.
    await _again(() => db.table(table, connection: connection).delete());
  }

  /// The row that [query] finds, as a write that has just met it did. A
  /// transaction of MySQL and MariaDB reads rows as they were at its first
  /// read, but writes to them as they are now, and only a locking read shows
  /// those. A shared one: other transactions whose insert met the row have a
  /// shared lock on it too, and would each wait for the other.
  Future<Map<String, Object?>?> _afterWrite(QueryBuilder query) =>
      (switch (db.dialectOf(connection)) {
        .mysql ||
        .mariadb when db.inTransactionOn(connection) => query.sharedLock(),
        _ => query,
      }).first();

  /// Adds to [query] that the row's owner is [owner], byte for byte: the
  /// collation of the column (Laravel's own table on MySQL has one that knows
  /// no case and no accents) would take another's lock for this one's.
  QueryBuilder _ownedBy(QueryBuilder query, String owner) {
    final column = db.grammarFor(connection).wrap('owner');
    return query.whereRaw(
      switch (db.dialectOf(connection)) {
        .postgres => '$column COLLATE "C" = ?',
        .sqlite => '$column COLLATE BINARY = ?',
        // Not a `_bin` collation, which pads with spaces and is one of a
        // character set, the column's.
        .mysql || .mariadb =>
          'CAST(CONVERT($column USING utf8mb4) AS BINARY) = '
              'CAST(CONVERT(? USING utf8mb4) AS BINARY)',
      },
      [owner],
    );
  }

  /// The end is computed before the statement, which may wait for another
  /// connection or for one of the pool: a lock that ran out meanwhile is not
  /// taken, as in [ProcessStore.acquireLock]. Its row is left for the next
  /// caller to take over: by then it may be one that this owner took anew.
  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    await _lotteryPrune(lockTable);
    var sent = ProcessClock.now;
    var end = _lockEnd(ttl);
    bool kept() => _holds(ttl, sent, end);

    if (await _insertNew(lockTable, <String, Object?>{
      'key': name,
      'owner': owner,
      'expiration': end,
    })) {
      return kept();
    }
    // Held: take it over when this owner holds it or it expired.
    final updated = await _again(() {
      sent = ProcessClock.now;
      end = _lockEnd(ttl);
      return db
          .table(lockTable, connection: connection)
          .where('key', name)
          .where((QueryBuilder q) {
            _ownedBy(q, owner).orWhere('expiration', '<=', _now);
          })
          .update(<String, Object?>{'owner': owner, 'expiration': end});
    });
    if (updated > 0) {
      return kept();
    }
    // MySQL and MariaDB count the rows an UPDATE changed, not those it
    // found: the owner taking its lock again within the same second writes
    // the owner and the end the row already has, and changes none (#881).
    // The UPDATE matches any row of this owner, so one that is there now
    // already held the values it wrote: the lock is this owner's, until then.
    final row = await _afterWrite(
      db.table(lockTable, connection: connection).where('key', name),
    );
    if (row != null) {
      final until = (row['expiration'] as num?)?.toInt() ?? 0;
      return row['owner'] == owner &&
          (ttl <= Duration.zero || until > _now) &&
          kept();
    }
    // Released or pruned since the insert: free.
    sent = ProcessClock.now;
    end = _lockEnd(ttl);
    return await _insertNew(lockTable, <String, Object?>{
          'key': name,
          'owner': owner,
          'expiration': end,
        }) &&
        kept();
  }

  /// One `UPDATE` of the row that [owner] holds and that has not
  /// expired. MySQL and MariaDB count the rows it changed, not those it
  /// found: a refresh to the end the row already has (within the same
  /// second) changes none, so a row of [owner] with exactly that end
  /// counts as refreshed too. One whose statement took as long as [ttl] is
  /// false: the new end may have passed.
  @override
  Future<bool> refreshLock(String name, String owner, Duration ttl) async {
    final sent = ProcessClock.now;
    final now = _now;
    final expiration = _lockEnd(ttl);
    QueryBuilder held() => _ownedBy(
      db.table(lockTable, connection: connection).where('key', name),
      owner,
    ).where('expiration', '>', now);
    final refreshed =
        await _again(
              () => held().update(<String, Object?>{'expiration': expiration}),
            ) >
            0 ||
        await _afterWrite(held().where('expiration', expiration)) != null;
    return refreshed && _holds(ttl, sent, expiration);
  }

  /// Whether a lock of [ttl] that was written with [end] by a statement that
  /// went at [sent] is still one: by the time that has passed, and by the
  /// clock that the next caller compares [end] with, which may have been set.
  static bool _holds(Duration ttl, int sent, int end) =>
      ttl <= Duration.zero || !ProcessStore._ranOut(ttl, sent) && end > _now;

  @override
  Future<bool> releaseLock(String name, String owner) async =>
      await _again(
        () => _ownedBy(
          db.table(lockTable, connection: connection).where('key', name),
          owner,
        ).delete(),
      ) >
      0;

  @override
  Future<void> forceReleaseLock(String name) => _again(
    () =>
        db.table(lockTable, connection: connection).where('key', name).delete(),
  );

  @override
  Future<String?> lockOwner(String name) async {
    final row = await db
        .table(lockTable, connection: connection)
        .where('key', name)
        .first();
    if (row == null || ((row['expiration'] as num?)?.toInt() ?? 0) <= _now) {
      return null;
    }
    return row['owner'] as String?;
  }
}

/// A call that has, or waits for, the mutex of a key in one [FileStore].
final class _MutexCall {
  _MutexCall(this.turn);

  /// How long the calls queued one after the other have had the mutex.
  final Stopwatch turn;

  /// Completes when the call has given the mutex up.
  final Completer<void> done = Completer<void>();
}

/// The writes of one key waiting in a [FileStore] (see `FileStore._write`).
final class _KeyWrites {
  /// The newest payload queued behind the running write.
  String? nextPayload;

  /// Whether it, or a write it replaced, must be on the disk when it is done.
  bool nextDurable = false;

  /// Completes every caller whose write [nextPayload] replaced.
  Completer<SharedResult<void>>? next;
}

/// One walk of [ProcessStore.isJsonShaped]: the collections it went
/// through (by identity), and how many values it may still visit.
final class _JsonShapeWalk {
  // The runtime types of the maps and lists it takes, compared one by
  // one: a set of types costs as much again.
  static final Type _decodedMap = jsonDecode('{}').runtimeType;
  static final Type _dynamicMap = <String, dynamic>{}.runtimeType;
  static final Type _objectMap = <String, Object?>{}.runtimeType;
  static final Type _decodedList = jsonDecode('[]').runtimeType;
  static final Type _dynamicList = <dynamic>[].runtimeType;
  static final Type _objectList = <Object?>[].runtimeType;

  final Set<Object> _seen = Set<Object>.identity();
  int _left = ProcessStore.jsonShapedValues;

  bool shaped(Object? value, int depth) {
    if (--_left < 0) {
      return false;
    }
    switch (value) {
      case null || String() || int() || bool():
        return true;
      case final double number:
        return number.isFinite;
      case Map() || List() when depth >= ProcessStore._jsonDepth:
        return false;
      case final Map<Object?, Object?> map:
        final type = map.runtimeType;
        if (type != _decodedMap && type != _dynamicMap && type != _objectMap) {
          return false;
        }
        // Reached before: shared, or a cycle.
        if (!_seen.add(map)) {
          return false;
        }
        for (final entry in map.values) {
          if (!shaped(entry, depth + 1)) {
            return false;
          }
        }
        return true;
      case final List<Object?> list:
        final type = list.runtimeType;
        if (type != _decodedList &&
            type != _dynamicList &&
            type != _objectList) {
          return false;
        }
        if (!_seen.add(list)) {
          return false;
        }
        for (final element in list) {
          if (!shaped(element, depth + 1)) {
            return false;
          }
        }
        return true;
      default:
        return false;
    }
  }
}
