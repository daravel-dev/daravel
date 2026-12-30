import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart' show SharedResult, runDetachedAsync;
import 'package:meta/meta.dart';

import 'config.dart';
import 'connection.dart';
import 'connection_use.dart';
import 'resp.dart';
import 'waiting_line.dart';
import 'wire.dart';

/// A Lua script, sent by its SHA1 (`EVALSHA`), and by its source to a server
/// that does not know it.
///
/// Redis says so with an error that begins with `NOSCRIPT`, and a script can
/// return such an error of its own once it has written: one whose source
/// holds that word is always sent by its source.
final class RedisScript {
  /// A Lua script, sent by its SHA once Redis knows it.
  RedisScript(this.source) : sha = sha1.convert(utf8.encode(source)).toString();

  /// The Lua source.
  final String source;

  /// The SHA-1 of [source], for `EVALSHA`.
  final String sha;

  late final bool _saysNoScript = source.contains('NOSCRIPT');
}

/// The Redis Cluster hash slot of [key] (0 to 16383): CRC16 of the key, or
/// of its hash tag (the text between the first `{` and the next `}`, when
/// not empty), so `{user:7}:a` and `{user:7}:b` share a slot.
int redisHashSlot(String key) => _hashSlot(utf8.encode(key));

int _hashSlot(Uint8List key) {
  var bytes = key;
  final open = bytes.indexOf(0x7b);
  if (open >= 0) {
    final close = bytes.indexOf(0x7d, open + 1);
    if (close > open + 1) {
      bytes = bytes.sublist(open + 1, close);
    }
  }
  var crc = 0;
  for (final byte in bytes) {
    crc = ((crc << 8) & 0xff00) ^ _crc16[((crc >> 8) ^ byte) & 0xff];
  }
  return crc & 0x3fff;
}

/// CRC16-CCITT (XMODEM), the checksum Redis Cluster uses for slots.
final List<int> _crc16 = List<int>.generate(256, (i) {
  var crc = i << 8;
  for (var bit = 0; bit < 8; bit++) {
    crc = (crc & 0x8000) != 0 ? ((crc << 1) ^ 0x1021) : crc << 1;
  }
  return crc & 0xffff;
}, growable: false);

/// A Redis client for one isolate, for one server ([RedisNodeClient]: a
/// standalone server or Sentinel's master) or a Redis Cluster
/// ([RedisClusterClient]), as its [config] says.
///
/// Commands share one connection per server (replies are matched in order,
/// so concurrent commands pipeline), opened on first use and again after it
/// drops. Blocking commands and Pub/Sub take connections of their own
/// ([dedicated], [subscribe]).
abstract base class RedisClient {
  /// A client for [config]: one node, a sentinel set, or a cluster.
  factory RedisClient(RedisConnectionConfig config) => switch (config.mode) {
    RedisMode.cluster => RedisClusterClient(config),
    RedisMode.standalone || RedisMode.sentinel => RedisNodeClient(config),
  };

  RedisClient._(this.config);

  /// The connection settings.
  final RedisConnectionConfig config;

  /// Sends one command (`['SET', 'key', 'value']`) and returns its reply:
  /// a `String`, `int`, `List`, `null`, ... An error reply throws
  /// [RedisCommandException] ([RedisUnavailableException] when the server
  /// cannot serve now); a dropped connection or a timeout,
  /// [RedisConnectionException].
  ///
  /// A blocking command ([blockingTimeout]: `BLPOP`, `XREADGROUP … BLOCK`,
  /// ...) runs on a connection of its own, so it does not hold up
  /// the commands pipelined on the shared one, and its [timeout] defaults
  /// to the time it blocks plus the command timeout (none when it blocks
  /// without limit), not to the command timeout alone.
  ///
  /// `WAIT` and `WAITAOF` ask about the writes of their own connection, so
  /// alone they throw an [UnsupportedError]: send them behind the write in one
  /// [pipeline], or on a [dedicated] connection (in a cluster, only there).
  ///
  /// A command that changes the connection for those after it (`MULTI`,
  /// `EXEC`, `DISCARD`, `WATCH`, `UNWATCH`, `SELECT`) is not sent: all callers
  /// share that connection. It throws an [UnsupportedError]; send it with
  /// what belongs to it in one [pipeline], or on a [dedicated] connection.
  /// What takes the connection over altogether throws one too, in a
  /// [pipeline] as well: `SUBSCRIBE` and its kin (use [subscribe]),
  /// `MONITOR`, `SYNC`, `CLIENT REPLY`, `HELLO` with a version, `AUTH`,
  /// `RESET` and `QUIT`.
  ///
  /// [undo] gives a command the server is to run after [args] when the
  /// connection is given up before the reply of [args] has come (see
  /// [RedisConnection.send]): the caller is told that [args] failed, and
  /// the server may run it all the same. A blocking command has none, nor
  /// has a command a cluster splits over several nodes, nor one a cluster
  /// node answers with `ASK`.
  Future<Object?> command(
    List<Object?> args, {
    Duration? timeout,
    RedisUndo? undo,
  }) {
    final RedisArgs now;
    try {
      now = RedisArgs.of(args);
    } on Object catch (error, stack) {
      return Future.error(error, stack);
    }
    return _run(now, _asItIs, timeout: timeout, undo: undo);
  }

  /// [command], with what [read] makes of the reply: called as soon as the
  /// reply is there, outside the zone of the caller, so it must not ask for
  /// the current request or container. The list [args] is given away: only
  /// this client holds it, and it has texts and numbers (another value by
  /// [RedisArgs.one]).
  @internal
  Future<T> commandAs<T>(
    List<Object?> args,
    T Function(Object? reply) read, {
    Duration? timeout,
    RedisUndo? undo,
  }) => _run(RedisArgs.settled(args), read, timeout: timeout, undo: undo);

  /// Sends the command [args] where it belongs.
  Future<T> _run<T>(
    RedisArgs args,
    T Function(Object? reply) read, {
    Duration? timeout,
    RedisUndo? undo,
  });

  /// How long the command [args] may block on the server: `null` when it
  /// does not block, [Duration.zero] when it blocks without limit (a
  /// timeout of `0`). Reads the timeout of `BLPOP`, `BRPOP`, `BRPOPLPUSH`,
  /// `BLMOVE`, `BZPOPMIN`, `BZPOPMAX`, `BLMPOP` and `BZMPOP` (seconds), of
  /// `WAIT` and `WAITAOF` (milliseconds) and the `BLOCK` option of `XREAD`
  /// and `XREADGROUP` (milliseconds).
  static Duration? blockingTimeout(List<Object?> args) =>
      RedisArgs.of(args, atOnce: true).blocks;

  /// Sends [commands] together and returns their replies in order, an
  /// error reply as a [RedisCommandException] in its place.
  ///
  /// With a blocking command among them ([blockingTimeout]) all of them run
  /// on a connection of their own, still in their order, and each may take as
  /// long as they block together plus the command timeout. So do those of a
  /// transaction (`WATCH`, `MULTI` ... `EXEC`) or after a `SELECT`, which
  /// end with the pipeline. At most eight of these run at a time; the next
  /// ones wait in line, and past the command timeout they fail with a
  /// [RedisConnectionException] and nothing is sent.
  ///
  /// In a cluster each command goes to its server by itself: only a blocking
  /// one runs apart, and a transaction throws an [UnsupportedError] before
  /// anything is sent.
  Future<List<Object?>> pipeline(List<List<Object?>> commands);

  /// A connection of its own, for blocking commands (`BLPOP`) on [key]
  /// (whose server it reaches in a cluster), its pushes to [onMessage];
  /// closed with the client.
  Future<RedisConnection> dedicated({
    String? key,
    void Function(List<Object?> message)? onMessage,
  });

  /// A client of each master: this one on a single server, one per master
  /// of a cluster.
  Future<List<RedisNodeClient>> masterClients();

  /// Whether [close] was called.
  bool get isClosed;

  /// Messages published on [channels] (or matching them, with [pattern]),
  /// on a connection of its own that subscribes again after it drops.
  ///
  /// [sharded] uses sharded Pub/Sub (`SSUBSCRIBE`, Redis 7): in a cluster
  /// a message travels only within the shard of its channel, so the
  /// channels must share a hash slot (`{orders}:created`,
  /// `{orders}:paid`).
  ///
  /// Throws [RedisConnectionException] once the client is closed: nothing
  /// would close the subscription's connection.
  RedisSubscription subscribe(
    List<String> channels, {
    bool pattern = false,
    bool sharded = false,
  });

  /// The keys matching [match] (a `SCAN` glob), on every master.
  Stream<String> scan({String? match, int count = 500});

  /// The hash slot of [key] in a cluster; null on one server, where every
  /// key is together.
  int? slot(String key) => null;

  /// What this client did: connections opened, commands waiting for
  /// replies, Sentinel or Cluster lookups and redirections.
  Map<String, Object?> get stats;

  /// Closes every connection of this client, one still in its handshake
  /// (`AUTH`, `SELECT`, `ROLE`) too, and dials no server afterwards; a
  /// TCP connect or TLS handshake still under way ends at once.
  /// The commands waiting for them fail with [RedisConnectionException]
  /// (`Client closed.`).
  Future<void> close();

  /// Runs [script] in one round trip: by its SHA1, or by its source the
  /// first time this server sees it.
  Future<Object?> eval(
    RedisScript script, {
    List<String> keys = const [],
    List<Object?> args = const [],
  }) => evalAs(script, keys, args, _asItIs);

  /// [eval], with what [read] makes of the reply, as [commandAs].
  @internal
  Future<T> evalAs<T>(
    RedisScript script,
    List<String> keys,
    List<Object?> args,
    T Function(Object? reply) read,
  ) async {
    final sent = _evalOf(script, keys, args);
    try {
      return await _run(sent, read);
    } on RedisCommandException catch (error) {
      if (!_isUnknown(sent, error)) {
        rethrow;
      }
      return _run(_byItsSource(script, sent), read);
    }
  }

  static RedisArgs _evalOf(
    RedisScript script,
    List<String> keys,
    List<Object?> args,
  ) => RedisArgs.settled([
    script._saysNoScript ? 'EVAL' : 'EVALSHA',
    script._saysNoScript ? script.source : script.sha,
    keys.length,
    ...keys,
    for (final arg in args) arg is String ? arg : RedisArgs.one(arg),
  ]);

  /// Whether [error] is the server's own, that it does not know the script
  /// of the command [sent], which then has not run. By its words: the code
  /// alone may be that of an error the script returned after it wrote.
  static bool _isUnknown(RedisArgs sent, RedisCommandException error) =>
      sent[0] == 'EVALSHA' &&
      error.message.startsWith('NOSCRIPT No matching script.');

  /// The command [sent] of [_evalOf], for a server that does not know
  /// [script].
  static RedisArgs _byItsSource(RedisScript script, RedisArgs sent) => sent
    ..[0] = 'EVAL'
    ..[1] = script.source;

  /// Whether [error] may be the answer of a script or function that ran: it
  /// gives any text it likes, after its writes. Then [args] is not sent again;
  /// the servers' own refusals, which come before the first write, are known
  /// by their words, from the first to the last. A script that answers with
  /// the very same ones after a write is taken for refused.
  static bool _mayHaveRun(RedisArgs args, RedisCommandException error) {
    final name = args.text(0).toUpperCase();
    return (name.startsWith('EVAL') || name.startsWith('FCALL')) &&
        !_refusals.hasMatch(error.message);
  }

  /// The sentences of Redis (7.4 and before) and Valkey (8). The first two may
  /// be passed on by a script, whose place the server names behind them (Redis
  /// 7) or before them: a replica takes no write of a script, so that none came
  /// before. What else a script passes on may follow its writes.
  static final RegExp _refusals = RegExp(
    r'^(?:(?:ERR Error running script \(call to \S+\): @user_script: ?\d+: '
    '@user_script: ?\\d+: -)?'
    "(?:READONLY You can't write against a read only (?:replica|slave)|"
    'MASTERDOWN Link with MASTER is down and '
    "(?:replica|slave)-serve-stale-data is set to 'no')"
    r'\.(?: script: \S+, on @user_(?:script|function):\d+\.)? ?|'
    r'READONLY Can not run script with write flag on readonly replica\.?|'
    "MASTERDOWN Link with MASTER is down, replica-serve-stale-data is set to "
    r"'no' and 'allow-stale' flag is not set on the script\.|"
    r'(?:MOVED|ASK) \d+ \S*:\d+|'
    r'TRYAGAIN Multiple keys request during rehashing of slot)$',
  );

  static Object? _asItIs(Object? reply) => reply;
  static String? _asText(Object? reply) => reply as String?;
  static int _asCount(Object? reply) => reply! as int;
  static bool _isOk(Object? reply) => reply == 'OK';

  /// The string at [key], or null (`GET`).
  Future<String?> get(String key) => commandAs(['GET', key], _asText);

  /// `SET`; [ttl] sets `PX`, [onlyIfAbsent] `NX` (then `false` when the key
  /// existed), [onlyIfPresent] `XX` (then `false` when it did not).
  Future<bool> set(
    String key,
    Object value, {
    Duration? ttl,
    bool onlyIfAbsent = false,
    bool onlyIfPresent = false,
  }) {
    final Object? now;
    try {
      now = RedisArgs.one(value);
    } on Object catch (error, stack) {
      return Future.error(error, stack);
    }
    return commandAs([
      'SET',
      key,
      now,
      if (ttl != null) ...['PX', max(1, ttl.inMilliseconds)],
      if (onlyIfAbsent) 'NX',
      if (onlyIfPresent) 'XX',
    ], _isOk);
  }

  /// Deletes [keys] and returns how many existed (`DEL`).
  Future<int> del(List<String> keys) =>
      keys.isEmpty ? Future.value(0) : commandAs(['DEL', ...keys], _asCount);

  /// `PUBLISH` (`SPUBLISH` when [sharded]): how many subscribers received
  /// [message].
  Future<int> publish(String channel, String message, {bool sharded = false}) =>
      commandAs([sharded ? 'SPUBLISH' : 'PUBLISH', channel, message], _asCount);
}

/// One server: a standalone Redis or Valkey, or the master Sentinel
/// reports ([RedisMode.sentinel]).
///
/// With Sentinel, every connection asks the Sentinels for the master, then
/// checks with `ROLE` that the server is one. After a failover the old
/// master is a replica and refuses writes (`READONLY`): the client connects
/// again and sends the refused command once more (it did not run, so this
/// is safe). Without Sentinel too, since the address may be a name or a
/// proxy that leads to the new master by now, but there at most once a
/// second: the server may be a replica for good.
final class RedisNodeClient extends RedisClient {
  /// A client of one node, or of the master a sentinel set names.
  RedisNodeClient(super.config) : _sentinels = [...config.nodes], super._();

  RedisConnection? _connection;
  SharedResult<RedisConnection>? _opening;
  bool _closed = false;
  final Set<RedisConnection> _dedicated = {};
  final Set<RedisSubscription> _subscriptions = {};

  /// Every connection of this client that is not closed yet, from the
  /// moment its socket is open (before `AUTH`, `SELECT` and `ROLE`): the
  /// shared one, dedicated ones, subscriptions' and Sentinels'. close()
  /// ends them all, a handshake still waiting for its reply too.
  final Set<RedisConnection> _connections = {};

  /// One for each connect under way, completed by close() to end its TCP
  /// connect or TLS handshake (its socket is not open yet). One for each:
  /// a listener on a future of the client's life would stay for ever.
  final Set<Completer<void>> _cancels = {};

  /// The Sentinels, the last one that answered first.
  final List<RedisNode> _sentinels;
  int _connects = 0;
  int _failovers = 0;

  /// Opens a connection to the server (Sentinel's master, checked), with
  /// [onMessage] receiving its Pub/Sub messages and pushes; closed with
  /// the client.
  Future<RedisConnection> connect({
    void Function(List<Object?> message)? onMessage,
  }) async {
    try {
      final target = await _target();
      final connection = await _dial(target, onMessage: onMessage);
      _connects++;
      if (config.mode == RedisMode.sentinel) {
        try {
          final role = await connection.send(['ROLE']);
          if (role is! List || role.isEmpty || role.first != 'master') {
            throw RedisConnectionException(
              '${target.host}:${target.port} is not the master of '
              '${config.sentinelService} (yet).',
            );
          }
        } on Object {
          await connection.close();
          rethrow;
        }
      }
      return connection;
    } on Object {
      if (_closed) {
        // close() ended the handshake, or came before it.
        throw const RedisConnectionException('Client closed.');
      }
      rethrow;
    }
  }

  /// Opens a connection to [target], which close() ends at once, while it
  /// connects too.
  Future<RedisConnection> _dial(
    RedisConnectionConfig target, {
    void Function(List<Object?> message)? onMessage,
  }) async {
    if (_closed) {
      // No connection more: neither the next Sentinel nor the master.
      throw const RedisConnectionException('Client closed.');
    }
    final cancel = Completer<void>();
    _cancels.add(cancel);
    try {
      return await RedisConnection.open(
        target,
        onMessage: onMessage,
        connected: _track,
        cancel: cancel.future,
      );
    } finally {
      _cancels.remove(cancel);
    }
  }

  void _track(RedisConnection connection) {
    if (_closed) {
      // Its socket was still connecting when close() ran.
      unawaited(connection.close());
      return;
    }
    _connections.add(connection);
    unawaited(connection.done.then((_) => _connections.remove(connection)));
  }

  /// The server to connect to: [config] itself, or the master that the
  /// first answering Sentinel names.
  Future<RedisConnectionConfig> _target() async {
    if (config.mode != RedisMode.sentinel) {
      return config;
    }
    Object? lastError;
    for (final sentinel in [..._sentinels]) {
      RedisConnection? connection;
      try {
        connection = await _dial(
          config.node(sentinel.host, sentinel.port, sentinel: true),
        );
        final reply = await connection.send([
          'SENTINEL',
          'get-master-addr-by-name',
          config.sentinelService,
        ]);
        if (reply case [final String host, final Object? port]) {
          _sentinels
            ..remove(sentinel)
            ..insert(0, sentinel);
          return config.node(host, int.parse('$port'));
        }
        lastError = 'it does not know ${config.sentinelService}';
      } on Object catch (error) {
        lastError = error;
      } finally {
        await connection?.close();
      }
    }
    throw RedisConnectionException(
      'No Sentinel of ${config.redacted} names a master: $lastError',
    );
  }

  Future<RedisConnection> _open() {
    final current = _connection;
    if (current != null && !current.isClosed) {
      return Future.value(current);
    }
    if (_closed) {
      return Future.error(const RedisConnectionException('Client closed.'));
    }
    // Shared by every command waiting for the connection, from any zone: a
    // SharedResult, so a failed connect reaches each of them.
    final opening = _opening ??= SharedResult(() async {
      try {
        // Detached: the connection's socket listeners outlive the command
        // (and the request) that opens it (Review #149).
        final connection = await runDetachedAsync(
          connect,
          name: 'redis connection',
        ).value;
        if (_closed) {
          // close() ran while it connected: nothing else would close it,
          // and its socket would keep the process alive after shutdown.
          await connection.close();
          throw const RedisConnectionException('Client closed.');
        }
        return _connection = connection;
      } finally {
        _opening = null;
      }
    });
    return opening.value;
  }

  /// Since the last [_leave] without Sentinel.
  final Stopwatch _sinceLeft = Stopwatch();

  /// Stops using [replica], a connection whose server says it is no master
  /// ([RedisUnavailableException.fromReplica]); whether to try another one.
  bool _leave(RedisConnection replica) {
    if (!identical(_connection, replica)) {
      return true; // Another command has left it already.
    }
    if (config.mode != RedisMode.sentinel) {
      if (_sinceLeft.isRunning &&
          _sinceLeft.elapsed < const Duration(seconds: 1)) {
        return false;
      }
      _sinceLeft
        ..reset()
        ..start();
    }
    _failovers++;
    _connection = null;
    unawaited(_drain(replica));
    return true;
  }

  /// Closes [left] once what is on its way has its replies, also a command
  /// of a caller that was given the connection just before it was left:
  /// hence at least one pause. Each command has its own timeout.
  static Future<void> _drain(RedisConnection left) async {
    do {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    } while (!left.isClosed && left.inFlight > 0);
    await left.close();
  }

  /// Connections of blocking commands between two of them, so a worker
  /// looping on `XREADGROUP … BLOCK` does not connect for each one.
  final List<RedisConnection> _idleBlocking = [];
  static const int _maxIdleBlocking = 4;

  /// How many pipelines with `MULTI`, `WATCH` or `SELECT` run at a time, each
  /// on a connection that is its own meanwhile; the next ones wait in line.
  /// Every isolate has a client, and a server its `maxclients` (10,000): in a
  /// storm a connection for each request would take Redis down. A transaction
  /// is one round trip, so that eight of them, at half a millisecond, are
  /// 16,000 a second.
  static const int _maxTransactions = 8;
  final WaitingLine _transactions = WaitingLine(_maxTransactions);

  /// Their connections between two of them: no more than there are places.
  final List<RedisConnection> _idleTransactions = [];

  @override
  Future<T> _run<T>(
    RedisArgs args,
    T Function(Object? reply) read, {
    Duration? timeout,
    RedisUndo? undo,
  }) {
    if (ConnectionUse.of(args) case final use?) {
      return use == ConnectionUse.waits
          ? _blocking(args, timeout).then(read)
          : Future.error(
              ConnectionUse.refusal(args, cluster: false),
              StackTrace.current,
            );
    }
    return _ask(args, read, timeout: timeout, undo: undo, refused: _refused);
  }

  /// Sends a command on the shared connection, behind those asked for before
  /// it. No future stands between the reply and who asked: each costs about
  /// as much as the command itself.
  Future<T> _ask<T>(
    RedisArgs args,
    T Function(Object? reply) read, {
    required RedisRefused refused,
    Duration? timeout,
    RedisUndo? undo,
  }) {
    final command = RedisCommand<T>(
      args,
      read,
      limit: timeout ?? config.commandTimeout,
      undo: undo,
      refused: refused,
    );
    _send(command);
    return command.future;
  }

  /// The commands waiting for the shared connection to open, in their order.
  final List<RedisCommand<Object?>> _waiting = [];

  void _send(RedisCommand<Object?> command) {
    final connection = _connection;
    if (connection != null && !connection.isClosed && _waiting.isEmpty) {
      connection.enqueue(command);
      return;
    }
    _waiting.add(command);
    if (_waiting.length > 1) {
      return;
    }
    List<RedisCommand<Object?>> taken() {
      final commands = [..._waiting];
      _waiting.clear();
      return commands;
    }

    unawaited(
      _open().then<void>(
        (connection) => taken().forEach(connection.enqueue),
        onError: (Object error, StackTrace stack) {
          for (final command in taken()) {
            command.fail(error, stack);
          }
        },
      ),
    );
  }

  @override
  @internal
  Future<T> evalAs<T>(
    RedisScript script,
    List<String> keys,
    List<Object?> args,
    T Function(Object? reply) read,
  ) {
    // The server does not know the script: sent as it is.
    bool unknown(
      RedisConnection connection,
      RedisCommand<Object?> command,
      RedisCommandException error,
    ) {
      if (!RedisClient._isUnknown(command.args, error)) {
        return false;
      }
      RedisClient._byItsSource(script, command.args);
      command.refused = _refused;
      connection.enqueue(command);
      return true;
    }

    final RedisArgs sent;
    try {
      sent = RedisClient._evalOf(script, keys, args);
    } on Object catch (error, stack) {
      return Future.error(error, stack);
    }
    return _ask(
      sent,
      read,
      refused: (connection, command, error) =>
          unknown(connection, command, error) ||
          // The master may be another server, which does not know it either.
          _sendToMaster(connection, command, error, refused: unknown),
    );
  }

  /// [_sendToMaster], as one object for every command.
  late final RedisRefused _refused = _sendToMaster;

  /// Sends [command] once more to the server that is the master by now, when
  /// the one that refused it says that it is none. It did not run. Another
  /// error is the result, unless [refused] takes it.
  bool _sendToMaster(
    RedisConnection connection,
    RedisCommand<Object?> command,
    RedisCommandException error, {
    RedisRefused? refused,
  }) {
    if (error is! RedisUnavailableException ||
        !error.fromReplica ||
        RedisClient._mayHaveRun(command.args, error) ||
        !_leave(connection)) {
      return false;
    }
    _send(command..refused = refused);
    return true;
  }

  /// Runs a blocking command on a connection of its own.
  Future<Object?> _blocking(RedisArgs args, Duration? timeout) async {
    final [reply] = await _apart([args], timeout);
    if (reply is RedisCommandException) {
      throw reply;
    }
    return reply;
  }

  /// Runs [commands] behind each other on a connection that is theirs
  /// meanwhile; an error reply is a value.
  ///
  /// When one of them blocks, each may take [timeout], or else as long as they
  /// block together plus the command timeout, and is without limit when one
  /// blocks without limit or commands have none. When none does, they wait for
  /// one of [_maxTransactions] places first, and that is part of their time.
  Future<List<Object?>> _apart(
    List<RedisArgs> commands,
    Duration? timeout,
  ) async {
    var limit = config.commandTimeout;
    var waits = false;
    for (final args in commands) {
      if (args.blocks case final blocks?) {
        waits = true;
        if (limit != Duration.zero) {
          limit = blocks == Duration.zero ? Duration.zero : limit + blocks;
        }
      }
    }
    limit = timeout ?? limit;
    if (waits) {
      // It may hold its connection for long: it has none of the places.
      return _onOneOf(_idleBlocking, _maxIdleBlocking, commands, limit);
    }
    final waited = Stopwatch()..start();
    final entered = await _transactions.enter(limit);
    try {
      final inLine = waited.elapsed;
      if (!entered || limit != Duration.zero && inLine >= limit) {
        throw RedisConnectionException(
          '${commands.first.text(0)} timed out after '
          '${limit.inMilliseconds}ms: $_maxTransactions pipelines with a '
          'connection of their own were under way, and nothing was sent.',
        );
      }
      return await _onOneOf(
        _idleTransactions,
        _maxTransactions,
        commands,
        limit,
        inLine: inLine,
      );
    } finally {
      if (entered) {
        _transactions.leave();
      }
    }
  }

  /// Runs [commands] on one of the [idle] connections, or on a new one, which
  /// goes there afterwards unless there are [most]. [inLine] of the [limit]
  /// is over already.
  Future<List<Object?>> _onOneOf(
    List<RedisConnection> idle,
    int most,
    List<RedisArgs> commands,
    Duration limit, {
    Duration inLine = Duration.zero,
  }) async {
    RedisConnection? connection;
    while (connection == null && idle.isNotEmpty) {
      final next = idle.removeLast();
      if (!next.isClosed) {
        connection = next;
      }
    }
    // Detached, as the shared one: it outlives the request that opens it.
    connection ??= await runDetachedAsync(
      dedicated,
      name: 'redis connection',
    ).value;
    RedisCommand<Object?> command(RedisArgs args) => RedisCommand<Object?>(
      args,
      RedisClient._asItIs,
      limit: limit,
      waited: inLine,
      refused: _asValue,
    );
    final sent = [for (final args in commands) command(args)];
    final tidying = [for (final args in _tidying(commands)) command(args)];
    sent.forEach(connection.enqueue);
    tidying.forEach(connection.enqueue);
    // What Redis says to them, not what [commands] should have come to: an
    // EXEC that it refused has left the transaction open, and this is QUEUED.
    final tidy = Future.wait([for (final command in tidying) command.future])
        .then(
          (replies) => replies.every((reply) => reply == 'OK'),
          onError: (Object _) => false,
        );
    final List<Object?> replies;
    try {
      replies = await Future.wait([for (final command in sent) command.future]);
    } on Object {
      await connection.close();
      rethrow;
    }
    // An error reply leaves the connection in step. The next one may reach
    // the master when this one is a replica.
    if (await tidy &&
        !replies.any(_isFromReplica) &&
        !_closed &&
        !connection.isClosed &&
        idle.length < most) {
      idle.add(connection);
    } else {
      await connection.close();
    }
    return replies;
  }

  /// What makes a connection what it was before [commands], sent right behind
  /// them: it watches no key, and is in its own database.
  List<RedisArgs> _tidying(List<RedisArgs> commands) {
    final names = {
      for (final args in commands)
        if (ConnectionUse.of(args) == ConnectionUse.changesNext)
          args.text(0).toUpperCase(),
    };
    return [
      if (names.isNotEmpty) RedisArgs.settled(['UNWATCH']),
      if (names.contains('SELECT'))
        RedisArgs.settled(['SELECT', config.database]),
    ];
  }

  /// Makes an error reply the result of its command.
  static bool _asValue(
    RedisConnection connection,
    RedisCommand<Object?> command,
    RedisCommandException error,
  ) {
    command.answer(error);
    return true;
  }

  static bool _isFromReplica(Object? reply) =>
      reply is RedisUnavailableException && reply.fromReplica;

  @override
  Future<List<Object?>> pipeline(List<List<Object?>> commands) async {
    return _together([for (final args in commands) RedisArgs.of(args)]);
  }

  /// [pipeline]: behind each other on the shared connection, and apart from
  /// it when one of [commands] is none for that ([ConnectionUse]). Each may
  /// take [timeout].
  Future<List<Object?>> _together(
    List<RedisArgs> commands, {
    Duration? timeout,
  }) async {
    var apart = false;
    for (final args in commands) {
      final use = ConnectionUse.of(args);
      if (use == ConnectionUse.takesOver ||
          use == ConnectionUse.asksBack && identical(args, commands.first)) {
        throw ConnectionUse.refusal(args, cluster: false);
      }
      apart = apart || use != null;
    }
    if (apart) {
      return _apart(commands, timeout);
    }
    late RedisConnection connection;
    bool refused(
      RedisConnection on,
      RedisCommand<Object?> command,
      RedisCommandException error,
    ) {
      connection = on;
      return _asValue(on, command, error);
    }

    final replies = await Future.wait([
      for (final args in commands)
        _ask(args, RedisClient._asItIs, timeout: timeout, refused: refused),
    ]);
    if (replies.any(_isFromReplica)) {
      // Not sent again: the others of the pipeline ran.
      _leave(connection);
    }
    return replies;
  }

  @override
  bool get isClosed => _closed;

  @override
  Future<List<RedisNodeClient>> masterClients() async => [this];

  @override
  Future<RedisConnection> dedicated({
    String? key,
    void Function(List<Object?> message)? onMessage,
  }) async {
    if (_closed) {
      throw const RedisConnectionException('Client closed.');
    }
    final connection = await connect(onMessage: onMessage);
    if (_closed) {
      await connection.close();
      throw const RedisConnectionException('Client closed.');
    }
    _dedicated.add(connection);
    unawaited(connection.done.then((_) => _dedicated.remove(connection)));
    return connection;
  }

  @override
  RedisSubscription subscribe(
    List<String> channels, {
    bool pattern = false,
    bool sharded = false,
  }) {
    if (_closed) {
      throw const RedisConnectionException('Client closed.');
    }
    final subscription = RedisSubscription._(
      (onMessage) => connect(onMessage: onMessage),
      channels,
      pattern,
      sharded: sharded,
      connectTimeout: config.connectTimeout,
      onCancel: _subscriptions.remove,
    );
    _subscriptions.add(subscription);
    subscription._run();
    return subscription;
  }

  @override
  Stream<String> scan({String? match, int count = 500}) async* {
    var cursor = '0';
    do {
      final reply =
          (await command([
                'SCAN',
                cursor,
                if (match != null) ...['MATCH', match],
                'COUNT',
                count,
              ]))!
              as List;
      cursor = reply[0]! as String;
      for (final key in reply[1]! as List) {
        yield key! as String;
      }
    } while (cursor != '0');
  }

  @override
  Map<String, Object?> get stats => {
    'mode': config.mode.name,
    'server': _connection == null
        ? null
        : '${_connection!.config.host}:${_connection!.config.port}',
    'connected': _connection != null && !_connection!.isClosed,
    'connects': _connects,
    'in_flight': _connection?.inFlight ?? 0,
    'dedicated': _dedicated.length,
    'subscriptions': _subscriptions.length,
    if (config.mode == RedisMode.sentinel) 'failovers': _failovers,
  };

  @override
  Future<void> close() async {
    _closed = true;
    _transactions.close(const RedisConnectionException('Client closed.'));
    for (final cancel in [..._cancels]) {
      if (!cancel.isCompleted) {
        cancel.complete();
      }
    }
    for (final subscription in [..._subscriptions]) {
      await subscription.cancel();
    }
    _idleBlocking.clear();
    _idleTransactions.clear();
    for (final connection in [..._connections]) {
      await connection.close();
    }
    _connection = null;
  }
}

/// A Redis Cluster: each command goes to the master serving the hash slot
/// of its key, from a slot map read with `CLUSTER SLOTS` and corrected by
/// `MOVED` and `ASK` replies. `MGET`, `DEL`, `UNLINK`, `EXISTS` and
/// `TOUCH` over keys of several slots are split per slot; other commands
/// over several slots are refused by the server (`CROSSSLOT`), which is
/// why Daravel's own keys share a hash tag per atomic unit.
///
/// Commands without a key (`PING`, `PUBLISH`, `INFO`) go to one master;
/// Pub/Sub reaches the whole cluster from any node.
final class RedisClusterClient extends RedisClient {
  /// A client of a Redis Cluster, routing each key to its slot's node.
  RedisClusterClient(super.config) : super._();

  /// Clients of each node, by `host:port`.
  final Map<String, RedisNodeClient> _nodes = {};

  /// The master of each slot (`host:port`, empty when none serves it).
  List<String>? _slots;
  SharedResult<void>? _refreshing;
  final Set<RedisSubscription> _subscriptions = {};
  int _refreshes = 0;
  int _redirects = 0;

  static const int _maxRedirects = 5;

  /// Commands whose keys may be split across slots.
  static const Set<String> _splittable = {
    'MGET',
    'DEL',
    'UNLINK',
    'EXISTS',
    'TOUCH',
  };

  @override
  int slot(String key) => redisHashSlot(key);

  /// The slot of [key], an argument: that of the bytes that are sent.
  static int _slotOf(Object? key) =>
      key is Uint8List ? _hashSlot(key) : redisHashSlot('${key ?? ''}');

  RedisNodeClient _node(String address) {
    if (_closed) {
      // close() has already closed the nodes: nothing would close this one.
      throw const RedisConnectionException('Client closed.');
    }
    final colon = address.lastIndexOf(':');
    return _nodes[address] ??= RedisNodeClient(
      config.node(
        address.substring(0, colon),
        int.parse(address.substring(colon + 1)),
      ),
    );
  }

  /// The masters serving slots, by `host:port`.
  Future<List<String>> masters() async {
    await _ensureMap();
    return {..._slots!.where((address) => address.isNotEmpty)}.toList();
  }

  Future<void> _ensureMap() async {
    if (_slots == null) {
      await refresh();
    }
  }

  /// Reads the slot map again, from the first node that answers. Calls
  /// meanwhile, from any zone, share the read and get its error too.
  Future<void> refresh() => (_refreshing ??= SharedResult(() async {
    try {
      await _refresh();
    } finally {
      _refreshing = null;
    }
  })).value;

  Future<void> _refresh() async {
    final seeds = {for (final n in config.nodes) '${n.host}:${n.port}'};
    final known = _slots == null ? const <String>{} : {..._slots!};
    Object? lastError;
    for (final address in {...known.where((a) => a.isNotEmpty), ...seeds}) {
      try {
        final reply = await _node(address).command(['CLUSTER', 'SLOTS']);
        final host = address.substring(0, address.lastIndexOf(':'));
        final slots = List<String>.filled(16384, '');
        for (final range in reply! as List) {
          if (range case [
            final int start,
            final int end,
            [final String nodeHost, final int port, ...],
            ...,
          ]) {
            final master = nodeHost.isEmpty || nodeHost == '?'
                ? host
                : nodeHost;
            slots.fillRange(start, end + 1, '$master:$port');
          }
        }
        if (slots.every((address) => address.isEmpty)) {
          // It has not met its cluster, or has left it: another may know.
          throw const RedisUnavailableException(
            'CLUSTERDOWN No master serves slots',
          );
        }
        _slots = slots;
        _refreshes++;
        final serving = {...slots};
        for (final gone in [
          for (final a in _nodes.keys)
            if (!serving.contains(a) && !seeds.contains(a)) a,
        ]) {
          unawaited(_nodes.remove(gone)!.close());
        }
        return;
      } on Object catch (error) {
        if (_closed) {
          throw const RedisConnectionException('Client closed.');
        }
        lastError = error;
      }
    }
    if (lastError case RedisUnavailableException(code: 'CLUSTERDOWN')) {
      throw lastError;
    }
    throw RedisConnectionException(
      'No node of ${config.redacted} answers CLUSTER SLOTS: $lastError',
    );
  }

  /// The master of [slot], or any master for a command without a key.
  Future<String> _address(int? slot) async {
    await _ensureMap();
    if (slot == null) {
      var masters = await this.masters();
      if (masters.isEmpty) {
        await refresh();
        masters = await this.masters();
      }
      if (masters.isEmpty) {
        throw const RedisUnavailableException(
          'CLUSTERDOWN No master serves slots',
        );
      }
      return masters.first;
    }
    var address = _slots![slot];
    if (address.isEmpty) {
      await refresh();
      address = _slots![slot];
    }
    if (address.isEmpty) {
      throw RedisUnavailableException('CLUSTERDOWN Hash slot $slot not served');
    }
    return address;
  }

  /// The keys of a command, as far as routing needs them.
  static List<String> keysOf(List<Object?> args) {
    final now = RedisArgs.of(args, atOnce: true);
    return [for (final i in _keysAt(now)) now.text(i)];
  }

  /// Where the keys of [args] are among them.
  static List<int> _keysAt(RedisArgs args) {
    if (args.length < 2) {
      return const [];
    }
    switch (args.text(0).toUpperCase()) {
      case 'PING' ||
          'ECHO' ||
          'INFO' ||
          'TIME' ||
          'SCAN' ||
          'PUBLISH' ||
          'CLUSTER' ||
          'CONFIG' ||
          'DBSIZE' ||
          'FLUSHDB' ||
          'FLUSHALL' ||
          'SCRIPT' ||
          'CLIENT' ||
          'COMMAND' ||
          'ROLE' ||
          'WAIT' ||
          'HELLO' ||
          'AUTH' ||
          'SELECT':
        return const [];
      // The number of keys comes third: behind a script, a function or, for
      // the two pops, a timeout.
      case 'BLMPOP' ||
          'BZMPOP' ||
          'EVAL' ||
          'EVALSHA' ||
          'EVAL_RO' ||
          'EVALSHA_RO' ||
          'FCALL' ||
          'FCALL_RO':
        final count = args.length > 2 ? int.tryParse(args.text(2)) ?? 0 : 0;
        return [for (var i = 3; i < 3 + count && i < args.length; i++) i];
      case 'BLPOP' || 'BRPOP' || 'BZPOPMIN' || 'BZPOPMAX' when args.length > 2:
        return [for (var i = 1; i < args.length - 1; i++) i];
      case 'XREAD' || 'XREADGROUP':
        var streams = 1;
        while (streams < args.length &&
            args.text(streams).toUpperCase() != 'STREAMS') {
          streams++;
        }
        final count = (args.length - streams - 1) ~/ 2;
        return [for (var i = streams + 1; i <= streams + count; i++) i];
      case 'MGET' ||
          'DEL' ||
          'UNLINK' ||
          'EXISTS' ||
          'TOUCH' ||
          'WATCH' ||
          'SINTER' ||
          'SUNION' ||
          'SDIFF' ||
          'PFCOUNT':
        return [for (var i = 1; i < args.length; i++) i];
      case 'MSET' || 'MSETNX':
        return [for (var i = 1; i < args.length; i += 2) i];
      case 'OBJECT' || 'MEMORY' || 'XGROUP' || 'XINFO' when args.length > 2:
        return const [2];
      default:
        return const [1];
    }
  }

  @override
  Future<T> _run<T>(
    RedisArgs args,
    T Function(Object? reply) read, {
    Duration? timeout,
    RedisUndo? undo,
  }) {
    if (_refusal(args) case final refusal?) {
      return Future.error(refusal, StackTrace.current);
    }
    return _route(args, timeout, undo).then(read);
  }

  /// Why the command [args] is not for the connections all callers share:
  /// told before the first one of a pipeline is sent, since each goes to its
  /// server by itself.
  static UnsupportedError? _refusal(RedisArgs args) =>
      switch (ConnectionUse.of(args)) {
        null || ConnectionUse.waits => null,
        _ => ConnectionUse.refusal(args, cluster: true),
      };

  Future<Object?> _route(
    RedisArgs args,
    Duration? timeout,
    RedisUndo? undo,
  ) async {
    final keys = _keysAt(args);
    final name = args.text(0).toUpperCase();
    if (keys.length > 1 && _splittable.contains(name)) {
      final bySlot = <int, List<int>>{};
      for (var i = 0; i < keys.length; i++) {
        bySlot.putIfAbsent(_slotOf(args[keys[i]]), () => []).add(i);
      }
      if (bySlot.length > 1) {
        final groups = bySlot.entries.toList();
        final parts = await Future.wait([
          for (final MapEntry(key: slot, value: indexes) in groups)
            _send(
              slot,
              RedisArgs.settled([
                args.first,
                for (final i in indexes) args[keys[i]],
              ]),
              timeout,
            ),
        ]);
        if (name == 'MGET') {
          final values = List<Object?>.filled(keys.length, null);
          for (var g = 0; g < groups.length; g++) {
            final indexes = groups[g].value;
            final part = parts[g]! as List;
            for (var k = 0; k < indexes.length; k++) {
              values[indexes[k]] = part[k];
            }
          }
          return values;
        }
        return parts.fold<int>(0, (sum, part) => sum + (part! as int));
      }
    }
    return _send(
      keys.isEmpty ? null : _slotOf(args[keys.first]),
      args,
      timeout,
      undo: undo,
    );
  }

  Future<Object?> _send(
    int? slot,
    RedisArgs args,
    Duration? timeout, {
    int redirects = 0,
    String? asking,
    RedisUndo? undo,
  }) async {
    final address = asking ?? await _address(slot);
    final node = _node(address);
    try {
      if (asking != null) {
        final [_, reply] = await node._together([
          RedisArgs.settled(['ASKING']),
          args,
        ], timeout: timeout);
        if (reply is RedisCommandException) {
          throw reply;
        }
        return reply;
      }
      return await node._run(
        args,
        RedisClient._asItIs,
        timeout: timeout,
        undo: undo,
      );
    } on RedisUnavailableException {
      // Its slot may be served elsewhere: as for a lost connection.
      unawaited(refresh().catchError((Object _) {}));
      rethrow;
    } on RedisCommandException catch (error) {
      if (redirects >= _maxRedirects || RedisClient._mayHaveRun(args, error)) {
        rethrow;
      }
      switch (error.code) {
        case 'MOVED' || 'ASK':
          // MOVED 3999 127.0.0.1:6381 (an empty host: the replying node's).
          final to = _redirectedTo(error, address);
          _redirects++;
          if (error.code == 'MOVED') {
            final parts = error.message.split(' ');
            final moved = int.tryParse(parts.length > 1 ? parts[1] : '');
            if (moved != null && _slots != null) {
              _slots![moved] = to;
            }
            unawaited(refresh().catchError((Object _) {}));
            return _send(
              slot,
              args,
              timeout,
              redirects: redirects + 1,
              undo: undo,
            );
          }
          return _send(
            slot,
            args,
            timeout,
            redirects: redirects + 1,
            asking: to,
          );
        case 'TRYAGAIN':
          // A slot being migrated: its keys are briefly split.
          await Future<void>.delayed(const Duration(milliseconds: 50));
          return _send(
            slot,
            args,
            timeout,
            redirects: redirects + 1,
            undo: undo,
          );
      }
      rethrow;
    } on RedisConnectionException {
      // The node may have failed over: read the map again for next time.
      unawaited(refresh().catchError((Object _) {}));
      rethrow;
    }
  }

  /// The `host:port` that [error] (`MOVED` or `ASK`) of the node at [address]
  /// names.
  static String _redirectedTo(RedisCommandException error, String address) {
    final parts = error.message.split(' ');
    final target = parts.length > 2 ? parts[2] : '';
    return target.startsWith(':')
        ? '${address.substring(0, address.lastIndexOf(':'))}$target'
        : target;
  }

  /// A connection to the master that [ask], the answer to a command for [key],
  /// names (`ASK`). It serves the key to whom sends `ASKING` right before each
  /// command, while the slot is still another's.
  @internal
  Future<RedisConnection> dedicatedAt(
    RedisCommandException ask, {
    required String key,
  }) async => _node(_redirectedTo(ask, await _address(slot(key)))).dedicated();

  @override
  Future<List<Object?>> pipeline(List<List<Object?>> commands) async {
    final sent = [for (final args in commands) RedisArgs.of(args)];
    for (final args in sent) {
      if (_refusal(args) case final refusal?) {
        throw refusal;
      }
    }
    return Future.wait([
      for (final args in sent)
        _route(args, null, null).then<Object?>(
          (reply) => reply,
          onError: (Object error, StackTrace stack) =>
              error is RedisCommandException
              ? error
              : Error.throwWithStackTrace(error, stack),
        ),
    ]);
  }

  @override
  Future<RedisConnection> dedicated({
    String? key,
    void Function(List<Object?> message)? onMessage,
  }) async =>
      _node(await _address(key == null ? null : slot(key)))
          .dedicated(onMessage: onMessage);

  @override
  Future<List<RedisNodeClient>> masterClients() async => [
    for (final address in await masters()) _node(address),
  ];

  @override
  bool get isClosed => _closed;
  bool _closed = false;

  @override
  RedisSubscription subscribe(
    List<String> channels, {
    bool pattern = false,
    bool sharded = false,
  }) {
    if (_closed) {
      throw const RedisConnectionException('Client closed.');
    }
    final slots = {for (final channel in channels) slot(channel)};
    if (sharded && slots.length > 1) {
      throw ArgumentError.value(
        channels,
        'channels',
        'sharded channels must share a hash slot (give them a hash tag)',
      );
    }
    final subscription = RedisSubscription._(
      (onMessage) async {
        if (sharded) {
          // The shard may have moved: read the map again first.
          await refresh();
        }
        return _node(await _address(sharded ? slots.first : null))
            .connect(onMessage: onMessage);
      },
      channels,
      pattern,
      sharded: sharded,
      connectTimeout: config.connectTimeout,
      onCancel: _subscriptions.remove,
    );
    _subscriptions.add(subscription);
    subscription._run();
    return subscription;
  }

  @override
  Stream<String> scan({String? match, int count = 500}) async* {
    for (final address in await masters()) {
      yield* _node(address).scan(match: match, count: count);
    }
  }

  @override
  Map<String, Object?> get stats => {
    'mode': config.mode.name,
    'masters': _slots == null
        ? 0
        : {..._slots!.where((a) => a.isNotEmpty)}.length,
    'slot_map_reads': _refreshes,
    'redirects': _redirects,
    'subscriptions': _subscriptions.length,
    'nodes': {
      for (final MapEntry(key: address, value: node) in _nodes.entries)
        address: node.stats,
    },
  };

  @override
  Future<void> close() async {
    _closed = true;
    for (final subscription in [..._subscriptions]) {
      await subscription.cancel();
    }
    // A copy: a slot map read that ends meanwhile drops nodes from _nodes
    // (and closes them); no node is added once closed (_node).
    for (final node in [..._nodes.values]) {
      await node.close();
    }
    _nodes.clear();
  }
}

/// A Pub/Sub message.
final class RedisMessage {
  /// A message on [channel] (matched by [pattern] for `PSUBSCRIBE`).
  const RedisMessage(this.channel, this.payload, {this.pattern});

  /// The channel it was published on.
  final String channel;

  /// The message.
  final String payload;

  /// The pattern it matched (`PSUBSCRIBE`).
  final String? pattern;
}

/// A subscription that survives dropped connections (messages published
/// while it reconnects are lost: Pub/Sub is at most once).
final class RedisSubscription {
  RedisSubscription._(
    this._connect,
    this.channels,
    this.pattern, {
    required this._connectTimeout,
    required this._onCancel,
    this.sharded = false,
  });

  final Future<RedisConnection> Function(
    void Function(List<Object?> message) onMessage,
  )
  _connect;
  final Duration _connectTimeout;
  final void Function(RedisSubscription subscription) _onCancel;

  /// The channels or patterns subscribed.
  final List<String> channels;

  /// Whether [channels] are patterns.
  final bool pattern;

  /// Sharded Pub/Sub (`SSUBSCRIBE`).
  final bool sharded;
  final StreamController<RedisMessage> _messages =
      StreamController<RedisMessage>.broadcast();
  final Completer<void> _ready = Completer<void>();
  final StreamController<void> _resumed = StreamController<void>.broadcast();
  RedisConnection? _connection;
  bool _cancelled = false;

  /// Ends the pause before the next connect at once (cancel()).
  void Function()? _wake;

  /// The confirmation of the SUBSCRIBE being waited for, which cancel()
  /// fails so its timeout does not hold the process.
  Completer<void>? _confirming;

  /// The messages, as they arrive.
  Stream<RedisMessage> get messages => _messages.stream;

  /// Completes once the server confirmed the first subscription, and with a
  /// [RedisConnectionException] when the subscription is cancelled ([cancel],
  /// or the client closes) before that. With a [RedisCommandException] when
  /// the server refuses it: an ACL user without the right to the channel, a
  /// wrong password, a server without `SSUBSCRIBE`. It goes on asking then,
  /// and [messages] has what comes once it may subscribe.
  Future<void> get ready => _ready.future;

  /// Whether the connection was lost after the server had confirmed the
  /// subscription, and it has not confirmed it again: what is published now
  /// does not arrive.
  bool get away => _away;
  bool _away = false;

  /// An event each time the server confirmed the subscription once more: its
  /// connection was lost, and with it what was published until now.
  Stream<void> get resumed => _resumed.stream;

  void _run() => unawaited(_loop());

  Future<void> _loop() async {
    var backoff = const Duration(milliseconds: 100);
    final random = Random();
    while (!_cancelled) {
      RedisConnection? connection;
      try {
        final confirmed = Completer<void>();
        connection = await _connect(
          (message) => _onMessage(message, confirmed),
        );
        if (_cancelled) {
          await connection.close();
          return;
        }
        _connection = connection..subscriber = true;
        connection.write([
          sharded
              ? 'SSUBSCRIBE'
              : pattern
              ? 'PSUBSCRIBE'
              : 'SUBSCRIBE',
          ...channels,
        ]);
        _confirming = confirmed;
        await confirmed.future.timeout(_connectTimeout);
        _away = false;
        if (!_ready.isCompleted) {
          _ready.complete();
        } else {
          _resumed.add(null);
        }
        backoff = const Duration(milliseconds: 100);
        await connection.done;
        _away = true;
      } on RedisCommandException catch (error) {
        if (_isRefusal(error) && !_ready.isCompleted) {
          // Nobody has to wait for it: then it is no uncaught error.
          _ready.future.ignore();
          _ready.completeError(error);
        }
      } on Object {
        // Reconnect below.
      }
      // One whose SUBSCRIBE was not confirmed in time is still open, and
      // the next takes its place in _connection.
      await connection?.close();
      if (_cancelled) {
        return;
      }
      // Full jitter, up to five seconds. A timer cancel() stops: a pending
      // one would keep the process alive after shutdown.
      final paused = Completer<void>();
      final timer = Timer(
        Duration(milliseconds: random.nextInt(backoff.inMilliseconds + 1)),
        paused.complete,
      );
      _wake = () {
        timer.cancel();
        if (!paused.isCompleted) {
          paused.complete();
        }
      };
      await paused.future;
      _wake = null;
      backoff = Duration(milliseconds: min(5000, backoff.inMilliseconds * 2));
    }
  }

  /// Whether [error] stays until somebody changes the server or the settings,
  /// unlike a shard that moved or a server that has too many clients.
  static bool _isRefusal(RedisCommandException error) =>
      const {'NOPERM', 'NOAUTH', 'WRONGPASS'}.contains(error.code) ||
      error.message.startsWith('ERR unknown command');

  void _onMessage(List<Object?> message, Completer<void> confirmed) {
    switch (message) {
      case [RespError(:final message)]:
        if (!confirmed.isCompleted) {
          confirmed.completeError(RedisUnavailableException.ofReply(message));
        }
      case ['subscribe' || 'psubscribe' || 'ssubscribe', ...]:
        if (!confirmed.isCompleted) {
          confirmed.complete();
        }
      case [
        'message' || 'smessage',
        final String channel,
        final String payload,
      ]:
        _messages.add(RedisMessage(channel, payload));
      case ['sunsubscribe', _, 0]:
        // The shard moved (or the server unsubscribed us): subscribe again
        // where it is now.
        unawaited(_connection?.close());
      case [
        'pmessage',
        final String pattern,
        final String channel,
        final String payload,
      ]:
        _messages.add(RedisMessage(channel, payload, pattern: pattern));
    }
  }

  /// Unsubscribes and closes the connection.
  Future<void> cancel() async {
    _cancelled = true;
    _onCancel(this);
    _wake?.call();
    if (!_ready.isCompleted) {
      // Nobody has to wait for it: then it is no uncaught error.
      _ready.future.ignore();
      _ready.completeError(
        const RedisConnectionException('Subscription cancelled.'),
      );
    }
    if (_confirming case final confirming? when !confirming.isCompleted) {
      confirming.completeError(
        const RedisConnectionException('Subscription cancelled.'),
      );
    }
    await _connection?.close();
    // Not awaited: they end once every listener has heard it, and one that is
    // paused may never.
    unawaited(_messages.close());
    unawaited(_resumed.close());
  }
}

/// The Redis clients of this isolate, by connection name (`default`,
/// `cache`); bound in the container by `withRedis()`.
final class RedisManager {
  /// A manager of the connections in [config].
  RedisManager(this.config);

  /// The Redis settings.
  final RedisConfig config;
  final Map<String, RedisClient> _clients = {};
  String? _refusal;

  /// The client of the connection [name]. Throws a [StateError] once the
  /// application has shut down: nothing would close it any more.
  RedisClient connection([String name = 'default']) =>
      _clients[name] ??= _client(name);

  RedisClient _client(String name) {
    if (_refusal case final refusal?) {
      throw StateError('Redis connection [$name] refused: $refusal');
    }
    return RedisClient(config.connection(name));
  }

  /// Makes every later [connection] that has no client yet throw a
  /// [StateError] that says [reason], as `DatabaseManager.refuseConnections`
  /// does (`Application.shutdown`, once it has closed them). The clients
  /// there are not touched.
  void refuseConnections(String reason) => _refusal = reason;

  /// The clients opened so far, by connection name.
  Map<String, RedisClient> get clients => Map.unmodifiable(_clients);

  /// Closes every connection. One asked for afterwards opens as usual,
  /// unless the application has shut down.
  Future<void> close() async {
    // Taken out first: one asked for meanwhile is a new one, which stays.
    final clients = [..._clients.values];
    _clients.clear();
    for (final client in clients) {
      await client.close();
    }
  }
}
