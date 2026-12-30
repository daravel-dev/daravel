import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';

import 'client.dart';
import 'resp.dart';

/// Channel state shared by every broadcasting server through Redis
/// (`REVERB_SCALING_DRIVER=redis`), with the same results as the
/// database's: presence members, `member_added` once per user across the
/// servers, the channels API and cache channels.
///
/// A channel's connections are a hash (socket → server, user, join order);
/// each server keeps a heartbeat key alive ([beat]), and the connections of
/// a server whose key expired (it crashed) are dropped as they are read, or
/// by the others' heartbeats, and the clients are told who left with it. A
/// server that lives after all finds that out with its next heartbeat, puts
/// its connections back and tells of them.
///
/// Every script has one channel's hash and publishes what it changed there
/// itself, so that clients hear of the changes in their order, and of all of
/// them. In a cluster a script cannot look at the heartbeat as well: what it
/// drops is what was read, and a server writes its entries anew when it puts
/// them back.
final class RedisChannelState implements ChannelState {
  /// Channel state of the server [server] in Redis, keys prefixed with
  /// [prefix].
  RedisChannelState(
    this.client, {
    required this.server,
    this.worker,
    this.prefix = '',
  });

  /// The Redis connection.
  final RedisClient client;

  /// This server's id.
  final String server;

  /// The worker isolate holding this state's connections, when known.
  final String? worker;

  /// Who holds the connections this state records: `<server>/<worker>`.
  /// Each worker isolate beats on its own, so the connections of one that
  /// crashed are dropped once its heartbeat key expires, and a respawned
  /// worker (the same name) forgets its previous life at its first beat.
  String get instance => worker == null ? server : '$server/$worker';

  /// The name in Redis: [instance], and which life of it this is. One that
  /// started again has another name, and another heartbeat, than the one
  /// that crashed.
  late final String _life =
      '$instance#${Random.secure().nextInt(1 << 32).toRadixString(36)}';

  bool _started = false;

  /// The connections this state holds, by channel and socket: what
  /// [_restore] puts back.
  final Map<String, Map<String, _Present>> _present = {};

  /// The connections whose leave failed, with what was known of them: their
  /// entries may be there still, and [beat] drops them ([_leaveLate]). Nobody
  /// else would, for as long as this server lives.
  final Map<(String channel, String socket), _Present?> _unleft = {};

  /// How often this server found that others may have taken it for dead: a
  /// part of the entries it writes.
  int _losses = 0;

  /// With how many heartbeats [_present] is still written again.
  int _restores = 0;

  /// For how many heartbeats more nobody can tell who left a channel: entries
  /// of this server were gone, so those of the others may be, who write them
  /// again with their heartbeats.
  int _unsure = 0;

  /// Whether a [RedisBroadcastRelay] hands the servers what this publishes. An
  /// application may have another relay beside this state, or one on another
  /// Redis: then the server that asked tells them.
  bool _relayed = false;

  /// When the last heartbeat that arrived was sent (wall clock).
  DateTime? _leased;

  /// The heartbeat on its way, which a join of another connection may wait
  /// for: in a zone of its own, where a failed future does not arrive.
  SharedResult<void>? _leasing;

  /// The heartbeats in a row, none later than [liveness] after the one
  /// before it, and when the last one was (wall clock).
  int _steady = 0;
  DateTime? _beaten;

  /// Whether this server may take a silent one for dead. After an outage of
  /// Redis every server was silent, and the first to be back would take all
  /// the others for dead: it waits for a few heartbeats, in which those that
  /// live send theirs. Until then their connections only do not count.
  bool get _mayBury => _steady > 3;

  /// Every how many heartbeats the dead servers are looked for whose
  /// channels nobody reads.
  static const int _sweepEvery = 6;

  /// The key prefix.
  final String prefix;

  /// How long a server may stay silent before its members stop counting.
  static const Duration liveness = Duration(seconds: 30);

  /// How long a cache channel keeps its last frame, as Pusher Channels.
  static const Duration cacheTtl = Duration(minutes: 30);

  String get _base => '${prefix}daravel:broadcast:';
  String _members(String channel) => '${_base}members:$channel';
  String get _channels => '${_base}channels';
  String get _sequence => '${_base}seq';
  String _server(String name) => '${_base}server:$name';

  /// The names of the servers that were alive, to find those that are not.
  String get _servers => '${_base}servers';
  String _cache(String channel) => '${_base}cache:$channel';

  /// Says this isolate is alive. The first beat also drops what a previous
  /// isolate of the same name left (it crashed and this one replaces it).
  /// Now and then one looks for servers that died.
  Future<void> beat() async {
    if (!_started) {
      await _forgetEarlierLives();
      _started = true;
    }
    final steady = _steady;
    _steady = 0; // unless this one arrives
    await _lease();
    final now = DateTime.now();
    final last = _beaten;
    _beaten = now;
    _steady = last != null && now.difference(last) < liveness ? steady + 1 : 1;
    if (_restores > 0) {
      final losses = _losses;
      await _restore(all: _restores == 1);
      if (losses == _losses) {
        _restores--;
      }
    }
    if (_unsure > 0) {
      _unsure--;
    }
    if (_unleft.isNotEmpty) {
      await _leaveLate();
    }
    if (_mayBury && _steady % _sweepEvery == 0) {
      await _sweep();
    }
  }

  /// Sends the heartbeat; when the last one had expired, others may have
  /// dropped the connections of this server.
  Future<void> _lease() => (_leasing ??= SharedResult(
    () => _renew().whenComplete(() => _leasing = null),
  )).value;

  Future<void> _renew() async {
    final last = _leased;
    final sent = DateTime.now();
    final keys = [_server(_life), _servers];
    final together = _together(keys);
    final had = await client.eval(
      _renewLease,
      keys: together ? keys : keys.sublist(0, 1),
      args: [liveness.inMilliseconds, _life],
    );
    if (!together) {
      // After the key: who takes a server off this list looks at its key then.
      await client.command(['SADD', _servers, _life]);
    }
    _leased = sent;
    if (last == null
        ? _present.isNotEmpty
        : had == 0 || sent.difference(last) >= liveness) {
      _lost();
    }
  }

  /// Entries of this server are gone, or may be, that it did not drop.
  void _lost() {
    _losses++;
    _unsure = 4;
    // Once more with the next heartbeat: a server of 1.32 drops by the
    // socket alone, also what was put back. And by then nobody is about to
    // tell that a member left because this server did not count.
    _restores = 2;
  }

  /// Sets the heartbeat, and puts the server on the list of them where one
  /// script may have both; returns whether the last heartbeat was there still.
  static final RedisScript _renewLease = RedisScript('''
local had = redis.call('EXISTS', KEYS[1])
redis.call('SET', KEYS[1], '1', 'PX', ARGV[1])
if KEYS[2] then
  redis.call('SADD', KEYS[2], ARGV[2])
end
return had
''');

  /// Writes the connections again that others may have dropped, and tells
  /// every server's clients of the users of those that were. With [all] of
  /// every user: while this server was silent its connections did not count,
  /// so the clients may have been told that one left whose entry stayed. A
  /// client that knows a user does not hear of it again.
  Future<void> _restore({required bool all}) async {
    const many = 1000;
    for (final channel in _present.keys.toList()) {
      final mine = [
        for (final entry in {...?_present[channel]}.entries)
          if (!entry.value.left) entry,
      ];
      for (var i = 0; i < mine.length; i += many) {
        final some = [
          for (final entry in mine.sublist(i, min(i + many, mine.length)))
            if (!entry.value.left &&
                identical(_present[channel]?[entry.key], entry.value))
              entry,
        ];
        if (some.isEmpty) {
          continue;
        }
        final done = Completer<void>();
        for (final MapEntry(key: socket) in some) {
          _returning[(channel, socket)] = done.future;
        }
        try {
          await _putBack(channel, some, all: all);
        } finally {
          for (final MapEntry(key: socket) in some) {
            unawaited(_returning.remove((channel, socket)));
          }
          done.complete();
        }
      }
    }
  }

  /// Makes the leaves up for that failed ([_unleft]), and tells every server's
  /// clients which users are gone with them.
  Future<void> _leaveLate() async {
    // In a cluster one node may be away, and the others not: each channel is
    // tried, one that fails once.
    final failed = <String>{};
    (Object, StackTrace)? first;
    for (final (channel, socket) in _unleft.keys.toList()) {
      if (!_unleft.containsKey((channel, socket)) || failed.contains(channel)) {
        continue; // it subscribed again meanwhile, or would fail too
      }
      final done = Completer<void>();
      _returning[(channel, socket)] = done.future;
      try {
        await _leaveAndTell(channel, socket, _unleft[(channel, socket)]);
      } on Object catch (error, stackTrace) {
        failed.add(channel);
        first ??= (error, stackTrace);
      } finally {
        unawaited(_returning.remove((channel, socket)));
        done.complete();
      }
    }
    if (first case (final error, final stackTrace)) {
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// [_leave] where no connection asked, whose server would tell the others.
  Future<void> _leaveAndTell(
    String channel,
    String socket,
    _Present? present,
  ) async {
    final left = await _leave(channel, socket, present);
    if (left case (removed: final userId?, told: false)) {
      try {
        await client.publish(
          _topic,
          _memberEvent('removed', channel, {'user_id': userId}),
        );
      } on Object {
        // Told by the next heartbeat, as a leave whose answer was lost.
        _unleft.putIfAbsent((
          channel,
          socket,
        ), () => present ?? _Present(userId, null, 0));
        rethrow;
      }
    }
  }

  /// The connections [_restore] or [_leaveLate] is at, and when it is through
  /// with them. One of them that subscribes again waits for that: what is
  /// written and dropped there is that of the subscription before.
  final Map<(String channel, String socket), Future<void>> _returning = {};

  Future<void> _putBack(
    String channel,
    List<MapEntry<String, _Present>> some, {
    required bool all,
  }) async {
    await _listed(
      channel,
      (keys) => client.eval(
        _writeAgain,
        keys: keys,
        args: [
          channel,
          _topic,
          if (all) 'all' else '',
          for (final MapEntry(key: socket, value: present) in some) ...[
            socket,
            _entry(present),
            if (present.userId case final userId?)
              _memberEvent('added', channel, {
                'user_id': userId,
                'user_info': ?present.userInfo,
              })
            else
              '',
          ],
        ],
      ),
    );
    // Those that left as they were written.
    for (final MapEntry(key: socket, value: present) in some) {
      if (present.left) {
        await _leaveAndTell(channel, socket, present);
      }
    }
  }

  /// Writes entries (ARGV: the channel, the topic, `all`, then socket, entry
  /// and message of each) and publishes the messages of those that were not
  /// there, or of all, each once. KEYS: see [_listed].
  static final RedisScript _writeAgain = RedisScript('''
local told = {}
for i = 4, #ARGV, 3 do
  local message = ARGV[i + 2]
  if message ~= '' and not told[message]
    and (ARGV[3] == 'all' or redis.call('HEXISTS', KEYS[1], ARGV[i]) == 0) then
    told[message] = true
    redis.call('PUBLISH', ARGV[2], message)
  end
  redis.call('HSET', KEYS[1], ARGV[i], ARGV[i + 1])
end
if KEYS[2] then
  redis.call('SADD', KEYS[2], ARGV[1])
end
''');

  /// The connection [present] as it is written; `e` is this server's alone.
  String _entry(_Present present) => jsonEncode({
    's': _life,
    'u': present.userId,
    'i': present.userInfo,
    'n': present.order,
    'e': _losses,
  });

  /// What the relay publishes when a user comes to or leaves [topic], to
  /// everybody but the connection [except]. Another application's topic is
  /// `<app id>:<channel>`, and its clients know the channel alone.
  static String _memberEvent(
    String what,
    String topic,
    Map<String, Object?> data, {
    String except = '',
  }) {
    final frame = jsonEncode({
      'event': 'pusher_internal:member_$what',
      'data': jsonEncode(data),
      'channel': topic.substring(topic.indexOf(':') + 1),
    });
    // No server's own: each one hands it to its clients, this one too.
    return jsonEncode({'o': '', 'c': topic, 'f': '$except\n$frame'});
  }

  String get _topic => '${prefix}daravel:broadcast';

  Future<List<String>> _names(String set) async =>
      ((await client.command(['SMEMBERS', set]))! as List).cast<String>();

  /// Drops what the earlier lives of this [instance] left.
  Future<void> _forgetEarlierLives() async {
    final ended = <String>{};
    for (final channel in await _names(_channels)) {
      final theirs = <String, List<_Member>>{};
      for (final member in await _entries(channel)) {
        // 1.32 wrote the instance alone.
        if (member.server == instance ||
            member.server.startsWith('$instance#') && member.server != _life) {
          (theirs[member.server] ??= []).add(member);
        }
      }
      for (final MapEntry(key: server, value: members) in theirs.entries) {
        if (ended.add(server)) {
          // It crashed a moment ago, and its heartbeat has not expired yet.
          // If it lives, it finds it gone.
          await client.del([_server(server)]);
        }
        await _drop(channel, server, members);
      }
    }
  }

  /// Drops the connections of the servers that died, on every channel:
  /// where nobody joins or leaves, nothing else would.
  Future<void> _sweep() async {
    final names = (await _names(_servers))..remove(_life);
    var dead = await _silent(names);
    if (dead.isEmpty) {
      return;
    }
    // One server at a time goes through the channels; when it dies too,
    // another one does after a minute.
    final mine = await client.command([
      'SET',
      '${_base}sweep',
      _life,
      'NX',
      'EX',
      '60',
    ]);
    if (mine == null) {
      return;
    }
    // One that came back meanwhile may have written to a channel this has
    // passed, and died: it stays on the list, for the next search. It is
    // seen for as long as its heartbeat lasts, so this looks more often.
    var looked = DateTime.now();
    for (final channel in await _names(_channels)) {
      // Also while a heartbeat is on its way, which this may last until:
      // the dead are forgotten below, and nothing else looks for them.
      final (members, _) = await _read(channel, bury: true);
      if (members.isEmpty) {
        await _unlist(channel);
      }
      if (DateTime.now().difference(looked) >= liveness ~/ 3) {
        looked = DateTime.now();
        dead = await _silent(dead.toList());
      }
    }
    if (dead.isNotEmpty) {
      await client.command(['SREM', _servers, ...dead]);
      final back = dead.difference(await _silent(dead.toList()));
      if (back.isNotEmpty) {
        await client.command(['SADD', _servers, ...back]);
      }
    }
    await client.del(['${_base}sweep']);
  }

  /// Runs [script], which puts a connection on [channel] (the first of its
  /// keys), and puts the channel on the list. The script does both when it
  /// may have the list too, as its second key: a script Redis does not know
  /// is sent again, behind the commands that were sent after it.
  Future<T> _listed<T>(
    String channel,
    Future<T> Function(List<String> keys) script,
  ) {
    final keys = [_members(channel), _channels];
    return _together(keys)
        ? script(keys)
        : _listedBeside(channel, () => script([keys.first]));
  }

  /// Runs [write], which puts a connection on [channel], with the command
  /// that puts the channel on the list. Both at once: when this server dies
  /// between them nobody would find the connection. Listing the channel again
  /// is harmless.
  Future<T> _listedBeside<T>(String channel, Future<T> Function() write) async {
    Future<Object?> list() => client.command(['SADD', _channels, channel]);
    final (result, _) = await (write(), list()).wait;
    if (!_together([_members(channel), _channels])) {
      // On two servers of a cluster the second may come first, and
      // [_unlist] between them.
      await list();
    }
    return result;
  }

  /// Takes [channel], where nobody is who lives, off the list, unless it
  /// still holds connections of a dead server that were not dropped yet
  /// ([_mayBury]): they are found through the list. That server would not
  /// find them when it comes back under the same name, and they would count
  /// as its own, for good.
  Future<void> _unlist(String channel) async {
    final keys = [_members(channel), _channels];
    if (_together(keys)) {
      await client.eval(_unlistEmpty, keys: keys, args: [channel]);
      return;
    }
    if (await client.command(['EXISTS', keys.first]) == 0) {
      await client.command(['SREM', _channels, channel]);
      // Who joins lists it once more after the connection is written.
      if (await client.command(['EXISTS', keys.first]) == 1) {
        await client.command(['SADD', _channels, channel]);
      }
    }
  }

  static final RedisScript _unlistEmpty = RedisScript('''
if redis.call('EXISTS', KEYS[1]) == 0 then
  redis.call('SREM', KEYS[2], ARGV[1])
end
''');

  /// The [keys] of [_listed], and this server's heartbeat where one script may
  /// have it too. A connection is not written without one: it has to be found
  /// if this server dies.
  List<String> _beating(List<String> keys) {
    final beat = _server(_life);
    // The script of the heartbeat has the list of servers then (_renew).
    return keys.length > 1 && _together([...keys, beat, _servers])
        ? [...keys, beat]
        : keys;
  }

  /// Whether one script may have all of [keys]: always on one server, in a
  /// cluster when they share a slot (a prefix with a hash tag).
  bool _together(List<String> keys) =>
      keys.every((key) => client.slot(key) == client.slot(keys.first));

  /// Those of [servers] whose heartbeat stopped.
  Future<Set<String>> _silent(List<String> servers) async {
    if (servers.isEmpty) {
      return const {};
    }
    final alive =
        (await client.command(['MGET', ...servers.map(_server)]))! as List;
    return {
      for (var i = 0; i < servers.length; i++)
        if (alive[i] == null) servers[i],
    };
  }

  /// Every connection of [channel], of dead servers too.
  Future<List<_Member>> _entries(String channel) async =>
      _decode((await client.command(['HGETALL', _members(channel)]))!);

  static List<_Member> _decode(Object reply) {
    final fields = reply is Map
        ? [
            for (final e in reply.entries) ...[e.key, e.value],
          ]
        : reply as List;
    return [
      for (var i = 0; i + 1 < fields.length; i += 2)
        _Member.decode('${fields[i]}', '${fields[i + 1]}'),
    ];
  }

  /// Drops [members] of the dead [server] from [channel], and tells every
  /// server's clients which users left with them. Of several servers at it
  /// at once, one drops an entry and tells it. An entry that was written
  /// again since it was read stays, and where one script can see it, so do
  /// all when the heartbeat is back.
  Future<void> _drop(
    String channel,
    String server,
    List<_Member> members,
  ) async {
    final keys = [_members(channel), _server(server)];
    final users = {for (final member in members) ?member.userId};
    await client.eval(
      _dropEntries,
      keys: _together(keys) ? keys : keys.sublist(0, 1),
      args: [
        _topic,
        members.length,
        for (final member in members) ...[member.socket, member.raw],
        for (final userId in users) ...[
          userId,
          _memberEvent('removed', channel, {'user_id': userId}),
        ],
      ],
    );
  }

  /// Drops the entries in ARGV (the topic, how many, socket and entry of
  /// each, then users and their messages) and publishes the messages of the
  /// users who had one and have none left. Nothing when the heartbeat
  /// KEYS[2] is there.
  static final RedisScript _dropEntries = RedisScript('''
if KEYS[2] and redis.call('EXISTS', KEYS[2]) == 1 then
  return
end
local gone, users = {}, 3 + 2 * tonumber(ARGV[2])
for i = 3, users - 1, 2 do
  if redis.call('HGET', KEYS[1], ARGV[i]) == ARGV[i + 1] then
    redis.call('HDEL', KEYS[1], ARGV[i])
    local ok, member = pcall(cjson.decode, ARGV[i + 1])
    if ok and type(member) == 'table' and type(member.u) == 'string' then
      gone[member.u] = true
    end
  end
end
if not next(gone) then
  return
end
for _, raw in ipairs(redis.call('HVALS', KEYS[1])) do
  local ok, member = pcall(cjson.decode, raw)
  if ok and type(member) == 'table' and type(member.u) == 'string' then
    gone[member.u] = nil
  end
end
for i = users, #ARGV, 2 do
  if gone[ARGV[i]] then
    redis.call('PUBLISH', ARGV[1], ARGV[i + 1])
  end
end
''');

  /// The live connections of [channel], in join order; drops those of
  /// servers that stopped beating.
  Future<List<_Member>> _live(String channel) async =>
      (await _read(channel)).$1;

  /// [_live], and the servers that stopped beating, whose connections are
  /// dropped with [bury], or when this server may ([_mayBury]). Of [entries]
  /// when they were read already.
  Future<(List<_Member>, Set<String>)> _read(
    String channel, {
    bool bury = false,
    List<_Member>? entries,
  }) async {
    final members = entries ?? await _entries(channel);
    final dead = await _silent(
      ({for (final m in members) m.server}..remove(_life)).toList(),
    );
    if (dead.isNotEmpty) {
      if (bury || _mayBury) {
        for (final server in dead) {
          await _drop(channel, server, [
            for (final m in members)
              if (m.server == server) m,
          ]);
        }
      }
      members.removeWhere((m) => dead.contains(m.server));
    }
    return (members..sort((a, b) => a.order.compareTo(b.order)), dead);
  }

  /// The users on [channels], and those whose servers are all silent: they do
  /// not count, and are not gone before somebody has dropped them.
  ///
  /// Null when Redis has lost what was written to it (it started again with
  /// nothing, or a replica that was behind took its place): the servers write
  /// their entries again with their heartbeats, and before all of them have,
  /// nobody can tell who left. It is seen by the entries of this server.
  Future<Map<String, Object?>?> _listMembers(List<String> channels) async {
    final written = [
      for (final channel in channels) {...?_present[channel]},
    ];
    final all = await Future.wait(channels.map(_entries));
    for (final (i, channel) in channels.indexed) {
      final there = {for (final member in all[i]) member.socket};
      if (written[i].entries.any(
        (entry) =>
            !there.contains(entry.key) &&
            !entry.value.left &&
            identical(_present[channel]?[entry.key], entry.value),
      )) {
        _lost();
        break;
      }
    }
    if (_unsure > 0) {
      return null;
    }
    final silent = await _silent(
      ({
        for (final members in all)
          for (final member in members) member.server,
      }..remove(_life)).toList(),
    );
    return {
      for (final (i, channel) in channels.indexed)
        channel: _counted(all[i], silent),
    };
  }

  static Map<String, Object?> _counted(List<_Member> all, Set<String> silent) {
    final members = _users([
      for (final member in all)
        if (!silent.contains(member.server)) member,
    ]);
    return {
      'members': members,
      'silent': {
        for (final member in all)
          if (member.userId case final userId?
              when !members.containsKey(userId))
            userId,
      }.toList(),
    };
  }

  /// A presence join under a member limit, atomic: refused (`{0}`) when
  /// the user is not a member and the channel holds the limit's number of
  /// users, else the entry written (`{1, previous entry}`).
  ///
  /// KEYS: see [_beating]. ARGV: the channel, the socket, the user, the limit,
  /// the entry, and the servers whose connections do not count.
  static final RedisScript _joinCapped = RedisScript('''
if KEYS[3] and redis.call('EXISTS', KEYS[3]) == 0 then
  return {-1}
end
local users, count, member_already = {}, 0, false
local dead = {}
for i = 6, #ARGV do
  dead[ARGV[i]] = true
end
for _, raw in ipairs(redis.call('HVALS', KEYS[1])) do
  local ok, member = pcall(cjson.decode, raw)
  if ok and type(member) == 'table' and type(member.u) == 'string'
    and not dead[member.s] then
    if member.u == ARGV[3] then
      member_already = true
    end
    if not users[member.u] then
      users[member.u] = true
      count = count + 1
    end
  end
end
if not member_already and count >= tonumber(ARGV[4]) then
  return {0}
end
local previous = redis.call('HGET', KEYS[1], ARGV[2])
redis.call('HSET', KEYS[1], ARGV[2], ARGV[5])
if KEYS[2] then
  redis.call('SADD', KEYS[2], ARGV[1])
end
return {1, previous}
''');

  /// A user as an entry has them ([_entry]), to find those of one as text:
  /// Redis' own JSON does not read all that Dart's writes (half of a surrogate
  /// pair, a deep `user_info`). In every version the entry begins with `s` and
  /// `u`, and no text in JSON has a `"` without a `\` before it, so the first
  /// `,"u":` is the user.
  static String _inEntry(String userId) => ',"u":${jsonEncode(userId)}';

  /// A presence join without a limit, in one step for whoever looks: the entry
  /// is written, and when the user had none, everybody is told (PUBLISH).
  /// Returns whether that was so, and the entries there were before.
  ///
  /// KEYS: see [_beating]. ARGV: the channel, the socket, the user as
  /// [_inEntry], the entry, the topic and the message.
  static final RedisScript _joinPresence = RedisScript('''
if KEYS[3] and redis.call('EXISTS', KEYS[3]) == 0 then
  return {-1}
end
local before, new = redis.call('HGETALL', KEYS[1]), 1
for i = 2, #before, 2 do
  local at = string.find(before[i], ',"u":', 1, true)
  if at and string.sub(before[i], at, at + #ARGV[3] - 1) == ARGV[3] then
    new = 0
    break
  end
end
redis.call('HSET', KEYS[1], ARGV[2], ARGV[4])
if KEYS[2] then
  redis.call('SADD', KEYS[2], ARGV[1])
end
if new == 1 then
  redis.call('PUBLISH', ARGV[5], ARGV[6])
end
return {new, before}
''');

  /// A connection leaves, in one step for whoever looks: the entry is dropped,
  /// and when the user has none left, everybody is told. Returns whether the
  /// channel holds any connection, and the servers of the user's others, each
  /// as the JSON of its entry has it.
  ///
  /// KEYS: see [_listed]. ARGV: the channel, the socket, and with a user those
  /// of [_joinPresence] without the entry.
  static final RedisScript _dropEntry = RedisScript('''
redis.call('HDEL', KEYS[1], ARGV[2])
local reply = {redis.call('EXISTS', KEYS[1])}
if ARGV[3] then
  for _, raw in ipairs(redis.call('HVALS', KEYS[1])) do
    local at = string.find(raw, ',"u":', 1, true)
    if at and string.sub(raw, at, at + #ARGV[3] - 1) == ARGV[3] then
      reply[#reply + 1] = string.sub(raw, #'{"s":' + 1, at - 1)
    end
  end
  if #reply == 1 then
    redis.call('PUBLISH', ARGV[4], ARGV[5])
  end
end
if KEYS[2] and reply[1] == 0 then
  redis.call('SREM', KEYS[2], ARGV[1])
end
return reply
''');

  static Map<String, Object?> _users(List<_Member> members) => {
    for (final m in members)
      if (m.userId != null) m.userId!: m.userInfo,
  };

  @override
  Future<Object?> call(String op, Map<String, Object?> args) async {
    switch (op) {
      case 'join':
        return _join(
          args['channel']! as String,
          args['socket']! as String,
          args['user_id'] as String?,
          args['user_info'],
          (args['max_members'] as num?)?.toInt() ?? 0,
        );
      case 'leave':
        final (:removed, :told) = await _leave(
          args['channel']! as String,
          args['socket']! as String,
        );
        return {'removed': removed, if (told && _relayed) 'relayed': true};
      case 'channel':
        final members = await _live(args['channel']! as String);
        return {
          'occupied': members.isNotEmpty,
          'subscription_count': members.length,
          'user_count': _users(members).length,
        };
      case 'channels':
        final prefix = args['prefix'] as String? ?? '';
        final names = ((await client.command(['SMEMBERS', _channels]))! as List)
            .cast<String>();
        final counts = <String, int>{};
        for (final name in names.where((n) => n.startsWith(prefix))) {
          final members = await _live(name);
          if (members.isEmpty) {
            await _unlist(name);
          } else {
            counts[name] = members.length;
          }
        }
        return counts;
      case 'users':
        return _users(await _live(args['channel']! as String)).keys.toList();
      case 'members':
        return _listMembers((args['channels']! as List).cast());
      case 'connections':
        final names = ((await client.command(['SMEMBERS', _channels]))! as List)
            .cast<String>();
        // One application's: `<app>:<channel>`, or without `:` for ''.
        final app = args['app'] as String?;
        return {
          for (final name in names)
            if (app == null ||
                (app.isEmpty ? !name.contains(':') : name.startsWith('$app:')))
              ...(await _live(name)).map((m) => m.socket),
        }.length;
      case 'cache_set':
        await client.set(
          _cache(args['channel']! as String),
          args['frame']! as String,
          ttl: cacheTtl,
        );
        return null;
      case 'cache_get':
        return client.get(_cache(args['channel']! as String));
    }
    throw StateError('Unknown channels operation [$op].');
  }

  Future<Map<String, Object?>> _join(
    String channel,
    String socket,
    String? userId,
    Object? userInfo,
    int maxMembers,
  ) async {
    if (_leased case final leased?
        when DateTime.now().difference(leased) >= liveness) {
      // This server was silent itself. A connection it writes has to be
      // found if it dies: it goes back on the list of servers first.
      await _lease();
    }
    while (_returning.containsKey((channel, socket))) {
      await _returning[(channel, socket)];
    }
    // Not to be put back as it was, while it is written anew.
    final before = _forget(channel, socket);
    final late = _unleft.containsKey((channel, socket));
    final unleft = _unleft.remove((channel, socket));
    var isOn = false;
    try {
      final joined = await _joinAs(
        channel,
        socket,
        userId,
        userInfo,
        maxMembers,
        before,
      );
      isOn = joined['full'] != true;
      return joined;
    } finally {
      if (late && !isOn) {
        // Not on the channel, and what it left there is there still.
        _unleft.putIfAbsent((channel, socket), () => unleft);
      }
    }
  }

  Future<Map<String, Object?>> _joinAs(
    String channel,
    String socket,
    String? userId,
    Object? userInfo,
    int maxMembers,
    _Present? before,
  ) async {
    // The clients may have been told that the user left, while this server was
    // silent. One that knows the user does not hear of it again.
    var added = userId != null && before != null && _restores > 0;
    while (true) {
      final losses = _losses;
      final joined = await _write(
        channel,
        socket,
        userId,
        userInfo,
        maxMembers,
      );
      if (joined == null) {
        // Its heartbeat is gone, which the clock did not say.
        await _lease();
      } else if (joined['full'] == true) {
        _forget(channel, socket);
        if (before != null) {
          // Refused as another user: it is on the channel as it was.
          (_present[channel] ??= {})[socket] = before;
        }
        return joined;
      } else if (losses == _losses) {
        return {...joined, 'added': added || joined['added'] == true};
      }
      // This server was taken for dead as the entry was on its way, and did
      // not know of it as it put the others back: written again, and told.
      added = userId != null;
    }
  }

  _Present? _forget(String channel, String socket) {
    final sockets = _present[channel];
    final present = sockets?.remove(socket);
    if (sockets != null && sockets.isEmpty) {
      _present.remove(channel);
    }
    return present;
  }

  /// The entry of a connection on a presence channel, or null when this
  /// server's heartbeat is gone, where a script sees that ([_beating]).
  Future<Map<String, Object?>?> _write(
    String channel,
    String socket,
    String? userId,
    Object? userInfo,
    int maxMembers,
  ) async {
    // A connection subscribing again replaces its entry (HSET), and is not
    // announced again, as in Reverb.
    if (userId != null && maxMembers > 0) {
      return _writeCapped(channel, socket, userId, userInfo, maxMembers);
    }
    final order = (await client.command(['INCR', _sequence]))! as int;
    final present = _Present(userId, userInfo, order);
    final entry = _entry(present);
    if (userId == null) {
      await _listedBeside(
        channel,
        () => client.command(['HSET', _members(channel), socket, entry]),
      );
      (_present[channel] ??= {})[socket] = present;
      return {'added': false, 'members': null};
    }
    final reply =
        (await _listed(
              channel,
              (keys) => client.eval(
                _joinPresence,
                keys: _beating(keys),
                args: [
                  channel,
                  socket,
                  _inEntry(userId),
                  entry,
                  _topic,
                  _memberEvent('added', channel, {
                    'user_id': userId,
                    'user_info': ?userInfo,
                  }, except: socket),
                ],
              ),
            ))!
            as List;
    if (reply.first == -1) {
      return null;
    }
    final [Object? told, Object? entries] = reply;
    (_present[channel] ??= {})[socket] = present;
    final before = _decode(entries!);
    final (members, _) = await _read(
      channel,
      entries: [
        for (final member in before)
          if (member.socket != socket) member,
        _Member.decode(socket, entry),
      ],
    );
    return {
      // The user's first connection on any server. One whose others are all on
      // servers that are silent, and do not count, is told by who asked.
      'added':
          told == 1 ||
          ![
            for (final member in members)
              if (member.socket != socket) member,
            for (final member in before)
              if (member.socket == socket) member,
          ].any((member) => member.userId == userId),
      if (told == 1 && _relayed) 'relayed': true,
      'members': _users(members),
    };
  }

  Future<Map<String, Object?>?> _writeCapped(
    String channel,
    String socket,
    String userId,
    Object? userInfo,
    int maxMembers,
  ) async {
    // A new user past the limit is refused, nothing written. The count and the
    // write are one script, so joins at once, on any server, cannot both take
    // the last place.
    final (_, dead) = await _read(channel);
    final order = (await client.command(['INCR', _sequence]))! as int;
    final present = _Present(userId, userInfo, order);
    final reply =
        (await _listed(
              channel,
              (keys) => client.eval(
                _joinCapped,
                keys: _beating(keys),
                args: [
                  channel,
                  socket,
                  userId,
                  maxMembers,
                  _entry(present),
                  ...dead,
                ],
              ),
            ))!
            as List;
    if (reply.first == -1) {
      return null;
    }
    if (reply.first == 0) {
      return {'full': true, 'added': false, 'members': null};
    }
    final previous = reply.length > 1 ? reply[1] : null;
    (_present[channel] ??= {})[socket] = present;
    final members = await _live(channel);
    return {
      // The user's first connection on any server: the first in join order,
      // not the only one. Of two that join at once each may see both, and
      // then neither was the only one. Both may be told as first; a client
      // hears one of them.
      'added':
          members.where((m) => m.userId == userId).firstOrNull?.socket ==
              socket &&
          (previous is! String ||
              _Member.decode(socket, previous).userId != userId),
      'members': _users(members),
    };
  }

  /// Drops the connection. The user whose last one it was ([removed]), and
  /// whether everybody was told.
  Future<({String? removed, bool told})> _leave(
    String channel,
    String socket, [
    _Present? leaving,
  ]) async {
    // Remembered until it is done: an entry that is not there was dropped
    // with those of a server taken for dead, or by a try whose answer was
    // lost, and the clients may show the user still.
    final known = (leaving ?? _present[channel]?[socket])?..left = true;
    try {
      final left = await _leaveAs(channel, socket, known);
      _unleft.remove((channel, socket));
      return left;
    } on Object {
      _unleft[(channel, socket)] = known;
      rethrow;
    }
  }

  Future<({String? removed, bool told})> _leaveAs(
    String channel,
    String socket,
    _Present? known,
  ) async {
    final String? userId;
    if (known != null) {
      userId = known.userId;
    } else {
      // Written by a join whose answer was lost, or not at all.
      final raw = await client.command(['HGET', _members(channel), socket]);
      if (raw is! String) {
        return (removed: null, told: false);
      }
      userId = _Member.decode(socket, raw).userId;
    }
    final keys = [_members(channel), _channels];
    final [Object? occupied, ...others] =
        (await client.eval(
              _dropEntry,
              keys: _together(keys) ? keys : keys.sublist(0, 1),
              args: [
                channel,
                socket,
                if (userId != null) ...[
                  _inEntry(userId),
                  _topic,
                  _memberEvent('removed', channel, {
                    'user_id': userId,
                  }, except: socket),
                ],
              ],
            ))!
            as List;
    if (occupied == 0 && !_together(keys)) {
      await _unlist(channel);
    }
    if (identical(_present[channel]?[socket], known)) {
      _forget(channel, socket); // unless the socket subscribed again since
    }
    // The user's last connection on any server. One whose others are all on
    // servers that are silent, and do not count, is told by who asked.
    return userId == null ||
            await _anyLives({
              for (final server in others) '${jsonDecode('$server')}',
            })
        ? (removed: null, told: false)
        : (removed: userId, told: others.isEmpty);
  }

  /// Whether one of [servers] is not silent.
  Future<bool> _anyLives(Set<String> servers) async =>
      servers.contains(_life) ||
      (await _silent(servers.toList())).length < servers.length;
}

/// A connection on a channel, as [RedisChannelState] keeps it.
final class _Present {
  _Present(this.userId, this.userInfo, this.order);

  final String? userId;
  final Object? userInfo;
  final int order;

  /// Whether it is leaving: it is not put back.
  bool left = false;
}

final class _Member {
  _Member(
    this.socket,
    this.raw,
    this.server,
    this.userId,
    this.userInfo,
    this.order,
  );

  factory _Member.decode(String socket, String raw) {
    final data = jsonDecode(raw) as Map<String, Object?>;
    return _Member(
      socket,
      raw,
      '${data['s']}',
      data['u'] as String?,
      data['i'],
      (data['n'] as num?)?.toInt() ?? 0,
    );
  }

  final String socket;

  /// The entry as it is in Redis.
  final String raw;
  final String server;
  final String? userId;
  final Object? userInfo;
  final int order;
}

/// Relays the Pusher server's frames between servers through Redis Pub/Sub
/// (`REVERB_SCALING_DRIVER=redis`), as Laravel Reverb does: each frame is
/// published once with the server that sent it, and every other server
/// hands it to its own connections. At most once, as Pub/Sub is.
final class RedisBroadcastRelay implements ReconnectingRelay {
  /// Relays broadcasts between servers through Redis pub/sub.
  RedisBroadcastRelay(this.client, {required this.state, this.prefix = ''}) {
    state._relayed = identical(client, state.client) && prefix == state.prefix;
  }

  /// The Redis connection.
  final RedisClient client;

  /// Sends the heartbeat while the relay runs.
  final RedisChannelState state;

  /// The key and channel prefix.
  final String prefix;

  String get _topic => '${prefix}daravel:broadcast';
  RedisSubscription? _subscription;
  Timer? _heartbeat;

  /// The start under way, or done: every caller of [start] shares it.
  SharedResult<void>? _started;

  @override
  bool get away => _subscription?.away ?? true;

  @override
  Stream<void> get resumed => _subscription?.resumed ?? const Stream.empty();

  @override
  Future<void> send(String channel, String envelope) => client.publish(
    _topic,
    jsonEncode({'o': state.server, 'c': channel, 'f': envelope}),
  );

  @override
  Future<void> start(void Function(String channel, String envelope) deliver) {
    late final SharedResult<void> own;
    return (_started ??= own = SharedResult(() async {
      // Once [_started] is set: it says whether [close] came meanwhile.
      await null;
      try {
        await _start(deliver, () => identical(_started, own));
      } on Object {
        // Refused, or closed: the next start begins anew.
        if (identical(_started, own)) {
          await close();
        }
        rethrow;
      }
    })).value;
  }

  Future<void> _start(
    void Function(String channel, String envelope) deliver,
    bool Function() wanted,
  ) async {
    void check() {
      if (!wanted()) {
        throw const RedisConnectionException('The relay was closed.');
      }
    }

    check();
    await state.beat();
    check();
    // Before the heartbeat: on a client closed meanwhile it throws, and
    // the start fails with no timer left to keep the process alive.
    final subscription = _subscription = client.subscribe([_topic]);
    _heartbeat = Timer.periodic(
      const Duration(seconds: 10),
      (_) => unawaited(state.beat().catchError((Object _) {})),
    );
    subscription.messages.listen((message) {
      final Map<String, Object?> data;
      try {
        data = jsonDecode(message.payload) as Map<String, Object?>;
      } on FormatException {
        return;
      }
      if (data['o'] != state.server) {
        deliver('${data['c']}', '${data['f']}');
      }
    });
    await subscription.ready;
  }

  @override
  Future<void> close() async {
    _started = null;
    _heartbeat?.cancel();
    final subscription = _subscription;
    _subscription = null;
    await subscription?.cancel();
  }
}
