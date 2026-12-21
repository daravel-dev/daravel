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
/// a server whose key expired (it crashed) are dropped as they are read.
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
  String _cache(String channel) => '${_base}cache:$channel';

  /// Says this isolate is alive. The first beat also drops what a previous
  /// isolate of the same name left (it crashed and this one replaces it).
  Future<void> beat() async {
    if (!_started) {
      await _forgetPreviousLife();
      _started = true;
    }
    await client.set(_server(instance), '1', ttl: liveness);
  }

  Future<void> _forgetPreviousLife() async {
    final names = ((await client.command(['SMEMBERS', _channels]))! as List)
        .cast<String>();
    for (final name in names) {
      final reply = (await client.command(['HGETALL', _members(name)]))!;
      final fields = reply is Map
          ? [
              for (final e in reply.entries) ...[e.key, e.value],
            ]
          : reply as List;
      final mine = [
        for (var i = 0; i + 1 < fields.length; i += 2)
          if (_Member.decode('${fields[i]}', '${fields[i + 1]}').server ==
              instance)
            '${fields[i]}',
      ];
      if (mine.isNotEmpty) {
        await client.command(['HDEL', _members(name), ...mine]);
      }
    }
  }

  /// The live connections of [channel], in join order; drops those of
  /// servers that stopped beating.
  Future<List<_Member>> _live(String channel) async {
    final reply = (await client.command(['HGETALL', _members(channel)]))!;
    final fields = reply is Map
        ? [
            for (final e in reply.entries) ...[e.key, e.value],
          ]
        : reply as List;
    final members = <_Member>[
      for (var i = 0; i + 1 < fields.length; i += 2)
        _Member.decode('${fields[i]}', '${fields[i + 1]}'),
    ];
    final servers = {for (final m in members) m.server}..remove(instance);
    if (servers.isEmpty) {
      return members..sort((a, b) => a.order.compareTo(b.order));
    }
    final names = servers.toList();
    final alive =
        (await client.command(['MGET', ...names.map(_server)]))! as List;
    final dead = {
      for (var i = 0; i < names.length; i++)
        if (alive[i] == null) names[i],
    };
    final gone = [
      for (final m in members)
        if (dead.contains(m.server)) m.socket,
    ];
    if (gone.isNotEmpty) {
      await client.command(['HDEL', _members(channel), ...gone]);
    }
    return members.where((m) => !dead.contains(m.server)).toList()
      ..sort((a, b) => a.order.compareTo(b.order));
  }

  /// A presence join under a member limit, atomic: refused (`{0}`) when
  /// the user is not a member and the channel holds the limit's number of
  /// users, else the entry written (`{1, previous entry}`).
  ///
  /// KEYS: the channel's members only, so it runs on a cluster. ARGV:
  /// the socket, the user, the limit, the entry.
  static final RedisScript _joinCapped = RedisScript('''
local users, count, member_already = {}, 0, false
for _, raw in ipairs(redis.call('HVALS', KEYS[1])) do
  local ok, member = pcall(cjson.decode, raw)
  if ok and type(member) == 'table' and type(member.u) == 'string' then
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
          // server, cannot both take the last place. The members of
          // stopped servers go first, so they do not count.
          await _live(channel);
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
          // The user's first connection on any server.
          'added':
              members.where((m) => m.userId == userId).length == 1 &&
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
          await client.command(['SREM', _channels, channel]);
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
            await client.command(['SREM', _channels, name]);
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
