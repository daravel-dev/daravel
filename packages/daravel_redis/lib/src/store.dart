import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';

import 'client.dart';
import 'config.dart';
import 'resp.dart';
import 'serializer.dart';
import 'tags.dart';

/// `CACHE_STORE=redis`: a cache, locks and rate limits shared by every
/// server (scope `cluster`).
///
/// Numbers are stored as they are (so `INCRBY` works on them and Laravel
/// reads them), anything else as JSON or, with [RedisSerializer.php], as
/// Laravel's `serialize()` writes it; both are read. Locks are Laravel's
/// `RedisLock`:
/// `SET name owner NX PX` and a release that checks the owner. [flush]
/// keeps them and [flushLocks] releases them, in a database of their own
/// or in the cache's. Reads fail
/// open (a dropped connection is a miss, and so is a server that cannot
/// serve now, [RedisUnavailableException]), except the strict ones
/// ([getStrict], [manyStrict]); writes and locks throw.
final class RedisStore
    implements
        TouchableCacheStore,
        ReplacingCacheStore,
        WindowCounterStore,
        RateCounterStore,
        TaggableCacheStore,
        LockRefreshingCacheStore,
        LockFlushingCacheStore,
        StrictReadCacheStore,
        CachePrefixShaping {
  /// A cache store in Redis, sharing keys with Laravel's when the prefix
  /// matches.
  RedisStore(
    this.client, {
    RedisClient? lockClient,
    this.prefix = '',
    this.flushPrefix = '',
    this.serializer = RedisSerializer.json,
    this.laravelCompat,
  }) : lockClient = lockClient ?? client;

  /// The Laravel version whose key layout is written; the application's
  /// `COMPAT_LARAVEL_VERSION` when null.
  final int? laravelCompat;

  /// `RedisStore::setPrefix`: up to Laravel 10 a non-empty cache prefix gets
  /// a `:` (`$this->prefix = ! empty($prefix) ? $prefix.':' : '';`, 9.52.16
  /// and 10.48.29); from 11.0.0 it is kept as given. The repository puts it
  /// before keys, tag lists and lock names, as Laravel's store does.
  @override
  String shapePrefix(String prefix) =>
      prefix.isNotEmpty && (laravelCompat ?? currentLaravelCompat()) <= 10
      ? '$prefix:'
      : prefix;

  /// How values that are not numbers are written (`REDIS_SERIALIZER`).
  final RedisSerializer serializer;

  /// The Redis connection.
  final RedisClient client;

  /// Where locks live: Laravel keeps them on the `default` connection
  /// (`lock_connection`), apart from the cache's database.
  final RedisClient lockClient;

  /// Put before every key (`REDIS_PREFIX`).
  final String prefix;

  /// What [flush] deletes, after [prefix]: the cache's own prefix
  /// (`CACHE_PREFIX`), so it never takes queues or other data with it.
  final String flushPrefix;

  @override
  StateScope get scope => StateScope.cluster;

  String _key(String key) => '$prefix$key';

  /// Laravel's `RedisLock` key: the connection prefix, then the lock's name
  /// (which carries the cache prefix), so both frameworks see one lock.
  String _lock(String name) => '$prefix$name';

  /// Tagged entries laid out as Laravel 12 lays them out
  /// ([RedisTaggedCacheStore]).
  @override
  TaggedCacheStore tags(List<String> names, {String prefix = ''}) =>
      RedisTaggedCacheStore(this, names, prefix: prefix);

  /// Drops expired keys from every tag list of this cache (Laravel's
  /// `cache:prune-stale-tags`); returns how many lists it visited.
  Future<int> flushStaleTags() async {
    final now = Clock.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    var lists = 0;
    await for (final key in client.scan(
      match: '${_escape('$prefix${shapePrefix(flushPrefix)}')}tag:*:entries',
    )) {
      await client.command(['ZREMRANGEBYSCORE', key, 0, now]);
      lists++;
    }
    return lists;
  }

  /// The key [key] has in Redis, after [prefix].
  String keyOf(String key) => _key(key);

  /// Numbers as they are, as Laravel's `RedisStore` does (`is_numeric`).
  String encode(Object? value) => switch (value) {
    final int number => '$number',
    final double number when number.isFinite => '$number',
    _ => switch (serializer) {
      RedisSerializer.json => jsonEncode(value),
      RedisSerializer.php => PhpSerializer.encode(value),
    },
  };

  /// A value written by Daravel (JSON) or Laravel (`serialize()`), or the
  /// raw text when it is neither.
  static Object? decode(String? raw) {
    if (raw == null) {
      return null;
    }
    try {
      return PhpSerializer.looksSerialized(raw)
          ? PhpSerializer.decode(raw)
          : _count(raw) ?? jsonDecode(raw);
    } on FormatException {
      return raw;
    }
  }

  /// [raw] when it is a number as a counter is: digits, without a sign.
  static int? _count(String raw) {
    final length = raw.length;
    if (length == 0 || length > 15) {
      return null;
    }
    var number = 0;
    for (var i = 0; i < length; i++) {
      final digit = raw.codeUnitAt(i) - 0x30;
      if (digit < 0 || digit > 9 || (i == 0 && digit == 0 && length > 1)) {
        return null;
      }
      number = number * 10 + digit;
    }
    return number;
  }

  @override
  Future<Object?> get(String key) async {
    try {
      return await getStrict(key);
    } on CacheUnreachableException {
      return null;
    }
  }

  @override
  Future<Object?> getStrict(String key) =>
      client.commandAs(['GET', _key(key)], _value);

  static Object? _value(Object? reply) => decode(reply as String?);

  @override
  Future<Map<String, Object?>> many(List<String> keys) async {
    try {
      return await manyStrict(keys);
    } on CacheUnreachableException {
      return {for (final key in keys) key: null};
    }
  }

  @override
  Future<Map<String, Object?>> manyStrict(List<String> keys) async {
    if (keys.isEmpty) {
      return const {};
    }
    final values = (await client.command(['MGET', ...keys.map(_key)]))! as List;
    return {
      for (var i = 0; i < keys.length; i++)
        keys[i]: decode(values[i] as String?),
    };
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      client.set(_key(key), encode(value), ttl: ttl);

  @override
  Future<void> putMany(Map<String, Object?> values, {Duration? ttl}) =>
      Future.wait([
        for (final MapEntry(:key, :value) in values.entries)
          put(key, value, ttl: ttl),
      ]);

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) =>
      client.set(_key(key), encode(value), ttl: ttl, onlyIfAbsent: true);

  @override
  Future<bool> replace(String key, Object? value, {Duration? ttl}) =>
      client.set(_key(key), encode(value), ttl: ttl, onlyIfPresent: true);

  @override
  Future<int> increment(String key, [int by = 1]) =>
      client.commandAs(['INCRBY', _key(key), by], _number);

  @override
  Future<int> decrement(String key, [int by = 1]) =>
      client.commandAs(['DECRBY', _key(key), by], _number);

  static int _number(Object? reply) => reply! as int;
  static bool _isOne(Object? reply) => reply == 1;

  @override
  Future<void> forever(String key, Object? value) => put(key, value);

  @override
  Future<bool> forget(String key) =>
      client.commandAs(['DEL', _key(key)], _isOne);

  /// Deletes this cache's keys only (`SCAN` and `UNLINK` in batches, on
  /// every master of a cluster), never the whole database as Laravel's
  /// `FLUSHDB` does. The locks stay: in a database of their own no key of
  /// theirs is met, and in the cache's (a cluster has only one) a script
  /// tells them from the values ([flushLocks] releases them).
  @override
  Future<void> flush() => _deleteMatching(
    client,
    (keys) => _sharesDatabase
        ? _sweep(client, keys, locks: false)
        : client.command(['UNLINK', ...keys]),
  );

  /// Releases every lock of this cache, whoever holds it; the values stay,
  /// and so does what else is kept beside the locks, such as the sessions
  /// of `SESSION_DRIVER=redis`. Laravel's store empties the lock
  /// connection's database, and refuses when it is the cache's too. With an
  /// empty prefix the cache owns every key of the connection's prefix, so
  /// other text there goes too.
  @override
  Future<void> flushLocks() => _deleteMatching(
    lockClient,
    (keys) => _sweep(lockClient, keys, locks: true),
  );

  /// Hands the keys of this cache on [client] to [delete], in batches.
  Future<void> _deleteMatching(
    RedisClient client,
    Future<void> Function(List<String> keys) delete,
  ) async {
    var batch = <String>[];
    await for (final key in client.scan(
      match: '${_escape('$prefix${shapePrefix(flushPrefix)}')}*',
    )) {
      batch.add(key);
      if (batch.length >= 500) {
        await delete(batch);
        batch = [];
      }
    }
    if (batch.isNotEmpty) {
      await delete(batch);
    }
  }

  /// Deletes those of [keys] that are locks, or those that are not: the
  /// server looks at each and deletes it in one step, one script per slot.
  Future<void> _sweep(
    RedisClient client,
    List<String> keys, {
    required bool locks,
  }) async {
    final slots = <int?, List<String>>{};
    for (final key in keys) {
      (slots[client.slot(key)] ??= []).add(key);
    }
    await Future.wait([
      for (final together in slots.values)
        client.eval(
          _sweepScript,
          keys: together,
          args: [if (locks) 'locks' else 'values', _sharesDatabase ? 1 : 0],
        ),
    ]);
  }

  /// A lock is a text (its owner) that is not what `serialize()` writes, and
  /// beside the values of a cache not a number or JSON either: the same
  /// question as [_readsAsValue].
  static final RedisScript _sweepScript = RedisScript(r'''
local shared = ARGV[2] == '1'
local deleted = 0
for _, key in ipairs(KEYS) do
  local lock = false
  if redis.call('TYPE', key).ok == 'string' then
    local text = redis.call('GETRANGE', key, 0, 63)
    lock = text ~= 'N;' and not string.find(text, '^[bidsaOCE]:')
    if lock and shared then
      local number = string.match(text, '^%s*[+-]?(.-)%s*$')
      number = string.match(number, '^(.-)[eE][+-]?%d+$') or number
      lock = text ~= 'true' and text ~= 'false' and text ~= 'null'
        and not string.find(text, '^["%[{]')
        and not string.find(number, '^%d+%.?%d*$')
        and not string.find(number, '^%.%d+$')
    end
  end
  if lock == (ARGV[1] == 'locks') then
    deleted = deleted + redis.call('UNLINK', key)
  end
end
return deleted''');

  /// Whether locks and values are in one database, by its number: two
  /// connections with different numbers never are, and two with the same one
  /// may be, under whatever name each reaches the server.
  late final bool _sharesDatabase =
      _database(client.config) == _database(lockClient.config);

  static int _database(RedisConnectionConfig config) =>
      config.mode == RedisMode.cluster ? 0 : config.database;

  static final RegExp _valueText = RegExp(
    r'^(?:N;$|[bidsaOCE]:|(?:true|false|null)$|["\[{]'
    // PHP's is_numeric, which Laravel stores as it is.
    r'|[ \t-\r]*[+-]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?'
    r'[ \t-\r]*$)',
  );

  /// Whether a lock held for [owner] would read like a value of the cache.
  static bool _readsAsValue(String owner) =>
      _valueText.hasMatch(owner.length > 64 ? owner.substring(0, 64) : owner);

  /// What a lock of [owner] holds: the owner, as Laravel writes it. Beside
  /// the values of a cache, one that reads like a value (`42`) is written
  /// after `owner:`, so [flush] and [flushLocks] know it for a lock (and so
  /// is one that begins with that, to stay another owner than the first).
  String _held(String owner) =>
      _sharesDatabase && (_readsAsValue(owner) || owner.startsWith(_ownerMark))
      ? '$_ownerMark$owner'
      : owner;

  static const String _ownerMark = 'owner:';

  /// [run] with what a lock of [owner] holds, and when that finds no lock,
  /// with the owner as Laravel writes it.
  Future<bool> _asOwner(
    String owner,
    Future<bool> Function(String held) run,
  ) async {
    final held = _held(owner);
    return await run(held) ||
        (held != owner && !owner.startsWith(_ownerMark) && await run(owner));
  }

  /// [text] with the glob characters of `SCAN MATCH` escaped.
  static String _escape(String text) =>
      text.replaceAllMapped(RegExp(r'[*?\[\]\\]'), (m) => '\\${m[0]}');

  @override
  Future<bool> touch(String key, Duration ttl) => client.commandAs([
    'PEXPIRE',
    _key(key),
    max(1, ttl.inMilliseconds),
  ], _isOne);

  // -------------------------------------------------------------------
  // Locks (Laravel's RedisLock).

  static final RedisScript _release = RedisScript('''
if redis.call('GET', KEYS[1]) == ARGV[1] then
  return redis.call('DEL', KEYS[1])
else
  return 0
end''');

  /// Removes the lock when it is held for the owner and its time to live
  /// is what a `SET` of ARGV[2] milliseconds sent at most ARGV[3]
  /// milliseconds ago has left it. A lock without a time to live stays.
  static final RedisScript _releaseLost = RedisScript('''
if redis.call('GET', KEYS[1]) == ARGV[1] then
  local ttl = tonumber(ARGV[2])
  local left = redis.call('PTTL', KEYS[1])
  if left >= 0 and left <= ttl and left >= ttl - tonumber(ARGV[3]) then
    return redis.call('DEL', KEYS[1])
  end
end
return 0''');

  /// What [_releaseLost] allows on top of the time the `SET` has waited:
  /// the release may reach the server and run that much later than the
  /// `SET` did, counted from when each was sent.
  static const Duration _releaseLostSlack = Duration(milliseconds: 50);

  /// `SET name owner NX PX`. When the connection is given up before the
  /// reply has come (a timeout on a server that hangs), the server may
  /// still run the `SET` later, for a caller that was told it failed: the
  /// lock would be held by nobody until its TTL. A release therefore
  /// follows the `SET` on the same connection, so the server runs it
  /// after the `SET`. The release cannot see what the `SET` answered, and
  /// goes by what the `SET` would have left: it removes the lock only when
  /// it is held for [owner] and the time it has left lies between [ttl]
  /// and [ttl] less the time the `SET` has waited (and one millisecond and
  /// [_releaseLostSlack]); [ttl] counts in whole milliseconds here, one at
  /// least, as in the `SET`. In every other state it does nothing: a lock
  /// of someone else stays, and so does one without a time to live, one
  /// with more time left than [ttl] and one with less than that span.
  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    final key = _lock(name);
    final held = _held(owner);
    final milliseconds = max(1, ttl.inMilliseconds);
    return await lockClient.command(
          ['SET', key, held, 'PX', milliseconds, 'NX'],
          undo: (waited) => [
            'EVAL',
            _releaseLost.source,
            1,
            key,
            held,
            milliseconds,
            waited.inMilliseconds + 1 + _releaseLostSlack.inMilliseconds,
          ],
        ) ==
        'OK';
  }

  @override
  Future<bool> releaseLock(String name, String owner) => _asOwner(
    owner,
    (held) async =>
        await lockClient.eval(_release, keys: [_lock(name)], args: [held]) == 1,
  );

  /// Sets a new time to live when the lock is held for the owner: one
  /// script, so no other owner's lock is ever extended (#565).
  static final RedisScript _refresh = RedisScript('''
if redis.call('GET', KEYS[1]) == ARGV[1] then
  return redis.call('PEXPIRE', KEYS[1], ARGV[2])
else
  return 0
end''');

  /// `PEXPIRE` of the lock when it is held for [owner], in one script; an
  /// expired lock is gone, so it is never refreshed. [ttl] counts in whole
  /// milliseconds, one at least, as in [acquireLock].
  @override
  Future<bool> refreshLock(String name, String owner, Duration ttl) => _asOwner(
    owner,
    (held) async =>
        await lockClient.eval(
          _refresh,
          keys: [_lock(name)],
          args: [held, max(1, ttl.inMilliseconds)],
        ) ==
        1,
  );

  @override
  Future<void> forceReleaseLock(String name) => lockClient.del([_lock(name)]);

  @override
  Future<String?> lockOwner(String name) async {
    final held = await lockClient.get(_lock(name));
    if (held != null && held.startsWith(_ownerMark)) {
      final owner = held.substring(_ownerMark.length);
      return _held(owner) == held ? owner : held;
    }
    return held;
  }

  // -------------------------------------------------------------------
  // Rate limits: one round trip per attempt.

  /// Counts a hit unless the window is full; the window starts with its
  /// first hit and its key expires with it. What `INCR` refuses (`1e3`, which
  /// `tonumber` reads) fails here too, so that a full window is a count.
  static final RedisScript _hit = RedisScript('''
local max = tonumber(ARGV[1])
local raw = redis.call('GET', KEYS[1]) or '0'
if string.find(raw, '[^%d-]') then
  return redis.error_reply('ERR value is not an integer or out of range')
end
local hits = tonumber(raw)
if hits >= max then
  return {0, hits, redis.call('PTTL', KEYS[1])}
end
hits = redis.call('INCR', KEYS[1])
if hits == 1 then
  redis.call('PEXPIRE', KEYS[1], ARGV[2])
end
return {1, hits, redis.call('PTTL', KEYS[1])}''');

  @override
  Future<({bool allowed, int hits, DateTime resetAt})> hitWindow(
    String key,
    int maxHits,
    Duration window,
  ) async {
    final reply =
        (await client.eval(
              _hit,
              keys: [_key(key)],
              args: [maxHits, max(1, window.inMilliseconds)],
            ))!
            as List;
    return (
      allowed: reply[0] == 1,
      hits: reply[1]! as int,
      resetAt: _resetAt(reply[2]! as int, window),
    );
  }

  static final RegExp _whole = RegExp(r'^-?\d+$');

  @override
  Future<({int hits, DateTime resetAt})?> currentWindow(String key) async {
    // One pipeline: of two commands sent apart, a lost connection is two
    // errors in one, which nobody takes for an outage.
    final replies = await client.pipeline([
      ['GET', _key(key)],
      ['PTTL', _key(key)],
    ]);
    for (final reply in replies) {
      if (reply is RedisCommandException) {
        // A key of another type: [hitWindow] fails on it as well.
        throw reply.code == 'WRONGTYPE'
            ? const DamagedCacheEntryException('in Redis')
            : reply;
      }
    }
    final [raw as String?, ttl] = replies;
    if (raw == null) {
      return null;
    }
    final hits = _whole.hasMatch(raw) ? int.tryParse(raw) : null;
    if (hits == null) {
      throw const DamagedCacheEntryException('in Redis');
    }
    return (hits: hits, resetAt: _resetAt(ttl! as int, Duration.zero));
  }

  /// A sliding window in one hash: a field per window, the previous one
  /// weighted by how much of it the window still covers. Time is the
  /// server's (`TIME`), so servers with drifting clocks agree.
  static final RedisScript _sliding = RedisScript('''
if redis.replicate_commands then redis.replicate_commands() end
local t = redis.call('TIME')
local now = tonumber(t[1]) * 1000 + math.floor(tonumber(t[2]) / 1000)
local max = tonumber(ARGV[1])
local window = tonumber(ARGV[2])
local index = math.floor(now / window)
local current = tonumber(redis.call('HGET', KEYS[1], index) or '0')
local previous = tonumber(redis.call('HGET', KEYS[1], index - 1) or '0')
local elapsed = now - index * window
local count = previous * (window - elapsed) / window + current
if count + 1 > max then
  local wait
  if current + 1 > max then
    -- Into the next window, until this one weighs little enough.
    wait = window - elapsed + math.ceil(window * (1 - (max - 1) / current))
  else
    -- Later in this window, until the previous one weighs little enough.
    wait = math.ceil(window - (max - current - 1) * window / previous - elapsed)
  end
  if wait < 1 then wait = 1 end
  return {0, 0, 2 * window - elapsed, wait}
end
redis.call('HINCRBY', KEYS[1], index, 1)
if redis.call('HLEN', KEYS[1]) > 2 then
  for _, field in ipairs(redis.call('HKEYS', KEYS[1])) do
    -- Higher ones are of a window that was shorter.
    local of = tonumber(field)
    if of ~= index and of ~= index - 1 then
      redis.call('HDEL', KEYS[1], field)
    end
  end
end
redis.call('PEXPIRE', KEYS[1], 2 * window)
return {1, math.floor(max - count - 1), 2 * window - elapsed, 0}''');

  /// GCRA: the key holds the theoretical arrival time of the next hit; a
  /// hit passes when that is at most one window ahead of now.
  static final RedisScript _gcra = RedisScript(
    '''
if redis.replicate_commands then redis.replicate_commands() end
local t = redis.call('TIME')
local now = tonumber(t[1]) * 1000 + tonumber(t[2]) / 1000
local max = tonumber(ARGV[1])
local window = tonumber(ARGV[2])
local interval = window / max
local tat = tonumber(redis.call('GET', KEYS[1]) or '0')
if tat < now then tat = now end
local next = tat + interval
local allowAt = next - window
if allowAt > now then
  return {0, 0, math.ceil(tat - now), math.ceil(allowAt - now)}
end
redis.call('SET', KEYS[1], string.format('%.3f', next), 'PX', math.ceil(next - now))
return {1, math.floor((now - allowAt) / interval), math.ceil(next - now), 0}''',
  );

  ({bool allowed, int remaining, Duration resetIn, Duration retryAfter})
  _counted(Object? reply) {
    final [allowed, remaining, resetIn, retryAfter] = (reply! as List)
        .cast<int>();
    return (
      allowed: allowed == 1,
      remaining: max(0, remaining),
      resetIn: Duration(milliseconds: max(0, resetIn)),
      retryAfter: Duration(milliseconds: max(0, retryAfter)),
    );
  }

  @override
  Future<({bool allowed, int remaining, Duration resetIn, Duration retryAfter})>
  hitSlidingWindow(String key, int maxHits, Duration window) async => _counted(
    await client.eval(
      _sliding,
      keys: [_key(key)],
      args: [maxHits, max(1, window.inMilliseconds)],
    ),
  );

  @override
  Future<({bool allowed, int remaining, Duration resetIn, Duration retryAfter})>
  hitGcra(String key, int maxHits, Duration window) async => _counted(
    await client.eval(
      _gcra,
      keys: [_key(key)],
      args: [maxHits, max(1, window.inMilliseconds)],
    ),
  );

  /// The window's end from the key's time to live (`PTTL`: -1 without one,
  /// -2 when gone).
  static DateTime _resetAt(int ttlMs, Duration window) => Clock.now()
      .toUtc()
      .add(ttlMs >= 0 ? Duration(milliseconds: ttlMs) : window);
}
