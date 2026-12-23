import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';

/// The Redis queue as a worker of 1.32 (and of 1.30 and 1.31) has it: its Lua
/// scripts, word for word, and what it sends with them. During a deploy such
/// a worker runs beside those of this version, on the same keys.
final class Queue132 {
  /// On the keys of [now].
  Queue132(this.now);

  /// The queue of this version.
  final RedisQueue now;

  static const String _group = 'daravel';
  bool get _stream => now.engine == RedisQueueEngine.stream;
  int get _now => DateTime.now().millisecondsSinceEpoch;
  int get _retryAfter => now.retryAfter.inMilliseconds;

  String get _list =>
      '${now.prefix}${now.namespace}:${_stream ? 'stream' : 'queue'}:{default}';
  String get _delayed => '$_list:delayed';
  String get _reserved => '$_list:reserved';
  String get _notify => '$_list:notify';
  String _job(Object id) => '$_list:job:$id';

  /// Pushes [payload].
  Future<void> push(JobPayload payload) => now.client.eval(
    _push,
    keys: [_list, _delayed, _notify, _job(payload.uuid)],
    args: [payload.uuid, payload.encode(), _now, _now, now.engine.name],
  );

  /// Reserves a job: its id, its payload as stored and its attempts.
  Future<(String, String, int)?> pop() async {
    final reply = _stream
        ? await now.client.eval(
            _streamPop,
            keys: [_list, _delayed],
            args: [_now, _retryAfter, _job(''), _group],
          )
        : await now.client.eval(
            _pop,
            keys: [_list, _delayed, _reserved],
            args: [_now, _retryAfter, _job('')],
          );
    return switch (reply) {
      [final String id, final String payload, final int attempts] => (
        id,
        payload,
        attempts,
      ),
      _ => null,
    };
  }

  /// Extends a reservation; whether it was.
  Future<bool> touch(String id, int attempts) async =>
      await now.client.eval(
        _touch,
        keys: [_list, _job(id), _reserved],
        args: [_now + _retryAfter, id, '$attempts', now.engine.name, _group],
      ) ==
      1;

  /// Puts a job back; whether it did.
  Future<bool> release(String id, int attempts) async =>
      await now.client.eval(
        _release,
        keys: [_list, _delayed, _reserved, _notify, _job(id)],
        args: [id, _now, _now, now.engine.name, _group, '$attempts'],
      ) ==
      1;

  /// Removes a job; whether it did.
  Future<bool> delete(String id, int attempts) async =>
      await now.client.eval(
        _delete,
        keys: [_list, _job(id), _reserved, _delayed],
        args: [id, '$attempts', now.engine.name, _group],
      ) ==
      1;

  /// Hands the job of a worker that is gone back; whether it did.
  Future<bool> reclaim(String id, int attempts) async =>
      await now.client.eval(
        _reclaim,
        keys: [_list, _reserved, _notify, _job(id)],
        args: [id, now.engine.name, _group, '$attempts'],
      ) ==
      1;

  static final RedisScript _push = RedisScript('''
redis.call('HSET', KEYS[4], 'payload', ARGV[2], 'attempts', 0, 'available_at', ARGV[4])
if tonumber(ARGV[4]) > tonumber(ARGV[3]) then
  redis.call('ZADD', KEYS[2], ARGV[4], ARGV[1])
else
  if ARGV[5] == 'stream' then
    redis.call('HSET', KEYS[4], 'entry', redis.call('XADD', KEYS[1], '*', 'id', ARGV[1]))
  else
    redis.call('RPUSH', KEYS[1], ARGV[1])
  end
  redis.call('RPUSH', KEYS[3], 1)
  redis.call('LTRIM', KEYS[3], -100, -1)
end
return 1''');

  static final RedisScript _pop = RedisScript('''
local now = tonumber(ARGV[1])
for _, set in ipairs({KEYS[2], KEYS[3]}) do
  local due = redis.call('ZRANGEBYSCORE', set, '-inf', now, 'LIMIT', 0, 100)
  for _, id in ipairs(due) do
    redis.call('ZREM', set, id)
    redis.call('RPUSH', KEYS[1], id)
  end
end
local id = redis.call('LPOP', KEYS[1])
while id do
  local job = ARGV[3] .. id
  if redis.call('EXISTS', job) == 1 then
    local attempts = redis.call('HINCRBY', job, 'attempts', 1)
    redis.call('ZADD', KEYS[3], now + tonumber(ARGV[2]), id)
    return {id, redis.call('HGET', job, 'payload'), attempts}
  end
  id = redis.call('LPOP', KEYS[1])
end
return false''');

  static final RedisScript _streamPop = RedisScript('''
redis.pcall('XGROUP', 'CREATE', KEYS[1], ARGV[4], '0', 'MKSTREAM')
local due = redis.call('ZRANGEBYSCORE', KEYS[2], '-inf', ARGV[1], 'LIMIT', 0, 100)
for _, id in ipairs(due) do
  redis.call('ZREM', KEYS[2], id)
  local added = redis.call('XADD', KEYS[1], '*', 'id', id)
  if redis.call('EXISTS', ARGV[3] .. id) == 1 then
    redis.call('HSET', ARGV[3] .. id, 'entry', added)
  end
end
for _ = 1, 100 do
  local entry
  local claimed = redis.call('XAUTOCLAIM', KEYS[1], ARGV[4], ARGV[4], ARGV[2], '0-0', 'COUNT', 1)
  if claimed[2][1] then
    entry = claimed[2][1]
  else
    local read = redis.call('XREADGROUP', 'GROUP', ARGV[4], ARGV[4], 'COUNT', 1, 'STREAMS', KEYS[1], '>')
    if read then
      entry = read[1][2][1]
    end
  end
  if not entry then
    return false
  end
  local job = entry[2] and (ARGV[3] .. entry[2][2])
  if job and redis.call('EXISTS', job) == 1 then
    local attempts = redis.call('HINCRBY', job, 'attempts', 1)
    redis.call('HSET', job, 'entry', entry[1])
    return {entry[2][2], redis.call('HGET', job, 'payload'), attempts}
  end
  redis.call('XACK', KEYS[1], ARGV[4], entry[1])
  redis.call('XDEL', KEYS[1], entry[1])
end
return false''');

  static final RedisScript _release = RedisScript('''
if redis.call('HGET', KEYS[5], 'attempts') ~= ARGV[6] then
  return 0
end
if ARGV[4] == 'stream' then
  local entry = redis.call('HGET', KEYS[5], 'entry')
  if not entry or redis.call('XACK', KEYS[1], ARGV[5], entry) == 0 then
    return 0
  end
  redis.call('XDEL', KEYS[1], entry)
  redis.call('HDEL', KEYS[5], 'entry')
elseif redis.call('ZREM', KEYS[3], ARGV[1]) == 0 then
  return 0
end
redis.call('HSET', KEYS[5], 'available_at', ARGV[2])
if tonumber(ARGV[2]) > tonumber(ARGV[3]) then
  redis.call('ZADD', KEYS[2], ARGV[2], ARGV[1])
else
  if ARGV[4] == 'stream' then
    redis.call('HSET', KEYS[5], 'entry', redis.call('XADD', KEYS[1], '*', 'id', ARGV[1]))
  else
    redis.call('RPUSH', KEYS[1], ARGV[1])
  end
  redis.call('RPUSH', KEYS[4], 1)
  redis.call('LTRIM', KEYS[4], -100, -1)
end
return 1''');

  static final RedisScript _touch = RedisScript('''
if redis.call('HGET', KEYS[2], 'attempts') ~= ARGV[3] then
  return 0
end
if ARGV[4] == 'stream' then
  local entry = redis.call('HGET', KEYS[2], 'entry')
  if not entry then
    return 0
  end
  return #redis.call('XCLAIM', KEYS[1], ARGV[5], ARGV[5], 0, entry, 'JUSTID')
end
return redis.call('ZADD', KEYS[3], 'XX', 'CH', ARGV[1], ARGV[2])''');

  static final RedisScript _delete = RedisScript('''
if redis.call('HGET', KEYS[2], 'attempts') ~= ARGV[2] then
  return 0
end
if redis.call('ZREM', KEYS[4], ARGV[1]) == 0 then
  if ARGV[3] == 'stream' then
    local entry = redis.call('HGET', KEYS[2], 'entry')
    if entry then
      redis.call('XACK', KEYS[1], ARGV[4], entry)
      redis.call('XDEL', KEYS[1], entry)
    end
  elseif redis.call('ZREM', KEYS[3], ARGV[1]) == 0 then
    redis.call('LREM', KEYS[1], 1, ARGV[1])
  end
end
redis.call('DEL', KEYS[2])
return 1''');

  static final RedisScript _reclaim = RedisScript('''
if ARGV[4] ~= '' and redis.call('HGET', KEYS[4], 'attempts') ~= ARGV[4] then
  return 0
end
if ARGV[2] == 'stream' then
  local entry = redis.call('HGET', KEYS[4], 'entry')
  if not entry then
    return 0
  end
  local pending = redis.call('XPENDING', KEYS[1], ARGV[3], entry, entry, 1)
  if not pending[1] then
    return 0
  end
  redis.call('XACK', KEYS[1], ARGV[3], entry)
  redis.call('XDEL', KEYS[1], entry)
  redis.call('HDEL', KEYS[4], 'entry')
  redis.call('HSET', KEYS[4], 'entry', redis.call('XADD', KEYS[1], '*', 'id', ARGV[1]))
else
  if redis.call('ZREM', KEYS[2], ARGV[1]) == 0 then
    return 0
  end
  redis.call('RPUSH', KEYS[1], ARGV[1])
end
redis.call('RPUSH', KEYS[3], 1)
redis.call('LTRIM', KEYS[3], -100, -1)
return 1''');
}
