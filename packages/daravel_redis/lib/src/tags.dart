import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';

import 'client.dart';
import 'store.dart';

/// Laravel 12's `RedisTaggedCache` and `RedisTagSet`, key for key, so both
/// frameworks read, write and flush the same tagged entries:
///
/// | Key (after `REDIS_PREFIX`) | Holds |
/// | :-- | :-- |
/// | `<cache prefix><sha1>:<key>` | the value; `sha1` of `tag:<a>:entries\|tag:<b>:entries` |
/// | `<cache prefix>tag:<name>:entries` | the tag's keys (`<sha1>:<key>`), by when they expire (zset; -1 for never) |
///
/// A flush deletes every key its tags list and takes them off the lists;
/// [flushStale] drops the expired ones from the lists.
final class RedisTaggedCacheStore
    implements
        TaggedCacheStore,
        ReplacingCacheStore,
        LockRefreshingCacheStore,
        StrictReadCacheStore {
  /// The values of [store] tagged with every one of [names].
  RedisTaggedCacheStore(this.store, this.names, {this.prefix = ''})
    : _namespace = sha1
          .convert(utf8.encode(names.map((n) => 'tag:$n:entries').join('|')))
          .toString();

  /// The store holding the values.
  final RedisStore store;
  @override
  final List<String> names;

  /// The cache prefix (`CACHE_PREFIX`).
  final String prefix;
  final String _namespace;

  @override
  StateScope get scope => StateScope.cluster;

  /// A key as the tags' lists hold it (Laravel's `itemKey`).
  String _entry(String key) => '$_namespace:$key';

  /// The tag's list, in the store's key space.
  String _tag(String name) => store.keyOf('${prefix}tag:$name:entries');

  String _value(String key) => '$prefix${_entry(key)}';

  @override
  Future<String> itemKey(String key) async => _value(key);

  /// Lists [key] under every tag, expiring after [ttl] (never when null);
  /// [onlyNew] keeps an expiry already set (`ZADD NX`), [onlyListed] lists
  /// nothing new (`ZADD XX`).
  Future<void> _addEntry(
    String key, {
    Duration? ttl,
    bool onlyNew = false,
    bool onlyListed = false,
  }) {
    final score = ttl == null ? -1 : _expiry(ttl);
    return Future.wait([
      for (final name in names)
        store.client.command([
          'ZADD',
          _tag(name),
          if (onlyNew) 'NX',
          if (onlyListed) 'XX',
          score,
          _entry(key),
        ]),
    ]);
  }

  /// Lists [key] before the value is there, so that a flush finds it whatever
  /// happens in between, and once more behind it: a flush that ran in between
  /// has taken it off the lists, and none would find the value.
  Future<void> _write(
    String key,
    Future<void> Function() value, {
    Duration? ttl,
  }) async {
    await _addEntry(key, ttl: ttl);
    await _behind(key, value(), () => _relist(key, ttl: ttl));
  }

  /// The results of [change], which is sent, and of what [after] asks the
  /// tags' lists behind it. On one connection that is sent at once. In a
  /// cluster the lists may be on other masters than the value, which answer
  /// in any order: there it waits for the answer. Only one slot is sure to
  /// stay on one master.
  Future<List<Object?>> _behind(
    String key,
    Future<Object?> change,
    Future<Object?> Function() after,
  ) async {
    final slot = store.client.slot(store.keyOf(_value(key)));
    if (names.any((name) => store.client.slot(_tag(name)) != slot)) {
      return [await change, await after()];
    }
    return Future.wait([change, after()]);
  }

  /// Lists [key] again once its value is there. Another request can have
  /// written the key for longer in between: that stays, or a flush would miss
  /// its value once the entry is pruned. An entry left too long goes at the
  /// next flush.
  Future<void> _relist(String key, {Duration? ttl}) async {
    if (ttl == null) {
      return _addEntry(key);
    }
    final expiry = _expiry(ttl);
    await Future.wait([
      for (final name in names)
        store.client.eval(
          _extend,
          keys: [_tag(name)],
          args: [expiry, _entry(key)],
        ),
    ]);
  }

  static int _expiry(Duration ttl) =>
      Clock.now().toUtc().millisecondsSinceEpoch ~/ 1000 +
      (ttl.inMilliseconds / 1000).ceil();

  /// `ZADD` of ARGV[2] with the expiry ARGV[1], unless it is listed for
  /// longer, or for ever (-1).
  static final RedisScript _extend = RedisScript('''
local listed = tonumber(redis.call('ZSCORE', KEYS[1], ARGV[2]) or 0)
if listed ~= -1 and listed < tonumber(ARGV[1]) then
  redis.call('ZADD', KEYS[1], ARGV[1], ARGV[2])
end''');

  @override
  Future<Object?> get(String key) => store.get(_value(key));

  @override
  Future<Map<String, Object?>> many(List<String> keys) async =>
      _named(keys, await store.many([for (final key in keys) _value(key)]));

  @override
  Future<Object?> getStrict(String key) => store.getStrict(_value(key));

  @override
  Future<Map<String, Object?>> manyStrict(List<String> keys) async => _named(
    keys,
    await store.manyStrict([for (final key in keys) _value(key)]),
  );

  Map<String, Object?> _named(List<String> keys, Map<String, Object?> found) =>
      {for (final key in keys) key: found[_value(key)]};

  /// Without [ttl], forever; with one of zero or less, a forget (Laravel's
  /// `put`).
  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async {
    if (ttl == null) {
      return forever(key, value);
    }
    if (ttl <= Duration.zero) {
      await forget(key);
      return;
    }
    await _write(key, () => store.put(_value(key), value, ttl: ttl), ttl: ttl);
  }

  @override
  Future<void> putMany(Map<String, Object?> values, {Duration? ttl}) =>
      Future.wait([
        for (final MapEntry(:key, :value) in values.entries)
          put(key, value, ttl: ttl),
      ]);

  /// Listed before the value is there, so that a flush finds it whatever
  /// happens in between. The expiry on the lists is that of the value: one
  /// that was there already keeps its own.
  ///
  /// The lists are written again after the value ([_relist]), for a key that
  /// was still listed since one that expired.
  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) async {
    if (ttl != null && ttl <= Duration.zero) {
      return store.add(_value(key), value, ttl: ttl);
    }
    await _addEntry(key, ttl: ttl, onlyNew: true);
    if (!await store.add(_value(key), value, ttl: ttl)) {
      return false;
    }
    await _relist(key, ttl: ttl);
    return true;
  }

  /// A key that is there is on the tags' lists already, and gets its new
  /// expiry there before the value does, as with a `put`. One that is not
  /// leaves nothing.
  @override
  Future<bool> replace(String key, Object? value, {Duration? ttl}) async {
    await _addEntry(key, ttl: ttl, onlyListed: true);
    if (!await store.replace(_value(key), value, ttl: ttl)) {
      return false;
    }
    await _relist(key, ttl: ttl);
    return true;
  }

  /// Counts with [change]. A counter that is there keeps its time, and its
  /// entry with it; one that had expired begins anew without any, though the
  /// lists still hold the expiry of the one before. Asked right behind the
  /// change, as a flush in between has taken it off them ([_write]).
  Future<int> _count(String key, Future<int> Function() change) async {
    await _addEntry(key, onlyNew: true);
    final [counted, scores] = await _behind(
      key,
      Future.wait<Object?>([
        change(),
        store.client.command(['PTTL', store.keyOf(_value(key))]),
      ]),
      () => Future.wait([
        for (final name in names)
          store.client.command(['ZSCORE', _tag(name), _entry(key)]),
      ]),
    );
    final [number, left] = counted! as List<Object?>;
    final listed = scores! as List<Object?>;
    final ttl = left! as int;
    if (ttl == -1 && listed.any((score) => score != '-1')) {
      await _addEntry(key);
    } else if (ttl > 0 && listed.contains(null)) {
      await _addEntry(key, ttl: Duration(milliseconds: ttl), onlyNew: true);
    }
    return number! as int;
  }

  @override
  Future<int> increment(String key, [int by = 1]) =>
      _count(key, () => store.increment(_value(key), by));

  @override
  Future<int> decrement(String key, [int by = 1]) =>
      _count(key, () => store.decrement(_value(key), by));

  @override
  Future<void> forever(String key, Object? value) async {
    await _write(key, () => store.forever(_value(key), value));
  }

  @override
  Future<bool> forget(String key) => store.forget(_value(key));

  /// Every key the tags list, deleted 1000 at a time and taken off every
  /// list (Laravel's `flush`; one command per slot in a cluster).
  @override
  Future<void> flush() async {
    final entries = <String>{};
    for (final name in names) {
      var cursor = '0';
      do {
        final reply =
            (await store.client.command([
                  'ZSCAN',
                  _tag(name),
                  cursor,
                  'COUNT',
                  1000,
                ]))!
                as List;
        cursor = reply[0]! as String;
        final pairs = reply[1]! as List;
        for (var i = 0; i < pairs.length; i += 2) {
          entries.add(pairs[i]! as String);
        }
      } while (cursor != '0');
    }
    final all = entries.toList();
    for (var start = 0; start < all.length; start += 1000) {
      final chunk = all.sublist(
        start,
        start + 1000 > all.length ? all.length : start + 1000,
      );
      final values = [for (final entry in chunk) store.keyOf('$prefix$entry')];
      await store.client.del(values);
      await Future.wait([
        for (final name in names)
          store.client.command(['ZREM', _tag(name), ...chunk]),
      ]);
      // What was written since is on no list any more.
      await store.client.del(values);
    }
  }

  @override
  Future<void> flushStale() => Future.wait([
    for (final name in names)
      store.client.command([
        'ZREMRANGEBYSCORE',
        _tag(name),
        0,
        Clock.now().toUtc().millisecondsSinceEpoch ~/ 1000,
      ]),
  ]);

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) =>
      store.acquireLock(name, owner, ttl);

  @override
  Future<bool> refreshLock(String name, String owner, Duration ttl) =>
      store.refreshLock(name, owner, ttl);

  @override
  Future<bool> releaseLock(String name, String owner) =>
      store.releaseLock(name, owner);

  @override
  Future<void> forceReleaseLock(String name) => store.forceReleaseLock(name);

  @override
  Future<String?> lockOwner(String name) => store.lockOwner(name);
}
