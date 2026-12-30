import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:meta/meta.dart';

import '../database/database_manager.dart';
import '../database/query/query_builder.dart';
import '../database/schema/connection_tables.dart';
import '../database/schema/migration.dart';
import '../database/schema/schema_builder.dart';
import '../foundation/clock.dart';
import '../foundation/config.dart';
import '../server/coordinator_ops.dart';
import 'broadcast_config.dart';

/// Where a [PusherServer] keeps who is on which channel, the members of
/// presence channels and the last event of cache channels: the
/// coordinator (one server, every isolate) or the database
/// ([DatabaseChannelState], several servers). The operations and their
/// results are the coordinator's `ChannelMembershipService`'s.
///
/// A state may tell the servers itself, as it changes the list, that a user
/// joined or left: through the relay, this server too, and with `relayed: true`
/// in its answer. The server then sends the others nothing.
abstract interface class ChannelState {
  /// Runs [op] with [args] on the shared state.
  Future<Object?> call(String op, Map<String, Object?> args);
}

/// Carries the Pusher server's frames to the other servers and theirs to
/// this one (`REVERB_SCALING_ENABLED`): [DatabaseBroadcastRelay], or a
/// driver registered with `ApplicationBuilder.withBroadcastScaling`
/// (package:daravel_redis's Pub/Sub).
abstract interface class BroadcastRelay {
  /// Hands [envelope] (`<except socket>\n<frame>`) to the other servers.
  Future<void> send(String channel, String envelope);

  /// Starts handing the other servers' frames to [deliver] (this isolate's
  /// connections) until [close]; completes once it listens.
  Future<void> start(void Function(String channel, String envelope) deliver);

  /// Stops relaying.
  Future<void> close();
}

/// A [BroadcastRelay] whose connection can be lost, and with it what the other
/// servers send until it is back: Redis' Pub/Sub keeps nothing. (The database
/// does: [DatabaseBroadcastRelay] reads on where it stopped.)
abstract interface class ReconnectingRelay implements BroadcastRelay {
  /// Whether it hears nothing now: its connection is lost. A client that
  /// subscribes to a presence channel waits a moment for it to be back, since
  /// what is sent until then is missing in the list of members it gets.
  bool get away;

  /// An event each time it listens again after it was away, from when it was
  /// started ([start]). The Pusher server then compares the members of the
  /// presence channels it has clients on with what it told them.
  Stream<void> get resumed;
}

/// The channel state and relay of a scaling driver.
typedef BroadcastScaling = ({ChannelState state, BroadcastRelay relay});

/// This server's name among the others when [BroadcastConfig.serverId] is
/// not set: the host and the process, which every worker isolate shares.
String defaultBroadcastServerId() => '${Platform.localHostname}:$pid';

/// Channel state shared by every server through the database
/// (`REVERB_SCALING_ENABLED`): a presence channel's members are the same
/// whichever server a client is connected to, and `member_added` goes out
/// once per user across all of them.
///
/// Each server sends a heartbeat ([beat]); members of a server that has
/// been silent for [liveness] (it crashed) are no longer counted, and
/// [prune] deletes them and tells the clients of the others. A server that
/// lives after all finds that out with its next heartbeat, puts its members
/// back and tells of them.
final class DatabaseChannelState implements ChannelState {
  /// Channel state of the server [server] in [db], kept by the isolate
  /// [worker] (`daravel-worker-N` under a supervisor).
  DatabaseChannelState(
    this.db, {
    required this.server,
    this.worker,
    this.connection,
  });

  /// The database holding the state.
  final DatabaseManager db;

  /// This server's id.
  final String server;

  /// The worker isolate holding this state's connections, when known.
  final String? worker;

  /// Who holds the connections this state records: `<server>/<worker>`.
  /// Each worker isolate beats on its own, so the connections of one that
  /// crashed stop counting after [liveness] while its siblings live on,
  /// and a respawned worker (the same name) forgets its previous life at
  /// its first [beat].
  String get instance => worker == null ? server : '$server/$worker';

  /// The name in the tables: [instance], and which life of it this is. One
  /// that started again has another name than the one that crashed, so
  /// whoever deletes the members of the earlier life leaves the new ones
  /// alone, a server of 1.32 too, for which it is one more server.
  late final String _life =
      '$instance#${Random.secure().nextInt(1 << 32).toRadixString(36)}';

  bool _started = false;

  /// The connections this state holds, by channel and socket: what
  /// [_restore] puts back.
  final Map<String, Map<String, _Present>> _present = {};

  /// The connections whose leave failed, with what was known of them: their
  /// rows may be there still, and [beat] deletes them ([_leaveLate]). Nobody
  /// else would, for as long as this server lives.
  final Map<(String channel, String socket), _Present?> _unleft = {};

  /// Users who may be there after all, and whom [_tellBack] could not tell of
  /// yet.
  final Set<(String channel, String userId)> _untold = {};

  /// How often this server found that others may have taken it for dead.
  int _losses = 0;

  /// With how many heartbeats [_present] is still compared with the table.
  int _restores = 0;

  /// The heartbeat others see ([_now] as it was written).
  int? _seenAt;

  /// The heartbeats in a row, none later than [liveness] after the one
  /// before it, and when the last one was (wall clock).
  int _steady = 0;
  DateTime? _beaten;

  /// Whether this server may take a silent one for dead. After an outage of
  /// the database every server was silent, and the first to be back would
  /// take all the others for dead: it waits for a few heartbeats, in which
  /// those that live send theirs.
  bool get _mayBury => _steady > 3;

  /// The connection of the tables; the default one when null.
  final String? connection;

  /// How long a server may stay silent before its members stop counting.
  static const Duration liveness = Duration(seconds: 30);

  /// How long a cache channel keeps its last frame, as Pusher Channels.
  static const Duration cacheTtl = Duration(minutes: 30);

  static int get _now => Clock.now().toUtc().millisecondsSinceEpoch ~/ 1000;

  QueryBuilder _table(String name) => db.table(name, connection: connection);

  /// The servers whose members count: this one and those heard from lately.
  Future<List<String>> _liveServers() async {
    final rows = await _table('broadcast_servers')
        .where('seen_at', '>', _now - liveness.inSeconds)
        .select(['server'])
        .get();
    return {_life, for (final row in rows) '${row['server']}'}.toList();
  }

  Future<List<Map<String, Object?>>> _members(String channel) async =>
      _table('broadcast_members')
          .where('channel', channel)
          .whereIn('server', await _liveServers())
          .orderBy('id')
          .get();

  /// Says this isolate is alive. The first beat also deletes what a
  /// previous isolate of the same name left (it crashed and this one
  /// replaces it), whose members would otherwise count until it has been
  /// silent for [liveness].
  Future<void> beat() async {
    if (!_started) {
      await _buryEarlierLives();
      _started = true;
    }
    final steady = _steady;
    _steady = 0; // unless this one arrives
    final before = _seenAt;
    final seen = _now;
    final servers = _table('broadcast_servers').where('server', _life);
    if (before == null ||
        // No row, or on MySQL one that holds this very second.
        await servers.update({'seen_at': seen}) == 0 &&
            !await servers.exists()) {
      await _table('broadcast_servers').upsert(
        <String, Object?>{'server': _life, 'seen_at': seen},
        const ['server'],
      );
      // Only now: a connection written until then may be deleted yet.
      if (before != null || _present.isNotEmpty) {
        _lose();
      }
    } else if (_now - before >= liveness.inSeconds) {
      // Long enough not to count: the clients were told that its members left
      // whose other connections did. And a server of 1.32 may have deleted
      // them and left the heartbeat, as it came just then.
      _lose();
    }
    _seenAt = seen;
    final now = DateTime.now();
    final last = _beaten;
    _beaten = now;
    _steady = last != null && now.difference(last) < liveness ? steady + 1 : 1;
    if (_restores > 0) {
      await _restore(all: _restores == 1);
      _restores--;
    }
    if (_untold.isNotEmpty) {
      await _tellBack(const {});
      await db.notify(DatabaseBroadcastRelay.notification, '', connection);
    }
    if (_unleft.isNotEmpty) {
      await _leaveLate();
    }
  }

  /// Makes the leaves up for that failed ([_unleft]), and tells every server's
  /// clients which users are gone with them.
  Future<void> _leaveLate() async {
    final late = [
      for (final MapEntry(key: (channel, socket), value: present)
          in _unleft.entries)
        (channel: channel, socket: socket, present: present),
    ];
    var told = false;
    for (final chunk in _chunks(late, 500)) {
      // Without those that subscribed again meanwhile, and maybe left again.
      final some = [
        for (final one in chunk)
          if (_unleft.containsKey((one.channel, one.socket)) &&
              identical(_unleft[(one.channel, one.socket)], one.present))
            one,
      ];
      if (some.isEmpty) {
        continue;
      }
      final tells = await _keepingOff(some, () => _leaveNow(some));
      told = told || tells;
    }
    if (told) {
      await db.notify(DatabaseBroadcastRelay.notification, '', connection);
    }
  }

  /// Deletes the rows of [some] and tells of the users who are gone with
  /// them; whether there was one to tell of.
  Future<bool> _leaveNow(List<_Late> some) async {
    final gone = await db.transaction(
      () async {
        final pairs = {for (final one in some) (one.channel, one.socket)};
        final held = [
          for (final row
              in await _table('broadcast_members')
                  .where('server', _life)
                  .whereIn(
                    'socket',
                    {for (final one in some) one.socket}.toList(),
                  )
                  .select(['id', 'channel', 'socket', 'user_id'])
                  .get())
            if (pairs.contains(('${row['channel']}', '${row['socket']}'))) row,
        ];
        for (final ids in _chunks([for (final row in held) row['id']], 1000)) {
          await _table('broadcast_members').whereIn('id', ids).delete();
        }
        return _tellGone({
          for (final row in held)
            if (row['user_id'] != null)
              ('${row['channel']}', '${row['user_id']}'),
          // Deleted by the try whose answer was lost.
          for (final (:channel, socket: _, :present) in some)
            if (present?.userId case final userId?) (channel, userId),
        });
      },
      connection: connection,
      attempts: 5,
    );
    for (final (:channel, :socket, :present) in some) {
      _unleft.remove((channel, socket));
      _forgetThat(channel, socket, present);
    }
    await _tellBack(gone);
    return gone.isNotEmpty;
  }

  void _lose() {
    _losses++;
    // Once more with the next heartbeat: a server of 1.32 deletes by the
    // name alone, also after this one. And by then nobody is about to tell
    // that a member left because this server did not count.
    _restores = 2;
  }

  /// Puts the connections back that others deleted, and tells every server's
  /// clients of their users: they were told that those left. With [all] of
  /// every user, also of those nobody deleted; a client that knows one does
  /// not hear of it again.
  Future<void> _restore({required bool all}) async {
    final mine = [
      for (final MapEntry(key: channel, value: sockets) in _present.entries)
        for (final MapEntry(key: socket, value: present) in sockets.entries)
          (channel: channel, socket: socket, present: present),
    ];
    if (mine.isEmpty) {
      return;
    }
    final there = {
      for (final row in await _table(
        'broadcast_members',
      ).where('server', _life).select(['channel', 'socket']).get())
        ('${row['channel']}', '${row['socket']}'),
    };
    var told = false;
    for (final chunk in _chunks(mine, 1000)) {
      final some = [
        for (final one in chunk)
          if (!one.present.left &&
              identical(_present[one.channel]?[one.socket], one.present) &&
              (all && one.present.userId != null ||
                  !there.contains((one.channel, one.socket))))
            one,
      ];
      if (some.isEmpty) {
        continue;
      }
      told = true;
      await _keepingOff(some, () => _putBack(some, there));
    }
    if (told) {
      await db.notify(DatabaseBroadcastRelay.notification, '', connection);
    }
  }

  /// The connections [_restore] or [_leaveLate] is at, and when it is through
  /// with them. One of them that subscribes again waits for that: what is
  /// written and deleted there is that of the subscription before.
  final Map<(String channel, String socket), Future<void>> _returning = {};

  /// Runs [change] while the connections of [some] that subscribe again wait.
  Future<T> _keepingOff<T>(
    List<_Late> some,
    Future<T> Function() change,
  ) async {
    final done = Completer<void>();
    for (final (:channel, :socket, present: _) in some) {
      _returning[(channel, socket)] = done.future;
    }
    try {
      return await change();
    } finally {
      for (final (:channel, :socket, present: _) in some) {
        unawaited(_returning.remove((channel, socket)));
      }
      done.complete();
    }
  }

  /// Writes those of [some] that are not [there], and tells of all of them.
  Future<void> _putBack(
    List<({String channel, String socket, _Present present})> some,
    Set<(String channel, String socket)> there,
  ) async {
    final rows = [
      for (final (:channel, :socket, :present) in some)
        if (!there.contains((channel, socket))) _row(channel, socket, present),
    ];
    final users = {
      for (final (:channel, socket: _, :present) in some)
        if (present.userId case final userId?)
          (channel, userId): present.userInfo,
    };
    await db.transaction(
      () async {
        if (rows.isNotEmpty) {
          await _table('broadcast_members').insert(rows);
        }
        await _tell([
          for (final MapEntry(key: (channel, userId), value: info)
              in users.entries)
            (channel, _memberAdded(channel, userId, info)),
        ]);
      },
      connection: connection,
      attempts: 5,
    );
    // Those that left as they were written, or told of.
    for (final (:channel, :socket, :present) in some) {
      if (present.left) {
        final left = await _leave(channel, socket, present);
        if (left['removed'] case final String userId) {
          await _tell([(channel, _memberRemoved(channel, userId))]);
        }
      }
    }
  }

  /// Deletes what the earlier lives of this [instance] left.
  Future<void> _buryEarlierLives() async {
    final servers = await _table('broadcast_servers')
        .select(['server', 'seen_at'])
        .get();
    for (final row in servers) {
      final name = '${row['server']}';
      // 1.32 wrote the instance alone.
      if (name == instance || name.startsWith('$instance#') && name != _life) {
        await _bury(name, (row['seen_at']! as num).toInt());
      }
    }
  }

  /// Deletes the dead [server] with the members it held, and tells every
  /// server's clients which users left with it: those with no connection
  /// elsewhere. All of it or nothing: when its heartbeat is no longer the
  /// one of [seenAt] it lives, or another server buried it. A heartbeat that
  /// comes meanwhile waits, and finds no row.
  Future<void> _bury(String server, int seenAt) async {
    final gone = await db.transaction(
      () async {
        final buried = await _table('broadcast_servers')
            .where('server', server)
            .where('seen_at', seenAt)
            .delete();
        if (buried == 0) {
          return <(String, String)>{};
        }
        final held = await _table('broadcast_members')
            .where('server', server)
            .select(['id', 'channel', 'user_id'])
            .lockForUpdate()
            .get();
        // One that joins now is not among those told: it stays, for the next
        // heartbeat of its server, or [_adoptMembers].
        for (final ids in _chunks([for (final row in held) row['id']], 1000)) {
          await _table('broadcast_members').whereIn('id', ids).delete();
        }
        return _tellGone({
          for (final row in held)
            if (row['user_id'] != null)
              ('${row['channel']}', '${row['user_id']}'),
        });
      },
      connection: connection,
      attempts: 5,
    );
    if (gone.isNotEmpty) {
      await _tellBack(gone);
      await db.notify(DatabaseBroadcastRelay.notification, '', connection);
    }
  }

  /// Tells every server's clients that the users in [gone] left, except those
  /// with a connection elsewhere; who they were told of.
  Future<Set<(String channel, String userId)>> _tellGone(
    Set<(String channel, String userId)> gone,
  ) async {
    if (gone.isEmpty) {
      return gone;
    }
    final live = await _liveServers();
    final channels = {for (final (channel, _) in gone) channel}.toList();
    for (final some in _chunks(channels, 200)) {
      for (final row
          in await _table('broadcast_members')
              .whereIn('channel', some)
              .whereIn('server', live)
              .select(['channel', 'user_id'])
              .get()) {
        gone.remove(('${row['channel']}', '${row['user_id']}'));
      }
    }
    await _tell([
      for (final (channel, userId) in gone)
        (channel, _memberRemoved(channel, userId)),
    ]);
    return gone;
  }

  /// Tells of those in [gone] who are there after all, once the transaction
  /// that deleted their rows is through. A server they joined meanwhile may
  /// have seen those rows still, and told nobody. A client that knows one
  /// does not hear of it again. When it fails, [beat] does it.
  Future<void> _tellBack(Set<(String channel, String userId)> gone) async {
    _untold.addAll(gone);
    if (_untold.isEmpty) {
      return;
    }
    gone = {..._untold};
    final live = await _liveServers();
    final back = <(String channel, String userId), String?>{};
    final channels = {for (final (channel, _) in gone) channel}.toList();
    for (final some in _chunks(channels, 200)) {
      for (final row
          in await _table('broadcast_members')
              .whereIn('channel', some)
              .whereIn('server', live)
              .whereNotNull('user_id')
              .select(['channel', 'user_id', 'user_info'])
              .get()) {
        final user = ('${row['channel']}', '${row['user_id']}');
        if (gone.contains(user)) {
          back[user] ??= row['user_info'] as String?;
        }
      }
    }
    await _tell([
      for (final MapEntry(key: (channel, userId), value: info) in back.entries)
        (channel, _memberAdded(channel, userId, info)),
    ]);
    _untold.removeAll(gone);
  }

  static Iterable<List<T>> _chunks<T>(List<T> all, int size) sync* {
    for (var i = 0; i < all.length; i += size) {
      yield all.sublist(i, min(i + size, all.length));
    }
  }

  /// Writes frames for the clients of every server, those of this one too.
  Future<void> _tell(List<(String channel, String frame)> frames) async {
    // Several statements: one takes 65 535 values on PostgreSQL and MySQL,
    // and a channel has no limit of members.
    for (final some in _chunks(frames, 1000)) {
      await _table('broadcast_messages').insert([
        for (final (channel, frame) in some)
          <String, Object?>{
            // No server's own: each one reads it for its clients.
            'origin': '',
            'channel': channel,
            'frame': frame,
            'created_at': _now,
          },
      ]);
    }
  }

  /// What the Pusher server sends when [userId]'s last connection leaves
  /// [topic], to everybody. Another application's topic is
  /// `<app id>:<channel>`, and its clients know the channel alone.
  static String _memberRemoved(String topic, String userId) =>
      _memberEvent('removed', topic, {'user_id': userId});

  /// The same for a user who joined, with the JSON of the user info.
  static String _memberAdded(String topic, String userId, String? userInfo) =>
      _memberEvent('added', topic, {
        'user_id': userId,
        if (userInfo != null) 'user_info': jsonDecode(userInfo),
      });

  static String _memberEvent(
    String what,
    String topic,
    Map<String, Object?> data,
  ) {
    final frame = jsonEncode({
      'event': 'pusher_internal:member_$what',
      'data': jsonEncode(data),
      'channel': topic.substring(topic.indexOf(':') + 1),
    });
    return '\n$frame';
  }

  /// Forgets servers silent for twice [liveness] with their members, whose
  /// leaving the clients of the others are told, and expired cache channels;
  /// without a relay also relayed messages older than a minute, which
  /// [DatabaseBroadcastRelay] deletes itself.
  Future<void> prune() async {
    final now = _now;
    if (_mayBury) {
      await _adoptMembers(now);
      final dead = await _table('broadcast_servers')
          .where('seen_at', '<=', now - 2 * liveness.inSeconds)
          .select(['server', 'seen_at'])
          .get();
      for (final row in dead) {
        await _bury('${row['server']}', (row['seen_at']! as num).toInt());
      }
    }
    if (!_relayed) {
      await _table('broadcast_messages')
          .where('created_at', '<', now - 60)
          .delete();
    }
    await _table('broadcast_cache').where('expires_at', '<=', now).delete();
  }

  /// Whether a relay runs with this state, which deletes the messages.
  bool _relayed = false;

  /// Lists the servers that hold members and are not listed, as silent for
  /// ever: one that was buried, and died with a join of it on its way.
  /// Nothing else would find those members. One that lives says so with its
  /// next heartbeat.
  Future<void> _adoptMembers(int now) async {
    final lost = await _table('broadcast_members')
        .where('created_at', '<=', now - 2 * liveness.inSeconds)
        .whereNotIn('server', _table('broadcast_servers').select(['server']))
        .distinct()
        .select(['server'])
        .get();
    if (lost.isNotEmpty) {
      await _table('broadcast_servers').insertOrIgnore([
        for (final row in lost)
          <String, Object?>{'server': row['server'], 'seen_at': 0},
      ]);
    }
  }

  @override
  Future<Object?> call(String op, Map<String, Object?> args) async {
    final call = ChannelsOp.decode(op, args);
    switch (call) {
      case JoinChannel(
        :final channel,
        :final socket,
        :final userId,
        :final userInfo,
        :final maxMembers,
      ):
        return _join(channel, socket, userId, userInfo, maxMembers ?? 0);
      case LeaveChannel(:final channel, :final socket):
        return _leave(channel, socket);
      case DescribeChannel(:final channel):
        final rows = await _members(channel);
        return {
          'occupied': rows.isNotEmpty,
          'subscription_count': rows.length,
          'user_count': _users(rows).length,
        };
      case ListChannels(:final prefix):
        final rows = await _table('broadcast_members')
            .whereIn('server', await _liveServers())
            .select(['channel'])
            .get();
        final counts = <String, int>{};
        for (final row in rows) {
          final name = '${row['channel']}';
          if (name.startsWith(prefix)) {
            counts[name] = (counts[name] ?? 0) + 1;
          }
        }
        return counts;
      case ListUsers(:final channel):
        return _users(await _members(channel)).keys.toList();
      case ListMembers(:final channels):
        return _listMembers(channels);
      case CountConnections():
        final rows = await _table('broadcast_members')
            .whereIn('server', await _liveServers())
            .select(['channel', 'socket'])
            .get();
        return {
          for (final row in rows)
            if (call.counts('${row['channel']}')) row['socket'],
        }.length;
      case CacheFrame(:final channel, :final frame):
        await _table('broadcast_cache').upsert(
          <String, Object?>{
            'channel': channel,
            'frame': frame,
            'expires_at': _now + cacheTtl.inSeconds,
          },
          const ['channel'],
        );
        return null;
      case CachedFrame(:final channel):
        final row = await _table('broadcast_cache')
            .where('channel', channel)
            .where('expires_at', '>', _now)
            .first();
        return row?['frame'];
      // The connection quota is the coordinator's alone: the Pusher server
      // asks it there, whatever holds the channels.
      case OpenConnection() || CloseConnection() || null:
        throw StateError('Unknown channels operation [$op].');
    }
  }

  /// The users on [channels], and those whose servers are all silent: they do
  /// not count, and are not gone before somebody has buried them.
  Future<Map<String, Object?>> _listMembers(List<String> channels) async {
    final live = (await _liveServers()).toSet();
    final rows = await _table('broadcast_members')
        .whereIn('channel', channels)
        .whereNotNull('user_id')
        .orderBy('id')
        .get();
    final byChannel = {
      for (final channel in channels) channel: <Map<String, Object?>>[],
    };
    for (final row in rows) {
      byChannel['${row['channel']}']?.add(row);
    }
    return byChannel.map((channel, rows) => MapEntry(channel, _by(live, rows)));
  }

  /// The users in [rows], by whether a server of theirs is among those that
  /// [live].
  static Map<String, Object?> _by(
    Set<String> live,
    List<Map<String, Object?>> rows,
  ) {
    final members = _users([
      for (final row in rows)
        if (live.contains('${row['server']}')) row,
    ]);
    return {
      'members': members,
      'silent': {
        for (final row in rows)
          if (!members.containsKey('${row['user_id']}')) '${row['user_id']}',
      }.toList(),
    };
  }

  Future<Map<String, Object?>> _join(
    String channel,
    String socket,
    String? userId,
    Object? userInfo,
    int maxMembers,
  ) async {
    final present = _Present(
      userId,
      userInfo == null ? null : jsonEncode(userInfo),
    );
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
        present,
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
    _Present present,
    int maxMembers,
    _Present? before,
  ) async {
    final userId = present.userId;
    // The clients may have been told that the user left, while this server was
    // silent. One that knows the user does not hear of it again.
    var added = userId != null && before != null && _restores > 0;
    while (true) {
      final losses = _losses;
      final joined = userId != null && maxMembers > 0
          ? await _writeCapped(channel, socket, present, maxMembers)
          : await _write(channel, socket, present);
      if (joined['full'] == true) {
        _forget(channel, socket);
        if (before != null) {
          // Refused as another user: it is on the channel as it was.
          (_present[channel] ??= {})[socket] = before;
        }
        return joined;
      }
      (_present[channel] ??= {})[socket] = present;
      added = added || joined['added'] == true;
      if (losses == _losses) {
        return {...joined, 'added': added};
      }
      // This server was taken for dead as the row was on its way, and did
      // not know of it as it put the others back: written again, and told.
      added = userId != null;
    }
  }

  /// [_forget], unless the socket subscribed again since.
  void _forgetThat(String channel, String socket, _Present? present) {
    if (identical(_present[channel]?[socket], present)) {
      _forget(channel, socket);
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

  /// A new user past the limit is refused, nothing written. The count and the
  /// write hold the channel's lock, so joins at once, on any server, cannot
  /// both take the last place.
  Future<Map<String, Object?>> _writeCapped(
    String channel,
    String socket,
    _Present present,
    int maxMembers,
  ) => db.transaction(
    () async {
      await _lockChannel(channel);
      final users = _users(await _members(channel));
      if (!users.containsKey(present.userId) && users.length >= maxMembers) {
        return {'full': true, 'added': false, 'members': null};
      }
      return _write(channel, socket, present);
    },
    connection: connection,
    // Joins at once on MySQL and MariaDB are expected to deadlock on the gap
    // locks of an empty channel: the server rolls one back, and the attempts
    // run it again (each deadlock lets one through).
    attempts: 12,
  );

  /// Makes the joins of [channel] wait for each other until the
  /// transaction ends: an advisory lock on PostgreSQL, the write lock
  /// SQLite's transactions take, a lock on the channel's rows (and the
  /// gap where new ones go) elsewhere.
  Future<void> _lockChannel(String channel) async {
    switch ((await db.executor(connection)).dialect) {
      case .postgres:
        await db.select('SELECT pg_advisory_xact_lock(hashtext(?))', [
          'daravel_presence:$channel',
        ], connection);
      case .sqlite:
        break;
      default:
        await _table('broadcast_members')
            .where('channel', channel)
            .select(['id'])
            .lockForUpdate()
            .get();
    }
  }

  Future<Map<String, Object?>> _write(
    String channel,
    String socket,
    _Present present,
  ) async {
    final userId = present.userId;
    // A connection subscribing to a channel it is on already (Pusher
    // clients may) replaces its row, as Reverb replaces its entry: a
    // second row was never deleted and kept the user present for ever.
    final all = await _mine(channel, socket).get();
    final previous = all.where((row) => row['user_id'] == userId).firstOrNull;
    if (previous != null) {
      // In place: between a delete and an insert the user is not there for
      // whoever reads the list, and nobody tells them of it afterwards.
      final mine = _mine(channel, socket).where('id', previous['id']);
      if (await mine.update({
                'user_info': present.userInfo,
                'created_at': _now,
              }) ==
              0 &&
          !await mine.exists()) {
        // Deleted meanwhile; on MySQL also one that is as it was.
        await _table('broadcast_members')
            .insert(_row(channel, socket, present));
      }
      if (all.length > 1) {
        // Written twice by an older version.
        await _mine(channel, socket).whereIn('id', [
          for (final row in all)
            if (!identical(row, previous)) row['id'],
        ]).delete();
      }
    } else {
      if (all.isNotEmpty) {
        await _mine(channel, socket).delete();
      }
      await _table('broadcast_members').insert(_row(channel, socket, present));
    }
    if (userId == null) {
      return {'added': false, 'members': null};
    }
    final rows = await _members(channel);
    final first = rows
        .where((row) => '${row['user_id']}' == userId)
        .firstOrNull;
    return {
      // The user's first connection on any server. The one with the lowest
      // id, not the only one: of two that join at once each may see both,
      // and then neither was the only one. Both may be told as first, when
      // the lower id commits later; a client hears one of them.
      'added': '${first?['socket']}' == socket && previous == null,
      'members': _users(rows),
    };
  }

  Map<String, Object?> _row(String channel, String socket, _Present present) =>
      {
        'server': _life,
        'socket': socket,
        'channel': channel,
        'user_id': present.userId,
        'user_info': present.userInfo,
        'created_at': _now,
      };

  /// This isolate's rows of [socket] on [channel].
  QueryBuilder _mine(String channel, String socket) =>
      _table('broadcast_members')
          .where('channel', channel)
          .where('socket', socket)
          .where('server', _life);

  Future<Map<String, Object?>> _leave(
    String channel,
    String socket, [
    _Present? leaving,
  ]) async {
    // Remembered until it is done: a row that is not there was deleted with
    // those of a server taken for dead, or by a try whose answer was lost,
    // and the clients may show the user still.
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

  Future<Map<String, Object?>> _leaveAs(
    String channel,
    String socket,
    _Present? known,
  ) async {
    final row = await _mine(channel, socket).first();
    if (row != null) {
      // Every row of it: rows written twice before this fix go too.
      await _mine(channel, socket).delete();
    }
    final userId = row == null ? known?.userId : row['user_id'];
    if (userId == null) {
      _forgetThat(channel, socket, known);
      return {'removed': null};
    }
    final others = (await _members(channel))
        .where((other) => '${other['user_id']}' == '$userId');
    _forgetThat(channel, socket, known);
    return {
      // The user's last connection on any server.
      'removed': others.isEmpty ? '$userId' : null,
    };
  }

  /// user id → user info, in join order.
  static Map<String, Object?> _users(List<Map<String, Object?>> rows) {
    final users = <String, Object?>{};
    for (final row in rows) {
      final id = row['user_id'];
      if (id != null) {
        users.putIfAbsent('$id', () {
          final info = row['user_info'];
          return info is String ? jsonDecode(info) : null;
        });
      }
    }
    return users;
  }
}

/// The wait of all who asked the relay for one read: until it is over, or
/// took a second.
final class _Asked {
  _Asked() {
    _limit = Timer(const Duration(seconds: 1), done.complete);
  }

  final Completer<void> done = Completer<void>();
  late final Timer _limit;

  void complete() {
    _limit.cancel();
    if (!done.isCompleted) {
      done.complete();
    }
  }
}

/// A connection whose state is made up for, and what is known of it.
typedef _Late = ({String channel, String socket, _Present? present});

/// A connection on a channel, as [DatabaseChannelState] keeps it: the user on
/// a presence channel, and the JSON of the user info.
final class _Present {
  _Present(this.userId, this.userInfo);

  final String? userId;
  final String? userInfo;

  /// Whether it is leaving: it is not put back.
  bool left = false;
}

/// Relays the Pusher server's frames between servers through the database
/// (`REVERB_SCALING_ENABLED`), as Reverb does through Redis: [send] stores
/// a frame, and every isolate of every other server reads it ([start]) and
/// hands it to its own connections.
///
/// PostgreSQL wakes the readers with `NOTIFY`; other databases are read
/// every [poll]. Ids are given out as frames are written, and seen as they
/// are committed: a reader remembers the ids it came past that were not
/// there, and delivers a frame that is committed after later ones (two
/// servers inserting at once, a transaction that takes its time) up to a
/// minute after them, once. Frames are deleted a minute after they were to
/// be seen.
final class DatabaseBroadcastRelay implements BroadcastRelay {
  /// Relays messages between servers through [db], polling every [poll].
  DatabaseBroadcastRelay(
    this.db, {
    required this.state,
    this.connection,
    this.poll = const Duration(milliseconds: 100),
    this.onError,
  });

  /// The database relaying the messages.
  final DatabaseManager db;

  /// Sends the heartbeat and prunes as the relay runs.
  final DatabaseChannelState state;

  /// The connection of the tables; the default one when null.
  final String? connection;

  /// How often new messages are read.
  final Duration poll;

  /// Called when relaying fails.
  final void Function(Object error)? onError;

  /// The notification that wakes the readers.
  static const String notification = 'daravel_broadcast';

  /// How long a frame is kept after it could be read, and how long an id
  /// that was not there is looked for.
  @internal
  @visibleForTesting
  Duration kept = const Duration(minutes: 1);

  /// How long it is looked for with every read; then once a second.
  static const Duration _missingYoung = Duration(seconds: 2);

  /// The most gaps remembered, the oldest forgotten first: with servers
  /// that write to a database each (`auto_increment_increment`), most ids
  /// never come, and each frame leaves a gap. Those of a minute, with 80
  /// frames a second.
  static const int _mostGaps = 5000;

  /// The most gaps named in one statement. What SQLite needs for one grows
  /// much faster than the gaps in it: seconds for 5000 at once, in which the
  /// isolate stands still, and about 0.2 s for them in parts.
  static const int _gapsAtOnce = 250;

  /// The most frames read at once.
  static const int _batch = 1000;

  /// How far back the start looks for ids that are not there yet.
  static const int _startBack = 1000;

  /// This server's id.
  String get server => state.server;

  bool _running = false;
  bool _closed = false;
  Future<void>? _loop;

  /// The next wait between reads: [poll] while frames flow, doubling up to
  /// [idlePoll] while none do, so idle isolates stop querying ten times a
  /// second each.
  late Duration _wait = poll;

  /// The longest wait between reads of an idle relay (without `NOTIFY`):
  /// a second, or [poll] when that is longer.
  Duration get idlePoll =>
      poll > const Duration(seconds: 1) ? poll : const Duration(seconds: 1);
  Completer<void>? _wake;

  /// Those who wait for what the next read brings ([caughtUp]), and those the
  /// reads of now are for.
  _Asked? _asked;
  _Asked? _asking;
  int _highest = 0;

  /// The ids below [_highest] that were not there, by when they were passed.
  final List<_Gap> _gaps = [];

  /// The frames there were as they were deleted last ([_prune]): the ids
  /// above `after` up to `highest` without the gaps.
  ({int after, int highest, List<_Gap> gaps}) _seen = (
    after: 0,
    highest: 0,
    gaps: const [],
  );

  /// When all of [_gaps] were looked for last.
  DateTime _lookedAt = DateTime.now();

  QueryBuilder get _messages =>
      db.table('broadcast_messages', connection: connection);

  /// Stores [envelope] (`<except socket>\n<frame>`) for the other servers.
  @override
  Future<void> send(String channel, String envelope) async {
    // Activity here: others are likely to answer, read at full pace.
    _wait = poll;
    await _messages.insert(<String, Object?>{
      'origin': server,
      'channel': channel,
      'frame': envelope,
      'created_at': Clock.now().toUtc().millisecondsSinceEpoch ~/ 1000,
    });
    await db.notify(notification, '', connection);
  }

  /// Starts reading the other servers' frames into [deliver] until [close].
  /// Fails when the database does not say where the frames of now begin, and
  /// can be called again then.
  @override
  Future<void> start(void Function(String channel, String envelope) deliver) {
    if (_running) {
      return Future<void>.value();
    }
    _running = true;
    state._relayed = true;
    final ready = Completer<void>();
    _loop = _run(deliver, ready);
    return ready.future;
  }

  Future<void> _run(
    void Function(String channel, String envelope) deliver,
    Completer<void> ready,
  ) async {
    StreamSubscription<String>? wakeups;
    try {
      await state.beat();
      _highest = ((await _messages.max('id')) as num?)?.toInt() ?? 0;
      // Frames sent before this server started are not for its clients;
      // those on their way are.
      final ids = [
        for (final row
            in await _messages
                .where('id', '>', _highest - _startBack)
                .where('id', '<=', _highest)
                .select(['id'])
                .orderBy('id')
                .get())
          (row['id']! as num).toInt(),
      ];
      final now = DateTime.now();
      final after = max(_highest - _startBack, 0);
      var before = after;
      for (final id in ids) {
        _passed(before, id, now);
        before = id;
      }
      // Which of those further back are there nobody asked: they are deleted
      // a minute later than the others.
      _seen = (after: after, highest: _highest, gaps: [..._gaps]);
    } on Object catch (error, stackTrace) {
      // Not read on without its place: every frame kept, sent before this
      // server started, would go to its clients as a new one.
      _running = false;
      state._relayed = false;
      ready.completeError(_explained(error), stackTrace);
      return;
    }
    try {
      final stream = await db.notifications(
        notification,
        connection: connection,
      );
      wakeups = stream?.listen(
        (_) {
          final wake = _wake;
          if (wake != null && !wake.isCompleted) {
            wake.complete();
          }
        },
        // The LISTEN connection could not be opened, or LISTEN failed:
        // reported, and the loop reads at the pace of [poll] again, as a
        // server without notifications does.
        onError: (Object error) {
          onError?.call(error);
          final failed = wakeups;
          wakeups = null;
          unawaited(failed?.cancel());
        },
      );
    } catch (error) {
      onError?.call(error);
    } finally {
      ready.complete();
    }
    var lastBeat = DateTime.now();
    var lastPrune = DateTime.now();
    while (!_closed) {
      if (_asking == null) {
        _asking = _asked;
        _asked = null;
      }
      var more = false;
      try {
        final int fresh;
        try {
          (fresh, :more) = await _read(deliver);
        } finally {
          if (!more) {
            _asking?.complete();
            _asking = null;
          }
        }
        _wait = fresh > 0 ? poll : _slower(_wait);
        final now = DateTime.now();
        if (now.difference(lastBeat) >= const Duration(seconds: 10)) {
          lastBeat = now;
          await state.beat();
        }
        if (now.difference(lastPrune) >= kept) {
          lastPrune = now;
          await state.prune();
          await _prune();
        }
      } catch (error) {
        onError?.call(error);
      }
      if (more) {
        continue; // what is new comes after that
      }
      // Notified servers still read once a second, in case one was missed.
      await _sleep(wakeups == null ? _wait : const Duration(seconds: 1));
    }
    _asking?.complete();
    _asked?.complete();
    await wakeups?.cancel();
  }

  /// Completes once the frames there are now were handed out, or could not be
  /// read: with a read that begins at once, or as many as it takes. All who
  /// ask meanwhile wait for the same, a second at most, also when the relay
  /// stands still.
  @internal
  Future<void> caughtUp() {
    if (!_running || _closed) {
      return Future<void>.value();
    }
    var asked = _asked;
    if (asked == null || asked.done.isCompleted) {
      // Not that of one who waited a second in vain.
      asked = _asked = _Asked();
    }
    if (_wake case final wake? when !wake.isCompleted) {
      wake.complete();
    }
    return asked.done.future;
  }

  /// [error], and what to do when it is a table missing on a [connection] of
  /// its own.
  Object _explained(Object error) {
    final advice = const CreateBroadcastingTables().whenMissing(
      error,
      db,
      connection,
    );
    return advice == null ? error : StateError('$error $advice');
  }

  Future<void> _sleep(Duration duration) async {
    if (_asking != null || _asked != null) {
      return; // there was more, or somebody asked since the read before
    }
    final wake = _wake = Completer<void>();
    final timer = Timer(duration, () {
      if (!wake.isCompleted) {
        wake.complete();
      }
    });
    await wake.future;
    timer.cancel();
    _wake = null;
  }

  Duration _slower(Duration wait) {
    final doubled = wait * 2;
    return doubled > idlePoll ? idlePoll : doubled;
  }

  /// Deletes the frames this server saw the last time, [kept] ago, whatever
  /// time is written in them: that is the time they were sent, and one whose
  /// transaction took a minute is to be read by the other servers yet.
  Future<void> _prune() async {
    final seen = _seen;
    _seen = (after: 0, highest: _highest, gaps: [..._gaps]);
    // In the order of their ids, as they were passed.
    final parts = DatabaseChannelState._chunks(seen.gaps, _gapsAtOnce).toList();
    var after = seen.after;
    for (var i = 0; i < parts.length - 1; i++) {
      final gaps = parts[i];
      await _deleteBetween(after, gaps.last.last, gaps);
      after = gaps.last.last;
    }
    await _deleteBetween(after, seen.highest, parts.lastOrNull ?? const []);
  }

  /// Deletes the frames above [after], up to [last], that are in no gap.
  Future<void> _deleteBetween(int after, int last, List<_Gap> gaps) async {
    final frames = _messages.where('id', '>', after).where('id', '<=', last);
    for (final gap in gaps) {
      frames.whereNotBetween('id', gap.first, gap.last);
    }
    await frames.delete();
  }

  /// Reads the frames not seen yet; returns how many there were, and whether
  /// there may be more.
  Future<(int, {bool more})> _read(
    void Function(String channel, String envelope) deliver,
  ) async {
    void hand(Map<String, Object?> row) {
      if (row['origin'] != server) {
        deliver('${row['channel']}', '${row['frame']}');
      }
    }

    final now = DateTime.now();
    var fresh = 0;
    if (_missing(now) case (final parts, :final all)) {
      for (final missing in parts) {
        final rows = await missing.orderBy('id').limit(_batch).get();
        for (final row in rows) {
          _found((row['id']! as num).toInt());
          fresh++;
          hand(row);
        }
        if (rows.length == _batch) {
          // More of them: what comes after those is for the next read, which
          // looks for all of them again.
          if (all) {
            _lookedAt = DateTime.fromMillisecondsSinceEpoch(0);
          }
          return (fresh, more: true);
        }
      }
      if (all) {
        // Given up once they were looked for after that time, not before: a
        // frame may have come since the last look.
        _gaps.removeWhere((gap) => now.difference(gap.since) > kept);
      }
    }
    final rows = await _messages
        .where('id', '>', _highest)
        .orderBy('id')
        .limit(_batch)
        .get();
    for (final row in rows) {
      final id = (row['id']! as num).toInt();
      _passed(_highest, id, now);
      _highest = id;
      fresh++;
      hand(row);
    }
    return (fresh, more: rows.length == _batch);
  }

  /// Remembers the ids between [before] and [id], when there are any.
  void _passed(int before, int id, DateTime now) {
    if (id > before + 1) {
      _gaps.add(_Gap(before + 1, id - 1, now));
      if (_gaps.length > _mostGaps) {
        _gaps.removeAt(0);
      }
    }
  }

  /// The frames of the ids that were not there, to be looked for [now], in
  /// statements of [_gapsAtOnce], and whether these are all of them; null when
  /// there are none.
  (List<QueryBuilder>, {bool all})? _missing(DateTime now) {
    if (_gaps.isEmpty) {
      return null;
    }
    var wanted = _gaps;
    final all = now.difference(_lookedAt) >= const Duration(seconds: 1);
    if (all) {
      _lookedAt = now;
    } else {
      wanted = [
        for (final gap in _gaps)
          if (now.difference(gap.since) < _missingYoung) gap,
      ];
    }
    if (wanted.isEmpty) {
      return null;
    }
    return (
      [
        for (final gaps in DatabaseChannelState._chunks(wanted, _gapsAtOnce))
          _within(gaps),
      ],
      all: all,
    );
  }

  /// The frames with the ids in [gaps].
  QueryBuilder _within(List<_Gap> gaps) =>
      _messages.where((QueryBuilder query) {
        query.whereIn('id', [
          for (final gap in gaps)
            if (gap.first == gap.last) gap.first,
        ]);
        for (final gap in gaps) {
          if (gap.first != gap.last) {
            query.orWhereBetween('id', gap.first, gap.last);
          }
        }
      });

  /// [id] was there after all: what is left of its gap is still missing.
  void _found(int id) {
    final at = _gaps.indexWhere((gap) => gap.first <= id && id <= gap.last);
    if (at < 0) {
      return;
    }
    final gap = _gaps[at];
    _gaps.replaceRange(at, at + 1, [
      if (gap.first < id) _Gap(gap.first, id - 1, gap.since),
      if (id < gap.last) _Gap(id + 1, gap.last, gap.since),
    ]);
  }

  /// Stops reading, once the read in progress (if any) is done: the
  /// application closes the database right after.
  @override
  Future<void> close() async {
    _closed = true;
    final wake = _wake;
    if (wake != null && !wake.isCompleted) {
      wake.complete();
    }
    await _loop;
  }
}

/// The ids [first] to [last] of relayed frames that were not there when a
/// reader came past them, at [since] (wall clock).
final class _Gap {
  const _Gap(this.first, this.last, this.since);

  final int first;
  final int last;
  final DateTime since;
}

/// The tables of `REVERB_SCALING_ENABLED`: relayed frames, channel
/// members, server heartbeats and cache channels.
///
/// They are made on `REVERB_SCALING_CONNECTION`, where the servers read and
/// write them, else on the connection of the migrations.
final class CreateBroadcastingTables extends Migration with ConnectionTables {
  /// The migration creating the broadcasting relay tables.
  const CreateBroadcastingTables();

  @override
  String get name => '0001_01_01_000003_create_broadcasting_tables';

  @internal
  @override
  String get connectionSetting => 'REVERB_SCALING_CONNECTION';

  /// That of another scaling driver is no database connection.
  @internal
  @override
  String? configuredConnection(ConfigRepository config) {
    if (!config.hasSection<BroadcastConfig>()) {
      return null;
    }
    final scaling = config.section<BroadcastConfig>();
    return scaling.scalingDriver == 'database'
        ? scaling.scalingConnection
        : null;
  }

  @internal
  @override
  List<String> get connectionTables => const [
    'broadcast_messages',
    'broadcast_members',
    'broadcast_servers',
    'broadcast_cache',
  ];

  @internal
  @override
  Future<void> createTables(SchemaBuilder schema) async {
    await schema.createIfNotExists('broadcast_messages', (table) {
      table.id();
      table.string('origin');
      table.string('channel');
      table.longText('frame');
      table.unsignedInteger('created_at').index();
    });
    await schema.createIfNotExists('broadcast_members', (table) {
      table.id();
      table.string('server').index();
      table.string('socket');
      table.string('channel').index();
      table.string('user_id').nullable();
      table.text('user_info').nullable();
      table.unsignedInteger('created_at');
    });
    await schema.createIfNotExists('broadcast_servers', (table) {
      table.string('server').primary();
      table.unsignedInteger('seen_at');
    });
    await schema.createIfNotExists('broadcast_cache', (table) {
      table.string('channel').primary();
      table.longText('frame');
      table.unsignedInteger('expires_at');
    });
  }
}
