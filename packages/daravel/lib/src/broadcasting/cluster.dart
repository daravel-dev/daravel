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
/// [prune] deletes them and tells the clients of the others.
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

  bool _started = false;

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
    return {instance, for (final row in rows) '${row['server']}'}.toList();
  }

  Future<List<Map<String, Object?>>> _members(String channel) async =>
      _table('broadcast_members')
          .where('channel', channel)
          .whereIn('server', await _liveServers())
          .orderBy('id')
          .get();

  /// Says this isolate is alive. The first beat also deletes what a
  /// previous isolate of the same name left (it crashed and this one
  /// replaces it), whose members would otherwise count again.
  Future<void> beat() async {
    if (!_started) {
      await _bury(instance);
      _started = true;
    }
    final steady = _steady;
    _steady = 0; // unless this one arrives
    await _table('broadcast_servers').upsert(
      <String, Object?>{'server': instance, 'seen_at': _now},
      const ['server'],
    );
    final now = DateTime.now();
    final last = _beaten;
    _beaten = now;
    _steady = last != null && now.difference(last) < liveness ? steady + 1 : 1;
  }

  /// Deletes the members the dead [server] held, and tells every server's
  /// clients which users left with it: those with no connection elsewhere.
  Future<void> _bury(String server) async {
    final channels = [
      for (final row
          in await _table('broadcast_members')
              .where('server', server)
              .whereNotNull('user_id')
              .distinct()
              .select(['channel'])
              .orderBy('channel')
              .get())
        '${row['channel']}',
    ];
    const many = 200;
    for (var i = 0; i < channels.length; i += many) {
      final some = channels.sublist(i, min(i + many, channels.length));
      // Deleted and told in one step. Of several servers at it at once the
      // first deletes the rows, and the others find none.
      await db.transaction(
        () async {
          QueryBuilder held() =>
              _table('broadcast_members')
                  .where('server', server)
                  .whereIn('channel', some);
          final gone = {
            for (final row
                in await held()
                    .select(['channel', 'user_id'])
                    .lockForUpdate()
                    .get())
              if (row['user_id'] != null)
                ('${row['channel']}', '${row['user_id']}'),
          };
          if (gone.isEmpty) {
            return;
          }
          await held().delete();
          for (final row
              in await _table('broadcast_members')
                  .whereIn('channel', some)
                  .whereIn('server', await _liveServers())
                  .select(['channel', 'user_id'])
                  .get()) {
            gone.remove(('${row['channel']}', '${row['user_id']}'));
          }
          final frames = [
            for (final (channel, userId) in gone)
              <String, Object?>{
                // No server's own: each one reads it for its clients, this
                // one too.
                'origin': '',
                'channel': channel,
                'frame': _memberRemoved(channel, userId),
                'created_at': _now,
              },
          ];
          // Several statements: one takes 65 535 values on PostgreSQL and
          // MySQL, and a channel has no limit of members.
          const rows = 1000;
          for (var i = 0; i < frames.length; i += rows) {
            await _table('broadcast_messages')
                .insert(frames.sublist(i, min(i + rows, frames.length)));
          }
        },
        connection: connection,
        attempts: 5,
      );
    }
    await _table('broadcast_members').where('server', server).delete();
    if (channels.isNotEmpty) {
      await db.notify(DatabaseBroadcastRelay.notification, '', connection);
    }
  }

  /// What the Pusher server sends when [userId]'s last connection leaves
  /// [topic], to everybody. Another application's topic is
  /// `<app id>:<channel>`, and its clients know the channel alone.
  static String _memberRemoved(String topic, String userId) {
    final frame = jsonEncode({
      'event': 'pusher_internal:member_removed',
      'data': jsonEncode({'user_id': userId}),
      'channel': topic.substring(topic.indexOf(':') + 1),
    });
    return '\n$frame';
  }

  /// Forgets servers silent for twice [liveness] with their members, whose
  /// leaving the clients of the others are told, relayed messages older
  /// than a minute and expired cache channels.
  Future<void> prune() async {
    final now = _now;
    final dead = [
      for (final row
          in await _table('broadcast_servers')
              .where('seen_at', '<=', now - 2 * liveness.inSeconds)
              .select(['server'])
              .get())
        '${row['server']}',
    ];
    if (_mayBury) {
      for (final server in dead) {
        await _bury(server);
        await _table('broadcast_servers')
            .where('server', server)
            // Unless it came back meanwhile.
            .where('seen_at', '<=', now - 2 * liveness.inSeconds)
            .delete();
      }
    }
    await _table('broadcast_messages')
        .where('created_at', '<', now - 60)
        .delete();
    await _table('broadcast_cache').where('expires_at', '<=', now).delete();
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
      case CountConnections():
        final rows = await _table('broadcast_members')
            .whereIn('server', await _liveServers())
            .select(['socket'])
            .get();
        return {for (final row in rows) row['socket']}.length;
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

  Future<Map<String, Object?>> _join(
    String channel,
    String socket,
    String? userId,
    Object? userInfo,
    int maxMembers,
  ) async {
    if (userId != null && maxMembers > 0) {
      // A new user past the limit is refused, nothing written. The count
      // and the write hold the channel's lock, so joins at once, on any
      // server, cannot both take the last place.
      return db.transaction(
        () async {
          await _lockChannel(channel);
          final users = _users(await _members(channel));
          if (!users.containsKey(userId) && users.length >= maxMembers) {
            return {'full': true, 'added': false, 'members': null};
          }
          return _write(channel, socket, userId, userInfo);
        },
        connection: connection,
        // Joins at once on MySQL and MariaDB are expected to deadlock on
        // the gap locks of an empty channel: the server rolls one back,
        // and the attempts run it again (each deadlock lets one through).
        attempts: 12,
      );
    }
    return _write(channel, socket, userId, userInfo);
  }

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
    String? userId,
    Object? userInfo,
  ) async {
    // A connection subscribing to a channel it is on already (Pusher
    // clients may) replaces its row, as Reverb replaces its entry: a
    // second row was never deleted and kept the user present for ever.
    final previous = await _mine(channel, socket).first();
    if (previous != null) {
      await _mine(channel, socket).delete();
    }
    await _table('broadcast_members').insert(<String, Object?>{
      'server': instance,
      'socket': socket,
      'channel': channel,
      'user_id': userId,
      'user_info': userInfo == null ? null : jsonEncode(userInfo),
      'created_at': _now,
    });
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
      'added':
          '${first?['socket']}' == socket &&
          (previous == null || '${previous['user_id']}' != userId),
      'members': _users(rows),
    };
  }

  /// This isolate's rows of [socket] on [channel].
  QueryBuilder _mine(String channel, String socket) =>
      _table('broadcast_members')
          .where('channel', channel)
          .where('socket', socket)
          .where('server', instance);

  Future<Map<String, Object?>> _leave(String channel, String socket) async {
    final row = await _mine(channel, socket).first();
    if (row == null) {
      return {'removed': null};
    }
    // Every row of it: rows written twice before this fix go too.
    await _mine(channel, socket).delete();
    final userId = row['user_id'];
    if (userId == null) {
      return {'removed': null};
    }
    final others = (await _members(channel))
        .where((other) => '${other['user_id']}' == '$userId');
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
/// minute after them, once.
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

  /// How long an id that was not there is looked for: as long as frames are
  /// kept ([DatabaseChannelState.prune]).
  static const Duration _missingFor = Duration(minutes: 1);

  /// How long it is looked for with every read; then once a second.
  static const Duration _missingYoung = Duration(seconds: 2);

  /// The most gaps remembered, the oldest forgotten first: with servers
  /// that write to a database each (`auto_increment_increment`), most ids
  /// never come.
  static const int _mostGaps = 500;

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
  int _highest = 0;

  /// The ids below [_highest] that were not there, by when they were passed.
  final List<_Gap> _gaps = [];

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
  @override
  Future<void> start(void Function(String channel, String envelope) deliver) {
    if (_running) {
      return Future<void>.value();
    }
    _running = true;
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
      for (var i = 1; i < ids.length; i++) {
        _passed(ids[i - 1], ids[i], now);
      }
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
      onError?.call(_explained(error));
    } finally {
      ready.complete();
    }
    var lastBeat = DateTime.now();
    var lastPrune = DateTime.now();
    while (!_closed) {
      try {
        final fresh = await _read(deliver);
        _wait = fresh > 0 ? poll : _slower(_wait);
        final now = DateTime.now();
        if (now.difference(lastBeat) >= const Duration(seconds: 10)) {
          lastBeat = now;
          await state.beat();
        }
        if (now.difference(lastPrune) >= const Duration(minutes: 1)) {
          lastPrune = now;
          await state.prune();
        }
      } catch (error) {
        onError?.call(error);
      }
      // Notified servers still read once a second, in case one was missed.
      await _sleep(wakeups == null ? _wait : const Duration(seconds: 1));
    }
    await wakeups?.cancel();
  }

  /// [error], and what to do when it is a table missing on a [connection] of
  /// its own.
  Object _explained(Object error) {
    final advice = const CreateBroadcastingTables().whenMissing(
      error,
      db,
      connection,
    );
    return advice == null ? error : '$error $advice';
  }

  Future<void> _sleep(Duration duration) async {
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

  /// Reads the frames not seen yet; returns how many there were.
  Future<int> _read(
    void Function(String channel, String envelope) deliver,
  ) async {
    void hand(Map<String, Object?> row) {
      if (row['origin'] != server) {
        deliver('${row['channel']}', '${row['frame']}');
      }
    }

    final now = DateTime.now();
    var fresh = 0;
    if (_missing(now) case final missing?) {
      for (final row in await missing.orderBy('id').limit(1000).get()) {
        _found((row['id']! as num).toInt());
        fresh++;
        hand(row);
      }
    }
    final rows = await _messages
        .where('id', '>', _highest)
        .orderBy('id')
        .limit(1000)
        .get();
    for (final row in rows) {
      final id = (row['id']! as num).toInt();
      _passed(_highest, id, now);
      _highest = id;
      fresh++;
      hand(row);
    }
    return fresh;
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

  /// The frames of the ids that were not there, to be looked for [now];
  /// null when there are none.
  QueryBuilder? _missing(DateTime now) {
    if (_gaps.isEmpty) {
      return null;
    }
    _gaps.removeWhere((gap) => now.difference(gap.since) > _missingFor);
    var wanted = _gaps;
    if (now.difference(_lookedAt) >= const Duration(seconds: 1)) {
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
    return _messages.where((QueryBuilder query) {
      query.whereIn('id', [
        for (final gap in wanted)
          if (gap.first == gap.last) gap.first,
      ]);
      for (final gap in wanted) {
        if (gap.first != gap.last) {
          query.orWhereBetween('id', gap.first, gap.last);
        }
      }
    });
  }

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
