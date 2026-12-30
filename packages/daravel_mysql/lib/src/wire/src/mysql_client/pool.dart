// Vendored from mysql_dart 4.0.1 (https://github.com/insinfo/mysql.dart),
// lib/src/mysql_client/pool.dart.
// Copyright (c) 2022-2025 Isaque Neves (MIT License) and
// Copyright 2022 Georgiy Uvarov (BSD License): see
// packages/daravel_mysql/THIRD_PARTY_NOTICES.md. Local changes are listed
// in packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'package:daravel/daravel.dart' show UnknownCommitException;
import '../../exception.dart';
import '../../mysql_dart.dart';

class MySQLPoolRetryOptions {
  final int maxAttempts;
  final Duration delay;
  final bool Function(Object error)? retryIf;

  const MySQLPoolRetryOptions({
    this.maxAttempts = 1,
    this.delay = const Duration(milliseconds: 50),
    this.retryIf,
  });
}

class MySQLPoolStatus {
  final int activeConnections;
  final int idleConnections;
  final int pendingConnections;

  const MySQLPoolStatus({
    required this.activeConnections,
    required this.idleConnections,
    required this.pendingConnections,
  });

  int get totalConnections => activeConnections + idleConnections;
}

class _PooledConnection {
  final MySQLConnection connection;
  final DateTime openedAt = DateTime.now();
  DateTime lastUsed = DateTime.now();
  Duration totalUsage = Duration.zero;
  int errorCount = 0;
  DateTime? _borrowedAt;

  _PooledConnection(this.connection);

  Duration get idleAge => DateTime.now().difference(lastUsed);

  void markBorrowed([DateTime? now]) {
    _borrowedAt = now ?? DateTime.now();
  }

  void markReleased() {
    if (_borrowedAt case final borrowedAt?) {
      final now = DateTime.now();
      totalUsage += now.difference(borrowedAt);
      lastUsed = now;
      _borrowedAt = null;
    }
  }
}

/// Daravel: a task that waits for a connection.
final class _Waiter extends LinkedListEntry<_Waiter> {
  _Waiter(this.isOver, this.order, this.waits);

  /// Its place in the order in which the tasks came.
  final int order;

  /// Whether it needs none any more; asked when its turn comes.
  final bool Function()? isOver;

  /// Told how to let it go, each time it has to wait.
  final void Function(void Function() leave)? waits;
  final Completer<_PooledConnection> turn = Completer<_PooledConnection>();

  /// Takes it out, wherever it stands; nothing when it waits no more.
  void leave() {
    if (list != null) unlink();
  }

  /// Where it waits.
  final Zone zone = Zone.current;
}

/// Daravel: the server had no connection left to give, and the pool has
/// others, open or opening.
class _RefusedBesideOthers implements Exception {
  _RefusedBesideOthers(this.error, this.stackTrace);

  final Object error;
  final StackTrace stackTrace;
}

/// Daravel: a connection of a pool, lent by [MySQLConnectionPool.takeReady].
typedef LentConnection = _PooledConnection;

/// Class to create and manage pool of database connections
class MySQLConnectionPool {
  final dynamic host;
  final int port;
  final String userName;
  final String _password;
  final int maxConnections;
  final String? databaseName;
  final bool secure;
  final SecurityContext? securityContext;
  final bool Function(X509Certificate certificate)? onBadCertificate;
  final bool verifyServerCertificate;
  final bool allowPublicKeyRetrieval;
  final String? serverPublicKey;
  final String collation;
  final int timeoutMs;
  final Duration idleTestThreshold;
  final Duration maxConnectionAge;
  final Duration maxSessionUse;
  final int maxErrorCount;
  final String? timeZone;
  final FutureOr<void> Function(MySQLConnection conn)? onConnectionOpen;

  /// The connection attributes of each new connection, asked once per
  /// connection (see `connectAttributes` in
  /// [MySQLConnection.createConnection]).
  final Map<String, String> Function()? connectAttributes;

  /// Daravel: told when the server has no connection left to give and the pool
  /// goes on with the [connections] it has or is opening.
  final void Function(int connections, Object refusal)? onFull;
  final MySQLPoolRetryOptions retryOptions;
  final int autoPreparedStatementCacheCapacity;
  final ZeroDateBehavior zeroDateBehavior;

  final List<_PooledConnection> _activeConnections = [];
  final List<_PooledConnection> _idleConnections = [];
  final LinkedList<_Waiter> _waiters = LinkedList();
  int _pendingConnections = 0;

  /// Daravel: why the last attempt to open a connection failed; null once one
  /// has opened since.
  Object? _refusal;

  /// Daravel: runs since then.
  final Stopwatch _sinceRefusal = Stopwatch()..start();

  /// Daravel: how long each connection that is being opened has taken.
  final Set<Stopwatch> _openings = {};

  /// Daravel: why the pool has no connection at all, when that is so because
  /// none could be opened: what a task that gives up waiting is to be told.
  Object? get whyNone {
    if (allConnectionsQty > 0) return null;
    // The task began to wait a moment before it began to open one, and gives
    // up before that does. A refusal from before then is not why.
    final isLate = _openings.any((it) =>
        it.elapsedMilliseconds >= timeoutMs * 0.9 &&
        (_refusal == null || it.elapsed <= _sinceRefusal.elapsed));
    return isLate
        ? TimeoutException(
            'MySQL connection timed out', Duration(milliseconds: timeoutMs))
        : _refusal;
  }

  /// Daravel: how many tasks have come that [takeReady] had nothing for.
  int _came = 0;

  /// The connections being opened, from connect() until they are added to
  /// the pool (`SET time_zone` and [onConnectionOpen] included), for
  /// [close] to end.
  final Set<MySQLConnection> _connecting = {};

  /// How many times [close] was called: a connection opened by an attempt
  /// that began before a close is closed when it comes.
  int _closes = 0;

  /// Creates new pool
  ///
  /// Almost all parameters are identical to [MySQLConnection.createConnection]
  /// Pass [maxConnections] to tell pool maximum number of connections it can use
  /// [timeoutMs] bounds both the TCP connection attempt and
  /// [MySQLConnection.connect] when creating new connections.
  /// [verifyServerCertificate] (default true): see
  /// [MySQLConnection.createConnection]; pass false for a server whose
  /// certificate cannot be verified (Docker, same host).
  /// [zeroDateBehavior] is passed to every connection; see
  /// [MySQLConnection.createConnection].
  MySQLConnectionPool({
    required this.host,
    required this.port,
    required this.userName,
    required String password,
    required this.maxConnections,
    this.databaseName,
    this.secure = true,
    this.collation = 'utf8_general_ci',
    this.timeoutMs = 10000,
    this.securityContext,
    this.onBadCertificate,
    this.verifyServerCertificate = true,
    this.allowPublicKeyRetrieval = false,
    this.serverPublicKey,
    this.idleTestThreshold = const Duration(minutes: 1),
    this.maxConnectionAge = const Duration(hours: 12),
    this.maxSessionUse = const Duration(hours: 8),
    this.maxErrorCount = 64,
    this.timeZone,
    this.onConnectionOpen,
    this.connectAttributes,
    this.onFull,
    this.retryOptions = const MySQLPoolRetryOptions(),
    this.autoPreparedStatementCacheCapacity = 32,
    this.zeroDateBehavior = ZeroDateBehavior.convertToNull,
  }) : _password = password {
    if (autoPreparedStatementCacheCapacity < 1) {
      throw ArgumentError.value(
        autoPreparedStatementCacheCapacity,
        'autoPreparedStatementCacheCapacity',
        'must be at least 1',
      );
    }
  }

  /// Number of active connections in this pool
  /// Active are connections which are currently interacting with the database
  int get activeConnectionsQty => _activeConnections.length;

  /// Number of idle connections in this pool
  /// Idle are connections which are currently not interacting with the database and ready to be used
  int get idleConnectionsQty => _idleConnections.length;

  /// Daravel: the tasks that wait for a connection.
  int get waitingQty => _waiters.length;

  /// Active + Idle connections
  int get allConnectionsQty => activeConnectionsQty + idleConnectionsQty;

  MySQLPoolStatus status() => MySQLPoolStatus(
        activeConnections: activeConnectionsQty,
        idleConnections: idleConnectionsQty,
        pendingConnections: _pendingConnections,
      );

  Iterable<_PooledConnection> get _allConnections =>
      _idleConnections.followedBy(_activeConnections);

  /// See [MySQLConnection.execute]
  Future<IResultSet> execute(
    String query, [
    Map<String, dynamic>? params,
    bool iterable = false,
  ]) async {
    if (iterable) {
      throw MySQLClientException(
        "MySQLConnectionPool.execute(..., iterable: true) is not supported because the stream keeps the connection busy. Use pool.withConnection((conn) => conn.execute(..., null, true)) and consume the stream before returning the connection.",
      );
    }

    return withConnection((conn) => conn.execute(query, params, iterable));
  }

  /// Closes all connections in this pool and frees resources
  ///
  /// It also ends the connections being opened, even in a TLS handshake
  /// the server never answers: what waits for them fails with
  /// `Connection closed`. The pool can open connections again afterwards.
  Future<void> close() async {
    _closes++;
    _askAgain?.cancel();
    _askAgain = null;
    for (final connection in _connecting.toList()) {
      try {
        await connection.close();
      } catch (_) {}
      // After connect(), close() refuses a connection busy with a statement
      // of its opening: closing its socket fails that statement.
      connection.getSocket().destroy();
    }
    for (final pooled in _allConnections.toList()) {
      try {
        await pooled.connection.close();
      } catch (_) {}
      // Daravel: close() refuses one that waits for an answer, which may never
      // come: this fails its statement.
      pooled.connection.getSocket().destroy();
    }
    _idleConnections.clear();
    _activeConnections.clear();
  }

  /// Daravel: [close], and nothing is opened again: a task that waited longer
  /// than that would leave its connection behind in a pool that nobody closes.
  /// Those that wait for a connection now are told.
  Future<void> closeForGood() {
    _isOver = true;
    final waiting = _waiters.toList();
    _waiters.clear();
    for (final waiter in waiting) {
      waiter.turn.completeError(
          MySQLClientException('Connection closed'), StackTrace.current);
    }
    return close();
  }

  bool _isOver = false;

  Future<T> withPrepared<T>(
    String query,
    FutureOr<T> Function(PreparedStmt stmt) callback, [
    bool iterable = false,
  ]) async {
    final pooled = await _getFreeConnection();
    var hadError = false;
    try {
      final stmt = await pooled.connection.prepare(query, iterable);
      try {
        return await callback(stmt);
      } finally {
        try {
          await stmt.deallocate();
        } catch (_) {
          hadError = true;
        }
      }
    } catch (e) {
      hadError = true;
      rethrow;
    } finally {
      await _releaseConnection(pooled, hadError: hadError);
    }
  }

  /// Get free connection from this pool (possibly new connection) and invoke callback function with this connection
  ///
  /// After callback completes, connection is returned into pool as idle connection
  /// This function returns callback result
  FutureOr<T> withConnection<T>(
      FutureOr<T> Function(MySQLConnection conn) callback) async {
    int attempt = 0;
    while (true) {
      attempt++;
      final pooled = takeReady() ?? await _getFreeConnection();
      try {
        final result = await callback(pooled.connection);
        final releasing = _releaseConnection(pooled);
        if (releasing != null) {
          await releasing;
        }
        return result;
      } catch (e) {
        await _releaseConnection(pooled, hadError: true);
        if (!_shouldRetry(e, attempt)) {
          rethrow;
        }
        await Future<void>.delayed(_retryDelay(attempt));
      }
    }
  }

  /// See [MySQLConnection.transactional]
  Future<T> transactional<T>(
      FutureOr<T> Function(MySQLConnection conn) callback) async {
    return withConnection((conn) {
      return conn.transactional(callback);
    });
  }

  /// The idle connection next in turn when it needs neither the `SELECT 1`
  /// of [idleTestThreshold] nor replacing, taken without waiting; null
  /// otherwise.
  ///
  /// Daravel: whoever takes it gives it back with [giveBack].
  LentConnection? takeReady() {
    if (_isOver || _idleConnections.isEmpty) {
      return null;
    }
    final pooled = _idleConnections.first;
    final now = DateTime.now();
    if (!pooled.connection.connected ||
        _shouldRecycle(pooled, now) ||
        now.difference(pooled.lastUsed) >= idleTestThreshold) {
      return null;
    }
    _idleConnections.removeAt(0);
    _activeConnections.add(pooled);
    pooled.markBorrowed(now);
    return pooled;
  }

  /// Daravel: the next connection that is free, or a new one while there is
  /// room, for whoever [takeReady] had none. When it has to wait and [isOver]
  /// says at its turn that it needs none any more, it is left out, and this
  /// never ends. Until then it is kept, unless it calls the `leave` that
  /// [waits] was given.
  Future<LentConnection> lend(
          {bool Function()? isOver,
          void Function(void Function() leave)? waits}) =>
      _getFreeConnection(isOver, null, waits);

  /// Daravel: gives back what [takeReady] or [lend] lent; null when that is done, else a
  /// future for the checks after an error or for closing the connection.
  Future<void>? giveBack(LentConnection lent, {bool hadError = false}) =>
      _releaseConnection(lent, hadError: hadError);

  Future<_PooledConnection> _getFreeConnection(
      [bool Function()? isOver,
      int? order,
      void Function(void Function() leave)? waits]) async {
    order ??= _came++;
    while (true) {
      if (_isOver) throw MySQLClientException('Connection closed');
      // if there is idle connection, return it
      if (_idleConnections.isNotEmpty) {
        final pooled = _idleConnections.removeAt(0);
        // Counted as active while it is tested: in no list, it left room
        // for a new connection, and the pool went over maxConnections.
        _activeConnections.add(pooled);
        if (await _ensureConnectionHealthy(pooled)) {
          pooled.markBorrowed();
          return pooled;
        }
        await _retireConnection(pooled);
        continue;
      }

      // we can still open another connection
      if (_mayOpen) {
        try {
          return await _createAndTrackConnection();
        } on _RefusedBesideOthers catch (refusal) {
          // Daravel: the task waits for one of the others, unless the last of
          // them has failed since.
          if (allConnectionsQty + _pendingConnections == 0) {
            Error.throwWithStackTrace(refusal.error, refusal.stackTrace);
          }
          if (_idleConnections.isNotEmpty) continue;
        }
      }

      final waiter = _Waiter(isOver, order, waits);
      _queue(waiter);
      waits?.call(waiter.leave);
      return waiter.turn.future;
    }
  }

  /// Daravel: lets [waiter] wait where it would stand had it waited from the
  /// start.
  void _queue(_Waiter waiter) {
    var before = _waiters.isEmpty ? null : _waiters.last;
    while (before != null && before.order > waiter.order) {
      before = before.previous;
    }
    if (before == null) {
      _waiters.addFirst(waiter);
    } else {
      before.insertAfter(waiter);
    }
  }

  Future<_PooledConnection> _createAndTrackConnection() async {
    if (_isOver) throw MySQLClientException('Connection closed');
    _pendingConnections++;
    final opening = Stopwatch()..start();
    _openings.add(opening);
    var created = false;
    final closes = _closes;
    try {
      late final MySQLConnection conn;
      for (var more = 2;; more--) {
        try {
          conn = await _open(closes);
          break;
        } on OpenAnotherException {
          if (more == 0 || closes != _closes) rethrow;
        }
      }
      _connecting.remove(conn);
      if (closes != _closes) {
        await conn.close();
        throw MySQLClientException('Connection closed');
      }

      conn.openedInAutocommit = conn.autocommit;
      final pooled = _PooledConnection(conn)..markBorrowed();
      _activeConnections.add(pooled);
      _refusal = null;

      conn.onClose(() {
        // Closed by the server: its slot is free for a waiting task.
        final wasIdle = _idleConnections.remove(pooled);
        final wasActive = _activeConnections.remove(pooled);
        if (wasIdle || wasActive) _wakeNextWaiter();
      });

      created = true;
      return pooled;
    } on MySQLServerException catch (error, stackTrace) {
      if (!hasNoConnectionLeft(error)) rethrow;
      _refusedSince = Stopwatch()..start();
      // Before the next task tries: two that count each other's attempt would
      // wait in turn, and ask the server without a pause.
      final others = allConnectionsQty + _pendingConnections - 1;
      if (others == 0) rethrow;
      _askAgainLater();
      onFull?.call(others, error);
      throw _RefusedBesideOthers(error, stackTrace);
    } finally {
      _pendingConnections--;
      _openings.remove(opening);
      // A failed attempt frees its slot without returning a connection; a
      // task waiting for a slot waited forever (after a server restart).
      if (!created) _wakeNextWaiter();
    }
  }

  /// Daravel: a new connection, ready for its first task. It stays among those
  /// that [close] ends until the caller has it.
  Future<MySQLConnection> _open(int closes) async {
    MySQLConnection? opening;
    try {
      final conn = await MySQLConnection.createConnection(
        host: host,
        port: port,
        userName: userName,
        password: _password,
        databaseName: databaseName,
        secure: secure,
        collation: collation,
        securityContext: securityContext,
        onBadCertificate: onBadCertificate,
        verifyServerCertificate: verifyServerCertificate,
        socketTimeout: Duration(milliseconds: timeoutMs),
        allowPublicKeyRetrieval: allowPublicKeyRetrieval,
        serverPublicKey: serverPublicKey,
        autoPreparedStatementCacheCapacity: autoPreparedStatementCacheCapacity,
        zeroDateBehavior: zeroDateBehavior,
        connectAttributes: connectAttributes?.call() ?? const {},
      );

      if (closes != _closes) {
        // The pool was closed during the TCP connect.
        await conn.close();
        throw MySQLClientException('Connection closed');
      }
      _connecting.add(opening = conn);
      await conn.connect(timeoutMs: timeoutMs);
      // Daravel: with a limit as well. A server that stops answering here
      // would keep this place of the pool for ever.
      await () async {
        if (timeZone != null) {
          await conn.execute('SET time_zone = :tz', {'tz': timeZone});
        }
        await onConnectionOpen?.call(conn);
      }()
          .timeout(Duration(milliseconds: timeoutMs), onTimeout: () {
        conn.getSocket().destroy();
        throw TimeoutException(
            'The first statements of a new connection were not answered in time',
            Duration(milliseconds: timeoutMs));
      });
      return conn;
    } catch (error) {
      // Not an error about the work of the task that needed the connection.
      if (closes == _closes &&
          (error is IOException ||
              error is MySQLException ||
              error is TimeoutException)) {
        _refusal = error;
        _sinceRefusal.reset();
      }
      if (opening != null) {
        _connecting.remove(opening);
        // Daravel: nobody else has it. A statement may still be running, which
        // close() refuses.
        try {
          await opening.close().timeout(Duration(milliseconds: timeoutMs));
        } catch (_) {}
        opening.getSocket().destroy();
      }
      rethrow;
    }
  }

  /// Gives [pooled] back; null when that is done, else a future for the
  /// checks after an error or for closing the connection.
  Future<void>? _releaseConnection(_PooledConnection pooled,
      {bool hadError = false}) {
    pooled.markReleased();

    // Daravel: also one that was closed in use, or the next that waits gets it.
    if (pooled.connection.closeOnRelease || !pooled.connection.connected) {
      return _retireConnection(pooled).whenComplete(_wakeNextWaiter);
    }

    if (hadError) {
      pooled.errorCount++;
      return _releaseAfterError(pooled);
    }
    return _returnConnection(pooled);
  }

  Future<void> _releaseAfterError(_PooledConnection pooled) async {
    // Still active (counted) while the SELECT 1 decides its fate.
    if (!await _canReuseAfterError(pooled)) {
      await _retireConnection(pooled);
      _wakeNextWaiter();
      return;
    }
    await _returnConnection(pooled);
  }

  Future<void>? _returnConnection(_PooledConnection pooled) {
    // As the server's last answer said, which after an error is the one to
    // the SELECT 1 above: the server rolls back when the connection ends.
    // With autocommit off, the next one's first write would open one, and
    // with it on, nothing undoes what the next one leaves that fails: each
    // goes on as it was opened, once its transaction has ended.
    if (pooled.connection.transactionOpen ||
        pooled.connection.autocommit != pooled.connection.openedInAutocommit) {
      return _retireConnection(pooled).whenComplete(_wakeNextWaiter);
    }

    _activeConnections.remove(pooled);

    if (_isOver || _shouldRecycle(pooled, pooled.lastUsed)) {
      return _retireConnection(pooled).whenComplete(_wakeNextWaiter);
    }

    if (_nextWaiter() case final waiter?) {
      pooled.markBorrowed();
      _activeConnections.add(pooled);
      waiter.turn.complete(pooled);
      return null;
    }

    _idleConnections.add(pooled);
    return null;
  }

  /// Daravel: takes out the first that still waits.
  _Waiter? _nextWaiter() {
    while (_waiters.isNotEmpty) {
      final waiter = _waiters.first..unlink();
      if (!(waiter.isOver?.call() ?? false)) {
        return waiter;
      }
    }
    return null;
  }

  bool _shouldRetry(Object error, int attempt) {
    // Daravel: nor when nobody knows whether the transaction is saved: again,
    // it would be done twice.
    if (retryOptions.maxAttempts <= attempt ||
        error is UnknownCommitException) {
      return false;
    }

    if (retryOptions.retryIf != null) {
      return retryOptions.retryIf!(error);
    }

    return error is SocketException || error is TimeoutException;
  }

  Duration _retryDelay(int attempt) {
    if (attempt <= 1) {
      return retryOptions.delay;
    }
    return retryOptions.delay * attempt;
  }

  bool _shouldRecycle(_PooledConnection pooled, [DateTime? now]) {
    if ((now ?? DateTime.now()).difference(pooled.openedAt) >=
        maxConnectionAge) {
      return true;
    }
    if (pooled.totalUsage >= maxSessionUse) {
      return true;
    }
    if (pooled.errorCount >= maxErrorCount) {
      return true;
    }
    return false;
  }

  Future<bool> _ensureConnectionHealthy(_PooledConnection pooled) async {
    if (!pooled.connection.connected) {
      return false;
    }

    if (_shouldRecycle(pooled)) {
      return false;
    }

    if (pooled.idleAge >= idleTestThreshold) {
      try {
        // Daravel: with a limit, as after an error. A server that says nothing
        // would keep this place of the pool.
        await pooled.connection
            .execute('SELECT 1')
            .timeout(Duration(milliseconds: timeoutMs));
        pooled.lastUsed = DateTime.now();
      } catch (_) {
        return false;
      }
    }

    return true;
  }

  Future<bool> _canReuseAfterError(_PooledConnection pooled) async {
    if (!pooled.connection.connected) {
      return false;
    }

    try {
      await pooled.connection
          .execute('SELECT 1')
          .timeout(Duration(milliseconds: timeoutMs));
      pooled.lastUsed = DateTime.now();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _retireConnection(_PooledConnection pooled) async {
    _idleConnections.remove(pooled);
    // Counted until closed, so its replacement does not open beside it.
    if (!_activeConnections.contains(pooled)) _activeConnections.add(pooled);
    try {
      if (pooled.connection.connected) {
        await pooled.connection
            .close()
            .timeout(Duration(milliseconds: timeoutMs));
      }
    } catch (_) {}
    pooled.connection.getSocket().destroy();
    _activeConnections.remove(pooled);
  }

  /// Daravel: whether a task gets a connection without waiting: one is idle, or
  /// the pool can open one more.
  bool get hasRoom => _idleConnections.isNotEmpty || _mayOpen;

  /// Daravel: whether the pool may open one more. Not for a second after the
  /// server refused one, as long as there are others to wait for: it would
  /// refuse each task that asks.
  bool get _mayOpen {
    final count = allConnectionsQty + _pendingConnections;
    if (count >= maxConnections) return false;
    if (_refusedSince case final since? when count > 0) {
      if (since.elapsed < _pause) return false;
      _refusedSince = null;
    }
    return true;
  }

  static const Duration _pause = Duration(seconds: 1);

  /// Daravel: since when the server has no connection left to give.
  Stopwatch? _refusedSince;
  Timer? _askAgain;

  /// Daravel: those that wait after the pause ask the server again, though no
  /// other task comes.
  void _askAgainLater() {
    _askAgain?.cancel();
    _askAgain = Zone.root.createTimer(_pause, () {
      _askAgain = null;
      _refusedSince = null;
      if (_waiters.isNotEmpty) _waiters.first.zone.run(_wakeNextWaiter);
    });
  }

  /// Daravel: whether [error] is the server saying that it has no connection
  /// left to give: `max_connections`, `max_user_connections`, or the limit of
  /// one user.
  static bool hasNoConnectionLeft(Object error) =>
      error is MySQLServerException &&
      const {1040, 1203, 1226}.contains(error.errorCode);

  /// Serves the first waiting task, if there is room for it. A connection
  /// that closes can call this twice, and without room the second task would
  /// queue again behind all the others. Whoever has the room calls this when
  /// it is free again.
  void _wakeNextWaiter() {
    if (_waiters.isEmpty) {
      return;
    }

    unawaited(() async {
      while (_waiters.isNotEmpty && hasRoom) {
        final waiter = _nextWaiter();
        if (waiter == null) {
          return;
        }
        try {
          final pooled = await _getFreeConnection(
              waiter.isOver, waiter.order, waiter.waits);
          if (!waiter.turn.isCompleted) {
            waiter.turn.complete(pooled);
          }
          return;
        } catch (error, stackTrace) {
          if (!waiter.turn.isCompleted) {
            waiter.turn.completeError(error, stackTrace);
          }
        }
      }
    }());
  }
}
