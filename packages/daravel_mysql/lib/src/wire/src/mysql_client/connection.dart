// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// lib/src/mysql_client/connection.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6
// ignore_for_file: close_sinks
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:daravel/daravel.dart' show ClientSockets, SqlDialect;
import 'package:daravel/database_driver.dart'
    show BodyEnds, TransactionEffect, TransactionLevel, pgNow;

import '../../mysql_protocol.dart';
import '../../exception.dart';
import '../mysql_protocol/column_utils.dart';
import '../mysql_protocol/result_columns.dart';
import '../mysql_protocol/row_reader.dart';
import 'caching_sha2_auth.dart';
import 'raw_socket_adapter.dart';
import 'time_limit.dart';
import 'zero_date_behavior.dart';

enum _MySQLConnectionState {
  fresh,
  waitInitialHandshake,
  initialHandshakeResponseSend,
  connectionEstablished,
  waitingCommandResponse,
  quitCommandSend,
  closed
}

/// Reads the packet whose payload is `buffer[start..end)`; its 4-byte header
/// is right before it.
typedef _PacketHandler = void Function(Uint8List buffer, int start, int end);

class AutoPreparedStatementCacheStats {
  final int hits;
  final int misses;
  final int evictions;
  final int cachedStatements;
  final int deferredCloses;
  final int capacity;

  /// Every COM_STMT_PREPARE this connection sent: those of [misses], of
  /// [MySQLConnection.prepare], and the retries after
  /// `ER_MAX_PREPARED_STMT_COUNT_REACHED`. The server's `Com_stmt_prepare`
  /// leaves out the prepares it refused with that error.
  final int prepares;

  const AutoPreparedStatementCacheStats({
    required this.hits,
    required this.misses,
    required this.evictions,
    required this.cachedStatements,
    required this.deferredCloses,
    required this.capacity,
    this.prepares = 0,
  });
}

/// Daravel: whether a KILL sent over [killer] reaches the session [threadId]
/// of the connection that asks ([MySQLConnection.executeWithin]).
typedef MayKill = Future<bool> Function(MySQLConnection killer, int threadId);

/// Daravel: what became of a `KILL QUERY`: the server has done it; nothing of
/// it will come, as it was not sent or was refused; or nobody knows.
enum _Kill { done, none, unknown }

/// Main class to interact with MySQL database
///
/// Use [MySQLConnection.createConnection] to create connection
class MySQLConnection {
  Socket _socket;

  Socket getSocket() {
    return _socket;
  }

  bool _connected = false;
  StreamSubscription<Uint8List>? _socketSubscription;
  _MySQLConnectionState _state = _MySQLConnectionState.fresh;
  final String _username;
  final String _password;
  final String _collation;
  final String? _databaseName;

  /// Reads one packet of the reply to the running command; see
  /// [_PacketHandler].
  _PacketHandler? _responseCallback;

  /// Daravel: reads the reply instead, when the command wants its result
  /// whole.
  _Reply? _reply;

  /// Daravel: what the server called itself in its greeting. A proxy may have
  /// said it.
  String get serverVersion => _serverVersion;
  String _serverVersion = '';

  /// Daravel: whether the server is a MariaDB, which now and then stops a
  /// statement that it still plans without an error (measured on 11.8): a
  /// `SELECT` has found nothing then, an `UPDATE` or a `DELETE` no row, and a
  /// `CALL` says that all is well. MySQL always gives its error.
  bool isMariaDb = false;

  /// Daravel: how long that lets each statement of this session run
  /// (`max_statement_time`). It is asked how many it has stopped
  /// ([_LimitCheck]) after each one that took as long, or a tenth less: its
  /// clock and this one do not run alike.
  set serverLimit(Duration limit) =>
      _serverLimit = limit.inMicroseconds * 9 ~/ 10;
  int? _serverLimit;

  /// Whether that limit may have hit what took so many microseconds and ended
  /// with [error], if any.
  bool _mayBeHit(int time, MySQLServerException? error) =>
      switch (_serverLimit) {
        null => false,
        final limit => time >= limit || error?.errorCode == _LimitCheck.code,
      };

  /// How many statements of this session it has hit; null when nobody knows.
  int? _limitHits = 0;

  /// Fails the command waiting for its reply; set while it runs. Without it,
  /// a command (and the commands queued behind it) waited forever when the
  /// server closed the connection (KILL, restart, network).
  void Function(Object error, [StackTrace? stackTrace])? _abortCommand;

  /// Incremented for every command sent; see the iterable `onCancel`.
  int _commandSerial = 0;
  final List<void Function()> _onCloseCallbacks = [];

  /// Commands run one at a time, in call order: concurrent callers of one
  /// connection wait for their turn instead of failing with "connection is
  /// busy with another command". The turn ends when the server finished
  /// replying (for an iterable result set, when its last row arrived).
  /// Null while no command runs: the next one starts at once.
  _Turn? _commandTail;

  /// Completes when the running [transactional] commits or rolls back;
  /// `null` when there is none. Commands from outside the transaction wait
  /// for it, so they never run inside another caller's transaction.
  Completer<void>? _transactionGate;

  /// Zone value set while [transactional]'s callback runs: commands issued
  /// from it (and from anything it starts) belong to the transaction. The
  /// key is per connection (a transaction on another connection, nested in
  /// the callback, does not hide it) and the value is the transaction's gate
  /// (work the callback left running does not join a later transaction).
  final Object _transactionZoneKey = Object();

  /// Daravel: the connection of the [transactional] whose callback runs here.
  static MySQLConnection? get ofTransaction =>
      Zone.current[_ofTransaction] as MySQLConnection?;
  static final Object _ofTransaction = Object();

  /// Daravel: the [inOneTurn] that has the turn now, and the zone key under
  /// which its commands know that they belong to it.
  Object? _sharedTurn;
  final Object _sharedTurnZoneKey = Object();

  /// Daravel: the error at which the server rolled back the transaction that
  /// [transactional] runs, until the next one starts. The session is in
  /// autocommit then, so nothing more of the callback is sent
  /// ([_inTransactionOf]).
  MySQLServerException? _transactionEndedBy;

  /// Daravel: the errors at which the server rolls back the whole
  /// transaction, not the statement: a deadlock (1213), a full lock table
  /// (1206), and MariaDB's 1020 for a row changed since the snapshot
  /// (`innodb_snapshot_isolation`, on by default since 11.6). A lock wait
  /// timeout (1205) is not one, unless the server runs with
  /// `innodb_rollback_on_timeout`.
  static bool _endsTransaction(int code) =>
      code == 1213 || code == 1020 || code == 1206;

  /// Daravel: see [_mayBeRolledBack].
  static const int _lockWaitTimeout = 1205;

  /// Daravel: a duplicate key, at which InnoDB takes back the statement and
  /// leaves the transaction as it was ("InnoDB Error Handling" in the manual).
  static const int _duplicateKey = 1062;

  /// Daravel: the last error of the callback that is sure to have ended
  /// nothing ([_noteFailed]).
  MySQLServerException? _endedNothing;

  /// Daravel: whether the callback of the transaction has ended: what it left
  /// behind has nobody to do something about an error.
  bool _callbackEnded = false;

  /// Daravel: the error that ended the callback, or the first one after it:
  /// nothing of the callback that still waits for its turn is sent then.
  (Object, StackTrace)? _transactionFailedAt;

  void _noteAfterCallback(Object error, StackTrace stackTrace) {
    if (_callbackEnded) _transactionFailedAt ??= (error, stackTrace);
  }

  /// See `queueConcurrentCalls` in [createConnection].
  final bool _queueConcurrentCalls;

  /// See `zeroDateBehavior` in [createConnection].
  final ZeroDateBehavior _zeroDateBehavior;

  /// Server thread id of this connection (handshake), used by KILL QUERY.
  int _serverConnectionId = 0;
  final bool _secure;
  Uint8List? _pendingPacketBytes;

  /// Chunks received for the incomplete packet in [_pendingPacketBytes],
  /// and the size of that packet (0 while its header is incomplete).
  BytesBuilder? _pendingChunks;
  int _pendingPacketLength = 0;

  /// Parts read so far of a payload split over several packets.
  BytesBuilder? _largePacket;
  Object? _lastError;
  int _serverCapabilities = 0;
  String? _activeAuthPluginName;
  int _timeoutMs = 10000;
  final int _autoPreparedStmtCacheCapacity;
  final LinkedHashMap<_StmtKey, PreparedStmt> _autoPreparedStmtCache =
      LinkedHashMap();

  /// Daravel: how often one of them was asked for ([PreparedStmt._used]).
  int _stmtUses = 0;

  /// Daravel: the auto-prepared statements that go next, with the number of
  /// the last use that each had then ([_longestUnused]).
  final ListQueue<(_StmtKey, int)> _unused = ListQueue<(_StmtKey, int)>();
  static const _unusedPerLook = 32;
  final ListQueue<int> _deferredStmtCloseIds = ListQueue<int>();
  int _autoPreparedCacheHits = 0;
  int _autoPreparedCacheMisses = 0;
  int _autoPreparedCacheEvictions = 0;
  int _autoPreparedCacheLooks = 0;
  int _preparesSent = 0;

  Map<String, String> _connectAttributes = const {};

  /// The connection attributes given to [createConnection], sent in the
  /// handshake when the server takes them (`CLIENT_CONNECT_ATTRS`).
  Map<String, String> get connectAttributes => _connectAttributes;

  /// Whether the server takes connection attributes.
  bool get _sendsAttributes =>
      _connectAttributes.isNotEmpty &&
      _serverCapabilities & mysqlCapFlagClientConnectAttrs != 0;

  SecurityContext? _securityContext;
  bool Function(X509Certificate certificate)? _onBadCertificate;
  bool _verifyServerCertificate = true;
  Duration? _socketTimeout;

  /// Host and port as given to [createConnection]: the TLS certificate is
  /// checked against this host, and `KILL QUERY` connects to it.
  dynamic _host;
  int _port = 0;
  final bool _allowPublicKeyRetrieval;
  final String? _serverPublicKey;
  Uint8List? _authSeed;
  bool _awaitingServerPublicKey = false;
  Completer<void>? _readyCompleter;

  /// Whether [connect] is running, the charset statement included: [close]
  /// then closes the socket.
  bool _connectRunning = false;
  final List<Completer<void>> _connectionEstablishedWaiters = [];

  MySQLConnection._({
    required Socket socket,
    required String username,
    required String password,
    required String collation,
    bool secure = true,
    String? databaseName,
    bool allowPublicKeyRetrieval = false,
    String? serverPublicKey,
    int autoPreparedStatementCacheCapacity = 32,
    bool queueConcurrentCalls = true,
    ZeroDateBehavior zeroDateBehavior = ZeroDateBehavior.convertToNull,
  })  : _socket = socket,
        _queueConcurrentCalls = queueConcurrentCalls,
        _zeroDateBehavior = zeroDateBehavior,
        _username = username,
        _password = password,
        _databaseName = databaseName,
        _secure = secure,
        _collation = collation,
        _allowPublicKeyRetrieval = allowPublicKeyRetrieval,
        _serverPublicKey = serverPublicKey,
        _autoPreparedStmtCacheCapacity = autoPreparedStatementCacheCapacity;

  /// Creates connection with provided options.
  ///
  /// Keep in mind, **this is async** function. So you need to await result.
  /// Don't forget to call [MySQLConnection.connect] to actually connect to database, or you will get errors.
  /// See examples directory for code samples.
  ///
  /// [host] host to connect to. Can be String or InternetAddress.
  /// [userName] database user name.
  /// [password] user password.
  /// [secure] If true - TLS will be used, if false - ordinary TCL connection.
  ///
  /// [verifyServerCertificate] (default true): with TLS, the server
  /// certificate must chain to a root trusted by [securityContext] (the
  /// system roots by default) and name [host]; otherwise the connection
  /// fails before the user name and password are sent. Pass false to accept
  /// any certificate, such as the one MySQL and MariaDB generate on first
  /// start (Docker, a server on the same host): the traffic is still
  /// encrypted, but nothing proves it reaches the right server. To keep
  /// verification with a private CA, add the CA to [securityContext]
  /// instead. [onBadCertificate], when given, decides instead of this flag.
  /// A Unix socket is local, so its certificate is not verified.
  ///
  /// [socketTimeout] bounds the TCP connection attempt (no limit by default);
  /// [connect]'s `timeoutMs` bounds the rest.
  /// [databaseName] Optional database name to connect to.
  /// [collation] Optional collaction to use.
  ///
  /// By default after connection is established, this library executes query to switch connection charset and collation:
  ///
  /// ```
  /// SET @@collation_connection=$_collation, @@character_set_client=utf8mb4, @@character_set_connection=utf8mb4, @@character_set_results=utf8mb4, @@autocommit=1
  /// ```
  ///
  /// [queueConcurrentCalls] (default true): concurrent callers wait for
  /// their turn, and commands from outside a [transactional] callback wait
  /// for it to end. With false, a command issued while another one runs
  /// fails with "connection is busy with another command" and a second
  /// [transactional] with "Already in transaction" (the 3.0.0 behavior,
  /// useful to detect a connection shared by mistake).
  ///
  /// [zeroDateBehavior] (default [ZeroDateBehavior.convertToNull]): what the
  /// typed reads return for a date [DateTime] cannot represent, such as the
  /// zero date `0000-00-00`; [ZeroDateBehavior.exception] throws instead.
  static Future<MySQLConnection> createConnection({
    required dynamic host,
    required int port,
    required String userName,
    required String password,
    bool secure = true,
    String? databaseName,
    String collation = 'utf8mb4_general_ci',
    SecurityContext? securityContext,
    bool Function(X509Certificate certificate)? onBadCertificate,
    bool verifyServerCertificate = true,
    bool allowPublicKeyRetrieval = false,
    String? serverPublicKey,
    int autoPreparedStatementCacheCapacity = 32,
    bool queueConcurrentCalls = true,
    ZeroDateBehavior zeroDateBehavior = ZeroDateBehavior.convertToNull,
    Duration? socketTimeout,
    Map<String, String> connectAttributes = const {},
  }) async {
    if (autoPreparedStatementCacheCapacity < 1) {
      throw ArgumentError.value(
        autoPreparedStatementCacheCapacity,
        'autoPreparedStatementCacheCapacity',
        'must be at least 1',
      );
    }

    // Logger.level = loggingLevel;
    // logger.d("Establishing socket connection");
    // Through RawSocket, which writes at once, and which the driver can close
    // during a TLS handshake the server never answers (see RawSocketAdapter).
    // Daravel: a plain connection may be the native engine's. Who overrides
    // the sockets of a zone wants those.
    final Socket socket = !secure && ClientSockets.overridden
        ? await Socket.connect(host, port, timeout: socketTimeout)
        : RawSocketAdapter(
            await ClientSockets.connect(
              host as Object,
              port,
              client: 'MySQL',
              secure: secure,
              timeout: socketTimeout,
            ),
          );
    // logger.d("Socket connection established");
    if (socket.address.type != InternetAddressType.unix) {
      // no support for extensions on sockets
      try {
        socket.setOption(SocketOption.tcpNoDelay, true);
      } on OSError {
        // Daravel: macOS says so of a connection that was reset. What the
        // server sent before, and the reset, are heard by whoever reads.
      }
    }

    final client = MySQLConnection._(
      socket: socket,
      username: userName,
      password: password,
      databaseName: databaseName,
      secure: secure,
      collation: collation,
      allowPublicKeyRetrieval: allowPublicKeyRetrieval,
      serverPublicKey: serverPublicKey,
      autoPreparedStatementCacheCapacity: autoPreparedStatementCacheCapacity,
      queueConcurrentCalls: queueConcurrentCalls,
      zeroDateBehavior: zeroDateBehavior,
    );

    // Armazena os parâmetros de SSL no cliente (adicione esses campos na classe)
    client._securityContext = securityContext;
    client._onBadCertificate = onBadCertificate;
    client._verifyServerCertificate = verifyServerCertificate;
    client._socketTimeout = socketTimeout;
    client._host = host;
    client._port = port;
    client._connectAttributes = Map.unmodifiable(connectAttributes);

    return client;
  }

  /// Returns true if this connection can be used to interact with database
  bool get connected {
    return _connected;
  }

  /// Daravel: how often [autoPreparedStatementCacheStats] has changed what it
  /// counts apart from the hits.
  int get prepareAttempts => _autoPreparedCacheMisses + _preparesSent;

  /// Daravel: how often all auto-prepared statements were gone through to
  /// find the ones not used for longest ([_longestUnused]).
  int get autoPreparedCacheLooks => _autoPreparedCacheLooks;

  /// Daravel: how many of those are queued to go next. Each keeps its text.
  int get autoPreparedCacheQueued => _unused.length;

  AutoPreparedStatementCacheStats get autoPreparedStatementCacheStats =>
      AutoPreparedStatementCacheStats(
        hits: _autoPreparedCacheHits,
        misses: _autoPreparedCacheMisses,
        evictions: _autoPreparedCacheEvictions,
        cachedStatements: _autoPreparedStmtCache.length,
        deferredCloses: _deferredStmtCloseIds.length,
        capacity: _autoPreparedStmtCacheCapacity,
        prepares: _preparesSent,
      );

  /// Registers callack to be executed when this connection is closed
  void onClose(void Function() callback) {
    _onCloseCallbacks.add(callback);
  }

  /// Initiate connection to database. To close connection, invoke [MySQLConnection.close] method.
  ///
  /// Default [timeoutMs] is 10000 milliseconds. It bounds the greeting, the
  /// TLS handshake, authentication and the charset setup together. A
  /// connection that fails or times out is closed and cannot be reused.
  Future<void> connect({
    int timeoutMs = 10000,
    bool setCharsetOnConnect = true,
  }) async {
    if (_state != _MySQLConnectionState.fresh) {
      throw MySQLClientException("Can not connect: status is not fresh");
    }

    _timeoutMs = timeoutMs;
    _lastError = null;
    _connectRunning = true;
    _state = _MySQLConnectionState.waitInitialHandshake;
    _readyCompleter = Completer<void>();
    _listenToSocket();

    final deadline = Duration(milliseconds: timeoutMs);
    final elapsed = Stopwatch()..start();
    Duration remaining() {
      final left = deadline - elapsed.elapsed;
      if (left <= Duration.zero) {
        throw TimeoutException('MySQL connection timed out', deadline);
      }
      return left;
    }

    try {
      await _readyCompleter!.future.timeout(remaining());
      _readyCompleter = null;

      // set connection charset, and autocommit, which the server's own
      // settings may have turned off
      if (setCharsetOnConnect) {
        await execute(
          'SET @@collation_connection=$_collation, @@character_set_client=utf8mb4, @@character_set_connection=utf8mb4, @@character_set_results=utf8mb4, @@autocommit=1',
        ).timeout(remaining());
      }
    } catch (error) {
      // Closes the transport even mid TLS handshake: a server that stopped
      // answering kept the TCP connection open after the timeout.
      _readyCompleter = null;
      _lastError = error;
      _forceClose();
      rethrow;
    } finally {
      _connectRunning = false;
    }
  }

  void _handleSocketClose() {
    _connected = false;
    _timeLimit.stop();
    _failConnectionEstablishedWaiters(
      MySQLClientException("Connection closed"),
    );
    _abortPendingCommand(
        _lastError ?? MySQLClientException("Connection closed"));
    _socket.destroy();

    for (var element in _onCloseCallbacks) {
      element();
    }
    _onCloseCallbacks.clear();
  }

  bool get _isTransportSecure {
    return _secure || _socket.address.type == InternetAddressType.unix;
  }

  Uint8List _buildCachingSha2Seed(Uint8List part1, Uint8List? part2) {
    final secondPart = part2 == null
        ? const <int>[]
        : (part2.length >= 12 ? Uint8List.sublistView(part2, 0, 12) : part2);
    return Uint8List.fromList([...part1, ...secondPart]);
  }

  void _listenToSocket() {
    // A write to a connection the server already closed (wait_timeout, KILL)
    // fails with "Connection reset by peer", reported on the socket's done
    // future; unobserved, it was an uncaught error in the caller's zone
    // (seen on Linux, where the server resets the closed connection). The
    // read side reports the same failure through onError below, which fails
    // the command.
    unawaited(_socket.done.then<void>((_) {}, onError: (Object error) {
      _lastError ??= error;
    }));
    _socketSubscription = _socket.listen(
      _onSocketData,
      onDone: _handleSocketClose,
      onError: _handleSocketProtocolError,
    );
  }

  void _handleSocketProtocolError(Object error, StackTrace st) {
    _lastError = error;
    _failConnectionEstablishedWaiters(error, st);
    _abortPendingCommand(error, st);
    if (_state != _MySQLConnectionState.closed) {
      // The socket is unusable after an error.
      _forceClose();
    }
  }

  void _abortPendingCommand(Object error, [StackTrace? stackTrace]) {
    final reply = _reply;
    final abort = _abortCommand;
    _reply = null;
    _abortCommand = null;
    reply?.fail(error, stackTrace);
    abort?.call(error, stackTrace);
  }

  /// Socket paused by an iterable result set's consumer (backpressure).
  bool _socketPausedForResultSet = false;

  /// Pauses the socket for a slow consumer of a streaming result set. It is
  /// resumed when the consumer resumes or, at the latest, when the command
  /// ends: a stream paused while its last rows were still buffered never
  /// called onResume, and the socket stayed paused, so the next command on
  /// the connection waited forever.
  void _pauseSocketForResultSet() {
    if (!_socketPausedForResultSet) {
      _socketPausedForResultSet = true;
      _socketSubscription?.pause();
    }
  }

  void _resumeSocketForResultSet() {
    if (_socketPausedForResultSet) {
      _socketPausedForResultSet = false;
      _socketSubscription?.resume();
    }
  }

  /// The server's status flags in its last answer: that of the last command,
  /// or of the last statement of a script that did not fail. An ERR packet
  /// carries none.
  int _statusFlags = mysqlServerFlagAutocommit;

  /// Daravel: see [transactionInDoubt].
  bool _failedWhileOpen = false;

  /// Daravel: whether a transaction may have ended at an error: a command of
  /// it failed, and no answer since has said that one is open. An ERR packet
  /// has no flags, and the server rolls back at some errors. A duplicate key is
  /// none of them ([_noteFailed]).
  bool get transactionInDoubt => _failedWhileOpen;

  /// Whether the server said a transaction is open ([_statusFlags]).
  bool get transactionOpen => _statusFlags & mysqlServerFlagInTransaction != 0;

  /// Whether the server said the session is in autocommit ([_statusFlags]).
  bool get autocommit => _statusFlags & mysqlServerFlagAutocommit != 0;

  /// Whether the session was in autocommit once its pool had opened it. When
  /// not, every statement opens a transaction, as the application asked.
  bool openedInAutocommit = false;

  /// Daravel: whether something of the transaction of [_runTransaction] may be
  /// saved before its `COMMIT`: it has ended at least once, also when another
  /// is open by now, or a statement was sent that may have ended it, and no
  /// answer since proves that it is open. The `COMMIT` or `ROLLBACK` of
  /// [_runTransaction] itself does not count.
  bool get mayHaveSaved => _hasEndedEarly || _isInDoubt;

  /// Daravel: whether it has ended, as an answer or the text of a statement
  /// says, and not only may have, by a procedure for one.
  bool get hasEndedEarly => _hasEndedEarly || _isInDoubt && _hasSentCommit;
  bool _hasSentCommit = false;
  bool _hasEndedEarly = false;
  bool _isInDoubt = false;

  /// Whether [_runTransaction] is at its own `COMMIT` or `ROLLBACK`.
  bool _isEnding = false;

  /// Whether the server has said that this transaction is open: a proxy that
  /// keeps that to itself says nothing by its silence.
  bool _tellsOpen = false;

  /// False once a statement was sent that may have ended the transaction and
  /// begun another in one: that one is open says nothing of the first then.
  bool _isProvable = true;

  /// Whether the server may have rolled the transaction back at an error that
  /// does not say so (1205, by `innodb_rollback_on_timeout`): what is sent
  /// next would then be saved at once.
  bool _mayBeRolledBack = false;

  /// Daravel: such an error of the running transaction, until the server has
  /// said what it did ([_askWhetherEnded]).
  MySQLServerException? _lockTimeout;

  /// How the callback has ended the transaction, as [_Seen] tells it.
  final BodyEnds ends = BodyEnds(SqlDialect.mysql);

  /// Asks whether the transaction is open, when only that can tell what a
  /// statement of the callback did that failed; null when there is no need.
  Future<void>? settleEnds() =>
      ends.isInDoubt && _connected && _transactionEndedBy == null
          ? _settleEnds()
          : null;

  Future<void> _settleEnds() async {
    try {
      await _boundary("DO 0");
    } catch (_) {
      if (!_connected) return; // The COMMIT tells that.
    }
    ends.giveUp();
  }

  /// What [query] of the callback can do to its transaction; null for one that
  /// is not of the callback.
  _Seen? _seenOf(String query, bool isScript) =>
      _inOwnTransaction && !_isEnding ? _Seen.of(query, isScript) : null;

  /// Before a statement of the callback with [effect] is sent, for its answer
  /// may be lost.
  void _noteSent(TransactionEffect effect) {
    if (effect.maySave || _mayBeRolledBack && autocommit) _isInDoubt = true;
    if (effect.commits) _hasSentCommit = true;
    if (effect.index >= TransactionEffect.mayReplace.index) _isProvable = false;
  }

  /// After the answer to it, one without an error.
  void _noteAnswered(_Seen seen) {
    final effect = seen.effect;
    if (effect == TransactionEffect.none) {
      ends.answered(isOpen: _openAsTold);
    } else {
      ends.ran(
        seen.query,
        isScript: seen.isScript,
        isOpen: _openAsTold,
        answers: _tellsOpen ? seen.answers : null,
      );
    }
    // With autocommit off another one is open after any statement.
    if (transactionOpen && autocommit && _tellsOpen && _isProvable) {
      _isInDoubt = _mayBeRolledBack = _hasSentCommit = false;
    } else if (effect == TransactionEffect.rollsBack && !_tellsOpen) {
      _isInDoubt = true;
    }
  }

  /// [transactionOpen]; null when a proxy keeps that to itself.
  bool? get _openAsTold => _tellsOpen ? transactionOpen : null;

  void _noteStatus(int flags) {
    final wasOpen = transactionOpen;
    _statusFlags = flags;
    if (wasOpen && !transactionOpen && !_isEnding) _hasEndedEarly = true;
    if (transactionOpen) _failedWhileOpen = false;
  }

  /// Daravel: whether the pool closes this connection when its user returns
  /// it, instead of lending it again: its session is not as it was opened.
  bool closeOnRelease = false;

  void _markConnectionEstablished() {
    _reply = null;
    _abortCommand = null;
    _resumeSocketForResultSet();
    _state = _MySQLConnectionState.connectionEstablished;
    _connected = true;

    final readyCompleter = _readyCompleter;
    if (readyCompleter != null && !readyCompleter.isCompleted) {
      readyCompleter.complete();
    }

    if (_connectionEstablishedWaiters.isEmpty) {
      return;
    }

    for (final waiter in _connectionEstablishedWaiters) {
      if (!waiter.isCompleted) {
        waiter.complete();
      }
    }
    _connectionEstablishedWaiters.clear();
  }

  void _failConnectionEstablishedWaiters(
    Object error, [
    StackTrace? stackTrace,
  ]) {
    final readyCompleter = _readyCompleter;
    if (readyCompleter != null && !readyCompleter.isCompleted) {
      readyCompleter.completeError(error, stackTrace);
    }

    if (_connectionEstablishedWaiters.isEmpty) {
      return;
    }

    for (final waiter in _connectionEstablishedWaiters) {
      if (!waiter.isCompleted) {
        waiter.completeError(error, stackTrace);
      }
    }
    _connectionEstablishedWaiters.clear();
  }

  void _handleCachingSha2AuthMoreData(MySQLPacket packet) {
    final payload = packet.payload as MySQLPacketExtraAuthData;
    final pluginData = payload.pluginData;

    if (_awaitingServerPublicKey) {
      final publicKeyPem = utf8.decode(pluginData, allowMalformed: true);
      final encryptedPassword = buildCachingSha2EncryptedPassword(
        _password,
        _authSeed!,
        publicKeyPem,
      );

      final responsePacket = MySQLPacket(
        sequenceID: packet.sequenceID + 1,
        payload: MySQLPacketExtraAuthDataResponse(
          data: encryptedPassword,
          appendNullTerminator: false,
        ),
        payloadLength: 0,
      );

      _awaitingServerPublicKey = false;
      _socket.add(responsePacket.encode());
      return;
    }

    if (pluginData.isEmpty) {
      throw MySQLClientException("Received empty extra auth data payload");
    }

    final status = pluginData[0];

    if (status == 3) {
      return;
    }

    if (status != 4) {
      throw MySQLClientException("Unsupported extra auth data status: $status");
    }

    if (_isTransportSecure) {
      final responsePacket = MySQLPacket(
        sequenceID: packet.sequenceID + 1,
        payload: MySQLPacketExtraAuthDataResponse(
          data: buildCachingSha2CleartextPassword(_password),
        ),
        payloadLength: 0,
      );

      _socket.add(responsePacket.encode());
      return;
    }

    if (_serverPublicKey != null) {
      final encryptedPassword = buildCachingSha2EncryptedPassword(
        _password,
        _authSeed!,
        _serverPublicKey,
      );

      final responsePacket = MySQLPacket(
        sequenceID: packet.sequenceID + 1,
        payload: MySQLPacketExtraAuthDataResponse(
          data: encryptedPassword,
          appendNullTerminator: false,
        ),
        payloadLength: 0,
      );

      _socket.add(responsePacket.encode());
      return;
    }

    if (_allowPublicKeyRetrieval) {
      final responsePacket = MySQLPacket(
        sequenceID: packet.sequenceID + 1,
        payload: MySQLPacketExtraAuthDataResponse(
          data: buildCachingSha2PublicKeyRequest(),
          appendNullTerminator: false,
        ),
        payloadLength: 0,
      );

      _awaitingServerPublicKey = true;
      _socket.add(responsePacket.encode());
      return;
    }

    throw MySQLClientException(
      "Auth plugin caching_sha2_password requires TLS, a pinned serverPublicKey, or allowPublicKeyRetrieval: true",
    );
  }

  /// Handles every packet [data] completes, in one synchronous pass: a
  /// result set costs one event however many packets it takes.
  void _onSocketData(Uint8List data) {
    if (_state == _MySQLConnectionState.closed) {
      return;
    }
    try {
      final buffer = _withPendingBytes(data);
      if (buffer != null) {
        _handlePackets(buffer);
        if (_reply case final ReadBatch batch when batch.isAnswered) {
          batch._end(
              isRest: _pendingPacketBytes != null || _largePacket != null);
        }
      }
    } catch (error, st) {
      _handleSocketProtocolError(error, st);
    }
  }

  /// The packet whose payload is `buffer[start..end)`, after its header.
  void _handlePacket(Uint8List buffer, int start, int end) {
    if (start == end) {
      throw const MySQLProtocolException(
        'Received empty MySQL packet payload',
      );
    }

    if (_state == _MySQLConnectionState.waitingCommandResponse) {
      if (_reply case final reply?) {
        reply.packet(buffer, start, end);
        return;
      }
      final callback = _responseCallback;
      if (callback == null) {
        throw MySQLClientException(
          'Received command response with no active callback',
        );
      }
      callback(buffer, start, end);
      return;
    }

    final data = Uint8List.sublistView(buffer, start - 4, end);

    if (_state == _MySQLConnectionState.waitInitialHandshake) {
      final pending = _processInitialHandshake(data);
      if (pending != null) {
        unawaited(pending.catchError(_handleSocketProtocolError));
      }
      return;
    }

    if (_state == _MySQLConnectionState.initialHandshakeResponseSend) {
      _handleInitialHandshakeResponse(data);
      return;
    }

    throw MySQLClientException(
      "Skipping socket data, because of connection bad state\nState: ${_state.name}\nData: $data",
    );
  }

  void _handleInitialHandshakeResponse(Uint8List data) {
    if (data[4] == 0xfe) {
      _handleAuthSwitchRequest(MySQLPacket.decodeAuthSwitchRequestPacket(data));
      return;
    }

    final packet = MySQLPacket.decodeGenericPacket(data);
    if (packet.payload is MySQLPacketExtraAuthData) {
      if (_activeAuthPluginName != 'caching_sha2_password') {
        throw MySQLClientException(
          "Unexpected auth plugin name $_activeAuthPluginName, while receiving MySQLPacketExtraAuthData packet",
        );
      }
      _handleCachingSha2AuthMoreData(packet);
      return;
    }

    if (packet.isErrorPacket()) {
      final errorPayload = packet.payload as MySQLPacketError;
      throw MySQLServerException(
        errorPayload.errorMessage,
        errorPayload.errorCode,
      );
    }

    if (packet.isOkPacket()) {
      _markConnectionEstablished();
      return;
    }

    throw const MySQLProtocolException(
      'Unexpected packet received during authentication handshake',
    );
  }

  void _handleAuthSwitchRequest(MySQLPacket authSwitchPacket) {
    final payload = authSwitchPacket.payload as MySQLPacketAuthSwitchRequest;
    if (payload.authPluginName != 'mysql_native_password' &&
        payload.authPluginName != 'caching_sha2_password') {
      throw MySQLClientException(
        'Unsupported auth plugin name: ${payload.authPluginName}',
      );
    }
    if (payload.authPluginData.length < 20) {
      throw const MySQLProtocolException(
        'Auth switch challenge must be at least 20 bytes',
      );
    }
    final challenge = Uint8List.sublistView(payload.authPluginData, 0, 20);
    _activeAuthPluginName = payload.authPluginName;
    _authSeed = Uint8List.fromList(challenge);

    final responsePayload = payload.authPluginName == 'mysql_native_password'
        ? MySQLPacketAuthSwitchResponse.createWithNativePassword(
            password: _password,
            challenge: challenge,
          )
        : MySQLPacketAuthSwitchResponse.createWithCachingSha2Password(
            password: _password,
            challenge: challenge,
          );
    final responsePacket = MySQLPacket(
      sequenceID: authSwitchPacket.sequenceID + 1,
      payload: responsePayload,
      payloadLength: 0,
    );

    _socket.add(responsePacket.encode());
  }

  /// [data] after the bytes kept of an incomplete packet, or null while
  /// that packet is still incomplete.
  Uint8List? _withPendingBytes(Uint8List data) {
    final pending = _pendingPacketBytes;
    if (pending == null) {
      return data;
    }
    // Chunks are collected until the packet is complete: merging all the
    // bytes received so far on every chunk was quadratic for packets of
    // several megabytes (over TLS, a 16 MB row took tens of seconds).
    final chunks = _pendingChunks ??= (BytesBuilder(copy: false)..add(pending));
    chunks.add(data);
    if (chunks.length < _pendingPacketLength) {
      return null;
    }
    _pendingChunks = null;
    _pendingPacketBytes = null;
    _pendingPacketLength = 0;
    return chunks.takeBytes();
  }

  /// Handles the complete packets of [buffer] and keeps the bytes of an
  /// incomplete last one. Each turn consumes at least a header, so whatever
  /// the server sent, the loop ends with the buffer.
  void _handlePackets(Uint8List buffer) {
    final length = buffer.length;
    var offset = 0;
    bytesRead += length;

    while (length - offset >= 4) {
      if (_reply case final _BufferedReply reply
          when reply._step == _BufferedReply._columns) {
        final passed = reply.passColumns(buffer, offset);
        if (_state == _MySQLConnectionState.closed) {
          return;
        }
        if (passed != offset) {
          offset = passed;
          continue;
        }
      }
      final start = offset + 4;
      final end = start + MySQLPacket.getPayloadLength(buffer, offset);
      if (end > length) {
        break;
      }
      offset = end;

      if (end - start == mysqlMaxPacketPayloadLength || _largePacket != null) {
        _addLargePacketPart(buffer, start, end);
      } else {
        _handlePacket(buffer, start, end);
      }
      if (_state == _MySQLConnectionState.closed) {
        return;
      }
    }

    if (offset < length) {
      final remaining = length - offset;
      final pendingCopy = Uint8List(remaining);
      pendingCopy.setRange(0, remaining, buffer, offset);
      _pendingPacketBytes = pendingCopy;
      _pendingPacketLength =
          remaining >= 4 ? MySQLPacket.getPacketLength(pendingCopy) : 0;
    }
  }

  /// A payload of 0xffffff bytes or more arrives split: packets of
  /// 0xffffff bytes, then a shorter (possibly empty) one. They are joined
  /// under the first header and handled as one packet; the empty last packet
  /// used to throw a RangeError and the parts were decoded as separate
  /// packets.
  void _addLargePacketPart(Uint8List buffer, int start, int end) {
    final first = _largePacket == null;
    final builder = _largePacket ??= BytesBuilder();
    if (builder.length + (end - start) > _maxJoinedPacketLength) {
      throw const MySQLProtocolException(
        'MySQL packet longer than 1 GiB',
      );
    }
    builder.add(Uint8List.sublistView(buffer, first ? start - 4 : start, end));
    if (end - start == mysqlMaxPacketPayloadLength) {
      return;
    }
    _largePacket = null;
    final packet = builder.takeBytes();
    _handlePacket(packet, 4, packet.length);
  }

  /// The most `max_allowed_packet` can be on MySQL and MariaDB, and the
  /// header: a server that never ends a split payload is stopped here.
  static const int _maxJoinedPacketLength = (1 << 30) + 4;

  Future<void>? _processInitialHandshake(Uint8List data) {
    // logger.d("Processing initial handshake");
    if (_startingTls) {
      throw _dataBeforeTls;
    }
    // First packet can be error packet
    if (MySQLPacket.detectPacketType(data) == MySQLGenericPacketType.error) {
      final packet = MySQLPacket.decodeGenericPacket(data);
      final payload = packet.payload as MySQLPacketError;
      throw MySQLServerException(payload.errorMessage, payload.errorCode);
    }

    final packet = MySQLPacket.decodeInitialHandshake(data);
    final payload = packet.payload;

    if (payload is! MySQLPacketInitialHandshake) {
      throw MySQLClientException("Expected MySQLPacketInitialHandshake packet");
    }
    // logger.d(payload);
    _serverVersion = payload.serverVersion;
    _serverCapabilities = payload.capabilityFlags;
    _serverConnectionId = payload.connectionID;
    _authSeed = _buildCachingSha2Seed(
      payload.authPluginDataPart1,
      payload.authPluginDataPart2,
    );

    if (_secure && (_serverCapabilities & mysqlCapFlagClientSsl == 0)) {
      throw MySQLClientException(
        "Server does not support SSL connection. Pass secure: false to createConnection or enable SSL support",
      );
    }

    if (_secure) {
      return _initiateSslAndSendHandshakeResponse(payload);
    }

    _sendInitialHandshakeResponse(payload);
    return null;
  }

  /// Daravel: the greeting was read, and TLS is to follow.
  bool _startingTls = false;

  /// Daravel: what is read before the TLS handshake is not the encrypted
  /// connection's, and must not become the start of its first packet.
  static const _dataBeforeTls = MySQLProtocolException(
    'The server sent data before the TLS handshake',
  );

  Future<void> _initiateSslAndSendHandshakeResponse(
    MySQLPacketInitialHandshake payload,
  ) async {
    _startingTls = true;
    final responsePayload = MySQLPacketSSLRequest.createDefault(
      initialHandshakePayload: payload,
      connectWithDB: _databaseName != null,
      connectAttributes: _sendsAttributes,
    );

    final responsePacket = MySQLPacket(
      sequenceID: 1,
      payload: responsePayload,
      payloadLength: 0,
    );

    final plain = _socket;
    if (plain is! RawSocketAdapter) {
      throw StateError('TLS needs the socket opened by createConnection');
    }
    plain.add(responsePacket.encode());
    await plain.flush();

    // The server sends nothing more in plain text. The TLS upgrade takes
    // the raw socket over; _socket stays the plain adapter until it
    // completes, so a connect() timeout closes the transport.
    await _socketSubscription?.cancel();
    _socketSubscription = null;
    if (_state == _MySQLConnectionState.closed) {
      // Refused meanwhile, or connect() timed out.
      return;
    }
    // Bytes not read yet go to the TLS handshake, which they fail.
    if (_pendingPacketBytes != null || _largePacket != null) {
      throw _dataBeforeTls;
    }
    final detached = plain.detachForUpgrade();

    var onBadCertificate = _onBadCertificate;
    if (onBadCertificate == null &&
        (!_verifyServerCertificate ||
            plain.address.type == InternetAddressType.unix)) {
      onBadCertificate = (_) => true;
    }

    final RawSecureSocket secureSocket;
    try {
      secureSocket = await RawSecureSocket.secure(
        detached.socket,
        subscription: detached.subscription,
        host: _host,
        context: _securityContext,
        onBadCertificate: onBadCertificate,
      );
    } on HandshakeException catch (e) {
      if (!'$e'.contains('CERTIFICATE_VERIFY_FAILED')) rethrow;
      throw HandshakeException(
        'The MySQL server certificate was rejected (${e.message}). Add '
        'the CA that signed it to securityContext, or pass '
        'verifyServerCertificate: false to accept any certificate '
        '(a server in Docker or on the same host)',
        e.osError,
      );
    }

    if (_state == _MySQLConnectionState.closed) {
      // connect() timed out while the handshake was finishing.
      unawaited(secureSocket.close().then<void>((_) {}, onError: (_) {}));
      return;
    }

    _socket = SecureRawSocketAdapter(secureSocket);
    _listenToSocket();
    _sendInitialHandshakeResponse(payload);
  }

  void _sendInitialHandshakeResponse(MySQLPacketInitialHandshake payload) {
    final authPluginName = payload.authPluginName;
    if (authPluginName == null ||
        (authPluginName != 'mysql_native_password' &&
            authPluginName != 'caching_sha2_password')) {
      throw MySQLClientException(
        "Unsupported auth plugin name: $authPluginName",
      );
    }
    if (payload.authPluginDataPart1.length != 8 ||
        payload.authPluginDataPart2 == null ||
        payload.authPluginDataPart2!.length < 12) {
      throw const MySQLProtocolException(
        'Initial handshake auth scramble must be at least 20 bytes',
      );
    }

    _activeAuthPluginName = authPluginName;
    final responsePayload = authPluginName == 'mysql_native_password'
        ? MySQLPacketHandshakeResponse41.createWithNativePassword(
            username: _username,
            password: _password,
            initialHandshakePayload: payload,
          )
        : MySQLPacketHandshakeResponse41.createWithCachingSha2Password(
            username: _username,
            password: _password,
            initialHandshakePayload: payload,
          );

    responsePayload.database = _databaseName;
    if (_sendsAttributes) {
      responsePayload.connectAttributes = _connectAttributes;
    }

    final responsePacket = MySQLPacket(
      payload: responsePayload,
      sequenceID: _secure ? 2 : 1,
      payloadLength: 0,
    );

    _state = _MySQLConnectionState.initialHandshakeResponseSend;
    _socket.add(responsePacket.encode());
  }

  /// Executes a SQL [query].
  ///
  /// This convenience method understands three invocation styles:
  ///
  /// ```dart
  /// // 1) Literals only (protocol text):
  /// final rs = await conn.execute('SELECT NOW() AS ts');
  ///
  /// // 2) Named parameters:
  /// await conn.execute(
  ///   'INSERT INTO book (title, price) VALUES (:title, :price)',
  ///   {'title': 'Dart Up', 'price': 42.5},
  /// );
  ///
  /// // 3) Positional parameters:
  /// await conn.execute(
  ///   'UPDATE book SET cover = ? WHERE id = ?',
  ///   [Uint8List.fromList(bytes), 10],
  /// );
  /// ```
  ///
  /// When [params] is a `Map<String, Object?>` or `List`, the driver transparently
  /// prepares and caches the statement so that binary values (BLOB/VARBINARY)
  /// travel via the MySQL binary protocol without manual `prepare()` calls.
  ///
  /// Set [iterable] to true to stream rows instead of buffering them all.
  ///
  /// Daravel: with [numbers], the buffered rows hold an `int` or a `double`
  /// where the column's type is one, instead of the text of the number
  /// (see [readTextRow] and [readBinaryRow] for the values that stay text).
  /// [rows] says what the caller knows of the columns, and takes the rows.
  /// With [isScript] the text may hold several statements ([mayHaveSaved]).
  Future<IResultSet> execute(
    String query, [
    Object? params,
    bool iterable = false,
    Duration? queryTimeout,
    bool numbers = false,
    RowsWanted? rows,
    bool isScript = false,
  ]) =>
      (iterable || queryTimeout != null
          ? null
          : _atOnce(query, params,
              numbers: numbers, rows: rows, isScript: isScript)) ??
      _serialized(() => _execute(query, params, iterable, queryTimeout,
          numbers: numbers, rows: rows, isScript: isScript));

  /// Daravel: [execute] for a buffered result, bounded by [limit]: past it
  /// the socket is closed, and the future fails with what [late] gives. In a
  /// transaction the time counts from the turn of the command: the ones
  /// before it have their own.
  Future<IResultSet> executeClosingAfter(
    String query,
    Object? params,
    Duration limit,
    Object Function() late, {
    bool numbers = false,
    RowsWanted? rows,
    bool isScript = false,
  }) {
    if (_atOnce(query, params,
            numbers: numbers,
            rows: rows,
            isScript: isScript,
            closeAfter: limit,
            late: late)
        case final running?) {
      return running;
    }
    Future<IResultSet> run() => _execute(query, params, false, null,
        numbers: numbers, rows: rows, isScript: isScript);
    if (_inOwnTransaction) {
      return _serialized(() => closingAfter(run(), limit, late));
    }
    final waits = _commandTail != null || _transactionGate != null;
    return closingAfter(_serialized(run), limit, late, waits: waits);
  }

  /// Daravel: [execute] with a time limit asked for when the command's turn
  /// comes, after those queued before it, and again once it is prepared.
  /// [limit] may throw instead: the command is then not sent.
  ///
  /// The limit covers the prepare too. Past it the command is stopped with
  /// `KILL QUERY` when [mayKill] says so of the connection that would send
  /// it, given this one's thread id; otherwise, or when the server does not
  /// answer within [_stopGrace], this connection is closed. [more] is asked
  /// before that, for how much longer it may take after all. [numbers] and
  /// [rows] as in [execute].
  Future<IResultSet> executeWithin(
    String query,
    Object? params,
    Duration? Function() limit,
    MayKill mayKill, {
    Duration Function()? more,
    bool numbers = false,
    RowsWanted? rows,
    bool isScript = false,
  }) =>
      _atOnce(query, params,
          numbers: numbers,
          rows: rows,
          isScript: isScript,
          limit: limit,
          mayKill: mayKill,
          more: more) ??
      _serialized(() => _execute(query, params, false, null,
          limit: limit,
          mayKill: mayKill,
          more: more,
          numbers: numbers,
          rows: rows,
          isScript: isScript));

  /// Daravel: sends a command with a buffered result when nothing is to be
  /// waited for before: the connection is free, and the statement is
  /// prepared. The common case, with one future for the command. Null when
  /// it has to go through [_serialized] and [_execute], which do the same in
  /// steps and give the errors.
  ///
  /// [limit] with [mayKill] bounds it as [executeWithin], [closeAfter] with
  /// [late] as [executeClosingAfter].
  Future<IResultSet>? _atOnce(
    String query,
    Object? params, {
    required bool numbers,
    required RowsWanted? rows,
    bool isScript = false,
    Duration? Function()? limit,
    MayKill? mayKill,
    Duration Function()? more,
    Duration? closeAfter,
    Object Function()? late,
  }) {
    if (_state != _MySQLConnectionState.connectionEstablished ||
        !_connected ||
        !_queueConcurrentCalls) {
      return null;
    }
    // In a turn that several commands share, or in one of its own.
    final shares = _hasSharedTurn;
    if (_commandTail != null && !shares) {
      return null;
    }
    final inTransaction = _transactionGate != null;
    if (inTransaction &&
        (!_inOwnTransaction ||
            _transactionEndedBy != null ||
            _lockTimeout != null)) {
      return null;
    }
    if (inTransaction &&
        (_hasCallbackSentEnd ||
            ends.hasDoubt ||
            _endOfTransaction.hasMatch(query))) {
      return null;
    }

    final PreparedStmt? stmt;
    final _StmtParams? values;
    try {
      if (params == null || params is List && params.isEmpty) {
        if (_autoPreparedStmtCache.isNotEmpty &&
            (_changesSchema(query) || _mayChangeMeaning(query))) {
          return null;
        }
        stmt = null;
        values = null;
      } else if (params is List) {
        if (_setsMode(query)) {
          return null;
        }
        values = _StmtParams.of(this, params);
        stmt = _knownStmt(_StmtKey(query, values.key));
        if (stmt == null) {
          return null;
        }
        if (stmt.numOfParams != params.length) {
          return null;
        }
      } else {
        return null;
      }
      final time = limit == null ? closeAfter : limit();
      final packet =
          stmt == null ? _queryPacket(query) : _executePacket(stmt, values!);
      final reply = _BufferedReply(
        this,
        binary: stmt != null,
        numbers: numbers,
        wanted: rows,
        stmt: stmt,
        seen: inTransaction ? _seenOf(query, isScript) : null,
        query: isScript ? null : query,
        inTransaction: inTransaction,
        turn: shares ? null : _commandTail = _Turn(),
      );
      if (time != null) {
        reply.limit(time, mayKill, late, more);
      }
      _await(reply, packet);
      return reply.future;
    } catch (error, stackTrace) {
      if (inTransaction && !shares) {
        return refuse(error, stackTrace);
      }
      return Future.error(error, stackTrace);
    }
  }

  /// Daravel: whether [readTogether] may begin: nothing runs here, and no
  /// transaction is open.
  bool get isFree =>
      _state == _MySQLConnectionState.connectionEstablished &&
      _connected &&
      _commandTail == null &&
      _transactionGate == null &&
      autocommit &&
      !transactionOpen;

  /// Daravel: reads that go out in one write. The connection must be [isFree],
  /// and nobody else may use it until [ReadBatch.send] has ended.
  ReadBatch readTogether() => ReadBatch._(this);

  /// Daravel: whether three commands in one write get their answers, and in
  /// their order. The second is unknown to every server, and a proxy that
  /// reads the commands answers it itself, before it has the first answer, or
  /// closes the connection. When this is false for a wrong order, the
  /// connection can still be used. Null when the connection ended, or nothing
  /// came of it: a proxy may have closed it, or the network lost it.
  Future<bool?> answersInOrder(Duration limit) {
    final order = _OrderCheck(this);
    _timeLimit.begin(limit, order.tooLate);
    _await(
        order,
        (BytesBuilder(copy: false)
              ..add(_queryPacket('SELECT 1'))
              ..add(const [1, 0, 0, 0, 0x7f])
              ..add(_ping))
            .takeBytes());
    return order.future;
  }

  /// Daravel: how many bytes of answers have come.
  int bytesRead = 0;

  /// The packet of a COM_PING.
  static final Uint8List _ping = Uint8List.fromList(const [1, 0, 0, 0, 0x0e]);

  /// Sends [packet], a command whose answer [reply] reads.
  void _await(_Reply reply, Uint8List packet) {
    _state = _MySQLConnectionState.waitingCommandResponse;
    ++_commandSerial;
    _reply = reply;
    if (reply case final _BufferedReply command) {
      if (command.seen case final seen?) _noteSent(seen.effect);
      if (_serverLimit != null) command._begun = ReadBatch.now;
    }
    try {
      _send(packet);
    } catch (error, stackTrace) {
      // A socket closed from outside.
      reply.fail(error, stackTrace);
      _forceClose();
    }
  }

  /// Writes [packet], a command, behind the statements to be closed: in one
  /// write.
  void _send(Uint8List packet) {
    if (_deferredStmtCloseIds.isNotEmpty) {
      final closes = BytesBuilder(copy: false);
      while (_deferredStmtCloseIds.isNotEmpty) {
        closes.add(MySQLPacket(
          sequenceID: 0,
          payload: MySQLPacketCommStmtClose(
            stmtID: _deferredStmtCloseIds.removeFirst(),
          ),
          payloadLength: 0,
        ).encode());
      }
      packet = (closes..add(packet)).takeBytes();
    }
    _socket.add(packet);
  }

  static Uint8List _queryPacket(String query) => MySQLPacket(
        sequenceID: 0,
        payload: MySQLPacketCommQuery(query: query),
        payloadLength: 0,
      ).encode();

  /// Daravel: with the types of [params] each time, also when they are those
  /// of the last time. The server keeps them for each statement, but a proxy
  /// (ProxySQL) keeps them for each text: of two statements with one text it
  /// read the values of one by the types of the other.
  static Uint8List _executePacket(PreparedStmt stmt, _StmtParams params) =>
      MySQLPacketCommStmtExecute(
        stmtID: stmt._preparedPacket.stmtID,
        params: params.values,
        paramTypeCodes: params.types,
        sendTypes: true,
      ).encodePacket(0);

  /// Daravel: fails with [error] in the turn of a command that cannot be sent
  /// because of it: in a transaction it counts as that command's error.
  Future<Never> refuse(Object error, StackTrace stackTrace) =>
      _serialized(() => Error.throwWithStackTrace(error, stackTrace));

  /// Daravel: [prepare], bounded as [executeWithin].
  Future<PreparedStmt> prepareWithin(
    String query,
    Duration? Function() limit,
    MayKill mayKill, {
    Duration Function()? more,
  }) =>
      _serialized(() {
        // Before it is sent: it may throw.
        final timeout = limit();
        return _applyQueryTimeout(
            _prepareMakingRoom(query, false), timeout, mayKill, more);
      });

  /// Daravel: how long the KILL of [executeWithin], and then the reply to
  /// the command it stopped, may each take.
  static const _stopGrace = Duration(seconds: 5);

  /// Daravel: runs [query], a statement without parameters, only when
  /// [send] answers true, asked right before the command is written, with
  /// no `await` in between; false when it was not sent. The KILL of an
  /// orphaned session (#207) asks there whether it may still run.
  Future<bool> executeIf(String query, bool Function() send) =>
      _serialized(() async {
        try {
          await _execute(query, null, false, null, send: send);
          return true;
        } on _NotSent {
          return false;
        }
      });

  Future<IResultSet> _execute(
    String query,
    Object? params,
    bool iterable,
    Duration? queryTimeout, {
    bool Function()? send,
    bool numbers = false,
    Duration? Function()? limit,
    MayKill? mayKill,
    Duration Function()? more,
    RowsWanted? rows,
    bool isScript = false,
  }) async {
    if (!_connected) {
      throw MySQLClientException("Can not execute query: connection closed");
    }

    if (_state == _MySQLConnectionState.waitingCommandResponse) {
      throw MySQLClientException(
        "Can not execute query: connection is busy with another command",
      );
    }

    final plan = _buildExecutePlan(query, params);
    if (_inOwnTransaction) {
      _checkEndByCallback(query);
    }
    final seen = _seenOf(query, isScript);
    if (seen != null &&
        seen.effect != TransactionEffect.none &&
        ends.hasDoubt &&
        _tellsOpen) {
      // Whether the statement that failed has ended the transaction can only be
      // asked before this one, which may end it too.
      await _execute("DO 0", null, false, queryTimeout,
          limit: limit, mayKill: mayKill, more: more);
    }

    if (send != null && plan.usePrepared) {
      throw ArgumentError.value(query, 'query', 'executeIf sends text only');
    }

    if (plan.usePrepared) {
      // Before anything is sent: it may throw.
      final prepareTimeout = limit?.call();
      if (_setsMode(plan.query)) {
        _invalidateAutoPreparedStmts();
      }
      final preparing = _getOrCreateAutoPreparedStmt(
          plan.query, iterable, plan.positionalParams);
      final (stmt, values) = limit == null
          ? await preparing
          : await _applyQueryTimeout(preparing, prepareTimeout, mayKill, more);
      // As in PreparedStmt.execute: extra parameters were silently ignored,
      // missing ones sent a malformed packet.
      if (stmt.numOfParams != plan.positionalParams.length) {
        throw MySQLClientException(
          "Can not execute query: number of passed params != number of prepared params",
        );
      }
      final timeout = limit == null ? queryTimeout : limit();
      final futureResult = _executePreparedStmt(
          stmt, values, iterable, numbers, rows, seen, plan.query);
      return _applyQueryTimeout(
          futureResult, timeout, mayKill, more, plan.query);
    }

    query = plan.query;
    if (limit != null) {
      queryTimeout = limit();
    }

    if (_autoPreparedStmtCache.isNotEmpty &&
        (_changesSchema(query) || _mayChangeMeaning(query))) {
      _invalidateAutoPreparedStmts();
    }

    // wait for ready state
    if (_state != _MySQLConnectionState.connectionEstablished) {
      await _waitForState(_MySQLConnectionState.connectionEstablished)
          .timeout(Duration(milliseconds: _timeoutMs));
    }

    // Encoded before the connection is marked busy: a failure here must not
    // leave it "busy with another command" forever.
    final encodedPacket = _queryPacket(query);

    // Daravel (executeIf): from here to the write below nothing is awaited.
    if (send != null && !send()) {
      throw const _NotSent();
    }

    if (!iterable) {
      final single = isScript ? null : query;
      final reply = _BufferedReply(this,
          binary: false,
          numbers: numbers,
          wanted: rows,
          seen: seen,
          query: single);
      _await(reply, encodedPacket);
      return _applyQueryTimeout(
          reply.future, queryTimeout, mayKill, more, single);
    }

    if (seen != null) _noteSent(seen.effect);
    return _applyQueryTimeout(
        _stream(encodedPacket, binary: false), queryTimeout, mayKill, more);
  }

  /// Sends [packet], a command, and streams the rows of its first result.
  Future<IResultSet> _stream(Uint8List packet, {required bool binary}) {
    _state = _MySQLConnectionState.waitingCommandResponse;

    final completer = Completer<IResultSet>();

    /**
     * 0 - initial
     * 1 - columnCount decoded
     * 2 - columnDefs parsed
     * 3 - eofParsed
     * 4 - rowsParsed
     */
    int state = 0;
    ColumnsReader? columnsReader;
    ResultColumns? columns;

    void Function(List<dynamic> values)? addRow;
    StreamSink<ResultSetRow>? sink;

    // An iterable result streams the first result only: the results after
    // it (multi-statement queries, CALL) are read and discarded. They used
    // to be left unread, and the next command got them as its reply.
    var discardResults = false;
    var streamClosed = false;

    // Daravel: the first result when it has no rows and others follow, one of
    // which may be an error: told once all are there.
    EmptyResultSet? first;

    void closeStream() {
      if (sink != null && !streamClosed) {
        streamClosed = true;
        unawaited(sink!.close());
      }
    }

    void fail(Object error, [StackTrace? stackTrace]) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      } else if (sink != null && !streamClosed) {
        sink!.addError(error, stackTrace);
        closeStream();
      }
    }

    void refuse(MySQLPacketError error) {
      _markConnectionEstablished();
      fail(MySQLServerException(error.errorMessage, error.errorCode));
    }

    // Ends the command, or waits for the next result.
    void endResult(int statusFlags) {
      _noteStatus(statusFlags);
      discardResults = true;
      if (statusFlags & mysqlServerFlagMoreResultsExists != 0) {
        state = 0;
        return;
      }
      state = 4;
      _markConnectionEstablished();
      if (first case final result?) completer.complete(result);
      closeStream();
    }

    final command = ++_commandSerial;
    bool streams() =>
        command == _commandSerial &&
        _state == _MySQLConnectionState.waitingCommandResponse;
    // Backpressure while this result set streams; see
    // _pauseSocketForResultSet.
    void onPause() {
      if (streams()) {
        _pauseSocketForResultSet();
      }
    }

    // Only while this result set is still streaming: once it ended, the
    // connection may be running the next command (queued meanwhile), which
    // must not be killed.
    void onCancel() {
      if (streams()) {
        _forceClose();
      }
    }

    void begin(List<MySQLColumnDefinitionPacket> columns) {
      if (binary) {
        final result = IterablePreparedStmtResultSet._(
          columns: columns,
          zeroDateBehavior: _zeroDateBehavior,
          onPause: onPause,
          onResume: _resumeSocketForResultSet,
          onCancel: onCancel,
        );
        sink = result._sink;
        addRow = (values) => sink!
            .add(ResultSetRow._(metadata: result._metadata, values: values));
        completer.complete(result);
      } else {
        final result = IterableResultSet._(
          columns: columns,
          zeroDateBehavior: _zeroDateBehavior,
          onPause: onPause,
          onResume: _resumeSocketForResultSet,
          onCancel: onCancel,
        );
        sink = result._sink;
        addRow = (values) => sink!
            .add(ResultSetRow._(metadata: result._metadata, values: values));
        completer.complete(result);
      }
    }

    _abortCommand = fail;
    _responseCallback = (buffer, start, end) {
      try {
        if (state == 1) {
          columns = columnsReader!.add(buffer, start, end);
          if (columns != null) {
            state = 2;
          }
          return;
        }
        final data = Uint8List.sublistView(buffer, start - 4, end);
        final type = MySQLPacket.detectPacketType(data);

        switch (state) {
          case 0:
            // if packet is OK packet, there is no data
            if (type == MySQLGenericPacketType.ok) {
              final ok = MySQLPacket.decodeGenericPacket(data).payload
                  as MySQLPacketOK;
              if (!discardResults) first = EmptyResultSet(okPacket: ok);
              endResult(ok.statusFlags);
              return;
            }
            final payload = MySQLPacket.decodeColumnCountPacket(data).payload;
            if (payload is MySQLPacketError) {
              // Also the error of a later statement of a multi-statement
              // query.
              refuse(payload);
              return;
            }
            state = 1;
            columnsReader = ColumnsReader(
                null, (payload as MySQLPacketColumnCount).columnCount.toInt());
          case 2:
            final packet = MySQLPacket.decodeGenericPacket(data);
            if (packet.isEOFPacket()) {
              state = 3;
            } else if (packet.payload case final MySQLPacketError error) {
              refuse(error);
            } else {
              throw _noEndOfColumns;
            }
          case 3:
            // An ERR packet can end a result set after some rows (e.g. an
            // error raised while a row is computed). It used to be decoded as
            // a row, which threw and closed the connection.
            if (type == MySQLGenericPacketType.error) {
              refuse(MySQLPacket.decodeGenericPacket(data).payload
                  as MySQLPacketError);
              return;
            }
            if (!discardResults && sink == null) {
              begin(columns!.packets);
            }
            if (type == MySQLGenericPacketType.eof) {
              endResult((MySQLPacket.decodeGenericPacket(data).payload
                      as MySQLPacketEOF)
                  .statusFlags);
              return;
            }
            if (!discardResults) {
              addRow!(binary
                  ? readBinaryRow(
                      buffer, start, end, columns!.packets, columns!.textual)
                  : readTextRow(buffer, start, end, columns!.binary));
            }
        }
      } catch (e) {
        fail(e, StackTrace.current);
        _forceClose();
      }
    };

    _send(packet);

    return completer.future;
  }

  /// Daravel: something else than the packet that ends the definitions.
  static const _noEndOfColumns = MySQLProtocolException(
    'Unexpected packet while waiting for column-definition EOF',
  );

  /// Execute [callback] inside database transaction
  ///
  /// If MySQLClientException is thrown inside [callback] function, transaction is rolled back
  ///
  /// The transaction holds the connection: commands (and other
  /// transactions) from other callers wait until it commits or rolls back,
  /// then run in call order. Commands issued from [callback], including
  /// concurrent ones, run inside the transaction. Do not wait, inside
  /// [callback], for work started outside it that uses this connection: that
  /// work waits for the transaction, which waits for it.
  ///
  /// A `START TRANSACTION` sent with [execute] gets no such protection:
  /// other callers' commands run inside it. Use [transactional].
  ///
  /// Daravel: past [rollbackLimit] without an answer to the `ROLLBACK`, those
  /// of the commands before it included, the connection is closed instead.
  /// Likewise past [limit] without one to the `START TRANSACTION` or the
  /// `COMMIT`.
  Future<T> transactional<T>(
      FutureOr<T> Function(MySQLConnection conn) callback,
      {Duration? rollbackLimit,
      Duration? limit}) async {
    if (_inOwnTransaction ||
        (!_queueConcurrentCalls && _transactionGate != null)) {
      throw MySQLClientException("Already in transaction");
    }
    while (_transactionGate != null) {
      await _transactionGate!.future;
    }
    final gate = Completer<void>();
    _transactionGate = gate;
    try {
      _boundaryLimit = limit;
      return await runZoned(() => _runTransaction(callback, rollbackLimit),
          zoneValues: {_transactionZoneKey: gate, _ofTransaction: this});
    } finally {
      _transactionGate = null;
      gate.complete();
    }
  }

  bool get _inOwnTransaction =>
      _transactionGate != null &&
      identical(Zone.current[_transactionZoneKey], _transactionGate);

  /// Daravel: runs [commands], which use this connection one after the other,
  /// in one turn: nothing that another call sends comes between them. Inside
  /// such a turn they are part of it.
  Future<T> inOneTurn<T>(Future<T> Function() commands) => _hasSharedTurn
      ? commands()
      : _serialized(() async {
          final turn = _sharedTurn = Object();
          try {
            return await runZoned(commands,
                zoneValues: {_sharedTurnZoneKey: turn});
          } finally {
            _sharedTurn = null;
          }
        });

  bool get _hasSharedTurn =>
      _sharedTurn != null &&
      identical(Zone.current[_sharedTurnZoneKey], _sharedTurn);

  /// Runs [command] in its turn (see [_commandTail]). Outside the running
  /// transaction, waits for it first.
  ///
  /// Daravel: a command of a transaction the server has rolled back is not
  /// sent, unless [always] (it closes a prepared statement).
  Future<T> _serialized<T>(Future<T> Function() command,
      {bool always = false}) async {
    if (!_queueConcurrentCalls) return _inTransactionOf(command, always);
    if (_hasSharedTurn) return _inTransactionOf(command, always);
    // No await before the command is queued when there is no transaction:
    // the call order is the execution order.
    while (_transactionGate != null && !_inOwnTransaction) {
      await _transactionGate!.future;
    }
    final inTransaction = !always && _inOwnTransaction;
    // The callback may be DB.transaction, which knows of its levels whether
    // their body has returned, while this callback waits for them.
    final level = inTransaction ? TransactionLevel.current : null;
    final previous = _commandTail;
    final turn = _commandTail = _Turn();
    try {
      if (previous != null) {
        await previous.over;
        // Not when the server has ended the transaction: [_inTransactionOf]
        // then gives the server's error, as to every command after it.
        if (inTransaction &&
            (_transactionFailedAt != null || (level?.hasFailed ?? false)) &&
            _transactionEndedBy == null) {
          throw MySQLClientException(
              "The transaction has failed, and this statement of it, which "
              "waited for the one before, was never sent.");
        }
      }
      return await _inTransactionOf(command, always);
    } catch (error, stackTrace) {
      if (inTransaction) {
        if (!_callbackEnded && !(level?.isLeftBehind ?? false)) {
          // It may have failed within the call, a value that cannot be sent.
          // By the next event a callback that does not wait for it has
          // returned; one that waits cannot have.
          await Future<void>(() {});
        }
        _noteAfterCallback(error, stackTrace);
        if (level?.isLeftBehind ?? false) level!.failed(error, stackTrace);
      }
      rethrow;
    } finally {
      _releaseTurnWhenIdle(turn);
    }
  }

  /// Daravel: runs [command] at its turn, or, when it belongs to a
  /// transaction the server has rolled back, throws the error that ended it.
  /// Asked here, not when the command is queued: it may have waited behind
  /// the one that failed.
  Future<T> _inTransactionOf<T>(
      Future<T> Function() command, bool always) async {
    if (!_inOwnTransaction) return command();
    if (_lockTimeout case final error? when !always) {
      await _askWhetherEnded(error);
    }
    if (_transactionEndedBy case final error? when !always) throw _ended(error);
    try {
      return await command();
    } on MySQLServerException catch (error) {
      _noteErrorInTransaction(error);
      rethrow;
    }
  }

  /// Asks, before anything more of the callback or the `COMMIT` is sent,
  /// whether the server has rolled the transaction back at [error], a 1205: it
  /// does with `innodb_rollback_on_timeout`, and says so only in its next
  /// answer. A write that got that answer would be saved, whatever becomes of
  /// the rest. Only a transaction that has met a 1205 pays for this.
  ///
  /// When the question fails, its error is that of the statement that waits
  /// for it, and the next one asks again.
  Future<void> _askWhetherEnded(MySQLServerException error) async {
    final wasEnding = _isEnding;
    _isEnding = true; // No statement of the callback.
    try {
      final asked = _execute("DO 0", null, false, null);
      await switch (_boundaryLimit) {
        null => asked,
        final limit => closingAfter(
            asked, limit, () => TimeoutException('No answer to DO 0', limit)),
      };
    } finally {
      _isEnding = wasEnding;
    }
    _lockTimeout = null;
    if (transactionOpen) {
      _mayBeRolledBack = false;
      ends.answered(isOpen: true);
    } else {
      _transactionEndedBy ??= error;
    }
  }

  /// Notes that [seen], a statement of the callback, failed. The code
  /// alone does not say that the transaction is still open: `CREATE TABLE ...
  /// SELECT` and a procedure can commit, and then meet a duplicate key.
  void _noteFailed(MySQLServerException error, _Seen seen) {
    final endsNothing = seen.effect == TransactionEffect.none;
    if (error.errorCode == _duplicateKey && endsNothing) {
      _endedNothing = error;
    }
    final mayBeRolledBack = error.errorCode == _lockWaitTimeout;
    if (_endsTransaction(error.errorCode) || endsNothing && !mayBeRolledBack) {
      return; // The first is told by itself ([_transactionEndedBy]).
    }
    ends.ran(
      seen.query,
      isScript: seen.isScript,
      isOpen: null,
      hasFailed: true,
      answers: _tellsOpen ? seen.answers : null,
      mayBeRolledBack: mayBeRolledBack,
    );
  }

  void _noteErrorInTransaction(MySQLServerException error) {
    if (_endsTransaction(error.errorCode)) _transactionEndedBy ??= error;
    if (error.errorCode == _lockWaitTimeout) {
      _mayBeRolledBack = true;
      // Not open before it, it has not ended here.
      if (_tellsOpen && transactionOpen) _lockTimeout = error;
    }
    if (transactionOpen && !identical(error, _endedNothing)) {
      _failedWhileOpen = true;
    }
  }

  /// Daravel: with the code of [error], so that what retries a transaction
  /// at that code does here too.
  static MySQLServerException _ended(MySQLServerException error) =>
      MySQLServerException(
          "The transaction was rolled back by the server at an earlier error, "
          "and nothing more of it is sent: ${error.message}",
          error.errorCode);

  void _releaseTurnWhenIdle(_Turn turn) {
    if (_connected && _state == _MySQLConnectionState.waitingCommandResponse) {
      // An iterable result set is still streaming its rows.
      _waitForState(_MySQLConnectionState.connectionEstablished)
          .then((_) {}, onError: (_) {})
          .whenComplete(() => _releaseTurn(turn));
    } else {
      _releaseTurn(turn);
    }
  }

  void _releaseTurn(_Turn turn) {
    if (identical(_commandTail, turn)) {
      _commandTail = null;
    }
    turn.end();
  }

  /// Daravel: whether the callback has sent a statement that ends the
  /// transaction ([_endOfTransaction]). Whether that ended it, and no other
  /// has begun, the server says: [transactionOpen].
  bool _hasCallbackSentEnd = false;

  /// Daravel: throws when the callback has ended the transaction itself and
  /// [query], which it sends now, does not begin another. With autocommit off
  /// there always is one. A migration goes on, as after a `CREATE TABLE`: it
  /// must be recorded once it has run.
  void _checkEndByCallback(String query) {
    if (transactionOpen) {
      // It ended nothing (a text with a COMMIT in it), or another has begun.
      _hasCallbackSentEnd = false;
    }
    if (_endOfTransaction.hasMatch(query)) {
      _hasCallbackSentEnd = true;
    } else if (_hasCallbackSentEnd &&
        autocommit &&
        !_beginOfTransaction.hasMatch(query) &&
        Zone.current[#daravelMigration] == null) {
      throw const MySQLClientException(
          "The transaction was ended by a COMMIT or ROLLBACK of its own body, "
          "and this statement of it was not sent: it would have been committed "
          "at once, whatever becomes of the rest.");
    }
  }

  /// A `COMMIT` or a `ROLLBACK`, or a script with one, but no `ROLLBACK TO` a
  /// savepoint. What commits by itself, such as `CREATE TABLE`, is not meant.
  static final _endOfTransaction = RegExp(
      '(?:^|;)$_betweenWords(?:commit|rollback(?!\\s+(?:work\\s+)?to\\b))\\b',
      caseSensitive: false);
  static final _beginOfTransaction = RegExp(
      '^$_betweenWords(?:begin|start\\s+transaction)\\b',
      caseSensitive: false);

  /// One blank at a time: a `\s+` in here could split a run of them in 2^n
  /// ways, and 25 in front of an UPDATE held up the isolate for seconds.
  static const _betweenWords = r'(?:\s|/\*(?!M?!)(?:[^*]|\*(?!/))*\*/|#[^\n]*\n'
      r'|--(?:[^\S\n][^\n]*)?\n)*';

  /// Daravel: sends [sql], which begins the transaction, commits it, or asks
  /// whether it is open. A server that says nothing to it for [_boundaryLimit]
  /// is gone: the connection is closed.
  Future<void> _boundary(String sql) => switch (_boundaryLimit) {
        null => execute(sql),
        final limit => executeClosingAfter(sql, null, limit,
            () => TimeoutException('No answer to $sql', limit)),
      };

  /// The `limit` of the [transactional] that runs.
  Duration? _boundaryLimit;

  Future<T> _runTransaction<T>(
      FutureOr<T> Function(MySQLConnection conn) callback,
      Duration? rollbackLimit) async {
    _hasCallbackSentEnd = false;
    // A failing START or ROLLBACK leaves no transaction state behind.
    _transactionEndedBy = _endedNothing = _lockTimeout = null;
    _callbackEnded = false;
    _transactionFailedAt = null;
    _isEnding = true; // Not of the callback yet.
    await _boundary("START TRANSACTION");
    _isEnding = _hasEndedEarly = _isInDoubt = _mayBeRolledBack = false;
    _hasSentCommit = false;
    _isProvable = true;
    _tellsOpen = transactionOpen;
    ends.begin();

    try {
      final result = await callback(this);
      // Daravel: success has everything, so what the callback left behind
      // must end well first.
      _callbackEnded = true;
      while (_commandTail != null) {
        await _commandTail!.over;
      }
      if (_transactionFailedAt case (final error, final stackTrace)?) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      // Daravel: throws when the server has rolled back, though the callback
      // caught that error.
      final wasConnected = _connected;
      _isEnding = true;
      try {
        await _boundary("COMMIT");
      } on MySQLServerException {
        rethrow;
      } catch (error, stackTrace) {
        // Daravel: it was sent, and no answer came.
        if (!wasConnected || _connected) rethrow;
        Error.throwWithStackTrace(unknownCommit(error), stackTrace);
      }
      return result;
    } catch (e, stackTrace) {
      _callbackEnded = true;
      _noteAfterCallback(e, stackTrace);
      try {
        // Daravel: sent also when the server has rolled back, and only it:
        // statements of the callback may still wait for their turn.
        final rollback = _serialized(() {
          _isEnding = true;
          return _execute("ROLLBACK", null, false, null);
        }, always: true);
        await (rollbackLimit == null
            ? rollback
            : rollback.timeout(rollbackLimit));
      } catch (_) {
        // The transaction could not be rolled back (connection busy, broken
        // or silent): close it, so the open transaction cannot leak into the
        // next user of this connection. The original error is kept.
        _forceClose();
      }
      Error.throwWithStackTrace(e, stackTrace);
    }
  }

  String _substitureParams(String query, Map<String, Object?> params) {
    final tokens = _findBindableNamedParams(query);

    if (tokens.isEmpty) {
      return query;
    }

    final buffer = StringBuffer();
    var lastIndex = 0;
    for (final token in tokens) {
      if (!params.containsKey(token.name)) {
        throw MySQLClientException(
            "There is no parameter with name: ${token.name}");
      }
      final value = params[token.name];
      final String sql;
      if (value == null) {
        sql = "NULL";
      } else if (value is String) {
        sql = "'${_escapeString(value)}'";
      } else if (value is num) {
        sql = value.toString();
      } else if (value is bool) {
        sql = value ? "TRUE" : "FALSE";
      } else {
        sql = "'${_escapeString(value.toString())}'";
      }
      buffer
        ..write(query.substring(lastIndex, token.start))
        ..write(sql);
      lastIndex = token.end;
    }
    buffer.write(query.substring(lastIndex));
    return buffer.toString();
  }

  /// `:name` placeholders outside string literals ('...', "..."),
  /// identifiers (`...`) and comments (-- , #, /* */). Counting quotes before
  /// the match broke on `\'` escapes and ignored comments and backticks.
  static List<_NamedParamToken> _findBindableNamedParams(String query) {
    final tokens = <_NamedParamToken>[];
    final length = query.length;
    bool isWord(int c) =>
        (c >= 0x30 && c <= 0x39) ||
        (c >= 0x41 && c <= 0x5a) ||
        (c >= 0x61 && c <= 0x7a) ||
        c == 0x5f;
    var i = 0;
    while (i < length) {
      final c = query.codeUnitAt(i);
      if (c == 0x27 || c == 0x22 || c == 0x60) {
        // '...', "..." (backslash and doubled-quote escapes), `...`.
        i++;
        while (i < length) {
          final d = query.codeUnitAt(i);
          if (d == 0x5c && c != 0x60 && i + 1 < length) {
            i += 2;
            continue;
          }
          if (d == c) {
            if (i + 1 < length && query.codeUnitAt(i + 1) == c) {
              i += 2;
              continue;
            }
            break;
          }
          i++;
        }
        i++;
        continue;
      }
      final isDashComment = c == 0x2d &&
          i + 1 < length &&
          query.codeUnitAt(i + 1) == 0x2d &&
          (i + 2 >= length || query.codeUnitAt(i + 2) <= 0x20);
      if (c == 0x23 || isDashComment) {
        while (i < length && query.codeUnitAt(i) != 0x0a) {
          i++;
        }
        continue;
      }
      if (c == 0x2f && i + 1 < length && query.codeUnitAt(i + 1) == 0x2a) {
        final close = query.indexOf('*/', i + 2);
        i = close < 0 ? length : close + 2;
        continue;
      }
      if (c == 0x3a &&
          i + 1 < length &&
          isWord(query.codeUnitAt(i + 1)) &&
          (i == 0 || query.codeUnitAt(i - 1) != 0x3a)) {
        var end = i + 1;
        while (end < length && isWord(query.codeUnitAt(end))) {
          end++;
        }
        tokens.add(_NamedParamToken(i, end, query.substring(i + 1, end)));
        i = end;
        continue;
      }
      i++;
    }
    return tokens;
  }

  _ExecutePlan _buildExecutePlan(String query, Object? params) {
    if (params == null) {
      return _ExecutePlan.text(query);
    }

    if (params is Map) {
      if (params.keys.any((key) => key is! String)) {
        throw MySQLClientException(
          "Unsupported params key type in ${params.runtimeType}. Use Map<String, Object?> "
          "for named params.",
        );
      }
      final mapParams = params.cast<String, Object?>();

      if (mapParams.isEmpty) {
        return _ExecutePlan.text(query);
      }

      final conversion = _convertNamedParamsToPositional(query);

      if (conversion.paramNames.isEmpty) {
        final substitutedQuery = _substitureParams(query, mapParams);
        return _ExecutePlan.text(substitutedQuery);
      }

      final positional = conversion.paramNames.map<dynamic>((name) {
        if (!mapParams.containsKey(name)) {
          throw MySQLClientException("There is no parameter with name: $name");
        }

        return mapParams[name];
      }).toList();

      return _ExecutePlan.prepared(conversion.query, positional);
    }

    if (params is List) {
      if (params.isEmpty) {
        return _ExecutePlan.text(query);
      }

      return _ExecutePlan.prepared(
        query,
        List<dynamic>.from(params),
      );
    }

    throw MySQLClientException(
      "Unsupported params type: ${params.runtimeType}. Use Map<String, Object?> "
      "for named params or List for positional params.",
    );
  }

  _NamedParamConversionResult _convertNamedParamsToPositional(String query) {
    final matches = _findBindableNamedParams(query);

    if (matches.isEmpty) {
      return _NamedParamConversionResult(query, const <String>[]);
    }

    final buffer = StringBuffer();
    final names = <String>[];
    int lastIndex = 0;

    for (final match in matches) {
      buffer.write(query.substring(lastIndex, match.start));
      buffer.write('?');
      names.add(match.name);
      lastIndex = match.end;
    }

    buffer.write(query.substring(lastIndex));

    return _NamedParamConversionResult(buffer.toString(), names);
  }

  /// [params] are part of the key: MySQL 8.0.22+ derives the type of a
  /// parameter when the statement is prepared (or reprepared after a DDL)
  /// and converts later values to it. `select ? as v` prepared for an int
  /// returned 0 for 'a', and an insert prepared while a column was temporal
  /// rejected utf8mb4 text once the column became varchar (error 3988).
  ///
  /// Daravel: with the parameters as they are sent.
  Future<(PreparedStmt, _StmtParams)> _getOrCreateAutoPreparedStmt(
    String query,
    bool iterable,
    List<dynamic> params,
  ) async {
    final values = _StmtParams.of(this, params);
    final key = _StmtKey(query, values.key, iterable: iterable);
    if (_knownStmt(key) case final known?) {
      return (known, values);
    }

    _autoPreparedCacheMisses++;
    final stmt = await _prepareMakingRoom(query, iterable);
    _autoPreparedStmtCache[key] = stmt.._used = ++_stmtUses;

    if (_autoPreparedStmtCache.length > _autoPreparedStmtCacheCapacity) {
      final oldestStmt = _autoPreparedStmtCache.remove(_longestUnused());
      if (oldestStmt != null) {
        _autoPreparedCacheEvictions++;
        _deferPreparedStmtClose(oldestStmt._preparedPacket.stmtID);
      }
    }

    return (stmt, values);
  }

  /// Daravel: the key of the auto-prepared statement not used for longest.
  ///
  /// A look through all of them finds the next [_unusedPerLook] as well. Each
  /// goes in its turn unless it was used since, which its number tells: every
  /// other statement has a higher number than they had, so the first that
  /// still has its own is the lowest of all.
  _StmtKey _longestUnused() {
    while (true) {
      while (_unused.isNotEmpty) {
        final (key, used) = _unused.removeFirst();
        if (_autoPreparedStmtCache[key]?._used == used) {
          return key;
        }
      }
      _autoPreparedCacheLooks++;
      final lowest = <(_StmtKey, int)>[];
      _autoPreparedStmtCache.forEach((key, stmt) {
        final used = stmt._used;
        if (lowest.length == _unusedPerLook) {
          if (used > lowest.last.$2) {
            return;
          }
          lowest.removeLast();
        }
        var at = lowest.length;
        while (at > 0 && lowest[at - 1].$2 > used) {
          at--;
        }
        lowest.insert(at, (key, used));
      });
      _unused.addAll(lowest);
    }
  }

  /// Daravel: the auto-prepared statement of [key], which becomes the most
  /// recently used; null as well when it is to be prepared again for its age
  /// ([PreparedStmt._isOld]), as of [at], or now.
  PreparedStmt? _knownStmt(_StmtKey key, {int? at}) {
    final known = _autoPreparedStmtCache[key];
    if (known == null) {
      return null;
    }
    if (known._isOld(at ?? ReadBatch.now)) {
      _autoPreparedStmtCache.remove(key);
      _deferPreparedStmtClose(known._preparedPacket.stmtID);
      return null;
    }
    _autoPreparedCacheHits++;
    known._used = ++_stmtUses;
    return known;
  }

  /// A statement that changes the schema: the auto-prepared statements may
  /// refer to tables whose columns changed, and MySQL keeps the parameter
  /// types derived when they were prepared. They are closed and prepared
  /// again on their next use.
  static final _schemaChange = RegExp(
      r'^\s*(create|alter|drop|rename|truncate)\b',
      caseSensitive: false);

  /// Daravel: [_schemaChange], asked only of a text that can begin so.
  static bool _changesSchema(String query) =>
      query.isNotEmpty &&
      switch (query.codeUnitAt(0) | 0x20) {
        0x73 || 0x69 || 0x75 || 0x77 => false, // select, show, insert, ...
        _ => _schemaChange.hasMatch(query),
      };

  /// `USE` as a word that is not part of an index hint, and MariaDB's
  /// `EXECUTE`, whose text was given before; or `sql_mode`.
  static final _otherMeaning = RegExp(
      r'(?<![a-z_$])(?:use(?!\s+(?:index|key)\b)|execute|sql_mode)'
      r'(?![a-z0-9_$])',
      caseSensitive: false);

  /// Daravel: whether [query], a text that is sent as it is, may change what
  /// a prepared statement means.
  ///
  /// It belongs to the database it was prepared in: the server keeps reading
  /// that one's tables, so after `USE` each is prepared again. And the server
  /// reads its text by the `sql_mode` of that moment (`PIPES_AS_CONCAT`,
  /// `ANSI_QUOTES`). Either word in a string or a comment counts too: that
  /// costs a prepare, no more.
  ///
  /// The usual statements hold a `USE` only behind a `;`, so the others are
  /// the only ones read by the expression without one.
  static bool _mayChangeMeaning(String query) {
    if (query.length < 4) {
      return false;
    }
    final second = query.codeUnitAt(1) | 0x20;
    final alone = switch (query.codeUnitAt(0) | 0x20) {
      0x73 => second != 0x65 || query.codeUnitAt(2) | 0x20 != 0x74, // not set
      0x75 => second != 0x73, // update, not use
      0x69 || 0x77 || 0x64 => true, // insert, with, delete
      _ => false,
    };
    return (!alone || query.contains(';')) && _otherMeaning.hasMatch(query);
  }

  static final _mode = RegExp(r'\bsql_mode\b', caseSensitive: false);

  /// Daravel: whether [query], which is sent with values, may set the
  /// `sql_mode` (see [_mayChangeMeaning]). Asked of every such statement: the
  /// usual ones are out after one letter, a `SELECT` after three.
  static bool _setsMode(String query) {
    var at = 0;
    while (at < query.length && query.codeUnitAt(at) <= 0x20) {
      at++;
    }
    if (at + 3 > query.length) {
      return false;
    }
    return switch (query.codeUnitAt(at) | 0x20) {
      0x73 => query.codeUnitAt(at + 1) | 0x20 == 0x65 &&
          query.codeUnitAt(at + 2) | 0x20 == 0x74 &&
          _mode.hasMatch(query),
      // Behind a comment.
      0x2f || 0x2d || 0x23 => _mode.hasMatch(query),
      _ => false,
    };
  }

  void _invalidateAutoPreparedStmts() {
    for (final stmt in _autoPreparedStmtCache.values) {
      _deferPreparedStmtClose(stmt._preparedPacket.stmtID);
    }
    _autoPreparedStmtCache.clear();
    _unused.clear();
  }

  void _deferPreparedStmtClose(int stmtId) {
    _deferredStmtCloseIds.addLast(stmtId);
  }

  /// Daravel: the time limit of the running command, on one timer.
  late final TimeLimit _timeLimit = TimeLimit(
    decrypting: () =>
        _secure ? const Duration(milliseconds: 20) : Duration.zero,
    settling: () =>
        _reply is _LimitCheck ? _LimitCheck._patience : Duration.zero,
  );

  Future<T> _applyQueryTimeout<T>(
    Future<T> future,
    Duration? queryTimeout, [
    MayKill? mayKill,
    Duration Function()? more,
    String? query,
  ]) {
    if (queryTimeout == null) return future;
    var given = queryTimeout;
    return _limited(
      future,
      queryTimeout,
      () => _stopCommand(future, given, mayKill, query),
      more == null
          ? null
          : () {
              final longer = more();
              given += longer;
              return longer;
            },
    );
  }

  /// [running], or what [stop] throws once [limit] has passed.
  Future<T> _limited<T>(
    Future<T> running,
    Duration limit,
    Future<T> Function() stop, [
    Duration Function()? more,
  ]) {
    final result = Completer<T>();
    var late = false;
    void passed() {
      late = true;
      stop().then<void>(result.complete, onError: result.completeError);
    }

    _timeLimit.begin(limit, passed, more);
    running.then<void>((value) {
      if (!late) {
        _timeLimit.end(passed);
        result.complete(value);
      }
    }, onError: (Object error, StackTrace stackTrace) {
      if (!late) {
        _timeLimit.end(passed);
        result.completeError(error, stackTrace);
      }
    });
    return result.future;
  }

  /// Daravel: [running], what a command of this connection gives. Once
  /// [limit] has passed since this call, the socket is closed instead, and
  /// the future fails with what [late] gives.
  ///
  /// With [waits] it is behind other commands, whose limits come and go on
  /// [_timeLimit] before it is sent.
  Future<T> closingAfter<T>(
    Future<T> running,
    Duration limit,
    Object Function() late, {
    bool waits = false,
  }) {
    Future<Never> stop() async {
      _socket.destroy();
      throw late();
    }

    return waits || _timeLimit.isRunning
        // Behind another command, whose time counts first.
        ? running.timeout(limit, onTimeout: stop)
        : _limited(running, limit, stop);
  }

  /// Ends the running command, whose answer is [future], past its time.
  ///
  /// Daravel: gives its result when the server has confirmed it after all, a
  /// write for one: that is done. Not rows, which can be those of a statement
  /// that was stopped (`SELECT SLEEP(5)`), nor what a MariaDB says of one that
  /// has found nothing ([_mayBeCut]; [query] is null when it is not known).
  Future<T> _stopCommand<T>(
    Future<T> future,
    Duration queryTimeout,
    MayKill? mayKill,
    String? query,
  ) async {
    // Daravel: the server may still answer with the error that ends the
    // transaction. The caller gets the timeout then, and
    // [_inTransactionOf] does not see that error.
    T? confirmed;
    var isUnanswered = false;
    final answered = future.then<void>((value) {
      if (value is IResultSet && _hasNoRows(value)) {
        if (!isMariaDb ||
            query == null ||
            !_mayBeCut(query, value, isHit: false)) {
          confirmed = value;
        }
      } else {
        // It has not said that it stopped it: an `INSERT … RETURNING` is done.
        isUnanswered = true;
      }
    }, onError: (Object error) {
      if (transactionOpen) _failedWhileOpen = true;
      if (error is MySQLServerException && _inOwnTransaction) {
        _noteErrorInTransaction(error);
      }
    });
    // The statement kept running on the server and the connection stayed
    // "busy" until it finished. Interrupt it and wait for its reply, so the
    // connection is ready for the next command when the error is thrown.
    try {
      if (mayKill == null) {
        if (await _killRunningQuery() == _Kill.unknown) {
          throw MySQLClientException("Nobody knows whether it was stopped");
        }
      } else if (await _killRunningQuery(mayKill).timeout(_stopGrace) !=
          _Kill.done) {
        throw MySQLClientException("Query not stopped");
      }
      await _waitForState(_MySQLConnectionState.connectionEstablished)
          .timeout(const Duration(seconds: 5));
      // Before the next command's turn.
      await answered.timeout(_stopGrace);
    } catch (_) {
      isUnanswered = true;
      _forceClose();
      // Given now, if it was there and the server was asked about it.
      await answered.timeout(_stopGrace, onTimeout: () {});
    }
    if (confirmed case final result?) {
      return result;
    }
    throw MySQLTimeoutException(
      "Query timed out after $queryTimeout",
      isUnanswered: isUnanswered,
    );
  }

  /// Daravel: whether [result], the answer to [query], can be that of one that
  /// a MariaDB has stopped ([isMariaDb]): it says that nothing was found. An
  /// `INSERT … SELECT` always had its error when measured.
  ///
  /// [isHit] says that the server's limit has hit it, which it also does at the
  /// very end of one that has done its work. Then what a `SELECT` gave is not
  /// believed either, and what a `CALL` says never tells anything.
  static bool _mayBeCut(String query, IResultSet result,
      {required bool isHit}) {
    final hasRows = result.cols.isNotEmpty;
    return switch (_firstWord.firstMatch(query)?[1]!.toLowerCase()) {
      'call' => isHit,
      'insert' || 'replace' when !isHit => false,
      // The rows of RETURNING show what was changed.
      'insert' ||
      'replace' ||
      'update' ||
      'delete' when hasRows =>
        _valuesOf(result).isEmpty,
      'insert' ||
      'replace' ||
      'update' ||
      'delete' ||
      'select' ||
      'with' when !hasRows =>
        result.affectedRows == BigInt.zero,
      _ => hasRows && (isHit || _saysNothing(result)),
    };
  }

  static Iterable<Iterable<Object?>> _valuesOf(IResultSet result) =>
      result.collected?.values ?? result.rows.map((row) => row.values);

  /// Whether there are no rows, or one of zeros and NULLs, as a count and a
  /// sum of nothing give.
  static bool _saysNothing(IResultSet result) {
    final rows = _valuesOf(result).take(2).toList();
    return rows.isEmpty ||
        rows.length == 1 &&
            rows.single.every((value) =>
                value == null ||
                value == 0 ||
                value is String && (value.isEmpty || num.tryParse(value) == 0));
  }

  static final RegExp _firstWord =
      RegExp('^$_betweenWords([a-z]+)', caseSensitive: false);

  /// Daravel: whether [result], and with a script each one after it, is an OK.
  static bool _hasNoRows(IResultSet result) {
    for (IResultSet? each = result; each != null; each = each.next) {
      if (each.cols.isNotEmpty) {
        return false;
      }
    }
    return true;
  }

  /// `KILL QUERY <thread id>` through a short-lived second connection (the
  /// MySQL protocol has no in-band cancel). Errors are ignored.
  ///
  /// Daravel: with [_Kill.unknown], and after a timeout of this future, it may
  /// still stop something, so the connection must be closed then. The second
  /// connection is closed [_stopGrace] after it was opened, whatever the server
  /// has not answered by then: else each statement past its time would leave
  /// one behind.
  ///
  /// [onSend] is called when it goes out.
  Future<_Kill> _killRunningQuery(
      [MayKill? mayKill, void Function()? onSend]) async {
    if (_serverConnectionId == 0) return _Kill.none;
    MySQLConnection? killer;
    Timer? limit;
    var isSent = false;
    try {
      // The host as given, not the resolved address: the certificate names
      // the host.
      killer = await MySQLConnection.createConnection(
        host: _host,
        port: _port,
        userName: _username,
        password: _password,
        secure: _secure,
        collation: _collation,
        securityContext: _securityContext,
        onBadCertificate: _onBadCertificate,
        verifyServerCertificate: _verifyServerCertificate,
        allowPublicKeyRetrieval: _allowPublicKeyRetrieval,
        serverPublicKey: _serverPublicKey,
        socketTimeout: _socketTimeout,
      );
      final socket = killer.getSocket;
      limit = Timer(_stopGrace, () => socket().destroy());
      await killer.connect();
      if (mayKill != null && !await mayKill(killer, _serverConnectionId)) {
        return _Kill.none;
      }
      isSent = true;
      onSend?.call();
      await killer.execute('KILL QUERY $_serverConnectionId');
      return _Kill.done;
    } catch (error) {
      // Best effort: the caller still gets the timeout.
      return isSent && error is! MySQLServerException
          ? _Kill.unknown
          : _Kill.none;
    } finally {
      try {
        await killer?.close();
      } catch (_) {}
      limit?.cancel();
    }
  }

  /// Prepares given [query]
  ///
  /// Returns [PreparedStmt] which can be used to execute prepared statement multiple times with different parameters
  /// See [PreparedStmt.execute]
  /// You shoud call [PreparedStmt.deallocate] when you don't need prepared statement anymore to prevent memory leaks
  ///
  /// Pass [iterable] true if you want to iterable result set. See [execute] for details
  Future<PreparedStmt> prepare(String query, [bool iterable = false]) =>
      _serialized(() => _prepareMakingRoom(query, iterable));

  /// `ER_MAX_PREPARED_STMT_COUNT_REACHED` (MySQL and MariaDB): the server
  /// holds `max_prepared_stmt_count` statements, over all its connections,
  /// and refuses to prepare another.
  static const int _maxPreparedStmtCountReached = 1461;

  /// [_prepare], and when the server refuses it with
  /// [_maxPreparedStmtCountReached] while this connection keeps
  /// auto-prepared statements: closes the least recently used half of them
  /// (rounded up) and prepares once more. The closes are sent before the
  /// second prepare. A second refusal is thrown.
  Future<PreparedStmt> _prepareMakingRoom(String query, bool iterable) async {
    try {
      return await _prepare(query, iterable);
    } on MySQLServerException catch (error) {
      if (error.errorCode != _maxPreparedStmtCountReached ||
          _autoPreparedStmtCache.isEmpty) {
        rethrow;
      }
      final kept = _autoPreparedStmtCache.entries.toList(growable: false)
        ..sort((a, b) => a.value._used.compareTo(b.value._used));
      for (final MapEntry(:key) in kept.take((kept.length + 1) ~/ 2)) {
        final stmt = _autoPreparedStmtCache.remove(key)!;
        _autoPreparedCacheEvictions++;
        _deferPreparedStmtClose(stmt._preparedPacket.stmtID);
      }
      _unused.clear();
      return _prepare(query, iterable);
    }
  }

  Future<PreparedStmt> _prepare(String query, bool iterable) async {
    if (!_connected) {
      throw MySQLClientException("Can not prepare stmt: connection closed");
    }

    if (_state == _MySQLConnectionState.waitingCommandResponse) {
      throw MySQLClientException(
        "Can not prepare stmt: connection is busy with another command",
      );
    }

    // wait for ready state
    if (_state != _MySQLConnectionState.connectionEstablished) {
      await _waitForState(_MySQLConnectionState.connectionEstablished)
          .timeout(Duration(milliseconds: _timeoutMs));
    }

    _state = _MySQLConnectionState.waitingCommandResponse;

    final payload = MySQLPacketCommStmtPrepare(query: query);
    _preparesSent++;

    final packet = MySQLPacket(
      sequenceID: 0,
      payload: payload,
      payloadLength: 0,
    );

    final completer = Completer<PreparedStmt>();

    /**
     * 0 - initial
     * 1 - first packet decoded
     * 2 - eof decoded
     */
    int state = 0;
    int numOfEofPacketsParsed = 0;
    int defsInCurrentBlock = 0;
    MySQLPacketStmtPrepareOK? preparedPacket;

    ++_commandSerial;
    _abortCommand = (Object error, [StackTrace? stackTrace]) {
      if (!completer.isCompleted) completer.completeError(error, stackTrace);
    };
    _responseCallback = (buffer, start, end) {
      try {
        final data = Uint8List.sublistView(buffer, start - 4, end);
        MySQLPacket? packet;

        switch (state) {
          case 0:
            packet = MySQLPacket.decodeCommPrepareStmtResponsePacket(data);
            state = 1;
            break;
          default:
            packet = null;
            final expectedDefs =
                (preparedPacket!.numOfParams > 0 && numOfEofPacketsParsed == 0)
                    ? preparedPacket!.numOfParams
                    : preparedPacket!.numOfCols;

            final packetType = MySQLPacket.detectPacketType(data);
            if (packetType == MySQLGenericPacketType.error) {
              final errorPacket = MySQLPacket.decodeGenericPacket(data);
              final error = errorPacket.payload as MySQLPacketError;
              _markConnectionEstablished();
              completer.completeError(
                MySQLServerException(error.errorMessage, error.errorCode),
              );
              return;
            }

            if (packetType == MySQLGenericPacketType.eof) {
              MySQLPacket.decodeGenericPacket(data);
              if (defsInCurrentBlock != expectedDefs) {
                throw const MySQLProtocolException(
                  'Unexpected EOF before all COM_STMT_PREPARE definitions arrived',
                );
              }
              defsInCurrentBlock = 0;
              numOfEofPacketsParsed++;

              var done = false;

              if (preparedPacket!.numOfCols > 0 &&
                  preparedPacket!.numOfParams > 0) {
                // there should be two EOF packets in this case
                if (numOfEofPacketsParsed == 2) {
                  done = true;
                }
              } else {
                // there should be only one EOF packet otherwise
                done = true;
              }

              if (done) {
                state = 2;

                completer.complete(PreparedStmt._(
                  preparedPacket: preparedPacket!,
                  connection: this,
                  iterable: iterable,
                ));

                _markConnectionEstablished();

                return;
              }
            } else {
              if (defsInCurrentBlock >= expectedDefs) {
                throw const MySQLProtocolException(
                  'Missing EOF after COM_STMT_PREPARE definition packets',
                );
              }
              MySQLPacket.decodeColumnDefPacket(data);
              defsInCurrentBlock++;
            }

            break;
        }

        if (packet != null) {
          final payload = packet.payload;

          if (payload is MySQLPacketStmtPrepareOK) {
            preparedPacket = payload;
            if (payload.numOfCols == 0 && payload.numOfParams == 0) {
              // No definitions and no EOF follow (DDL, INSERT without
              // placeholders, ...): prepare() used to wait forever for them.
              state = 2;
              _markConnectionEstablished();
              completer.complete(PreparedStmt._(
                preparedPacket: payload,
                connection: this,
                iterable: iterable,
              ));
              return;
            }
          } else if (payload is MySQLPacketError) {
            completer.completeError(
              MySQLServerException(payload.errorMessage, payload.errorCode),
            );
            _markConnectionEstablished();
            return;
          } else {
            completer.completeError(
              MySQLClientException(
                "Unexpected payload received in response to COMM_STMT_PREPARE request",
              ),
              StackTrace.current,
            );
            _forceClose();
            return;
          }
        }
      } catch (e) {
        completer.completeError(e, StackTrace.current);
        _forceClose();
      }
    };

    _send(packet.encode());

    return completer.future;
  }

  Future<IResultSet> _executePreparedStmt(
    PreparedStmt stmt,
    _StmtParams params,
    bool iterable, [
    bool numbers = false,
    RowsWanted? rows,
    _Seen? seen,
    String? query,
  ]) async {
    if (!_connected) {
      throw MySQLClientException(
          "Can not execute prepared stmt: connection closed");
    }

    if (_state == _MySQLConnectionState.waitingCommandResponse) {
      throw MySQLClientException(
        "Can not execute prepared stmt: connection is busy with another command",
      );
    }

    // wait for ready state
    if (_state != _MySQLConnectionState.connectionEstablished) {
      await _waitForState(_MySQLConnectionState.connectionEstablished)
          .timeout(Duration(milliseconds: _timeoutMs));
    }

    // Everything that can fail on the client side happens before the
    // connection is marked busy (an unsupported parameter used to leave it
    // "busy with another command" forever).
    final packet = _executePacket(stmt, params);
    if (iterable) {
      if (seen != null) _noteSent(seen.effect);
      return _stream(packet, binary: true);
    }
    final reply = _BufferedReply(this,
        binary: true,
        numbers: numbers,
        wanted: rows,
        stmt: stmt,
        seen: seen,
        query: query);
    _await(reply, packet);
    return reply.future;
  }

  /// Parameter values with no native MySQL binary type: maps, lists and sets
  /// become JSON text (for JSON columns), BigInt its decimal text. Daravel:
  /// not one that a BIGINT holds, signed or not, since a BIT takes a text for
  /// bytes: it is an int, or from 2^63 to 2^64 - 1 stays what it is.
  static Object? _normalizeParam(Object? value) {
    if (value == null || value is String || value is num) return value;
    if (value is Uint8List) return value;
    if (value is Map || value is List || value is Set) {
      try {
        return jsonEncode(value is Set ? value.toList() : value);
      } on JsonUnsupportedObjectError catch (e) {
        throw MySQLClientException(
          'Unsupported parameter value for JSON encoding: '
          '${e.unsupportedObject.runtimeType}',
        );
      }
    }
    if (value is BigInt) {
      if (value.isValidInt) return value.toInt();
      if (value.isNegative || value.bitLength != 64) return value.toString();
    }
    return value;
  }

  // adicionei esta função para determinar os tipos
  /// Função para determinar o tipo MySQL correspondente a [param].
  MySQLColumnType? _determineParamType(dynamic param) {
    if (param == null) {
      return MySQLColumnType.nullType;
    } else if (param is int) {
      // Seleciona o tipo inteiro apropriado com base no valor.
      if (param >= -128 && param <= 127) {
        return MySQLColumnType.tinyType;
      } else if (param >= -32768 && param <= 32767) {
        return MySQLColumnType.shortType;
      } else if (param >= -2147483648 && param <= 2147483647) {
        return MySQLColumnType.longType;
      } else {
        return MySQLColumnType.longLongType;
      }
    } else if (param is double) {
      return MySQLColumnType.doubleType;
    } else if (param is String) {
      // Poderia haver lógica adicional para diferenciar entre varStringType e stringType

      return MySQLColumnType.varStringType;
    } else if (param is DateTime) {
      return MySQLColumnType.dateTimeType;
    } else if (param is bool) {
      // Valores booleanos geralmente são representados como TINYINT(1)

      return MySQLColumnType.tinyType;
    } else if (param is Uint8List) {
      // Escolhe o tipo BLOB com base no tamanho dos dados
      final len = param.length;
      if (len <= 255) {
        return MySQLColumnType.tinyBlobType;
      } else if (len <= 65535) {
        return MySQLColumnType.blobType;
      } else if (len <= 16777215) {
        return MySQLColumnType.mediumBlobType;
      } else {
        return MySQLColumnType.longBlobType;
      }
    } else {
      throw MySQLClientException(
        "Unsupported parameter type: ${param.runtimeType}",
      );
    }
  }

  Future<void> _deallocatePreparedStmt(PreparedStmt stmt) async {
    if (!_connected) {
      throw MySQLClientException("Can not execute query: connection closed");
    }

    if (_state == _MySQLConnectionState.waitingCommandResponse) {
      throw MySQLClientException(
        "Can not deallocate prepared stmt: connection is busy with another command",
      );
    }

    // wait for ready state
    if (_state != _MySQLConnectionState.connectionEstablished) {
      await _waitForState(_MySQLConnectionState.connectionEstablished)
          .timeout(Duration(milliseconds: _timeoutMs));
    }

    final payload = MySQLPacketCommStmtClose(
      stmtID: stmt._preparedPacket.stmtID,
    );

    final packet = MySQLPacket(
      sequenceID: 0,
      payload: payload,
      payloadLength: 0,
    );

    _send(packet.encode());
  }

  String _escapeString(String value) {
    value = value.replaceAll(r"\", r'\\');
    value = value.replaceAll(r"'", r"''");
    return value;
  }

  /// Close this connection gracefully
  ///
  /// Before [connect] has finished, closes the socket: a [connect] under
  /// way, even in a TLS handshake or a statement the server never answers,
  /// fails with `Connection closed`.
  ///
  /// This is an error to use this connection after connection has been closed
  Future<void> close() async {
    final packet = MySQLPacket(
      sequenceID: 0,
      payload: MySQLPacketCommQuit(),
      payloadLength: 0,
    );

    if (_state == _MySQLConnectionState.closed) {
      // Already closed by the driver (cancelled stream, broken connection).
      return;
    }

    if (_state == _MySQLConnectionState.fresh || _connectRunning) {
      // Not connected yet, or busy with the charset statement: no QUIT to
      // send. During the TLS upgrade _socket is the plain adapter, whose
      // destroy() ends the handshake.
      _forceClose();
      return;
    }

    if (!_connected &&
        (_state == _MySQLConnectionState.connectionEstablished ||
            _state == _MySQLConnectionState.waitingCommandResponse)) {
      // The server already closed the socket (KILL, restart, network). There
      // is nothing to send; flushing the destroyed socket never completed,
      // so close() used to hang (or threw, when it happened mid-command).
      _forceClose();
      return;
    }

    if (_state != _MySQLConnectionState.connectionEstablished) {
      throw MySQLClientException(
        "Can not close connection. Connection state is not in connectionEstablished state",
      );
    }

    _socket.add(packet.encode());
    _state = _MySQLConnectionState.quitCommandSend;

    await _closeSocketAndCallHandlers();
  }

  Future<void> _closeSocketAndCallHandlers() async {
    if (_socketSubscription != null) {
      await _socketSubscription!.cancel();
    }

    await _socket.flush();
    await _socket.close();
    _socket.destroy();

    _pendingPacketBytes = null;
    _pendingChunks = null;
    _pendingPacketLength = 0;
    _largePacket = null;

    _connected = false;
    _timeLimit.stop();
    _state = _MySQLConnectionState.closed;

    for (var element in _onCloseCallbacks) {
      element();
    }

    _onCloseCallbacks.clear();
    _responseCallback = null;
    _lastError = null;
    _autoPreparedStmtCache.clear();
    _deferredStmtCloseIds.clear();
  }

  void _forceClose() {
    if (_socketSubscription != null) {
      _socketSubscription!.cancel();
    }

    _socket.destroy();
    _pendingPacketBytes = null;
    _pendingChunks = null;
    _pendingPacketLength = 0;
    _largePacket = null;

    _connected = false;
    _timeLimit.stop();
    _state = _MySQLConnectionState.closed;
    _failConnectionEstablishedWaiters(
      _lastError ?? MySQLClientException("Connection closed"),
    );
    _abortPendingCommand(
        _lastError ?? MySQLClientException("Connection closed"));

    for (var element in _onCloseCallbacks) {
      element();
    }

    _onCloseCallbacks.clear();
    _responseCallback = null;
    _lastError = null;
    _autoPreparedStmtCache.clear();
    _deferredStmtCloseIds.clear();
  }

  Future<void> _waitForState(_MySQLConnectionState state) async {
    if (_state == state) {
      return;
    }
    if (state != _MySQLConnectionState.connectionEstablished) {
      throw MySQLClientException(
        "_waitForState only supports connectionEstablished",
      );
    }

    final completer = Completer<void>();
    _connectionEstablishedWaiters.add(completer);

    if (_state == state && !completer.isCompleted) {
      completer.complete();
    }

    await completer.future;
  }
}

/// Base class to represent result of calling [MySQLConnection.execute] and [PreparedStmt.execute]
abstract class IResultSet
    with IterableMixin<IResultSet>
    implements Iterator<IResultSet>, Iterable<IResultSet> {
  /// Number of colums in this result if any
  int get numOfColumns;

  /// Number of rows in this result if any (unavailable for iterable results)
  int get numOfRows;

  /// Number of affected rows
  BigInt get affectedRows;

  /// Last insert ID
  BigInt get lastInsertID;

  /// Next result set, if any.
  /// Prepared statements and iterable result sets does not supprot this
  IResultSet? next;

  /// Daravel: the columns of a buffered result, to give back as
  /// [RowsWanted.known] with the next execution of the statement.
  ResultColumns? resultColumns;

  /// Daravel: what [RowsWanted.collect] made, with the rows, which [rows]
  /// then has not.
  RowCollector? collected;

  IResultSet? _current;

  @override
  Iterator<IResultSet> get iterator => this;

  @override
  IResultSet get current {
    if (_current != null) {
      return _current!;
    } else {
      throw RangeError("Trying to access past the end value");
    }
  }

  @override
  bool moveNext() {
    if (_current == null) {
      _current = this;
      return true;
    } else {
      if (_current!.next != null) {
        _current = _current!.next;
        return true;
      } else {
        return false;
      }
    }
  }

  /// Provides access to data rows (unavailable for iterable results)
  Iterable<ResultSetRow> get rows;

  /// Use [cols] to get info about returned columns
  Iterable<ResultSetColumn> get cols;

  /// Provides Stream like access to data rows. Use [rowsStream] to get rows from iterable results
  Stream<ResultSetRow> get rowsStream => Stream.fromIterable(rows);
}

/// Represents result of [MySQLConnection.execute] method
class ResultSet extends IResultSet {
  final MySQLPacketResultSet _resultSetPacket;
  final ZeroDateBehavior _zeroDateBehavior;
  late final _ResultSetMetadata _metadata =
      _ResultSetMetadata(_resultSetPacket.columns, _zeroDateBehavior);

  ResultSet._({
    required MySQLPacketResultSet resultSetPacket,
    required ZeroDateBehavior zeroDateBehavior,
  })  : _resultSetPacket = resultSetPacket,
        _zeroDateBehavior = zeroDateBehavior;

  @override
  int get numOfColumns => _resultSetPacket.columns.length;

  @override
  int get numOfRows => _resultSetPacket.rows.length;

  @override
  BigInt get affectedRows => BigInt.zero;

  @override
  BigInt get lastInsertID => BigInt.zero;

  @override
  Iterable<ResultSetRow> get rows => _resultSetPacket.rows
      .map((row) => ResultSetRow._(metadata: _metadata, values: row.values));

  @override
  Iterable<ResultSetColumn> get cols => _metadata.resultSetColumns;
}

/// Represents result of [MySQLConnection.execute] method when passing iterable = true
class IterableResultSet with IterableMixin<IResultSet> implements IResultSet {
  final _ResultSetMetadata _metadata;
  late StreamController<ResultSetRow> _controller;

  IterableResultSet._({
    required List<MySQLColumnDefinitionPacket> columns,
    required ZeroDateBehavior zeroDateBehavior,
    void Function()? onPause,
    void Function()? onResume,
    FutureOr<void> Function()? onCancel,
  }) : _metadata = _ResultSetMetadata(columns, zeroDateBehavior) {
    _controller = StreamController<ResultSetRow>(
      sync: true,
      onPause: onPause,
      onResume: onResume,
      onCancel: onCancel,
    );
  }

  @override
  ResultColumns? resultColumns;

  @override
  RowCollector? collected;

  @override
  IResultSet? get next => throw UnimplementedError();

  @override
  set next(val) => throw UnimplementedError();

  @override
  Iterator<IResultSet> get iterator => throw UnimplementedError();

  @override
  IResultSet? _current;

  @override
  IResultSet get current => throw UnimplementedError();

  @override
  bool moveNext() => throw UnimplementedError();

  StreamSink<ResultSetRow> get _sink => _controller.sink;

  @override
  Stream<ResultSetRow> get rowsStream => _controller.stream;

  @override
  int get numOfColumns => _metadata.columns.length;

  @override
  int get numOfRows => throw MySQLClientException(
        "numOfRows is not implemented for IterableResultSet",
      );

  @override
  BigInt get affectedRows => BigInt.zero;

  @override
  BigInt get lastInsertID => BigInt.zero;

  @override
  Iterable<ResultSetColumn> get cols => _metadata.resultSetColumns;

  @override
  Iterable<ResultSetRow> get rows => throw MySQLClientException(
        "Use rowsStream to get rows from IterableResultSet",
      );
}

/// Represents result of [PreparedStmt.execute] method
class PreparedStmtResultSet extends IResultSet {
  final MySQLPacketBinaryResultSet _resultSetPacket;
  final ZeroDateBehavior _zeroDateBehavior;
  late final _ResultSetMetadata _metadata =
      _ResultSetMetadata(_resultSetPacket.columns, _zeroDateBehavior);

  PreparedStmtResultSet._({
    required MySQLPacketBinaryResultSet resultSetPacket,
    required ZeroDateBehavior zeroDateBehavior,
  })  : _resultSetPacket = resultSetPacket,
        _zeroDateBehavior = zeroDateBehavior;

  @override
  int get numOfColumns => _resultSetPacket.columns.length;

  @override
  int get numOfRows => _resultSetPacket.rows.length;

  @override
  BigInt get affectedRows => BigInt.zero;

  @override
  BigInt get lastInsertID => BigInt.zero;

  @override
  Iterable<ResultSetRow> get rows => _resultSetPacket.rows
      .map((row) => ResultSetRow._(metadata: _metadata, values: row.values));

  @override
  Iterable<ResultSetColumn> get cols => _metadata.resultSetColumns;
}

/// Represents result of [PreparedStmt.execute] method when using iterable = true
class IterablePreparedStmtResultSet extends IResultSet {
  final _ResultSetMetadata _metadata;
  late StreamController<ResultSetRow> _controller;

  IterablePreparedStmtResultSet._({
    required List<MySQLColumnDefinitionPacket> columns,
    required ZeroDateBehavior zeroDateBehavior,
    void Function()? onPause,
    void Function()? onResume,
    FutureOr<void> Function()? onCancel,
  }) : _metadata = _ResultSetMetadata(columns, zeroDateBehavior) {
    _controller = StreamController<ResultSetRow>(
      sync: true,
      onPause: onPause,
      onResume: onResume,
      onCancel: onCancel,
    );
  }

  StreamSink<ResultSetRow> get _sink => _controller.sink;

  @override
  int get numOfColumns => _metadata.columns.length;

  @override
  int get numOfRows => throw MySQLClientException(
        "numOfRows is not implemented for IterableResultSet",
      );

  @override
  BigInt get affectedRows => BigInt.zero;

  @override
  BigInt get lastInsertID => BigInt.zero;

  @override
  Iterable<ResultSetRow> get rows => throw MySQLClientException(
        "Use rowsStream to get rows from IterablePreparedStmtResultSet",
      );

  @override
  Stream<ResultSetRow> get rowsStream => _controller.stream;

  @override
  Iterable<ResultSetColumn> get cols => _metadata.resultSetColumns;
}

/// Represents empty result set
class EmptyResultSet extends IResultSet {
  final MySQLPacketOK _okPacket;

  EmptyResultSet({required MySQLPacketOK okPacket}) : _okPacket = okPacket;

  @override
  int get numOfColumns => 0;

  @override
  int get numOfRows => 0;

  @override
  BigInt get affectedRows => _okPacket.affectedRows;

  @override
  BigInt get lastInsertID => _okPacket.lastInsertID;

  @override
  Iterable<ResultSetRow> get rows => List<ResultSetRow>.empty();

  @override
  Iterable<ResultSetColumn> get cols => List<ResultSetColumn>.empty();
}

/// Represents result set row data
class ResultSetRow {
  final _ResultSetMetadata _metadata;
  // isaque alterei String? to dynamic
  final List<dynamic> _values;

  ResultSetRow._({
    required _ResultSetMetadata metadata,
    // isaque alterei String? to dynamic
    required List<dynamic> values,
  })  : _metadata = metadata,
        _values = values;

  /// The values of the row, in the order of the columns: the list itself.
  List<dynamic> get values => _values;

  /// Get number of columns for this row
  int get numOfColumns => _metadata.columns.length;

  /// Get column data by column index (starting form 0)
  dynamic colAt(int colIndex) {
    if (colIndex < 0 || colIndex >= _values.length) {
      throw MySQLClientException("Column index is out of range");
    }

    final value = _values[colIndex];

    return value;
  }

  /// Same as [colAt] but performs conversion of string data, into provided type [T], if possible
  ///
  /// Conversion is "typesafe", meaning that actual MySQL column type will be checked,
  /// to decide is it possible to make such a conversion
  ///
  /// Throws [MySQLClientException] if conversion is not possible
  T? typedColAt<T>(int colIndex) {
    final value = colAt(colIndex);
    if (colIndex >= _metadata.columns.length) {
      throw MySQLClientException("Column index is out of range");
    }
    final colDef = _metadata.columns[colIndex];

    final typed = colDef.type
        .convertStringValueToProvidedType<T>(value, colDef.columnLength);
    // Only a date DateTime cannot represent converts a value to null.
    if (typed == null && value != null) {
      return _metadata.unrepresentableDate(value as Object);
    }
    return typed;
  }

  /// Get column data by column name
  dynamic colByName(String columnName) {
    return colAt(_metadata.columnIndex(columnName));
  }

  /// Same as [colByName] but performs conversion of string data, into provided type [T], if possible
  ///
  /// Conversion is "typesafe", meaning that actual MySQL column type will be checked,
  /// to decide is it possible to make such a conversion
  ///
  /// Throws [MySQLClientException] if conversion is not possible
  T? typedColByName<T>(String columnName) {
    return typedColAt<T>(_metadata.columnIndex(columnName));
  }

  /// Get data for all columns
  Map<String, dynamic> assoc() {
    final result = <String, dynamic>{};
    final columnNames = _metadata.columnNames;
    for (var colIndex = 0; colIndex < columnNames.length; colIndex++) {
      result[columnNames[colIndex]] = _values[colIndex];
    }
    return result;
  }

  /// Same as [assoc] but detects best dart type for columns, and converts string data into appropriate types
  Map<String, dynamic> typedAssoc() {
    final result = <String, dynamic>{};
    final columnNames = _metadata.columnNames;
    final bestMatchDartTypes = _metadata.bestMatchDartTypes;
    for (var colIndex = 0; colIndex < columnNames.length; colIndex++) {
      final columnName = columnNames[colIndex];
      final value = _values[colIndex];

      if (value == null) {
        result[columnName] = null;
        continue;
      }

      final dartType = bestMatchDartTypes[colIndex];

      result[columnName] = _convertTypedAssocValue(dartType, value);
    }

    return result;
  }

  dynamic _convertTypedAssocValue(Type dartType, dynamic value) {
    if (identical(dartType, int)) {
      if (value is int) {
        return value;
      }
      final text = value.toString();
      // BIGINT UNSIGNED above 2^63 - 1 does not fit a Dart int.
      return int.tryParse(text) ?? BigInt.parse(text);
    }

    if (identical(dartType, double)) {
      if (value is double) {
        return value;
      }
      if (value is num) {
        return value.toDouble();
      }
      return double.parse(value.toString());
    }

    if (identical(dartType, num)) {
      if (value is num) {
        return value;
      }
      return num.parse(value.toString());
    }

    if (identical(dartType, bool)) {
      if (value is bool) {
        return value;
      }
      if (value is num) {
        return value != 0;
      }
      return int.parse(value.toString()) > 0;
    }

    if (identical(dartType, DateTime)) {
      if (value is DateTime) {
        return value;
      }
      final text = value.toString();
      return tryParseMySqlDateTime(text) ?? _metadata.unrepresentableDate(text);
    }

    return value;
  }
}

class _ResultSetMetadata {
  final List<MySQLColumnDefinitionPacket> columns;
  late final List<String> columnNames = List<String>.unmodifiable(
    columns.map((column) => column.name),
  );
  late final List<Type> bestMatchDartTypes = List<Type>.unmodifiable(
    columns
        .map((column) => column.type.getBestMatchDartType(column.columnLength)),
  );
  late final List<ResultSetColumn> resultSetColumns =
      List<ResultSetColumn>.unmodifiable(
    columns
        .map(
          (column) => ResultSetColumn(
            name: column.name,
            type: column.type,
            length: column.columnLength,
          ),
        )
        .toList(growable: false),
  );
  late final Map<String, int> _columnIndexesByLowerName = {
    for (var i = 0; i < columns.length; i++) columns[i].name.toLowerCase(): i,
  };

  /// See `zeroDateBehavior` in [MySQLConnection.createConnection].
  final ZeroDateBehavior zeroDateBehavior;

  _ResultSetMetadata(this.columns, this.zeroDateBehavior);

  /// The typed value of [value], a date [DateTime] cannot represent.
  Null unrepresentableDate(Object value) {
    if (zeroDateBehavior == ZeroDateBehavior.exception) {
      throw MySQLClientException(
          'The date "$value" cannot be represented as a DateTime '
          '(zeroDateBehavior: exception); colAt() and assoc() return the text');
    }
    return null;
  }

  int columnIndex(String columnName) {
    final colIndex = _columnIndexesByLowerName[columnName.toLowerCase()];
    if (colIndex == null) {
      throw MySQLClientException("There is no column with name: $columnName");
    }
    return colIndex;
  }
}

/// Represents column definition
class ResultSetColumn {
  String name;
  MySQLColumnType type;
  int length;

  ResultSetColumn({
    required this.name,
    required this.type,
    required this.length,
  });
}

/// Prepared statement class
class PreparedStmt {
  final MySQLPacketStmtPrepareOK _preparedPacket;
  final MySQLConnection _connection;
  final bool _iterable;

  /// Daravel: the columns of its last result, for the check of
  /// [ReadBatch]. What the server says when it prepares a
  /// statement can be different: it does not know the values yet.
  ResultColumns? _columns;

  /// Daravel: the number of its last use among those of all that its
  /// connection keeps: the lowest is dropped when there is no more room.
  int _used = 0;

  /// Daravel: when it was prepared, by [ReadBatch.now].
  final int _since = ReadBatch.now;

  /// Daravel: whether a connection has kept it for a minute.
  ///
  /// MySQL gives a parameter the type of the column it is compared with when
  /// the statement is prepared, and keeps to it when another process changes
  /// that column: `at = ?` finds the date `2026-01-02` in a column that is a
  /// text by now. It says nothing of that, and a connection can live for hours.
  /// To prepare a statement once a minute costs next to nothing. (MariaDB asks
  /// for the type again; there it only costs that.)
  /// Also in the middle of a transaction: nobody else can change a table that
  /// it has used until it ends.
  bool _isOld(int now) =>
      now - _since >= (debugMaxAge?.inMicroseconds ?? _maxAge);

  static const int _maxAge = 60 * 1000000;

  /// Daravel: for a test that cannot wait for a minute.
  static Duration? debugMaxAge;

  PreparedStmt._({
    required MySQLPacketStmtPrepareOK preparedPacket,
    required MySQLConnection connection,
    required bool iterable,
  })  : _preparedPacket = preparedPacket,
        _connection = connection,
        _iterable = iterable;

  int get numOfParams => _preparedPacket.numOfParams;

  /// Executes this prepared statement with given [params]
  Future<IResultSet> execute(List<dynamic> params) async {
    if (numOfParams != params.length) {
      throw MySQLClientException(
        "Can not execute prepared stmt: number of passed params != number of prepared params",
      );
    }

    return _connection._serialized(() async => _connection._executePreparedStmt(
        this, _StmtParams.of(_connection, params), _iterable));
  }

  /// Deallocates this prepared statement
  ///
  /// Use this method to prevent memory leaks for long running connections
  /// All prepared statements are automatically deallocated by database when connection is closed
  Future<void> deallocate() {
    return _connection._serialized(
        () => _connection._deallocatePreparedStmt(this),
        always: true);
  }
}

class _ExecutePlan {
  final bool usePrepared;
  final String query;
  final List<dynamic> positionalParams;

  const _ExecutePlan._(this.usePrepared, this.query, this.positionalParams);

  factory _ExecutePlan.text(String query) =>
      _ExecutePlan._(false, query, const <dynamic>[]);

  factory _ExecutePlan.prepared(String query, List<dynamic> params) =>
      _ExecutePlan._(true, query, params);
}

class _NamedParamToken {
  const _NamedParamToken(this.start, this.end, this.name);

  final int start;
  final int end;
  final String name;
}

class _NamedParamConversionResult {
  final String query;
  final List<String> paramNames;

  const _NamedParamConversionResult(this.query, this.paramNames);
}

/// Daravel: what an auto-prepared statement is kept by: the SQL, the types of
/// the parameters, and whether its rows are streamed.
final class _StmtKey {
  _StmtKey(this.query, this.types, {this.iterable = false});

  final String query;
  final String types;
  final bool iterable;

  /// Of the hashes that the texts keep: that of a record goes through the
  /// runtime for each part.
  @override
  int get hashCode =>
      (query.hashCode * 31 + types.hashCode) * 2 + (iterable ? 1 : 0);

  @override
  bool operator ==(Object other) =>
      other is _StmtKey &&
      other.query == query &&
      other.types == types &&
      other.iterable == iterable;
}

/// Daravel: the parameters of a statement as they are sent.
final class _StmtParams {
  _StmtParams._(this.values, this.types);

  factory _StmtParams.of(MySQLConnection connection, List<dynamic> params) {
    final values = List<Object?>.filled(params.length, null);
    final types = Uint8List(params.length);
    for (var i = 0; i < values.length; i++) {
      final value = values[i] = MySQLConnection._normalizeParam(params[i]);
      types[i] = value is BigInt
          ? mysqlParamTypeUnsignedLongLong
          : connection._determineParamType(value)?.intVal ??
              mysqlColumnTypeNull;
    }
    return _StmtParams._(values, types);
  }

  final List<Object?> values;

  /// The code of the type of each of [values].
  final Uint8List types;

  /// The same as one character each: asked once, to find the statement.
  String get key =>
      types.length == 1 ? _ofOne[types[0]] : String.fromCharCodes(types);

  /// Of a single parameter, as most reads have it.
  static final List<String> _ofOne =
      List.generate(256, String.fromCharCode, growable: false);
}

/// Daravel: the turn of a command on its connection.
final class _Turn {
  Completer<void>? _over;

  /// Completes at [end]; only somebody who waits makes the future.
  Future<void> get over => (_over ??= Completer<void>()).future;

  void end() => _over?.complete();
}

/// Daravel: a statement of the callback of a transaction.
final class _Seen {
  const _Seen._(this.query, this.isScript, this.effect, this.answers);

  factory _Seen.of(String query, bool isScript) {
    final effect =
        TransactionEffect.of(query, SqlDialect.mysql, isScript: isScript);
    return effect == TransactionEffect.none
        ? _plain
        : _Seen._(query, isScript, effect, []);
  }

  /// Nearly all: they leave the transaction as it is.
  static const _plain = _Seen._('', false, TransactionEffect.none, <bool>[]);

  final String query;
  final bool isScript;
  final TransactionEffect effect;

  /// Whether a transaction was open behind each answer to it: a script and a
  /// procedure have several.
  final List<bool> answers;

  void answered({required bool isOpen}) {
    if (effect != TransactionEffect.none) answers.add(isOpen);
  }
}

/// Daravel: who reads the answer that is on its way.
abstract interface class _Reply {
  /// Reads the packet whose payload is `buffer[start..end)`.
  void packet(Uint8List buffer, int start, int end);

  /// Ends the command with [error], unless it has ended.
  void fail(Object error, [StackTrace? stackTrace]);
}

/// Daravel: a command whose results come whole, on its way to its answer: the
/// one future of its caller, and the reader of the reply, in either protocol.
final class _BufferedReply implements _Reply {
  _BufferedReply(
    this._connection, {
    required this.binary,
    required this.numbers,
    this.wanted,
    this.stmt,
    this.batch,
    this.seen,
    this.query,
    this.inTransaction = false,
    this.turn,
  }) : _result = batch == null ? Completer<IResultSet>() : null;

  final MySQLConnection _connection;

  /// Whether the rows are in the binary protocol, that of a prepared
  /// statement.
  final bool binary;

  /// See [MySQLConnection.execute].
  final bool numbers;
  final RowsWanted? wanted;

  /// The prepared statement that runs, to note its columns.
  final PreparedStmt? stmt;

  /// Who is told of the end of this, in place of a caller.
  final ReadBatch? batch;

  /// See [MySQLConnection._seenOf].
  final _Seen? seen;

  /// The text, when it is one statement; null when it is not known to be. And
  /// when it was sent, by [ReadBatch.now], if the server has a limit for it.
  final String? query;
  int _begun = 0;

  /// Whether an error of the server is noted for the transaction of the
  /// connection; else the caller does.
  final bool inTransaction;

  /// The turn that is over when the command is; null when the caller sees to
  /// it.
  final _Turn? turn;

  /// Null for a part of a [batch], which has one of its own.
  final Completer<IResultSet>? _result;
  Future<IResultSet> get future => _result!.future;

  /// Whether the server has answered, or cannot any more.
  bool _isOver = false;

  /// What the time limit of the command calls, if it has one.
  void Function()? _passed;

  /// Once the time of the command is up: completes with the answer after all.
  Completer<IResultSet>? _answeredLate;

  /// Gives the command [time]. Past it, the socket is closed and the command
  /// fails with what [late] gives, or without [late] it is stopped, as
  /// [mayKill] allows. [more] as in [TimeLimit.begin].
  void limit(
    Duration time,
    MayKill? mayKill,
    Object Function()? late,
    Duration Function()? more,
  ) {
    var given = time;
    void passed() {
      if (late != null) {
        fail(late(), StackTrace.current);
        _connection._socket.destroy();
        return;
      }
      final answered = _answeredLate = Completer<IResultSet>();
      _connection
          ._stopCommand(answered.future, given, mayKill, query)
          .then<void>((result) {
        _endTurn();
        _result!.complete(result);
      }, onError: (Object error, StackTrace stackTrace) {
        if (inTransaction && turn != null) {
          _connection._noteAfterCallback(error, stackTrace);
        }
        _endTurn();
        _result!.completeError(error, stackTrace);
      });
    }

    _connection._timeLimit.begin(
      time,
      _passed = passed,
      more == null
          ? null
          : () {
              final longer = more();
              given += longer;
              return longer;
            },
    );
  }

  void _endLimit() {
    if (_passed case final passed?) {
      _connection._timeLimit.end(passed);
    }
  }

  void _endTurn() {
    if (turn case final turn?) {
      _connection._releaseTurn(turn);
    }
  }

  void _complete() {
    _isOver = true;
    if (seen case final seen?) _connection._noteAnswered(seen);
    if (_answeredLate case final late?) {
      late.complete(_first);
      return;
    }
    _endLimit();
    _endTurn();
    _result!.complete(_first);
  }

  @override
  void fail(Object error, [StackTrace? stackTrace]) {
    if (_isOver) {
      return;
    }
    _isOver = true;
    if (seen case final seen? when error is MySQLServerException) {
      _connection._noteFailed(error, seen);
    }
    if (_answeredLate case final late?) {
      late.completeError(error, stackTrace);
      return;
    }
    _endLimit();
    if (inTransaction) {
      if (error is MySQLServerException) {
        _connection._noteErrorInTransaction(error);
      }
      // Of a turn that commands share, its caller sees to that.
      if (turn != null) {
        _connection._noteAfterCallback(error, stackTrace ?? StackTrace.current);
      }
    }
    _endTurn();
    _result!.completeError(error, stackTrace);
  }

  // The steps of a reply.
  static const int _start = 0;
  static const int _columns = 1;
  static const int _columnsEnd = 2;
  static const int _rows = 3;
  int _step = _start;

  ColumnsReader? _columnsReader;
  ResultColumns? _resultColumns;
  RowCollector? _collector;
  List<MySQLResultSetRowPacket> _textRows = const [];
  List<MySQLBinaryResultSetRowPacket> _binaryRows = const [];

  /// The results of a script or a CALL are chained through `next`.
  IResultSet? _first;
  IResultSet? _last;

  @override
  void packet(Uint8List buffer, int start, int end) {
    try {
      read(buffer, start, end);
    } catch (e) {
      fail(e, StackTrace.current);
      _connection._forceClose();
    }
  }

  /// [packet], which throws when it is not understood.
  void read(Uint8List buffer, int start, int end) {
    final head = buffer[start];
    final length = end - start;
    // An EOF has fewer than 9 bytes: a row of the text protocol whose first
    // value takes 16 MiB or more starts so too.
    final isEof = head == 0xfe && length < 9;
    switch (_step) {
      case _rows:
        if (isEof) {
          _addRows();
          _endResult(_statusOf(buffer, start, end));
        } else if (head == 0xff) {
          // It can end a result after some rows: an error raised while a row
          // is computed.
          _refuse(buffer, start, end);
        } else if (_collector case final collector? when !binary || head == 0) {
          collector.add(buffer, start, end);
        } else if (binary) {
          _binaryRows.add(MySQLBinaryResultSetRowPacket(
            values: readBinaryRow(buffer, start, end, _resultColumns!.packets,
                _resultColumns!.textual,
                numbers: numbers),
          ));
        } else {
          _textRows.add(MySQLResultSetRowPacket(
            values: readTextRow(buffer, start, end, _resultColumns!.binary,
                integers: numbers ? _resultColumns!.integers : null),
          ));
        }
      case _columns:
        final columns = _columnsReader!.add(buffer, start, end);
        if (columns != null) _described(columns);
      case _columnsEnd:
        if (isEof) {
          _statusOf(buffer, start, end);
          _step = _rows;
        } else if (head == 0xff) {
          _refuse(buffer, start, end);
        } else {
          throw MySQLConnection._noEndOfColumns;
        }
      default:
        if (head == 0x00 && length >= 7) {
          // Nothing but the counts: no rows.
          final ok =
              MySQLPacketOK.decode(Uint8List.sublistView(buffer, start, end));
          _add(EmptyResultSet(okPacket: ok));
          _endResult(ok.statusFlags);
        } else if (head == 0xff) {
          // Also the error of a later statement of a script.
          _refuse(buffer, start, end);
        } else {
          _columnsReader = ColumnsReader(
            wanted?.known ?? stmt?._columns,
            length == 1 && head > 0 && head < 0xfb
                ? head
                : (MySQLPacket.decodeColumnCountPacket(
                            Uint8List.sublistView(buffer, start - 4, end))
                        .payload as MySQLPacketColumnCount)
                    .columnCount
                    .toInt(),
          );
          _step = _columns;
        }
    }
  }

  /// Passes over the descriptions of all columns, when they are in [buffer]
  /// from [offset] on, and the same as the last time. Gives where they end, or
  /// [offset]: then [read] takes them one after the other.
  int passColumns(Uint8List buffer, int offset) {
    final end = _columnsReader!.pass(buffer, offset);
    if (end != offset) {
      try {
        _described(_columnsReader!.known);
      } catch (e) {
        fail(e, StackTrace.current);
        _connection._forceClose();
      }
    }
    return end;
  }

  void _described(ResultColumns columns) {
    _resultColumns = columns;
    _collector = wanted?.collect?.call(columns, wanted!.known, binary: binary);
    if (_collector == null) {
      binary ? _binaryRows = [] : _textRows = [];
    }
    _step = _columnsEnd;
  }

  /// The status flags of an EOF packet, which begins with 0xfe and has fewer
  /// than 9 bytes: behind them and the number of the warnings.
  static int _statusOf(Uint8List buffer, int start, int end) => end - start < 5
      // It says what is wrong with it.
      ? MySQLPacketEOF.decode(Uint8List.sublistView(buffer, start, end))
          .statusFlags
      : buffer[start + 3] | buffer[start + 4] << 8;

  void _refuse(Uint8List buffer, int start, int end) {
    final packet =
        MySQLPacketError.decode(Uint8List.sublistView(buffer, start, end));
    final error = MySQLServerException(packet.errorMessage, packet.errorCode);
    if (batch case final batch?) {
      batch._answered(error: error);
      return;
    }
    _finish(error);
  }

  void _addRows() {
    final columns = _resultColumns!;
    if (batch == null) {
      stmt?._columns = columns;
    }
    final count = columns.count;
    final IResultSet result = binary
        ? PreparedStmtResultSet._(
            resultSetPacket: MySQLPacketBinaryResultSet(
              columnCount: count,
              columns: columns.packets,
              rows: _binaryRows,
            ),
            zeroDateBehavior: _connection._zeroDateBehavior,
          )
        : ResultSet._(
            resultSetPacket: MySQLPacketResultSet(
              columnCount: count,
              columns: columns.packets,
              rows: _textRows,
            ),
            zeroDateBehavior: _connection._zeroDateBehavior,
          );
    _add(result
      ..resultColumns = columns
      ..collected = _collector);
  }

  void _add(IResultSet result) {
    if (_last case final last?) {
      last.next = result;
    } else {
      _first = result;
    }
    _last = result;
  }

  /// Ends the command, or waits for the next result.
  void _endResult(int statusFlags) {
    if (batch case final batch?) {
      batch._answered(result: _first, statusFlags: statusFlags);
      return;
    }
    _connection._noteStatus(statusFlags);
    seen?.answered(isOpen: _connection.transactionOpen);
    if (statusFlags & mysqlServerFlagMoreResultsExists != 0) {
      _step = _start;
      return;
    }
    _finish();
  }

  /// Ends the command: all of its answer is there, or its [error].
  void _finish([MySQLServerException? error]) {
    if (_connection._serverLimit != null &&
        _connection._mayBeHit(ReadBatch.now - _begun, error)) {
      _connection._await(
          _LimitCheck(_connection, (more) => _settle(more, error)),
          _LimitCheck._question);
      return;
    }
    _connection._markConnectionEstablished();
    error == null ? _complete() : fail(error);
  }

  /// The end, once the server was asked how many [more] its limit has hit.
  void _settle(int? more, MySQLServerException? error) {
    final query = this.query;
    if (error != null) {
      fail(error);
    } else if (query != null &&
        more != 0 &&
        MySQLConnection._mayBeCut(query, _first!, isHit: more != null)) {
      fail(_LimitCheck.missing, StackTrace.current);
    } else {
      _complete();
    }
  }
}

/// Daravel: asks a MariaDB how many statements of the session its limit has
/// hit, behind the answer to what may be one of them: those too that it stopped
/// without an error. Also behind an error, or the count would be taken for the
/// next one's.
final class _LimitCheck implements _Reply {
  _LimitCheck(this._connection, this._settle) {
    _grace = Timer(_patience, _connection._forceClose);
  }

  final MySQLConnection _connection;

  /// Gets how many it has hit since the last question; null when nobody knows.
  final void Function(int? more) _settle;
  final int _begun = ReadBatch.now;

  /// A server that has just answered does so again at once, or it is gone. The
  /// command's own time does not end meanwhile ([TimeLimit.settling]).
  static const _patience = Duration(seconds: 3);
  late final Timer _grace;

  /// `ER_STATEMENT_TIMEOUT`, and the error that the server did not give.
  static const int code = 1969;
  static const missing = MySQLServerException(
      'Query execution was interrupted (max_statement_time exceeded)', code);

  /// With the number of the session: a proxy may have asked another.
  static final Uint8List _question =
      MySQLConnection._queryPacket('SELECT CONNECTION_ID(), VARIABLE_VALUE '
          'FROM information_schema.SESSION_STATUS '
          "WHERE VARIABLE_NAME = 'Max_statement_time_exceeded'");

  /// How many packets have come, and how many of them an EOF: one is behind
  /// the columns, one behind the row.
  int _packets = 0;
  int _ends = 0;
  int? _hits;
  bool _isOver = false;

  void _end(int? hits) {
    if (_isOver) {
      return;
    }
    _isOver = true;
    _grace.cancel();
    final before = _connection._limitHits;
    // It may have been hit itself, once it had read the count.
    _connection._limitHits =
        _connection._mayBeHit(ReadBatch.now - _begun, null) ? null : hits;
    // After a `FLUSH STATUS` there are fewer. Where there are as many again,
    // nothing tells of the hit.
    _settle(
        hits == null || before == null || hits < before ? null : hits - before);
  }

  @override
  void packet(Uint8List buffer, int start, int end) {
    final head = start < end ? buffer[start] : -1;
    if (head == 0xfe && end - start < 9) {
      _ends++;
    } else if (_ends == 1) {
      // The number of the session, and the count up to the end.
      final count = start + head + 2;
      if (count <= end &&
          String.fromCharCodes(buffer, start + 1, count - 1) ==
              '${_connection._serverConnectionId}') {
        _hits = int.tryParse(String.fromCharCodes(buffer, count, end));
      }
    }
    if (_ends == 2 || head == 0xff || _packets++ == 0 && head == 0) {
      _connection._markConnectionEstablished();
      _end(_hits);
    }
  }

  @override
  void fail(Object error, [StackTrace? stackTrace]) => _end(null);
}

/// Daravel: the answers to [MySQLConnection.answersInOrder].
final class _OrderCheck implements _Reply {
  _OrderCheck(this._connection);

  final MySQLConnection _connection;
  final Completer<bool?> _result = Completer<bool?>();
  Future<bool?> get future => _result.future;

  /// What the answers were: rows, the number of an error, or 0.
  final List<Object> _answers = [];

  /// In an answer with rows: how many of its packets have come.
  int _packets = 0;

  @override
  void packet(Uint8List buffer, int start, int end) {
    final head = start < end ? buffer[start] : -1;
    if (_packets == 0) {
      switch (head) {
        case 0xff when end - start >= 3:
          _answers.add(buffer[start + 1] | buffer[start + 2] << 8);
        case 0x00:
          _answers.add(0);
        case _:
          _packets = 1;
      }
    } else if (++_packets > 3 && head == 0xfe && end - start < 9) {
      // The second of these: one is behind the column.
      _answers.add('rows');
      _packets = 0;
    }
    if (_answers.length == 3) {
      _connection
        .._timeLimit.end(tooLate)
        .._markConnectionEstablished();
      _result.complete(
          _answers[0] == 'rows' && _answers[1] == 1047 && _answers[2] == 0);
    }
  }

  void tooLate() {
    // Whoever has answered one of them is there, and keeps the others.
    _fail(_answers.isEmpty && _packets == 0 ? null : false);
    _connection._forceClose();
  }

  @override
  void fail(Object error, [StackTrace? stackTrace]) => _fail(null);

  void _fail(bool? result) {
    if (!_result.isCompleted) {
      _connection._timeLimit.end(tooLate);
      _result.complete(result);
    }
  }
}

/// Daravel: a read that goes out with those of other callers, see [ReadBatch].
final class BatchedRead {
  BatchedRead(this.query, this.params, {this.numbers = false, this.rows});

  final String query;
  final List<dynamic> params;

  /// See [MySQLConnection.execute].
  final bool numbers;
  final RowsWanted? rows;

  /// How long its caller waits once it is sent, and then [more]; then
  /// [onLate] is called, and its answer is of no use any more.
  Duration? limit;
  Duration Function()? more;
  void Function()? onLate;

  /// Its result, or else its own [error]; neither before the batch is whole.
  IResultSet? get result => _isWhole ? _result : null;
  MySQLServerException? get error => _isWhole ? _error : null;

  /// How many bytes its answer has, when the first of them could have come,
  /// and when the last came ([ReadBatch.now]).
  int size = 0;
  int begun = 0;
  int ended = 0;

  /// Whether the server may have stopped it at its own limit and not said so:
  /// it took as long, or found nothing once all up to it had, and
  /// [MySQLConnection.serverLimit] has hit more of the batch than have the
  /// error; or nobody knows, and it has found nothing.
  bool mayBeCut = false;

  /// With [mayBeCut], whether it took as long itself, not only all up to it.
  bool wasLong = false;

  IResultSet? _result;
  MySQLServerException? _error;
  bool _isWhole = false;
  late final PreparedStmt _stmt;
  int _deadline = _never;
  static const int _never = 0x7fffffffffffffff;
}

/// Daravel: reads of several callers that go out in one write, and get their
/// results all at once, when the last answer has been read.
///
/// An answer of MySQL does not say what it answers. So their number must be
/// right, for which a PING goes behind them: only its answer is an OK. And each must have the columns that its statement had the last time,
/// unless the server says that these changed. Else nobody gets anything, and
/// the connection is closed.
final class ReadBatch implements _Reply {
  ReadBatch._(this._connection);

  /// The clock of [BatchedRead.begun], in microseconds.
  static int get now => pgNow();

  final MySQLConnection _connection;
  final List<BatchedRead> _reads = [];
  final BytesBuilder _packets = BytesBuilder(copy: false);

  /// Since when it has been made up, which decides how old its statements are.
  /// The packets of those to be closed go out before all of its own: one that
  /// became too old between two reads would be closed under the first.
  final int _since = now;

  final _Turn _turn = _Turn();
  final Completer<void> _whole = Completer<void>();
  bool _isOver = false;

  /// How many have been answered.
  int _answers = 0;
  int _statusFlags = mysqlServerFlagAutocommit;
  _BufferedReply? _part;
  bool _isFenced = false;

  /// Whether the server's limit may have hit one of them, and how many have
  /// its error.
  bool _mayBeHit = false;
  int _told = 0;

  int get length => _reads.length;

  /// Takes [read] along; false when its statement is not prepared here, or
  /// has not run yet. Throws when a value of it cannot be written.
  bool add(BatchedRead read) {
    final values = _StmtParams.of(_connection, read.params);
    final stmt =
        _connection._knownStmt(_StmtKey(read.query, values.key), at: _since);
    if (stmt == null ||
        stmt._columns == null ||
        stmt.numOfParams != read.params.length) {
      return false;
    }
    _packets.add(MySQLConnection._executePacket(stmt, values));
    _reads.add(read.._stmt = stmt);
    return true;
  }

  /// Sends them, one at least. Ends when all have their results, or with a
  /// [BatchLostException]. Once nobody waits for any of them any more, the
  /// connection has [grace] to answer, and is closed then.
  Future<void> send({required Duration grace}) {
    if (!_connection.isFree || _reads.isEmpty) {
      return Future.error(
          StateError('Reads go out together on a free connection only.'),
          StackTrace.current);
    }
    _packets.add(MySQLConnection._ping);
    _connection._commandTail = _turn;
    final sent = _reads.first.begun = now;
    for (final read in _reads) {
      if (read.limit case final limit?) {
        read._deadline = sent + limit.inMicroseconds;
      }
    }
    final next = _nextDeadline();
    if (next != BatchedRead._never) {
      var isLast = false;
      _connection._timeLimit.begin(
        Duration(microseconds: next - sent),
        _tooLate,
        () {
          final left = _tellLate();
          if (left != null || isLast) {
            return left ?? Duration.zero;
          }
          isLast = true;
          return grace;
        },
      );
    }
    _connection._await(this, _packets.takeBytes());
    return _whole.future;
  }

  /// The place of the read that is being answered, [length] when all are, and
  /// since when it could be ([now]).
  int get turn => _answers;
  int get turnBegan => _reads[_answers].begun;

  /// Asks the server to stop what it is at (`KILL QUERY`), when [mayKill]
  /// says so of the connection that sends it. That may be too late, or hit the
  /// next read. Until this future is over the connection must not go to anybody
  /// else, nor after it when it gives false: the KILL may still come then.
  Future<bool> stop(MayKill mayKill) async =>
      await _connection._killRunningQuery(mayKill, () {
        _kills++;
        _killedFrom ??= _answers;
      }) !=
      _Kill.unknown;

  /// How many times it was asked, and the place of the first read that had no
  /// answer then: that one, or one behind it, is what was stopped. Null when it
  /// never was.
  int get kills => _kills;
  int _kills = 0;
  int? get killedFrom => _killedFrom;
  int? _killedFrom;

  /// Whether the server gives each read that it stops an error:
  /// [MySQLConnection.isMariaDb].
  bool get tellsWhatItStops => !_connection.isMariaDb;

  /// Closes the connection.
  void close() => _connection._forceClose();

  int _nextDeadline() {
    var next = BatchedRead._never;
    for (final read in _reads) {
      next = min(next, read._deadline);
    }
    return next;
  }

  /// Tells those whose time is up; how long the next one has, or null when
  /// nobody waits any more.
  Duration? _tellLate() {
    final time = now;
    var isAwaited = false;
    for (final read in _reads) {
      if (read._deadline <= time) {
        final longer = read.more?.call() ?? Duration.zero;
        if (longer > Duration.zero) {
          read._deadline = time + longer.inMicroseconds;
        } else {
          read._deadline = BatchedRead._never;
          final onLate = read.onLate;
          read.onLate = null;
          onLate?.call();
        }
      }
      isAwaited = isAwaited ||
          read.limit == null ||
          read._deadline != BatchedRead._never;
    }
    if (!isAwaited) {
      return null;
    }
    final next = _nextDeadline();
    return next == BatchedRead._never
        ? const Duration(days: 3650)
        : Duration(microseconds: next - time);
  }

  void _tooLate() {
    fail(const MySQLTimeoutException(
        'The reads that shared a connection were not answered in time'));
    _connection._forceClose();
  }

  /// Whether as many answers have come as there must be.
  bool get isAnswered => _isFenced;

  @override
  void packet(Uint8List buffer, int start, int end) {
    try {
      if (_isFenced) {
        throw const MySQLProtocolException(
            'The server gave more answers than it was asked for');
      }
      if (_answers < length) {
        final read = _reads[_answers];
        read.size += end - start + 4;
        (_part ??= _BufferedReply(
          _connection,
          binary: true,
          numbers: read.numbers,
          wanted: read.rows,
          stmt: read._stmt,
          batch: this,
        ))
            .read(buffer, start, end);
      } else if (buffer[start] == 0 && end - start >= 7) {
        _isFenced = true;
      } else {
        throw const MySQLProtocolException(
            'The server gave another number of answers than it was asked for');
      }
    } catch (error, stackTrace) {
      fail(error, stackTrace);
      _connection._forceClose();
    }
  }

  /// One read has its answer.
  void _answered(
      {IResultSet? result, MySQLServerException? error, int? statusFlags}) {
    final read = _reads[_answers]..ended = now;
    if (error == null) {
      _check(result?.resultColumns, read._stmt, statusFlags!);
      _statusFlags = statusFlags;
    }
    // An isolate that was busy reads several answers at once: the time that
    // this one took is then in that of one ahead of it.
    read.wasLong = _connection._mayBeHit(read.ended - read.begun, error);
    if (read.wasLong ||
        error == null &&
            _connection._mayBeHit(read.ended - _reads.first.begun, null) &&
            MySQLConnection._saysNothing(result!)) {
      _mayBeHit = true;
      read.mayBeCut = error == null;
      if (error?.errorCode == _LimitCheck.code) {
        _told++;
      }
    }
    read
      .._result = result
      .._error = error;
    _part = null;
    if (++_answers < length) {
      _reads[_answers].begun = read.ended;
    }
  }

  /// Whether [columns] can be those of an answer to [stmt].
  static void _check(ResultColumns? columns, PreparedStmt stmt, int flags) {
    final known = stmt._columns!;
    if (columns == null || flags & mysqlServerFlagMoreResultsExists != 0) {
      throw const MySQLProtocolException(
          'The server gave something else than the rows of one read');
    }
    if (identical(columns, known)) {
      return;
    }
    final now = columns.packets;
    final before = known.packets;
    // The flag comes with the first answer that has more columns, or fewer.
    var isSame = now.length == before.length ||
        flags & mysqlServerFlagMetadataChanged != 0;
    if (now.length == before.length) {
      for (var i = 0; i < now.length; i++) {
        isSame = isSame &&
            now[i].name == before[i].name &&
            now[i].type.intVal == before[i].type.intVal;
      }
    }
    if (!isSame) {
      throw const MySQLProtocolException(
          'The server gave an answer with other columns than this read had');
    }
    stmt._columns = columns;
  }

  /// All that has arrived is read; [isRest] says whether something is left
  /// that is no whole packet.
  void _end({required bool isRest}) {
    if (isRest) {
      fail(const MySQLProtocolException(
          'The server gave more answers than it was asked for'));
      _connection._forceClose();
      return;
    }
    if (_mayBeHit) {
      _connection._await(
          _LimitCheck(_connection, _settle), _LimitCheck._question);
      return;
    }
    _connection._markConnectionEstablished();
    _finish();
  }

  /// The end, once the server was asked how many [more] its limit has hit.
  void _settle(int? more) {
    for (final read in _reads) {
      if (read.mayBeCut) {
        read.mayBeCut = more == null
            ? MySQLConnection._saysNothing(read._result!)
            : more > _told;
      }
    }
    _finish();
  }

  void _finish() {
    _isOver = true;
    for (final read in _reads) {
      read._isWhole = true;
    }
    _connection
      .._timeLimit.end(_tooLate)
      .._noteStatus(_statusFlags)
      .._releaseTurn(_turn);
    _whole.complete();
  }

  @override
  void fail(Object error, [StackTrace? stackTrace]) {
    if (_isOver) {
      return;
    }
    _isOver = true;
    _connection
      .._timeLimit.end(_tooLate)
      .._releaseTurn(_turn);
    _whole.completeError(
        BatchLostException(error), stackTrace ?? StackTrace.current);
  }
}

/// Daravel: [MySQLConnection.executeIf]'s statement was not sent.
class _NotSent implements Exception {
  const _NotSent();
}
