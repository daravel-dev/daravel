import 'dart:async';
import 'dart:math';

import 'package:daravel/daravel.dart';

import 'client.dart';
import 'connection.dart';
import 'resp.dart';

/// How [RedisQueue] keeps its jobs (`QUEUE_REDIS_ENGINE`).
enum RedisQueueEngine {
  /// Lists and sorted sets, on any Redis or Valkey.
  list,

  /// A stream with a consumer group (Redis 6.2 or Valkey 7.2 and later):
  /// the server tracks the jobs being run (`XPENDING`) and hands those whose
  /// worker died to another (`XAUTOCLAIM`).
  stream,
}

/// `QUEUE_CONNECTION=redis`: jobs in Redis, picked up by workers on every
/// server as soon as they are pushed (`BLPOP`, no polling).
///
/// Keys share the hash tag of their queue (`{default}`), so each script
/// touches one Redis Cluster slot. A job's payload lives in a hash, apart
/// from its attempts, so it stays byte for byte what [JobPayload.encode]
/// wrote (Lua never rewrites it). The namespace (`daravel:`) keeps these
/// queues apart from Laravel's `queues:`, whose workers cannot run Daravel
/// jobs.
///
/// | Key ([RedisQueueEngine.list]) | Holds |
/// | :-- | :-- |
/// | `<ns>:queue:{q}` | ids of jobs ready to run (list) |
/// | `<ns>:queue:{q}:delayed` | ids by the time they become ready (zset) |
/// | `<ns>:queue:{q}:reserved` | ids being run, by when they expire (zset) |
/// | `<ns>:queue:{q}:notify` | tokens that wake waiting workers (list) |
/// | `<ns>:queue:{q}:job:<id>` | `payload`, `attempts`, `reservation`, `available_at` (hash) |
///
/// [RedisQueueEngine.stream] keeps the same under `<ns>:stream:{q}`, a
/// stream of job ids read by the consumer group `daravel`, without the
/// reserved set: a job read and not acknowledged within [retryAfter] (by
/// the server's clock) is claimed again.
///
/// Delivery is at least once: a reserved job not deleted within
/// [retryAfter] runs again, as with the database queue.
///
/// A worker has a job while the hash holds both its `attempts` and its
/// `reservation`. A job has its uuid as its id, so one that `queue:retry`
/// queues again is under the same key, and its attempts start anew: they
/// alone took the reservation of a worker that had lost the job before for
/// the one of a worker that has it now. The workers up to 1.32 know the
/// attempts only: they raise them and leave `reservation` as it is, so both
/// are compared.
final class RedisQueue
    implements
        WakeableQueueDriver,
        ExtendingQueueDriver,
        BrowsableQueueDriver,
        ReservationReclaimableQueueDriver,
        ReservationQueueDriver,
        ClearedLocksQueueDriver,
        NonDatabaseQueueDriver {
  /// A queue in Redis, as Laravel's `redis` queue driver.
  RedisQueue(
    this.client, {
    this.prefix = '',
    this.namespace = 'daravel',
    this.retryAfter = const Duration(seconds: 90),
    this.engine = RedisQueueEngine.list,
    this.logger,
  });

  @override
  Future<void> Function(JobPayload payload)? onCleared;

  /// Where an unexpected error of the blocking wait is told (at most once a
  /// second); none when null.
  final Logger? logger;

  /// When an unexpected wait error was last logged (wall clock).
  DateTime? _waitErrorLogged;

  /// The Redis connection.
  final RedisClient client;

  /// The key prefix.
  final String prefix;

  /// The queue namespace, shared with Laravel when equal.
  final String namespace;

  /// How long a reserved job may run before another worker takes it.
  @override
  final Duration retryAfter;

  /// Lists (Laravel's layout) or streams.
  final RedisQueueEngine engine;

  bool get _stream => engine == RedisQueueEngine.stream;

  /// The consumer group (and consumer) of [RedisQueueEngine.stream].
  static const String _group = 'daravel';

  @override
  String get name => 'redis';

  @override
  StateScope get scope => StateScope.cluster;

  static int get _now => Clock.now().toUtc().millisecondsSinceEpoch;

  String _list(String queue) =>
      '$prefix$namespace:${_stream ? 'stream' : 'queue'}:{$queue}';
  String _delayed(String queue) => '${_list(queue)}:delayed';
  String _reserved(String queue) => '${_list(queue)}:reserved';
  String _notify(String queue) => '${_list(queue)}:notify';
  String _jobPrefix(String queue) => '${_list(queue)}:job:';

  /// Queues a job, unless its id is in the queue already. Written over, its
  /// `attempts` would start again under the worker that has it, and a second
  /// worker would hold the same reservation. A hash whose id is nowhere (the
  /// list was evicted) is written anew, without the reservation it had.
  ///
  /// A delayed job that is due before the others wakes a worker too: it waits
  /// until the first of them is due, and has to look again.
  ///
  /// 0 when it waits for its first attempt: a retry pushed it and died before
  /// it deleted the record. -1 when it was attempted: whoever recorded its
  /// failure may be about to remove it, so it does not count as queued.
  ///
  /// ARGV 5 is there on the stream engine only, as ARGV 4 of [_delete]: every
  /// argument costs Redis more than comparing it does.
  static final RedisScript _push = RedisScript('''
if redis.call('EXISTS', KEYS[4]) == 1 then
  local queued = redis.call('ZSCORE', KEYS[2], ARGV[1])
  if not queued and ARGV[5] then
    local entry = redis.call('HGET', KEYS[4], 'entry')
    queued = entry and #redis.call('XRANGE', KEYS[1], entry, entry) > 0
  elseif not queued then
    queued = redis.call('ZSCORE', KEYS[5], ARGV[1])
    if not queued and redis.call('LREM', KEYS[1], 0, ARGV[1]) > 0 then
      queued = redis.call('RPUSH', KEYS[1], ARGV[1])
    end
  end
  if queued then
    return redis.call('HGET', KEYS[4], 'attempts') == '0' and 0 or -1
  end
  redis.call('DEL', KEYS[4])
end
redis.call('HSET', KEYS[4], 'payload', ARGV[2], 'attempts', '0', 'available_at', ARGV[4])
if tonumber(ARGV[4]) > tonumber(ARGV[3]) then
  redis.call('ZADD', KEYS[2], ARGV[4], ARGV[1])
  if redis.call('ZRANGE', KEYS[2], '0', '0')[1] == ARGV[1] then
    redis.call('RPUSH', KEYS[3], '1')
    redis.call('LTRIM', KEYS[3], '-100', '-1')
  end
else
  if ARGV[5] then
    redis.call('HSET', KEYS[4], 'entry', redis.call('XADD', KEYS[1], '*', 'id', ARGV[1]))
  else
    redis.call('RPUSH', KEYS[1], ARGV[1])
  end
  redis.call('RPUSH', KEYS[3], '1')
  redis.call('LTRIM', KEYS[3], '-100', '-1')
end
return 1''');

  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) async {
    final id = payload.uuid;
    final now = _now;
    final pushed = await client.eval(
      _push,
      keys: [
        _list(queue),
        _delayed(queue),
        _notify(queue),
        '${_jobPrefix(queue)}$id',
        _reserved(queue),
      ],
      args: [
        id,
        payload.encode(),
        now,
        now + (delay?.inMilliseconds ?? 0),
        if (_stream) engine.name,
      ],
    );
    if (pushed == -1) {
      throw JobStillQueuedException(id, queue);
    }
    return id;
  }

  /// Takes the delayed jobs that are due, up to 100, off their set: `due`.
  /// Whoever waited for the first of them may be the only worker that knew of
  /// it, and is at work once it has a job: `words` is how many others have to
  /// look, one for each job that is due and one for the next deadline. Two are
  /// read at first, which says in one command whether there is a next one.
  static const String _due = '''
local due = {}
local first = redis.call('ZRANGE', KEYS[2], '0', '1', 'WITHSCORES')
local words = #first > 0 and 1 or 0
if words == 1 and tonumber(first[2]) <= tonumber(ARGV[1]) then
  if #first == 2 then
    due, words = {first[1]}, 0
  elseif tonumber(first[4]) > tonumber(ARGV[1]) then
    due = {first[1]}
  else
    due = redis.call('ZRANGEBYSCORE', KEYS[2], '-inf', ARGV[1], 'LIMIT', '0', '100')
  end
  redis.call('ZREM', KEYS[2], unpack(due))
  words = words + #due
end''';

  /// Tells `words` waiting workers to look, at the list [notify]. The tokens
  /// that nobody waits for stay under 200.
  static String _tell(String notify) =>
      '''
if words > 0 then
  local tokens = {}
  for i = 1, math.min(words, 100) do
    tokens[i] = '1'
  end
  if redis.call('RPUSH', $notify, unpack(tokens)) >= 200 then
    redis.call('LTRIM', $notify, '-100', '-1')
  end
end''';

  /// Moves due delayed jobs and expired reservations to the list, then
  /// reserves the first job, and has others look for the rest ([_due]).
  static final RedisScript _pop = RedisScript('''
$_due
if due[1] then
  redis.call('RPUSH', KEYS[1], unpack(due))
end
local expired = redis.call('ZRANGEBYSCORE', KEYS[3], '-inf', ARGV[1], 'LIMIT', '0', '100')
if expired[1] then
  redis.call('ZREM', KEYS[3], unpack(expired))
  redis.call('RPUSH', KEYS[1], unpack(expired))
  words = words + #expired
end
local id = redis.call('LPOP', KEYS[1])
while id do
  local job = ARGV[3] .. id
  local stored = redis.call('HMGET', job, 'payload', 'attempts')
  if stored[1] or redis.call('EXISTS', job) == 1 then
    local attempts = tonumber(stored[2] or 0) + 1
    redis.call('HSET', job, 'attempts', attempts, 'reservation', ARGV[4])
    redis.call('ZADD', KEYS[3], ARGV[1] + ARGV[2], id)
    if id == due[1] or id == expired[1] then
      words = words - 1
    end
    ${_tell('KEYS[4]')}
    return {id, stored[1], attempts}
  end
  id = redis.call('LPOP', KEYS[1])
end
return false''');

  /// Moves due delayed jobs to the stream, then claims a job whose
  /// reservation expired or reads a new one, and records its entry. Others look
  /// for the rest ([_due]), and for the next expired one.
  ///
  /// `XPENDING` with `IDLE` looks at every job that runs until it finds one. It
  /// does while no more than 500 run; `XAUTOCLAIM` looks at ten in a call, and
  /// of more jobs a pop looks at 40, beginning where the last pop stopped
  /// (KEYS 4). So one that expired is found behind any number that run, and a
  /// pop costs no more however many those are.
  static final RedisScript _streamPop = RedisScript('''
redis.pcall('XGROUP', 'CREATE', KEYS[1], '$_group', '0', 'MKSTREAM')
$_due
for _, id in ipairs(due) do
  local added = redis.call('XADD', KEYS[1], '*', 'id', id)
  if redis.call('EXISTS', ARGV[3] .. id) == 1 then
    redis.call('HSET', ARGV[3] .. id, 'entry', added)
  end
end
local function claim()
  local running = redis.call('XPENDING', KEYS[1], '$_group')[1]
  if running == 0 then
    return false
  elseif running <= 500 then
    local first = redis.call('XPENDING', KEYS[1], '$_group', 'IDLE', ARGV[2], '-', '+', '1')[1]
    return first and redis.call('XAUTOCLAIM', KEYS[1], '$_group', '$_group', ARGV[2], first[1], 'COUNT', '1')[2][1]
  end
  local from, entry = redis.call('GET', KEYS[4]) or '0-0', nil
  for _ = 1, 4 do
    local claimed = redis.call('XAUTOCLAIM', KEYS[1], '$_group', '$_group', ARGV[2], from, 'COUNT', '1')
    from, entry = claimed[1], claimed[2][1]
    if entry or from == '0-0' then
      break
    end
  end
  redis.call('SET', KEYS[4], from, 'EX', '3600')
  return entry
end
local expired = true
for _ = 1, 100 do
  expired = expired and claim()
  local entry = expired
  if not entry then
    local read = redis.call('XREADGROUP', 'GROUP', '$_group', '$_group', 'COUNT', '1', 'STREAMS', KEYS[1], '>')
    if read then
      entry = read[1][2][1]
    end
  end
  if not entry then
    return false
  end
  local job = entry[2] and (ARGV[3] .. entry[2][2])
  local stored = job and redis.call('HMGET', job, 'payload', 'attempts')
  if stored and (stored[1] or redis.call('EXISTS', job) == 1) then
    local attempts = tonumber(stored[2] or 0) + 1
    redis.call('HSET', job, 'attempts', attempts, 'reservation', ARGV[4], 'entry', entry[1])
    if expired then
      words = words + 1
    elseif entry[2][2] == due[1] then
      words = words - 1
    end
    ${_tell('KEYS[3]')}
    return {entry[2][2], stored[1], attempts}
  end
  redis.call('XACK', KEYS[1], '$_group', entry[1])
  redis.call('XDEL', KEYS[1], entry[1])
end
return false''');

  /// What sets the reservations of this isolate apart from all others.
  static final String _isolate = () {
    final random = Random.secure();
    return [
      for (var i = 0; i < 2; i++) random.nextInt(1 << 32).toRadixString(36),
    ].join();
  }();
  static int _reservations = 0;

  @override
  Future<QueuedJob?> pop(String queue) async {
    final now = _now;
    final reservation = '$_isolate-${_reservations++}';
    final reply = _stream
        ? await client.eval(
            _streamPop,
            keys: [
              _list(queue),
              _delayed(queue),
              _notify(queue),
              '${_list(queue)}:claim',
            ],
            args: [
              now,
              retryAfter.inMilliseconds,
              _jobPrefix(queue),
              reservation,
            ],
          )
        : await client.eval(
            _pop,
            keys: [
              _list(queue),
              _delayed(queue),
              _reserved(queue),
              _notify(queue),
            ],
            args: [
              now,
              retryAfter.inMilliseconds,
              _jobPrefix(queue),
              reservation,
            ],
          );
    if (reply is! List || reply.length < 3) {
      return null;
    }
    final id = reply[0]! as String;
    final attempts = reply[2]! as int;
    // A hash without its payload (one a release made for a job already
    // deleted, before 1.28.0) reads as false.
    final raw = reply[1] is String ? reply[1]! as String : '';
    final JobPayload payload;
    try {
      payload = JobPayload.decode(raw);
    } on Object catch (error) {
      // A payload that does not decode would stay reserved and be popped
      // again after every retry_after, for ever. The worker records it in
      // failed_jobs and then removes it, as with the database queue; when
      // the record fails, it stays and is tried again.
      throw CorruptPayloadException(
        id: id,
        queue: queue,
        raw: raw,
        cause: error,
        remove: () => _remove(queue, id, attempts, reservation),
      );
    }
    // List engine: the reservation's score is s = now + R (R =
    // retryAfter in ms), and a pop at m moves it back only once s <= m
    // (ZRANGEBYSCORE -inf m), that is m >= now + R: never before, on the
    // clock of the process that pops next. Stream engine: XAUTOCLAIM takes
    // an entry idle for R ms on the Redis server's clock, counted from its
    // delivery, which is not before now on a server whose clock runs with
    // this process's; a server clock that runs fast or jumps ahead (Docker
    // on WSL 2 was measured jumping 1.45 s) takes it back earlier.
    return QueuedJob(
      id: id,
      queue: queue,
      payload: payload,
      attempts: attempts,
      reservation: reservation,
      raw: raw,
      reservedUntil: DateTime.fromMillisecondsSinceEpoch(
        now + retryAfter.inMilliseconds,
        isUtc: true,
      ),
    );
  }

  /// The head of an `if` for a job that is not the worker's (any more): its
  /// hash at [key] does not hold [attempts], or not [reservation]. An empty
  /// one is that of a [QueuedJob] nobody reserved (`daravel_horizon` makes one
  /// of a waiting job), or of a report without it: the attempts decide.
  static String _mine(String key, String attempts, String reservation) =>
      "local mine = redis.call('HMGET', $key, 'attempts', 'reservation')\n"
      "if mine[1] ~= $attempts or $reservation ~= '' "
      'and mine[2] ~= $reservation then';

  /// Puts a job back, only for the worker that still holds its
  /// reservation: the job's `attempts` and `reservation` must be the
  /// worker's (ARGV 6 and 7, see [_mine]), and the reservation must still be
  /// there (a `:reserved` member, or a pending stream entry: `XACK` says
  /// 1, and the hash's `entry` field goes with it). Otherwise 0 and
  /// nothing changes: no hash made for a job another worker deleted, no
  /// second copy queued, no other worker's reservation taken away.
  static final RedisScript _release = RedisScript('''
${_mine('KEYS[5]', 'ARGV[6]', 'ARGV[7]')}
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
  if redis.call('ZRANGE', KEYS[2], 0, 0)[1] == ARGV[1] then
    redis.call('RPUSH', KEYS[4], 1)
    redis.call('LTRIM', KEYS[4], -100, -1)
  end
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

  @override
  Future<void> release(QueuedJob job, Duration delay) async {
    final now = _now;
    final done = await client.eval(
      _release,
      keys: [
        _list(job.queue),
        _delayed(job.queue),
        _reserved(job.queue),
        _notify(job.queue),
        '${_jobPrefix(job.queue)}${job.id}',
      ],
      args: [
        job.id,
        now + delay.inMilliseconds,
        now,
        engine.name,
        _group,
        '${job.attempts}',
        job.reservation ?? '',
      ],
    );
    if (done != 1) {
      _notOwner(job, 'release');
    }
  }

  /// The jobs [_notOwner] warned about, newest last, so each is told once.
  final List<String> _warned = <String>[];

  /// Warns, once per job, that a worker acted on a job it no longer held:
  /// it ran past `retry_after` and another worker took it. The guard
  /// prevents the damage (a deleted or doubled job); the job still ran
  /// twice, which a longer `retry_after` (above the longest job, as in
  /// Laravel) prevents.
  void _notOwner(QueuedJob job, String action) {
    final key = '${job.queue}:${job.id}';
    if (_warned.contains(key)) {
      return;
    }
    _warned.add(key);
    if (_warned.length > 1000) {
      _warned.removeAt(0);
    }
    logger?.warning(
      'Job ${job.id} on queue [${job.queue}] ran past retry_after: another '
      'worker took it, so its $action did nothing. Raise retry_after above '
      'the longest job.',
    );
  }

  /// Extends a reservation that is still the worker's own ([_mine]): the
  /// reserved score, or the
  /// stream entry's idle time (`XCLAIM ... JUSTID`, which leaves the
  /// delivery count alone). Returns 1 when the job is reserved until then, 0
  /// when it is no longer the worker's: a job taken back to the list or an
  /// entry no longer pending.
  static final RedisScript _touch = RedisScript('''
${_mine('KEYS[2]', 'ARGV[3]', 'ARGV[6]')}
  return 0
end
if ARGV[4] == 'stream' then
  local entry = redis.call('HGET', KEYS[2], 'entry')
  if not entry then
    return 0
  end
  return #redis.call('XCLAIM', KEYS[1], ARGV[5], ARGV[5], 0, entry, 'JUSTID')
end
if not redis.call('ZSCORE', KEYS[3], ARGV[2]) then
  return 0
end
redis.call('ZADD', KEYS[3], ARGV[1], ARGV[2])
return 1''');

  @override
  Future<void> touch(QueuedJob job) => extend(job);

  /// [touch], and the new reservation's end: now plus [retryAfter] to the
  /// millisecond (the list engine's score; the stream engine resets the
  /// entry's idle time on the Redis server's clock, as for a pop).
  @override
  Future<DateTime?> extend(QueuedJob job) async {
    final until = _now + retryAfter.inMilliseconds;
    final done = await client.eval(
      _touch,
      keys: [
        _list(job.queue),
        '${_jobPrefix(job.queue)}${job.id}',
        _reserved(job.queue),
      ],
      args: [
        until,
        job.id,
        '${job.attempts}',
        engine.name,
        _group,
        job.reservation ?? '',
      ],
    );
    return done == 1
        ? DateTime.fromMillisecondsSinceEpoch(until, isUtc: true)
        : null;
  }

  /// Deletes a job, only for the worker that still holds it ([_mine], ARGV 2
  /// and 3), in one step: wherever its id is, and the hash.
  /// 0 when another worker holds it now.
  ///
  /// A reserved job (the common case) leaves the reserved set (list) or its
  /// stream entry; a job that waits (one `daravel_horizon` quarantines
  /// after a reclaim) leaves the delayed set, or the list (`LREM`, a scan of
  /// the list, only for such a job), or its stream entry (`XDEL`, read or
  /// not: every `XADD` records the entry in the hash). Before, a waiting
  /// job's id stayed in the list or stream, counted by `size` until a pop
  /// skipped it.
  static final RedisScript _delete = RedisScript('''
${_mine('KEYS[2]', 'ARGV[2]', 'ARGV[3]')}
  return 0
end
if redis.call('ZREM', KEYS[4], ARGV[1]) == 0 then
  if ARGV[4] then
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

  @override
  Future<void> delete(QueuedJob job) async {
    await deleteOwned(job);
  }

  @override
  Future<bool> deleteOwned(QueuedJob job) async {
    final removed = await _remove(
      job.queue,
      '${job.id}',
      job.attempts,
      job.reservation,
    );
    if (!removed) {
      _notOwner(job, 'delete');
    }
    return removed;
  }

  /// Whether the job's hash still holds [job]'s `attempts` and its
  /// `reservation`.
  @override
  Future<bool> owns(QueuedJob job) async {
    final held = await client.command([
      'HMGET',
      '${_jobPrefix(job.queue)}${job.id}',
      'attempts',
      'reservation',
    ]);
    return held is List &&
        held[0] == '${job.attempts}' &&
        (job.reservation == null || held[1] == job.reservation);
  }

  static final RedisScript _state = RedisScript('''
local job = redis.call('HMGET', KEYS[2], 'attempts', 'reservation')
local attempts = tonumber(job[1] or -1)
if attempts < tonumber(ARGV[2]) then
  return 'gone'
elseif attempts > tonumber(ARGV[2]) or ARGV[5] ~= '' and job[2] ~= ARGV[5] then
  return 'lost'
end
local held
if ARGV[3] == 'stream' then
  local entry = redis.call('HGET', KEYS[2], 'entry')
  -- An error, which has no length, when the stream itself is gone.
  held = entry and #redis.pcall('XPENDING', KEYS[1], ARGV[4], entry, entry, 1) > 0
else
  held = redis.call('ZSCORE', KEYS[3], ARGV[1])
end
return held and 'held' or 'ended'
''');

  @override
  Future<ReservationState> reservationOf(QueuedJob job) async {
    final state = await client.eval(
      _state,
      keys: [
        _list(job.queue),
        '${_jobPrefix(job.queue)}${job.id}',
        _reserved(job.queue),
      ],
      args: [
        job.id,
        '${job.attempts}',
        engine.name,
        _group,
        job.reservation ?? '',
      ],
    );
    return ReservationState.values.byName(state! as String);
  }

  /// Removes job [id] reserved with [attempts] as [reservation]; whether it
  /// was.
  Future<bool> _remove(
    String queue,
    String id,
    int attempts,
    String? reservation,
  ) async =>
      await client.eval(
        _delete,
        keys: [
          _list(queue),
          '${_jobPrefix(queue)}$id',
          _reserved(queue),
          _delayed(queue),
        ],
        args: [id, '$attempts', reservation ?? '', if (_stream) _group],
      ) ==
      1;

  @override
  Future<int> size(String queue) async {
    if (_stream) {
      // Entries stay in the stream until deleted: ready and running jobs.
      final (entries, delayed) = await (
        client.command(['XLEN', _list(queue)]),
        client.command(['ZCARD', _delayed(queue)]),
      ).wait;
      return (entries! as int) + (delayed! as int);
    }
    final (ready, delayed, reserved) = await (
      client.command(['LLEN', _list(queue)]),
      client.command(['ZCARD', _delayed(queue)]),
      client.command(['ZCARD', _reserved(queue)]),
    ).wait;
    return (ready! as int) + (delayed! as int) + (reserved! as int);
  }

  /// The first entry the group has not read yet, and its job's
  /// `available_at`.
  static final RedisScript _streamOldest = RedisScript('''
local last = '0-0'
local groups = redis.pcall('XINFO', 'GROUPS', KEYS[1])
if type(groups) == 'table' and not groups.err then
  for _, group in ipairs(groups) do
    local fields = {}
    for i = 1, #group, 2 do
      fields[group[i]] = group[i + 1]
    end
    if fields['name'] == ARGV[1] then
      last = fields['last-delivered-id']
    end
  end
end
local next
if last == '0-0' then
  next = redis.pcall('XRANGE', KEYS[1], '-', '+', 'COUNT', 1)
else
  next = redis.pcall('XRANGE', KEYS[1], '(' .. last, '+', 'COUNT', 1)
end
if type(next) ~= 'table' or next.err or not next[1] or not next[1][2] then
  return false
end
return redis.call('HGET', ARGV[2] .. next[1][2][2], 'available_at')''');

  @override
  Future<Duration?> oldestWait(String queue) async {
    Object? available;
    if (_stream) {
      available = await client.eval(
        _streamOldest,
        keys: [_list(queue)],
        args: [_group, _jobPrefix(queue)],
      );
    } else {
      final id = await client.command(['LINDEX', _list(queue), 0]);
      if (id is! String) {
        return null;
      }
      available = await client.command([
        'HGET',
        '${_jobPrefix(queue)}$id',
        'available_at',
      ]);
    }
    final since = available is String ? int.tryParse(available) : null;
    return since == null ? null : Duration(milliseconds: max(0, _now - since));
  }

  /// How many jobs one script of [clear] deletes. It holds up the server for
  /// everybody while it runs, and the client waits only so long for it.
  static const int _clearRound = 1000;

  /// How many bytes of payloads one script of [clear] reads, and one payload
  /// more at most. They are its answer when the jobs are unique, and jobs
  /// whose answer the client could not take are gone with their locks held.
  static const int _clearBytes = 1 << 20;

  /// Deletes up to `ARGV[3]` jobs, and what is left of the queue with the
  /// last of them. Those that wait come last: that many may be pushed between
  /// two rounds, and the delayed ones would never have their turn.
  ///
  /// It answers with the number deleted, whether there may be more (1), and,
  /// with `ARGV[4]`, the time now, the payloads of those that may name the
  /// owner of a unique lock and that no worker has: not reserved, or for
  /// longer than [retryAfter] (`ARGV[5]`).
  ///
  /// It reads all that it needs, then takes the ids out of the queue, and
  /// deletes the jobs last: a command that the server refuses (an ACL) ends
  /// it while they are whole.
  ///
  /// What it could not find out counts against giving a lock back: a job that
  /// `XPENDING` does not answer for (an ACL without it, say), and one whose
  /// key is no hash. Such a lock lives until its time is up, a year by
  /// default, and its id is skipped until then; that is the safe side, since
  /// a lock given back too early lets the job run twice at once.
  static final RedisScript _clear = RedisScript('''
local take = tonumber(ARGV[3])
local held, jobs, answer = {}, {}, {0, 0}
if ARGV[4] and ARGV[2] ~= 'stream' then
  for _, id in ipairs(redis.call('ZRANGEBYSCORE', KEYS[3], '(' .. ARGV[4], '+inf', 'LIMIT', 0, take)) do
    held[id] = true
  end
end
for from = 2, 3 do
  if #jobs < take then
    for _, id in ipairs(redis.call('ZRANGE', KEYS[from], 0, take - #jobs - 1)) do
      table.insert(jobs, {id, from})
    end
  end
end
local room = take - #jobs
if room > 0 and ARGV[2] == 'stream' then
  for _, entry in ipairs(redis.call('XRANGE', KEYS[1], '-', '+', 'COUNT', room)) do
    table.insert(jobs, {entry[2][2], 1, entry[1]})
  end
elseif room > 0 then
  for _, id in ipairs(redis.call('LRANGE', KEYS[1], 0, room - 1)) do
    table.insert(jobs, {id, 1})
  end
end
local function has_worker(id, entry)
  if not entry then
    return held[id]
  end
  local pending = redis.pcall('XPENDING', KEYS[1], '$_group', entry, entry, 1)
  if pending.err then
    return not string.find(pending.err, 'NOGROUP', 1, true)
  end
  return pending[1] and pending[1][3] < tonumber(ARGV[5])
end
local gone, bytes = {0, 0, 0}, 0
for _, job in ipairs(jobs) do
  local id, from, entry = job[1], job[2], job[3]
  if ARGV[4] and not has_worker(id, entry) then
    local payload = redis.pcall('HGET', ARGV[1] .. id, 'payload')
    if type(payload) == 'string' then
      bytes = bytes + #payload
      if string.find(payload, '"uniqueOwner"', 1, true) then
        table.insert(answer, payload)
      end
    elseif payload and not string.find(payload.err, 'WRONGTYPE', 1, true) then
      return payload
    end
  end
  gone[from] = gone[from] + 1
  answer[1] = answer[1] + 1
  if bytes >= $_clearBytes then
    break
  end
end
-- A server does not take back what a script did before a command that it
-- refuses: these take nothing, and ask whether those below may. No job has
-- an empty id.
redis.call('DEL', ARGV[1])
if ARGV[2] == 'stream' then
  redis.call('XDEL', KEYS[1], '0-0')
else
  redis.call('LTRIM', KEYS[1], 0, -1)
end
for from = 2, 3 do
  if gone[from] > 0 then
    redis.call('ZREMRANGEBYRANK', KEYS[from], 0, gone[from] - 1)
  end
end
if gone[1] > 0 and ARGV[2] ~= 'stream' then
  redis.call('LTRIM', KEYS[1], gone[1], -1)
end
for i = 1, answer[1] do
  if jobs[i][3] then
    redis.call('XDEL', KEYS[1], jobs[i][3])
  end
  redis.call('DEL', ARGV[1] .. jobs[i][1])
end
if #jobs == take or answer[1] < #jobs then
  answer[2] = 1
else
  redis.call('DEL', KEYS[1], KEYS[2], KEYS[3], KEYS[4])
end
return answer''');

  /// Goes on until the queue is empty, as Laravel's is after its one script.
  /// Whoever pushes faster than this deletes would keep it going for ever:
  /// it ends too when more are gone than there were and the queue has not
  /// become shorter by that.
  @override
  Future<int> clear(String queue) async {
    var before = await size(queue);
    var cleared = 0;
    var since = 0; // Deleted since `before` was asked.
    while (true) {
      final onCleared = this.onCleared;
      final answer =
          (await client.eval(
                _clear,
                keys: [
                  _list(queue),
                  _delayed(queue),
                  _reserved(queue),
                  _notify(queue),
                ],
                args: [
                  _jobPrefix(queue),
                  engine.name,
                  _clearRound,
                  if (onCleared != null) ...[_now, retryAfter.inMilliseconds],
                ],
              ))!
              as List<Object?>;
      final round = answer.first! as int;
      if (onCleared != null) {
        for (final raw in answer.skip(2)) {
          await _giveBackLock(raw! as String, onCleared);
        }
      }
      cleared += round;
      since += round;
      if (answer[1] == 0) {
        return cleared;
      }
      if (since > before) {
        final left = await size(queue);
        if (left >= before) {
          return cleared;
        }
        before = left;
        since = 0;
      }
    }
  }

  static Future<void> _giveBackLock(
    String raw,
    Future<void> Function(JobPayload payload) onCleared,
  ) async {
    final JobPayload payload;
    try {
      payload = JobPayload.decode(raw);
    } on Object {
      return; // Another release's.
    }
    if (payload.uniqueKey != null && payload.uniqueOwner != null) {
      await onCleared(payload);
    }
  }

  // -------------------------------------------------------------------
  // Browsing and reclaiming (daravel_horizon).

  /// The jobs of a page of ids: `{id, payload, attempts, available_at}`
  /// for each id whose hash still exists. `ARGV[1]`/`ARGV[2]` bound the
  /// page; `ARGV[3]` is the job hash prefix; `ARGV[4]` picks the source:
  /// `list` (ready ids of the list engine), `zset` (the delayed set) or
  /// `stream` (entries the consumer group has not read yet).
  static final RedisScript _browse = RedisScript('''
local first, last = tonumber(ARGV[1]), tonumber(ARGV[2])
local ids = {}
if ARGV[4] == 'list' then
  ids = redis.call('LRANGE', KEYS[1], first, last)
elseif ARGV[4] == 'zset' then
  ids = redis.call('ZRANGE', KEYS[1], first, last)
else
  local after = '-'
  local groups = redis.pcall('XINFO', 'GROUPS', KEYS[1])
  if type(groups) == 'table' and not groups.err then
    for _, group in ipairs(groups) do
      local fields = {}
      for i = 1, #group, 2 do
        fields[group[i]] = group[i + 1]
      end
      if fields['name'] == ARGV[5] and fields['last-delivered-id'] ~= '0-0' then
        after = '(' .. fields['last-delivered-id']
      end
    end
  end
  local entries = redis.pcall('XRANGE', KEYS[1], after, '+', 'COUNT', last + 1)
  if type(entries) == 'table' and not entries.err then
    for i = first + 1, #entries do
      if entries[i][2] then
        table.insert(ids, entries[i][2][2])
      end
    end
  end
end
local out = {}
for _, id in ipairs(ids) do
  local job = redis.call('HMGET', ARGV[3] .. id, 'payload', 'attempts', 'available_at')
  if job[1] then
    table.insert(out, {id, job[1], job[2] or '0', job[3] or '0'})
  end
end
return out''');

  /// Ready jobs: the list in pop order, or the stream entries the group
  /// has not read yet. Due delayed jobs and expired reservations are moved
  /// to the list by the next pop, so they show under [delayed] until then.
  @override
  Future<List<QueuedJobView>> pending(
    String queue, {
    int limit = 50,
    int offset = 0,
  }) => _views(queue, _list(queue), _stream ? 'stream' : 'list', limit, offset);

  /// Delayed jobs, by the time they become ready.
  @override
  Future<List<QueuedJobView>> delayed(
    String queue, {
    int limit = 50,
    int offset = 0,
  }) => _views(queue, _delayed(queue), 'zset', limit, offset);

  Future<List<QueuedJobView>> _views(
    String queue,
    String key,
    String source,
    int limit,
    int offset,
  ) async {
    final skip = max(0, offset);
    if (limit <= 0) {
      return const [];
    }
    final reply = await client.eval(
      _browse,
      keys: [key],
      args: [skip, skip + limit - 1, _jobPrefix(queue), source, _group],
    );
    return [
      for (final row in reply is List ? reply : const <Object?>[])
        if (row case [
          final String id,
          final String payload,
          final Object? attempts,
          final Object? available,
        ])
          QueuedJobView.fromStored(
            id: id,
            queue: queue,
            payload: payload,
            attempts: int.tryParse('$attempts') ?? 0,
            availableAt: DateTime.fromMillisecondsSinceEpoch(
              int.tryParse('$available') ?? 0,
              isUtc: true,
            ),
          ),
    ];
  }

  /// Hands a reserved job back: on the list engine it leaves the reserved
  /// set for the end of the list; on the stream engine its pending entry is
  /// acknowledged and the id added again (as [release] does, without
  /// `XCLAIM`). `attempts` and `available_at` are left alone; waiting
  /// workers are woken. With ARGV 4 (not empty), only while the job's
  /// `attempts` are those and its `reservation` is ARGV 5 ([_mine]): a job
  /// another worker reserved since is left to that worker
  /// ([reclaimReservation]).
  static final RedisScript _reclaim = RedisScript('''
if ARGV[4] ~= '' then
  ${_mine('KEYS[4]', 'ARGV[4]', 'ARGV[5]')}
    return 0
  end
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

  @override
  Future<bool> reclaim(String queue, Object jobId) =>
      _reclaimJob(queue, jobId, '', null);

  /// [reclaim], only while the job's hash holds [attempts] and, when it is
  /// given, [reservation]: a job another worker reserved since is left to it.
  /// The check and the hand-back are one script.
  @override
  Future<bool> reclaimReservation(
    String queue,
    Object jobId, {
    required int attempts,
    String? reservation,
  }) => _reclaimJob(queue, jobId, '$attempts', reservation);

  Future<bool> _reclaimJob(
    String queue,
    Object jobId,
    String attempts,
    String? reservation,
  ) async =>
      await client.eval(
        _reclaim,
        keys: [
          _list(queue),
          _reserved(queue),
          _notify(queue),
          '${_jobPrefix(queue)}$jobId',
        ],
        args: ['$jobId', engine.name, _group, attempts, reservation ?? ''],
      ) ==
      1;

  // -------------------------------------------------------------------
  // Waking idle workers.

  /// One blocking connection per hash slot of the queues' notify lists
  /// (one on a single server), and the `BLPOP` each one is waiting in.
  final Map<int?, RedisConnection> _blocking = {};
  final Map<int?, Future<void>> _waiting = {};

  /// How many calls of [waitForWork] wait for a token, by slot.
  final Map<int?, int> _waiters = {};

  /// The ends of those calls and of the pauses after an error, which
  /// [stopWaiting] brings about: a timer that is left would keep the process
  /// alive.
  final Set<Completer<void>> _untilOver = {};

  /// Counts [stopWaiting]: a connection that was being opened is not used.
  int _stops = 0;

  /// `BLPOP` on the queues' notify lists, on connections of their own, for
  /// [maxWait] at most and no longer than until the next delayed job is
  /// due, so that one runs on time. In a cluster, queues whose lists live
  /// on different slots wait in one `BLPOP` per slot, together.
  @override
  Future<void> waitForWork(List<String> queues, Duration maxWait) async {
    final over = Completer<void>();
    _untilOver.add(over);
    try {
      await _wait(queues, maxWait, over);
    } finally {
      _untilOver.remove(over);
    }
  }

  Future<void> _wait(
    List<String> queues,
    Duration maxWait,
    Completer<void> over,
  ) async {
    var wait = maxWait;
    final now = _now;
    for (final queue in queues) {
      // A server that is slow to answer holds no worker that stops.
      final next = await Future.any<Object?>([
        client.command(['ZRANGE', _delayed(queue), 0, 0, 'WITHSCORES']),
        over.future,
      ]);
      if (over.isCompleted) {
        return;
      }
      if (next case [_, final String score]) {
        final due = Duration(
          milliseconds: max(0, (double.tryParse(score) ?? 0).toInt() - now),
        );
        wait = due < wait ? due : wait;
      }
    }
    if (wait <= Duration.zero) {
      return;
    }
    final groups = <int?, List<String>>{};
    for (final queue in queues) {
      final key = _notify(queue);
      groups.putIfAbsent(client.slot(key), () => []).add(key);
    }
    for (final slot in groups.keys) {
      _waiters[slot] = (_waiters[slot] ?? 0) + 1;
    }
    final timer = Timer(wait, () {
      if (!over.isCompleted) over.complete();
    });
    try {
      await Future.any([
        for (final MapEntry(key: slot, value: keys) in groups.entries)
          _waiting.putIfAbsent(slot, () => _block(slot, keys, wait)),
        over.future,
      ]);
    } finally {
      timer.cancel();
      for (final slot in groups.keys) {
        _waiters[slot] = _waiters[slot]! - 1;
      }
    }
  }

  Future<void> _block(int? slot, List<String> keys, Duration wait) async {
    final stops = _stops;
    try {
      final blocking =
          _blocking[slot] ?? await client.dedicated(key: keys.first);
      if (stops != _stops) {
        return await blocking.close();
      }
      _blocking[slot] = blocking;
      final token = await blocking.send([
        'BLPOP',
        ...keys,
        // Seconds, with decimals (Redis 6+); never 0, which blocks forever.
        max(0.01, wait.inMilliseconds / 1000).toStringAsFixed(3),
      ], timeout: wait + const Duration(seconds: 5));
      if (token case [final String key, _] when _waiters[slot] == 0) {
        // It outlasted the worker's own wait. That one has a job, or looks at
        // the queue: the word goes back, for whoever waits next.
        unawaited(
          client.command(['RPUSH', key, '1']).catchError((Object _) => null),
        );
      }
    } on RedisConnectionException {
      // Stopped, or the connection dropped: open another next time.
      _blocking.remove(slot);
    } on Object catch (error) {
      // A slot moved (MOVED), the server refused, or anything else: another
      // connection next time, after a pause so a lasting error does not
      // spin. Never rethrown: this wait is shared by the workers waiting on
      // the slot, each in a zone of its own, which an error would not reach.
      if (error is! RedisCommandException) {
        final now = DateTime.now();
        final last = _waitErrorLogged;
        if (last == null ||
            now.difference(last) >= const Duration(seconds: 1)) {
          _waitErrorLogged = now;
          logger?.warning(
            'Redis queue wait failed (${error.runtimeType}); waiting with a '
            'new connection next time.',
          );
        }
      }
      try {
        await _blocking.remove(slot)?.close();
      } on Object {
        // Closing a broken connection: nothing more to do.
      }
      if (stops == _stops) {
        await _pause(
          wait < const Duration(seconds: 1) ? wait : const Duration(seconds: 1),
        );
      }
    } finally {
      unawaited(_waiting.remove(slot)); // this very wait, done
    }
  }

  /// Waits for [duration], or until [stopWaiting].
  Future<void> _pause(Duration duration) async {
    final over = Completer<void>();
    _untilOver.add(over);
    final timer = Timer(duration, () {
      if (!over.isCompleted) over.complete();
    });
    await over.future;
    timer.cancel();
    _untilOver.remove(over);
  }

  @override
  Future<void> stopWaiting() async {
    _stops++;
    for (final over in _untilOver) {
      if (!over.isCompleted) over.complete();
    }
    final blocking = [..._blocking.values];
    _blocking.clear();
    for (final connection in blocking) {
      await connection.close();
    }
  }
}
