import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../server/coordinator.dart';
import 'cache.dart';
import 'stores.dart';

/// A store whose entries can carry tags (Laravel's `TaggableStore`):
/// `Cache.tags(['posts']).put(...)`, then `Cache.tags(['posts']).flush()`
/// forgets them. The `memory` and `process` stores and daravel_redis's
/// support it; the `file` and `database` stores do not, as in Laravel.
abstract interface class TaggableCacheStore implements CacheStore {
  /// This store under [names]; [prefix] is the cache prefix the
  /// repository would have put before each key, which a tagged store lays
  /// out as Laravel does (`<prefix><sha1>:<key>`).
  TaggedCacheStore tags(List<String> names, {String prefix = ''});
}

/// A store seen through tags ([TaggableCacheStore.tags]): keys are
/// namespaced by the tags, in their order, and [flush] forgets only what
/// they tagged.
abstract interface class TaggedCacheStore implements CacheStore {
  /// The tags, in the order given.
  List<String> get names;

  /// The key [key] is stored under (Laravel's `taggedItemKey`, after the
  /// cache prefix).
  Future<String> itemKey(String key);

  /// Drops expired entries from the tags' bookkeeping (Redis's tag sets;
  /// nothing elsewhere).
  Future<void> flushStale();
}

/// Laravel's `TagSet` and `TaggedCache` over any store: each tag has a
/// random id (`tag:<name>:key`), keys live under the SHA-1 of the ids, and a
/// flush gives the tags new ids, so what they tagged is no longer reached
/// (and expires, or leaves the memory store's LRU).
final class TagSetCacheStore
    implements
        TaggedCacheStore,
        ReplacingCacheStore,
        LockRefreshingCacheStore,
        StrictReadCacheStore {
  /// The values of [store] tagged with every one of [names].
  TagSetCacheStore(this.store, this.names, {this.prefix = ''});

  /// The store holding the values.
  final CacheStore store;
  @override
  final List<String> names;

  /// The key prefix.
  final String prefix;

  static final Random _random = Random.secure();

  @override
  StateScope get scope => store.scope;

  String _tagKey(String name) => '${prefix}tag:$name:key';

  /// The id of tag [name], read strictly: one that could not be read is an
  /// error, not a tag without an id, whose new one would forget everything
  /// the tag holds. Of several that use a tag for the first time at once, one
  /// gives it its id, and the others read that.
  Future<String> _tagId(String name) async {
    final key = _tagKey(name);
    return await _wholeId(key) ??
        // Damaged, and of several that find it so one alone gives a new one.
        await Lock(store, '$key:repair').block(
          const Duration(seconds: 5),
          () async => await _wholeId(key) ?? await _resetTag(name),
          interval: const Duration(milliseconds: 10),
        );
  }

  /// The id at [key], which gets one when there is none; null for one that is
  /// damaged.
  Future<String?> _wholeId(String key) async {
    var id = await _strict(store, key);
    if (id == null) {
      final first = _newId();
      if (await store.add(key, first)) {
        return first;
      }
      id = await _strict(store, key);
    }
    return id is String && id.isNotEmpty ? id : null;
  }

  static String _newId() => [
    for (var i = 0; i < 12; i++)
      _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();

  static Future<Object?> _strict(CacheStore store, String key) =>
      store is StrictReadCacheStore ? store.getStrict(key) : store.get(key);

  /// Gives tag [name] a new id; for a [flush] also when the store comes to
  /// it after the call timed out, as it does to every other flush.
  Future<String> _resetTag(String name, {bool flush = false}) async {
    final store = this.store;
    final id = _newId();
    await (flush && store is ProcessStore
        ? store.putHoweverLate(_tagKey(name), id)
        : store.forever(_tagKey(name), id));
    return id;
  }

  @override
  Future<String> itemKey(String key) async {
    final ids = [for (final name in names) await _tagId(name)];
    return '$prefix${sha1.convert(utf8.encode(ids.join('|')))}:$key';
  }

  /// As [store] reads: a miss while it cannot be reached, unless its own reads
  /// throw then (`process`), and for a tag whose id is damaged (a [flush] gives
  /// it a new one).
  @override
  Future<Object?> get(String key) async {
    final String item;
    try {
      item = await itemKey(key);
    } on CacheUnreachableException {
      if (store is! StrictReadCacheStore) rethrow;
      return null;
    } on DamagedCacheEntryException {
      return null;
    }
    return store.get(item);
  }

  @override
  Future<Map<String, Object?>> many(List<String> keys) async {
    final List<String> items;
    try {
      items = [for (final key in keys) await itemKey(key)];
    } on CacheUnreachableException {
      if (store is! StrictReadCacheStore) rethrow;
      return {for (final key in keys) key: null};
    } on DamagedCacheEntryException {
      return {for (final key in keys) key: null};
    }
    final found = await store.many(items);
    return {for (var i = 0; i < keys.length; i++) keys[i]: found[items[i]]};
  }

  /// As strict as [store] can be, for the tags' ids too.
  @override
  Future<Object?> getStrict(String key) async =>
      _strict(store, await itemKey(key));

  @override
  Future<Map<String, Object?>> manyStrict(List<String> keys) async {
    final store = this.store;
    final items = [for (final key in keys) await itemKey(key)];
    final found = store is StrictReadCacheStore
        ? await store.manyStrict(items)
        : await store.many(items);
    return {for (var i = 0; i < keys.length; i++) keys[i]: found[items[i]]};
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async =>
      store.put(await itemKey(key), value, ttl: ttl);

  @override
  Future<void> putMany(Map<String, Object?> values, {Duration? ttl}) async {
    for (final MapEntry(:key, :value) in values.entries) {
      await put(key, value, ttl: ttl);
    }
  }

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) async =>
      store.add(await itemKey(key), value, ttl: ttl);

  /// In one step where [store] can ([ReplacingCacheStore]).
  @override
  Future<bool> replace(String key, Object? value, {Duration? ttl}) async =>
      CacheRepository(store).replace(await itemKey(key), value, ttl: ttl);

  @override
  Future<int> increment(String key, [int by = 1]) async =>
      store.increment(await itemKey(key), by);

  @override
  Future<int> decrement(String key, [int by = 1]) async =>
      store.decrement(await itemKey(key), by);

  @override
  Future<void> forever(String key, Object? value) async =>
      store.forever(await itemKey(key), value);

  @override
  Future<bool> forget(String key) async => store.forget(await itemKey(key));

  /// New ids for the tags (Laravel's `TagSet::reset`).
  @override
  Future<void> flush() async {
    for (final name in names) {
      await _resetTag(name, flush: true);
    }
  }

  @override
  Future<void> flushStale() async {}

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) =>
      store.acquireLock(name, owner, ttl);

  /// Refreshes the lock in [store]; an [UnsupportedError] when [store]
  /// cannot.
  @override
  Future<bool> refreshLock(String name, String owner, Duration ttl) async {
    final locks = store;
    if (locks is! LockRefreshingCacheStore) {
      throw UnsupportedError(
        'The ${locks.runtimeType} cache store cannot refresh a lock: it '
        'does not implement LockRefreshingCacheStore.',
      );
    }
    return locks.refreshLock(name, owner, ttl);
  }

  @override
  Future<bool> releaseLock(String name, String owner) =>
      store.releaseLock(name, owner);

  @override
  Future<void> forceReleaseLock(String name) => store.forceReleaseLock(name);

  @override
  Future<String?> lockOwner(String name) => store.lockOwner(name);
}
