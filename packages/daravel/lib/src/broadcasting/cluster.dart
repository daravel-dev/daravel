import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../database/database_manager.dart';
import '../database/query/query_builder.dart';
import '../database/schema/migration.dart';
import '../database/schema/schema_builder.dart';
import '../foundation/clock.dart';
import '../foundation/config.dart';
import '../foundation/container.dart';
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
/// [prune] deletes them.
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
      await _table('broadcast_members').where('server', instance).delete();
      _started = true;
    }
    await _table('broadcast_servers').upsert(
      <String, Object?>{'server': instance, 'seen_at': _now},
      const ['server'],
    );
  }

  /// Forgets servers silent for twice [liveness] with their members, relayed
  /// messages older than a minute and expired cache channels.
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
    if (dead.isNotEmpty) {
      await _table('broadcast_members').whereIn('server', dead).delete();
      await _table('broadcast_servers').whereIn('server', dead).delete();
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
    return {
      // The user's first connection on any server.
      'added':
          rows.where((row) => '${row['user_id']}' == userId).length == 1 &&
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
/// every [poll]. A reader looks back 64 ids, so a frame committed after a
/// later one (two servers inserting at once) is still delivered, once.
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

  static const int _lookBack = 64;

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
  final Set<int> _delivered = <int>{};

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
      // Frames sent before this server started are not for its clients:
      // mark the ones the look-back would read again as delivered.
      await _read((_, _) {});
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

  static final RegExp _missingTable = RegExp(
    "no such table|doesn't exist|does not exist",
    caseSensitive: false,
  );

  /// [error], and what to do when it is a table missing on a [connection] of
  /// its own: `migrate` leaves out a migration it has recorded, also one that
  /// made the tables on the default connection, as it once did.
  Object _explained(Object error) {
    final name = connection;
    if (name == null ||
        name == db.config.defaultConnection ||
        !_missingTable.hasMatch('$error')) {
      return error;
    }
    return '$error The broadcasting tables are missing on the connection '
        '[$name] (REVERB_SCALING_CONNECTION): list CreateBroadcastingTables '
        'in the migrations and run `dartisan migrate`. If it says there is '
        'nothing to migrate, an earlier release made them on the default '
        'connection: run `delete from migrations where migration = '
        "'${const CreateBroadcastingTables().name}'` there, then "
        '`dartisan migrate`. The old tables stay until you drop them.';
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
    var fresh = 0;
    final rows = await _messages
        .where('id', '>', max(0, _highest - _lookBack))
        .orderBy('id')
        .limit(1000)
        .get();
    for (final row in rows) {
      final id = (row['id']! as num).toInt();
      if (!_delivered.add(id)) {
        continue;
      }
      _highest = max(_highest, id);
      fresh++;
      if (row['origin'] != server) {
        deliver('${row['channel']}', '${row['frame']}');
      }
    }
    _delivered.removeWhere((id) => id <= _highest - 2 * _lookBack);
    return fresh;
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

/// The tables of `REVERB_SCALING_ENABLED`: relayed frames, channel
/// members, server heartbeats and cache channels.
///
/// They are made on `REVERB_SCALING_CONNECTION`, where the servers read and
/// write them, else on the connection of the migrations.
final class CreateBroadcastingTables extends Migration {
  /// The migration creating the broadcasting relay tables.
  const CreateBroadcastingTables();

  @override
  String get name => '0001_01_01_000003_create_broadcasting_tables';

  /// Tables on another connection than the migrations' are not in their
  /// transaction.
  @override
  bool get withinTransaction => _connection == null;

  /// The connection of the tables when it is not the migrations'. That of
  /// another scaling driver is no database connection.
  static String? get _connection {
    // Without an application (a tool, a test), on the schema it is given.
    final container = Container.currentOrNull;
    final config = container?.tryMake<ConfigRepository>();
    if (config == null || !config.hasSection<BroadcastConfig>()) {
      return null;
    }
    final scaling = config.section<BroadcastConfig>();
    final name = scaling.scalingDriver == 'database'
        ? scaling.scalingConnection
        : null;
    final db = container?.tryMake<DatabaseManager>();
    return name == db?.config.defaultConnection ? null : name;
  }

  static Future<SchemaBuilder> _schema(SchemaBuilder given) async {
    final name = _connection;
    return name == null
        ? given
        : SchemaBuilder(
            await Container.current.make<DatabaseManager>().executor(name),
          );
  }

  /// Only the tables not there yet: on a connection of their own,
  /// `migrate:fresh` (which empties the migrations' connection) leaves
  /// them, and runs this again.
  @override
  Future<void> up(SchemaBuilder given) async {
    final schema = await _schema(given);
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

  @override
  Future<void> down(SchemaBuilder given) async {
    final schema = await _schema(given);
    await schema.dropIfExists('broadcast_cache');
    await schema.dropIfExists('broadcast_servers');
    await schema.dropIfExists('broadcast_members');
    await schema.dropIfExists('broadcast_messages');
  }
}
