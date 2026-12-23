import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';

import 'client.dart';

/// Channel state shared by every broadcasting server through Redis
/// (`REVERB_SCALING_DRIVER=redis`), with the same results as the
/// database's: presence members, `member_added` once per user across the
/// servers, the channels API and cache channels.
///
/// A channel's connections are a hash (socket → server, user, join order);
/// each server keeps a heartbeat key alive ([beat]), and the connections of
/// a server whose key expired (it crashed) are dropped as they are read, or
/// by the others' heartbeats, and the clients are told who left with it.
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

  bool _started = false;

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
      await _forgetPreviousLife();
      _started = true;
    }
    final steady = _steady;
    _steady = 0; // unless this one arrives
    await client.set(_server(instance), '1', ttl: liveness);
    await client.command(['SADD', _servers, instance]);
    final now = DateTime.now();
    final last = _beaten;
    _beaten = now;
    _steady = last != null && now.difference(last) < liveness ? steady + 1 : 1;
    if (_mayBury && _steady % _sweepEvery == 0) {
      await _sweep();
    }
  }

  Future<List<String>> _names(String set) async =>
      ((await client.command(['SMEMBERS', set]))! as List).cast<String>();

  Future<void> _forgetPreviousLife() async {
    for (final name in await _names(_channels)) {
      final mine = [
        for (final m in await _entries(name))
          if (m.server == instance) m.socket,
      ];
      await _drop(name, mine);
    }
  }

  /// Drops the connections of the servers that died, on every channel:
  /// where nobody joins or leaves, nothing else would.
  Future<void> _sweep() async {
    final names = (await _names(_servers))..remove(instance);
    final dead = await _silent(names);
    if (dead.isEmpty) {
      return;
    }
    // One server at a time goes through the channels; when it dies too,
    // another one does after a minute.
    final mine = await client.command([
      'SET',
      '${_base}sweep',
      instance,
      'NX',
      'EX',
      '60',
    ]);
    if (mine == null) {
      return;
    }
    for (final channel in await _names(_channels)) {
      // Also while a heartbeat is on its way, which this may last until:
      // the dead are forgotten below, and nothing else looks for them.
      final (members, _) = await _read(channel, bury: true);
      if (members.isEmpty) {
        await _unlist(channel);
      }
    }
    // One that came back meanwhile says so again with its next heartbeat.
    await client.command(['SREM', _servers, ...dead]);
    await client.del(['${_base}sweep']);
  }

  /// Takes [channel], where nobody is who lives, off the list, unless it
  /// still holds connections of a dead server that were not dropped yet
  /// ([_mayBury]): they are found through the list. That server would not
  /// find them when it comes back under the same name, and they would count
  /// as its own, for good.
  Future<void> _unlist(String channel) async {
    if (await client.command(['EXISTS', _members(channel)]) == 0) {
      await client.command(['SREM', _channels, channel]);
    }
  }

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
  Future<List<_Member>> _entries(String channel) async {
    final reply = (await client.command(['HGETALL', _members(channel)]))!;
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

  /// Drops [sockets] of a dead server from [channel], and tells every
  /// server's clients which users left with them. Of several servers at it
  /// at once, one drops an entry and tells it.
  Future<void> _drop(String channel, List<String> sockets) async {
    if (sockets.isEmpty) {
      return;
    }
    final gone =
        (await client.eval(
              _dropEntries,
              keys: [_members(channel)],
              args: sockets,
            ))!
            as List;
    for (final userId in gone) {
      final frame = jsonEncode({
        'event': 'pusher_internal:member_removed',
        'data': jsonEncode({'user_id': '$userId'}),
        // Another application's is `<app id>:<channel>` here.
        'channel': channel.substring(channel.indexOf(':') + 1),
      });
      // No server's own: each one hands it to its clients, this one too.
      await client.publish(
        '${prefix}daravel:broadcast',
        jsonEncode({'o': '', 'c': channel, 'f': '\n$frame'}),
      );
    }
  }

  /// Drops the entries of the sockets in ARGV; returns the users who had one
  /// and have none left.
  static final RedisScript _dropEntries = RedisScript('''
local gone, some = {}, false
for _, socket in ipairs(ARGV) do
  local raw = redis.call('HGET', KEYS[1], socket)
  if raw then
    redis.call('HDEL', KEYS[1], socket)
    local ok, member = pcall(cjson.decode, raw)
    if ok and type(member) == 'table' and type(member.u) == 'string' then
      gone[member.u] = true
      some = true
    end
  end
end
if not some then
  return {}
end
for _, raw in ipairs(redis.call('HVALS', KEYS[1])) do
  local ok, member = pcall(cjson.decode, raw)
  if ok and type(member) == 'table' and type(member.u) == 'string' then
    gone[member.u] = nil
  end
end
local users = {}
for user in pairs(gone) do
  users[#users + 1] = user
end
return users
''');

  /// The live connections of [channel], in join order; drops those of
  /// servers that stopped beating.
  Future<List<_Member>> _live(String channel) async =>
      (await _read(channel)).$1;

  /// [_live], and the servers that stopped beating, whose connections are
  /// dropped with [bury], or when this server may ([_mayBury]).
  Future<(List<_Member>, Set<String>)> _read(
    String channel, {
    bool bury = false,
  }) async {
    final members = await _entries(channel);
    final dead = await _silent(
      ({for (final m in members) m.server}..remove(instance)).toList(),
    );
    if (dead.isNotEmpty) {
      if (bury || _mayBury) {
        await _drop(channel, [
          for (final m in members)
            if (dead.contains(m.server)) m.socket,
        ]);
      }
      members.removeWhere((m) => dead.contains(m.server));
    }
    return (members..sort((a, b) => a.order.compareTo(b.order)), dead);
  }

  /// A presence join under a member limit, atomic: refused (`{0}`) when
  /// the user is not a member and the channel holds the limit's number of
  /// users, else the entry written (`{1, previous entry}`).
  ///
  /// KEYS: the channel's members only, so it runs on a cluster. ARGV:
  /// the socket, the user, the limit, the entry, and the servers whose
  /// connections do not count.
  static final RedisScript _joinCapped = RedisScript('''
local users, count, member_already = {}, 0, false
local dead = {}
for i = 5, #ARGV do
  dead[ARGV[i]] = true
end
for _, raw in ipairs(redis.call('HVALS', KEYS[1])) do
  local ok, member = pcall(cjson.decode, raw)
  if ok and type(member) == 'table' and type(member.u) == 'string'
    and not dead[member.s] then
    if member.u == ARGV[2] then
      member_already = true
    end
    if not users[member.u] then
      users[member.u] = true
      count = count + 1
    end
  end
end
if not member_already and count >= tonumber(ARGV[3]) then
  return {0}
end
local previous = redis.call('HGET', KEYS[1], ARGV[1])
redis.call('HSET', KEYS[1], ARGV[1], ARGV[4])
return {1, previous}
''');

  static Map<String, Object?> _users(List<_Member> members) => {
    for (final m in members)
      if (m.userId != null) m.userId!: m.userInfo,
  };

  @override
  Future<Object?> call(String op, Map<String, Object?> args) async {
    switch (op) {
      case 'join':
        final channel = args['channel']! as String;
        final userId = args['user_id'] as String?;
        final socket = args['socket']! as String;
        final maxMembers = (args['max_members'] as num?)?.toInt() ?? 0;
        // A connection subscribing again replaces its entry (HSET), and is
        // not announced again, as in Reverb.
        final Object? previous;
        if (userId != null && maxMembers > 0) {
          // A new user past the limit is refused, nothing written. The
          // count and the write are one script, so joins at once, on any
          // server, cannot both take the last place.
          final (_, dead) = await _read(channel);
          final order = (await client.command(['INCR', _sequence]))! as int;
          final reply =
              (await client.eval(
                    _joinCapped,
                    keys: [_members(channel)],
                    args: [
                      socket,
                      userId,
                      maxMembers,
                      jsonEncode({
                        's': instance,
                        'u': userId,
                        'i': args['user_info'],
                        'n': order,
                      }),
                      ...dead,
                    ],
                  ))!
                  as List;
          if (reply.first == 0) {
            return {'full': true, 'added': false, 'members': null};
          }
          previous = reply.length > 1 ? reply[1] : null;
          // Its own command: one key per script keeps it to one slot of a
          // cluster. Listing the channel again is harmless.
          await client.command(['SADD', _channels, channel]);
        } else {
          previous = await client.command(['HGET', _members(channel), socket]);
          final order = (await client.command(['INCR', _sequence]))! as int;
          await (
            client.command([
              'HSET',
              _members(channel),
              socket,
              jsonEncode({
                's': instance,
                'u': userId,
                'i': args['user_info'],
                'n': order,
              }),
            ]),
            client.command(['SADD', _channels, channel]),
          ).wait;
        }
        if (userId == null) {
          return {'added': false, 'members': null};
        }
        final members = await _live(channel);
        return {
          // The user's first connection on any server: the first in join
          // order, not the only one. Of two that join at once each may see
          // both, and then neither was the only one. Both may be told as
          // first; a client hears one of them.
          'added':
              members.where((m) => m.userId == userId).firstOrNull?.socket ==
                  socket &&
              (previous is! String ||
                  _Member.decode(socket, previous).userId != userId),
          'members': _users(members),
        };
      case 'leave':
        final channel = args['channel']! as String;
        final socket = args['socket']! as String;
        final raw = await client.command(['HGET', _members(channel), socket]);
        if (raw is! String) {
          return {'removed': null};
        }
        await client.command(['HDEL', _members(channel), socket]);
        final left = _Member.decode(socket, raw);
        final members = await _live(channel);
        if (members.isEmpty) {
          await _unlist(channel);
        }
        final userId = left.userId;
        return {
          // The user's last connection on any server.
          'removed': userId != null && !members.any((m) => m.userId == userId)
              ? userId
              : null,
        };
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
      case 'connections':
        final names = ((await client.command(['SMEMBERS', _channels]))! as List)
            .cast<String>();
        return {
          for (final name in names) ...(await _live(name)).map((m) => m.socket),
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
}

final class _Member {
  _Member(this.socket, this.server, this.userId, this.userInfo, this.order);

  factory _Member.decode(String socket, String raw) {
    final data = jsonDecode(raw) as Map<String, Object?>;
    return _Member(
      socket,
      '${data['s']}',
      data['u'] as String?,
      data['i'],
      (data['n'] as num?)?.toInt() ?? 0,
    );
  }

  final String socket;
  final String server;
  final String? userId;
  final Object? userInfo;
  final int order;
}

/// Relays the Pusher server's frames between servers through Redis Pub/Sub
/// (`REVERB_SCALING_DRIVER=redis`), as Laravel Reverb does: each frame is
/// published once with the server that sent it, and every other server
/// hands it to its own connections. At most once, as Pub/Sub is.
final class RedisBroadcastRelay implements BroadcastRelay {
  /// Relays broadcasts between servers through Redis pub/sub.
  RedisBroadcastRelay(this.client, {required this.state, this.prefix = ''});

  /// The Redis connection.
  final RedisClient client;

  /// Sends the heartbeat while the relay runs.
  final RedisChannelState state;

  /// The key and channel prefix.
  final String prefix;

  String get _topic => '${prefix}daravel:broadcast';
  RedisSubscription? _subscription;
  Timer? _heartbeat;

  @override
  Future<void> send(String channel, String envelope) => client.publish(
    _topic,
    jsonEncode({'o': state.server, 'c': channel, 'f': envelope}),
  );

  @override
  Future<void> start(
    void Function(String channel, String envelope) deliver,
  ) async {
    if (_subscription != null) {
      return;
    }
    await state.beat();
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
    _heartbeat?.cancel();
    await _subscription?.cancel();
    _subscription = null;
  }
}
