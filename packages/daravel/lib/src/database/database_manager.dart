import 'dart:async';
import 'dart:math' as math;

import 'package:meta/meta.dart';

import '../foundation/cancellation.dart';
import '../foundation/clock.dart';
import '../foundation/container.dart';
import '../foundation/detached.dart';
import '../foundation/shared_result.dart';
import '../foundation/exceptions.dart';
import '../foundation/wait_marks.dart';
import '../logging/context.dart';
import '../logging/logger.dart';
import 'column_rows.dart';
import 'body_ends.dart';
import 'database_config.dart';
import 'postgres_driver.dart';
import 'query/query_ast.dart';
import 'query/query_builder.dart';
import 'query/query_grammar.dart';
import 'query/sql_effect.dart';
import 'query_executor.dart';
import 'saved_apart.dart';
import 'savepoint_executor.dart';
import 'sql_bindings.dart';
import 'sqlite_driver.dart';
import 'transaction_level.dart';

/// Manages named connections, Zone-aware transactions with savepoints and
/// raw SQL binding expansion (BLUEPRINT_V2 §5.6, ADR-005).
///
/// `DB.transaction(() async { ... })` stores the transaction executor in a
/// child zone; every query issued inside the callback — directly, via the
/// query builder, models or validation rules — resolves `executor` and
/// therefore joins the transaction without passing it around explicitly.
/// Nested calls create savepoints.
/// Builds the driver of a connection whose `driver` is not built in
/// (`mysql` and `mariadb` come from package:daravel_mysql).
typedef DatabaseDriverFactory = DatabaseDriver Function(
  String name,
  ConnectionConfig connection,
);

/// What [DatabaseManager.obstruct] puts before the work of [connection]:
/// waiting makes the database slow, throwing makes it fail.
/// [holdsConnection] is true inside a transaction of the application, which
/// has its connection of the pool already.
typedef DatabaseObstacle = Future<void> Function(
  String connection, {
  required bool holdsConnection,
});

/// Opens and keeps the database connections, runs transactions
/// (nested ones as savepoints) and after-commit callbacks, and hands out
/// query builders. `DB` is its facade.
final class DatabaseManager {
  /// A manager for [config]'s connections; drivers beyond SQLite and
  /// PostgreSQL are registered through `withDatabaseDriver`.
  DatabaseManager(
    this.config, {
    this._logger,
    Map<String, DatabaseDriverFactory> drivers = const {},
  }) : _driverFactories = drivers;

  final Map<String, DatabaseDriverFactory> _driverFactories;

  /// Zone key under which the active transaction executor is stored.
  static const Symbol transactionKey = #daravel.tx;

  /// Zone key holding the after-commit callbacks of the active transaction.
  static const Object afterCommitKey = #daravelAfterCommit;

  /// Zone key marking the callbacks list of a test baseline transaction.
  static const Object baselineKey = #daravelBaselineTransaction;

  /// Zone key holding the rollback callbacks of the active transaction
  /// level ([afterRollback]).
  static const Object afterRollbackKey = #daravelAfterRollback;

  /// Zone key tracking the savepoint depth of the active transaction.
  static const Symbol depthKey = #daravel.txDepth;

  /// Zone key of the level whose end waits for this work ([holdOpen]).
  static const Symbol _heldKey = #daravel.txHeld;

  /// Zone key of the innermost transaction level, on whatever connection. A
  /// driver has the level of its own statement ([_TransactionScope.asLevel]).
  static const Symbol _scopeKey = #daravel.txInnermost;

  /// The connections it manages.
  final DatabaseConfig config;
  final Logger? _logger;
  final Map<String, DatabaseDriver> _connections = <String, DatabaseDriver>{};
  // Shared by the requests that ask while it opens: a SharedResult, so a
  // connection that fails to open fails every one of them (a failing
  // future would hang those waiting from another request's zone).
  final Map<String, SharedResult<DatabaseDriver>> _connecting =
      <String, SharedResult<DatabaseDriver>>{};

  /// A separate manager whose only (and default) connection is [connection]
  /// under [name], with this manager's registered drivers: for tools that
  /// reach a database outside the configuration (`dartisan db:transfer`).
  /// Close it with [closeAll].
  DatabaseManager forConnection(String name, ConnectionConfig connection) =>
      DatabaseManager(
        DatabaseConfig(
          defaultConnection: name,
          connections: <String, ConnectionConfig>{name: connection},
          logConnections: config.logConnections,
        ),
        logger: _logger,
        drivers: _driverFactories,
      );

  /// A manager with a connection of its own to the database of the default one,
  /// or to that of [connection], which is the same with other options.
  /// Whoever listens to this one hears of its queries.
  @internal
  DatabaseManager beside([ConnectionConfig? connection]) {
    final name = config.defaultConnection;
    return forConnection(name, connection ?? config.connections[name]!)
      .._queryListeners = _queryListeners;
  }

  /// The server sessions the open connections hold, by connection name, for
  /// the drivers that can end them from elsewhere
  /// ([SessionTerminatingDriver]); connections not opened yet and other
  /// drivers are left out. A connection [closeAll] is closing, or left
  /// behind when it did not close in time, is still listed while its
  /// sessions are open: a transaction it holds keeps them, and a
  /// PostgreSQL `LISTEN` connection outlives the pool's close until its
  /// subscription is cancelled (#207).
  Map<String, List<String>> openSessions() {
    final sessions = <String, List<String>>{};
    List<String> add(String name, DatabaseDriver driver) {
      if (driver case final SessionTerminatingDriver terminating) {
        final ids = terminating.sessionIds();
        if (ids.isNotEmpty) {
          (sessions[name] ??= <String>[]).addAll(ids);
        }
        return ids;
      }
      return const [];
    }

    _connections.forEach(add);
    final gone = <DatabaseDriver>[];
    _closing.forEach((driver, closed) {
      if (add(driver.name, driver).isEmpty && closed) {
        gone.add(driver);
      }
    });
    gone.forEach(_closing.remove);
    return sessions;
  }

  /// The names of the open connections on a SQLite file (not `:memory:`),
  /// also one [closeAll] is still closing. Nothing can end them from
  /// elsewhere: a worker isolate killed while it holds one keeps the
  /// file's lock until the process exits (#207).
  List<String> openSqliteFiles() {
    bool onFile(String name, DatabaseDriver driver) =>
        driver.dialect == SqlDialect.sqlite &&
        config.connections[name]?.database != ':memory:';
    return <String>{
      for (final MapEntry(key: name, value: driver) in _connections.entries)
        if (onFile(name, driver)) name,
      for (final MapEntry(key: driver, value: closed) in _closing.entries)
        if (!closed && onFile(driver.name, driver)) driver.name,
    }.toList();
  }

  /// The drivers [closeAll] is closing, or left behind (their close timed
  /// out or failed), with whether their close completed: their sessions
  /// may still be open ([openSessions]), and one whose close completed is
  /// dropped once it lists none.
  final Map<DatabaseDriver, bool> _closing = <DatabaseDriver, bool>{};

  /// Ends the server session [id] of the connection named [connection]
  /// ([openSessions] of another manager, such as a killed worker's) from
  /// this manager's own connection of that name: `pg_terminate_backend`,
  /// `KILL CONNECTION`. True when the server ended it; false for a session
  /// already gone, or a driver that cannot end sessions
  /// ([SessionTerminatingDriver]). [proceed] is asked right before the
  /// session is ended, once the connection is open and one of its pool's
  /// is acquired: `false` ends nothing
  /// ([SessionTerminatingDriver.terminateSession]).
  Future<bool> terminateSession(
    String connection,
    String id, {
    bool Function()? proceed,
  }) async {
    final driver = await this.connection(connection);
    return driver is SessionTerminatingDriver &&
        (proceed == null || proceed()) &&
        await driver.terminateSession(id, proceed: proceed);
  }

  /// How the pools of the open connections are used, by connection name,
  /// for the drivers that say ([PoolReportingDriver]): what
  /// `db_pool_connections` and `db_pool_waiting` show on /metrics.
  Map<String, PoolUsage> poolUsage() => <String, PoolUsage>{
    for (final MapEntry(:key, :value) in _connections.entries)
      if (value case final PoolReportingDriver driver) key: ?driver.poolUsage(),
  };

  /// A connection in logs: its name, then its driver (`[sqlite] (pgsql)`
  /// when `DB_URL` gives the connection named `sqlite` a PostgreSQL URL).
  String _described(String name) =>
      '[$name] (${config.connections[name]?.driver ?? 'unknown'})';

  /// Returns the (lazily connected) driver for [name] or the default
  /// connection.
  Future<DatabaseDriver> connection([String? name]) {
    final connectionName = name ?? config.defaultConnection;
    final existing = _connections[connectionName];
    if (existing != null) {
      return Future<DatabaseDriver>.value(existing);
    }
    final pending = _connecting[connectionName];
    if (pending != null) {
      return pending.value;
    }
    // Read now, not when it begins to open: closeAll may be called before.
    final closes = _closes;
    // In a microtask, so that it is registered below before it can finish:
    // a factory that throws (a secret not there yet) ended it at once, its
    // `finally` removed nothing, and the failure stayed cached for good.
    // Detached: the connection outlives the request that opens it, and its
    // socket's listeners would live on in that request's zone (its log
    // context, its cancellation token; Review #149).
    final shared = SharedResult<DatabaseDriver>(
      () => runDetachedAsync(
        () => Future<DatabaseDriver>.microtask(() async {
          try {
            final driver = _createDriver(connectionName);
            try {
              await driver.connect();
            } catch (error, stack) {
              Error.throwWithStackTrace(
                _explained(driver, connectionName, error),
                stack,
              );
            }
            if (closes != _closes) {
              // closeAll came meanwhile and did not know of it: nothing
              // would close it any more. Listed until it is closed.
              await _close(driver, closeTimeout);
              throw StateError(
                'Database connection ${_described(connectionName)} was '
                'closed while it was opening.',
              );
            }
            _connections[connectionName] = driver;
            _askForWaits(driver);
            if (config.logConnections) {
              _logger?.debug(
                'Database connection ${_described(connectionName)} opened.',
              );
            }
            return driver;
          } on Object catch (error) {
            _noteConnection(error, connectionName);
            rethrow;
          } finally {
            _connecting.remove(connectionName);
          }
        }),
        name: 'database connection [$connectionName]',
      ).value,
    );
    _connecting[connectionName] = shared;
    return shared.value;
  }

  // Copied on write: a query reads them without copying, and a listener
  // removed while they are being called is still called this once.
  List<void Function(QueryExecuted event)> _queryListeners =
      const <void Function(QueryExecuted event)>[];

  /// Calls [listener] after every query (`DB::listen`). Listeners run
  /// synchronously on the query's isolate; keep them cheap.
  ///
  /// Register listeners once (in a service provider's `boot`): each one
  /// runs for every query of the isolate until removed. The returned
  /// function removes this one.
  void Function() listen(void Function(QueryExecuted event) listener) {
    // One of its own for each call: [listener] may be registered twice.
    void entry(QueryExecuted event) => listener(event);
    _queryListeners = [..._queryListeners, entry];
    return () => _queryListeners = [
      for (final other in _queryListeners)
        if (!identical(other, entry)) other,
    ];
  }

  List<_WaitListener> _waitListeners = const <_WaitListener>[];

  /// Calls [listener] with the time that each query which succeeded outside a
  /// transaction waited for a connection of its pool. Cheaper than [listen],
  /// which makes an event of every query: a server asks for this all the time.
  /// The query has its result by then, so an error of [listener] is logged.
  /// The returned function removes it.
  ///
  /// [onlyCounts] says that [listener] neither throws nor starts anything: it
  /// is then called without a look at the zone, for each query pays for that.
  @internal
  void Function() listenPoolWaits(
    void Function(Duration waited) listener, {
    bool onlyCounts = false,
  }) {
    final entry = _WaitListener(listener, onlyCounts: onlyCounts);
    _waitListeners = [..._waitListeners, entry];
    _connections.values.forEach(_askForWaits);
    return () {
      _waitListeners = [
        for (final other in _waitListeners)
          if (!identical(other, entry)) other,
      ];
      _connections.values.forEach(_askForWaits);
    };
  }

  void _askForWaits(DatabaseDriver driver) {
    if (driver case final PoolWaitTeller teller) {
      teller.queryWaited = _waitListeners.isEmpty ? null : _tellWait;
    }
  }

  void _tellWait(Duration waited) {
    for (final entry in _waitListeners) {
      if (entry.onlyCounts) {
        entry.listener(waited);
        continue;
      }
      try {
        // What it starts is no part of the query, nor of work it belongs to.
        PoolWaitProbe.outside(
          () => _outsideHeldWork(() => entry.listener(waited)),
        );
      } catch (error) {
        _logger?.warning('A listener of the pool waits failed: $error');
      }
    }
  }

  void _tellWaitOf(QueryExecuted event) {
    if (event.poolWaitMeasured) {
      _tellWait(event.poolWait);
    }
  }

  List<void Function(TransactionEvent event)> _transactionListeners =
      const <void Function(TransactionEvent event)>[];

  /// Calls [listener] when a transaction or savepoint begins, commits and
  /// rolls back, synchronously; keep it cheap. Register it once; the
  /// returned function removes it.
  void Function() listenTransactions(
    void Function(TransactionEvent event) listener,
  ) {
    void entry(TransactionEvent event) => listener(event);
    _transactionListeners = [..._transactionListeners, entry];
    return () => _transactionListeners = [
      for (final other in _transactionListeners)
        if (!identical(other, entry)) other,
    ];
  }

  void _notifyTransaction(TransactionEvent event) {
    final listeners = _transactionListeners;
    if (listeners.isNotEmpty) {
      _outsideHeldWork(() {
        for (final listener in listeners) {
          listener(event);
        }
      });
    }
  }

  /// [_notifyTransaction] after a rollback: the caller sees the error that
  /// rolled it back, so that of a listener is logged.
  void _notifyRolledBack(DbTransactionRolledBack event) {
    try {
      _notifyTransaction(event);
    } on Object catch (error) {
      _logger?.warning(
        'A listener of a rolled back transaction failed: $error',
      );
    }
  }

  /// Calls [listeners], also when the event comes from the framework's own
  /// work ([holdOpen]): what they start is not part of that work, and a
  /// transaction they leave open must count as open.
  static void _outsideHeldWork(void Function() listeners) =>
      Zone.current[_heldKey] == null
      ? listeners()
      : runZoned(listeners, zoneValues: {_heldKey: null});

  List<DatabaseObstacle> _obstacles = const <DatabaseObstacle>[];

  /// Runs [obstacle] before every statement and every transaction, on all
  /// connections: for tests of how an application behaves on a slow or a
  /// busy database (`Storm` of `daravel_test`). The time it takes counts as
  /// the query's. The returned function removes it.
  void Function() obstruct(DatabaseObstacle obstacle) {
    _obstacles = [..._obstacles, obstacle];
    return () => _obstacles = [
      for (final other in _obstacles)
        if (!identical(other, obstacle)) other,
    ];
  }

  Future<void> _meetObstacles(String connectionName) async {
    final holds = applicationTransactionLevel(connection: connectionName) > 0;
    for (final obstacle in _obstacles) {
      await obstacle(connectionName, holdsConnection: holds);
    }
  }

  /// Removes every query listener.
  void forgetListeners() =>
      _queryListeners = const <void Function(QueryExecuted event)>[];

  static const Symbol _captureKey = #daravel.queryCapture;

  /// Whether [captureQueries] was ever called: until then no zone has the key,
  /// and to find that out a query would look through every zone around it.
  static bool _captures = false;

  /// Runs [body] and returns its result with every query it ran, in this
  /// zone (nested calls each see their own queries): for tests that assert
  /// eager loading removed an N+1.
  Future<(T, List<QueryExecuted>)> captureQueries<T>(
    FutureOr<T> Function() body,
  ) async {
    _captures = true;
    final captured = <QueryExecuted>[];
    final outer = Zone.current[_captureKey] as List<List<QueryExecuted>>?;
    final result = await runZoned(
      () async => body(),
      zoneValues: {
        _captureKey: [...?outer, captured],
      },
    );
    return (result, captured);
  }

  List<_DurationHandler> _durationHandlers = const <_DurationHandler>[];
  final _QueryTime _isolateQueryTime = _QueryTime();

  /// The time of scopes that have ended, and hold nothing any more, while
  /// their work runs on.
  final Expando<_QueryTime> _lateQueryTimes = Expando<_QueryTime>();

  /// Calls [handler] once the queries of the current request, job or
  /// command have taken more than [threshold] in total (Laravel's
  /// `DB::whenQueryingForLongerThan`), once per scope. Register it once;
  /// the returned function removes it.
  void Function() whenQueryingForLongerThan(
    Duration threshold,
    void Function(QueryExecuted event) handler,
  ) {
    final entry = _DurationHandler(threshold, handler);
    _durationHandlers = [..._durationHandlers, entry];
    return () => _durationHandlers = [
      for (final other in _durationHandlers)
        if (!identical(other, entry)) other,
    ];
  }

  /// Time spent in queries by the current request, job or command (the
  /// isolate's total outside a scope).
  Duration get totalQueryDuration => _queryTime().total;

  _QueryTime _queryTime() {
    final Scope? scope;
    try {
      scope = Container.current.currentScope;
    } on StateError {
      return _isolateQueryTime;
    }
    if (scope == null) {
      return _isolateQueryTime;
    }
    if (scope.disposed) {
      return _lateQueryTimes[scope] ??= _QueryTime();
    }
    final existing = scope.record<_QueryTime>();
    if (existing != null) {
      return existing;
    }
    final time = _QueryTime();
    scope.putRecord<_QueryTime>(time);
    return time;
  }

  /// Reports [event] to listeners, captures and duration handlers. Runs in
  /// the zone of the query. When some throw, the others hear of it too, and the
  /// first error is thrown on.
  void _dispatch(QueryExecuted event) {
    (Object, StackTrace)? failure;
    void tell(void Function(QueryExecuted event) listener) {
      try {
        listener(event);
      } on Object catch (error, stack) {
        failure ??= (error, stack);
      }
    }

    final listeners = _queryListeners;
    if (listeners.isNotEmpty) {
      _outsideHeldWork(() => listeners.forEach(tell));
    }
    final captures = Zone.current[_captureKey] as List<List<QueryExecuted>>?;
    if (captures != null) {
      for (final captured in captures) {
        captured.add(event);
      }
    }
    final handlers = _durationHandlers;
    if (handlers.isNotEmpty) {
      final time = _queryTime()..total += event.time;
      for (final entry in handlers) {
        if (time.total > entry.threshold && time.fired.add(entry)) {
          _outsideHeldWork(() => tell(entry.handler));
        }
      }
    }
    if (failure case (final error, final stack)?) {
      Error.throwWithStackTrace(error, stack);
    }
  }

  bool get _observing =>
      _queryListeners.isNotEmpty ||
      _durationHandlers.isNotEmpty ||
      _obstacles.isNotEmpty ||
      _captures && Zone.current[_captureKey] != null;

  /// The active transaction executor of the current zone, or the connection.
  /// While anything listens (listeners, captures, duration handlers) it is
  /// wrapped to report each query.
  Future<QueryExecutor> executor([String? name]) {
    final QueryExecutor? ready;
    try {
      ready = readyExecutor(name);
    } on Object catch (error, stack) {
      return Future<QueryExecutor>.error(error, stack);
    }
    if (ready != null) {
      return Future<QueryExecutor>.value(ready);
    }
    final connectionName = name ?? config.defaultConnection;
    return connection(name).then((executor) {
      // Given up while the connection opened.
      _ensureNotGivenUp('a query on another connection');
      return _guarded(
        _observed(executor, connectionName),
        connectionName,
        null,
        Zone.current[_scopeKey] != null,
      );
    });
  }

  /// What [executor] gives when nothing has to be waited for: in a
  /// transaction, or on a connection that is open. Null else, and then
  /// [executor] opens it.
  @internal
  QueryExecutor? readyExecutor([String? name]) {
    final connectionName = name ?? config.defaultConnection;
    // Looked for once: most queries are outside every transaction.
    final scope = Zone.current[_scopeKey] as _TransactionScope?;
    final level = scope?.levelOn(this, connectionName);
    var executor = level?.executor;
    if (executor == null) {
      scope?.ensureNotGivenUp('a query on another connection');
      executor = _connections[connectionName];
    }
    return executor == null
        ? null
        : _guarded(
            _observed(executor, connectionName),
            connectionName,
            level,
            // Saved at once, whatever becomes of the transaction around.
            scope != null && level == null,
          );
  }

  /// [error] of [driver] on the way to a connection, before anything was sent
  /// on it, or of a transaction that is rolled back for certain: a
  /// [DatabaseUnreachableException] when the server is gone.
  static Object _explained(DatabaseDriver driver, String name, Object error) =>
      error is! QueryException &&
          error is! UnknownCommitException &&
          driver is UnreachableErrors &&
          (driver as UnreachableErrors).isUnreachable(error)
      ? DatabaseUnreachableException(name, error)
      : error;

  /// [executor] turning driver errors into [QueryException]s; [level] is the
  /// one of the transaction it runs in, if any, and [isApart] says that it runs
  /// in none, within one on another connection.
  QueryExceptionExecutor _guarded(
    QueryExecutor executor,
    String connectionName, [
    _TransactionScope? level,
    bool isApart = false,
  ]) => executor is QueryExceptionExecutor
      ? executor
      : QueryExceptionExecutor.of(
          this,
          executor,
          connectionName,
          _connections[connectionName],
          isInTransaction: level == null ? null : () => level.isAllOpen,
          onUnknown: _noteUnknown,
          onDone: isApart
              ? _noteApart
              : level != null && level.traffic.around != null
              ? level.traffic.noteWrite
              : null,
        );

  /// The tables of the `database` cache stores: what is written there is done
  /// again without harm, and says nothing about the work it belongs to.
  static final Set<String> _repeatable = {};

  /// Counts what is written to [tables], those of a cache, as no work that must
  /// not be done twice.
  @internal
  static void mayRepeatWritesTo(Set<String> tables) =>
      _repeatable.addAll(tables);

  /// The one table a statement writes to, of the few shapes that a cache store
  /// has: no script, no join, and no rows of a query.
  static final RegExp _target = RegExp(
    r'^\s*(?:'
    r'(?:insert(?:\s+or)?(?:\s+ignore)?|replace)\s+into\s+([^\s(;,]+)\s*'
    r'\([^()]*\)\s*values\b'
    r'|update\s+([^\s(;,]+)\s+set\b'
    r'|delete\s+from\s+([^\s(;,]+)(?:\s+where\b|\s*$)'
    r')[^;]*$',
    caseSensitive: false,
  );
  static final RegExp _quotes = RegExp('["`]');

  static bool _isRepeatable(String sql) {
    if (_repeatable.isEmpty) {
      return false;
    }
    final match = _target.firstMatch(sql);
    final table = match?[1] ?? match?[2] ?? match?[3];
    return _repeatable.contains(table?.replaceAll(_quotes, ''));
  }

  /// Notes that [sql] may have run without an answer.
  static void _noteUnknown(String sql) {
    if (!_isRepeatable(sql)) {
      _noteUnknownOutcome();
    }
  }

  static void _noteUnknownOutcome() {
    _noteAround(
      Zone.current[_scopeKey] as _TransactionScope?,
      (apart) => apart.isUnknown = true,
    );
  }

  /// Notes that [sql] ran on a connection without a transaction, within one on
  /// another.
  static void _noteApart(String sql, SqlDialect dialect) {
    final level = Zone.current[_scopeKey] as _TransactionScope?;
    // What the innermost ones know, those around them know too.
    final isKnown =
        (level?.traffic.apart.isSaved ?? false) &&
        (SavedApart.of(Scope.current)?.isSaved ?? false);
    if (!isKnown && _writes(sql, dialect)) {
      _noteAround(level, (apart) => apart.isSaved = true);
    }
  }

  static bool _writes(String sql, SqlDialect dialect) =>
      SqlEffect.saves(sql, dialect) && !_isRepeatable(sql);

  /// Notes with [note] in the transactions from [level] out, and in the
  /// request or job.
  static void _noteAround(
    _TransactionScope? level,
    void Function(SavedApart apart) note,
  ) {
    for (var one = level; one != null; one = one.around) {
      note(one.traffic.apart);
    }
    SavedApart.everywhere(note);
  }

  QueryExecutor _observed(QueryExecutor executor, String connectionName) {
    if (executor is ListeningQueryExecutor) {
      return executor;
    }
    final tells = _waitListeners.isNotEmpty && _mustTellWaitsOf(executor);
    return !tells && !_observing
        ? executor
        : ListeningQueryExecutor(
            executor,
            connectionName,
            [if (tells) _tellWaitOf, _dispatch],
            before: _obstacles.isEmpty
                ? null
                : () => _meetObstacles(connectionName),
          );
  }

  /// Whether [executor] is a driver of somebody else that has a pool perhaps,
  /// and whose waits only an event of each query tells.
  static bool _mustTellWaitsOf(QueryExecutor executor) =>
      executor is DatabaseDriver &&
      executor is! PoolWaitTeller &&
      executor is! SqliteDriver;

  /// Whether the default connection has an open transaction body in this
  /// zone. This becomes false before COMMIT completes. Use [afterCommit]
  /// to schedule work that depends on the outcome. See [inTransactionOn].
  bool get inTransaction => inTransactionOn();

  /// Whether this zone has an open transaction body on [connection]
  /// (the default when omitted). Late work sees false after the body ends
  /// or times out, even while the driver is committing or rolling back.
  /// A released savepoint follows its parent for this check and for
  /// callbacks. Its own query executor stays closed.
  bool inTransactionOn([String? connection]) =>
      _reachableScope(connection)?.callbackScope.isClosed == false;

  /// The innermost open level (a transaction, or a savepoint of one) of this
  /// zone on [connection]; null outside a transaction.
  @internal
  Object? transactionOn([String? connection]) =>
      inTransactionOn(connection) ? _reachableScope(connection) : null;

  /// Whether [afterCommit] has an open transaction body to wait for in this
  /// zone, on whatever connection.
  @internal
  bool get callbacksWait => _innermost?.callbackScope.isClosed == false;

  /// Whether [afterCommit] would wait in this zone for a transaction that rows
  /// of [connection] (the default one when `null`) are not part of: the
  /// innermost is on another connection. See [afterCommitOn].
  @internal
  bool callbacksWaitElsewhere(String? connection) =>
      _innermost != null && !identical(_innermost, _activeScope(connection));

  /// Whether the transaction [afterCommit] waits for in this zone has rolled
  /// back, or can only do that (its timeout passed, its work was cancelled).
  @internal
  bool get transactionLost =>
      _innermost?.callbackScope.outcome == _Outcome.rolledBack;

  /// Whether this manager still counts the transaction of the current zone
  /// on [connection] (the default connection when `null`) as open: false
  /// outside one, and once it ended under the zone (PostgreSQL refused a
  /// savepoint, a savepoint rollback failed, its timeout passed,
  /// or its body returned). It runs no query, so no query listener sees
  /// it, and it is the client's bookkeeping only: a transaction the
  /// server rolled back (MySQL on a deadlock) still counts as open until a
  /// savepoint's release or rollback fails. Ask it after running the work
  /// that may have ended the transaction in a savepoint
  /// (`transaction()` inside the transaction).
  bool transactionUsableOn([String? connection]) {
    final scope = _reachableScope(connection);
    return scope != null && !scope.isClosed;
  }

  /// Whether the current zone runs inside a transaction of this manager on
  /// [connection] (the default connection when `null`) that is still open:
  /// [transactionLevel] is above 0. Like [inTransactionOn], but also true in
  /// work left over from a nested transaction that rolled back.
  bool holdsTransactionOn([String? connection]) =>
      transactionLevel(connection: connection) > 0;

  /// The transactions whose body is open in the current zone, the innermost
  /// first: the manager and the connection of each, whatever the manager. For
  /// code that must guard a transaction it was not told of; one that knows
  /// its manager asks [inTransactionOn].
  @internal
  static List<(DatabaseManager, String)> get openTransactions {
    final open = <(DatabaseManager, String)>{};
    var scope = Zone.current[_scopeKey] as _TransactionScope?;
    while (scope != null) {
      if (scope.owner.inTransactionOn(scope.connectionName)) {
        open.add((scope.owner, scope.connectionName));
      }
      scope = scope.around;
    }
    return List.of(open);
  }

  /// The innermost level of the current zone on the connection [name] (the
  /// default one when `null`) of this manager, also from inside a transaction
  /// on another connection: as in Laravel, a connection knows its own
  /// transaction.
  _TransactionScope? _activeScope(String? name) {
    final scope = Zone.current[_scopeKey] as _TransactionScope?;
    return scope?.levelOn(this, name ?? config.defaultConnection);
  }

  /// [_activeScope], unless the zone is that of a body inside it, on another
  /// connection, that has ended ([_TransactionScope.endedInside]): then none.
  _TransactionScope? _reachableScope(String? name) {
    final scope = _activeScope(name);
    return scope?.endedInside == null ? scope : null;
  }

  /// Throws in the zone of a body that was given up, for what it asks, [sql],
  /// of a connection without a transaction around it. A transaction on another
  /// connection inside such a body has an outcome of its own, and goes on.
  static void _ensureNotGivenUp(String sql) =>
      (Zone.current[_scopeKey] as _TransactionScope?)?.ensureNotGivenUp(sql);

  /// The innermost transaction of the current zone on this manager, whatever
  /// its connection: the one a callback belongs to, as in Laravel, whose
  /// `DatabaseTransactionsManager` holds those of every connection and gives
  /// a callback to the last.
  _TransactionScope? get _innermost {
    var scope = Zone.current[_scopeKey] as _TransactionScope?;
    while (scope != null && !identical(scope.owner, this)) {
      scope = scope.around;
    }
    return scope;
  }

  /// Current savepoint depth (0 outside, 1 in the outer transaction) of the
  /// innermost transaction, whatever its connection. See [transactionLevel].
  int get transactionDepth => Zone.current[depthKey] as int? ?? 0;

  /// How many transaction levels are open on [connection] (the default
  /// connection when `null`) in the current zone: 0 outside, 1 in a
  /// transaction, one more for each savepoint inside it (Laravel's
  /// `DB::transactionLevel()`). As in Laravel, the transaction of
  /// [rollbackAfter] (refreshDatabase's) counts:
  /// [applicationTransactionLevel] leaves it out.
  int transactionLevel({String? connection}) => _countLevels(connection);

  /// [transactionLevel] without the transaction of [rollbackAfter]: 0 in
  /// the body of a refreshDatabase test, 1 inside its first [transaction].
  /// Outside such a wrapper, the same as [transactionLevel]. For code that
  /// must own its transaction and checks it is not a savepoint of a
  /// caller's ([inApplicationTransaction]).
  int applicationTransactionLevel({String? connection}) =>
      _countLevels(connection, omitWrapper: true);

  /// Whether a transaction of the application is open on the default
  /// connection: [inTransaction] without the transaction of
  /// [rollbackAfter], false in the body of a refreshDatabase test.
  bool get inApplicationTransaction => applicationTransactionLevel() > 0;

  /// [inApplicationTransaction] on any connection: for work outside the
  /// database that no rollback undoes, whichever of them it comes from. Also
  /// true in work that outlives a transaction which did not commit (its
  /// timeout passed, it was cancelled), or whose commit is not known yet:
  /// what it did before is gone, or may be.
  @internal
  bool get inAnyApplicationTransaction {
    var scope = Zone.current[_scopeKey] as _TransactionScope?;
    while (scope != null) {
      if (!scope.isBaseline) {
        // A released savepoint has the outcome of its parent, which comes too.
        final outcome = scope.isClosed ? scope.outcome : null;
        if (outcome != .committed && outcome != .released) {
          return true;
        }
      }
      scope = scope.around;
    }
    return false;
  }

  int _countLevels(String? name, {bool omitWrapper = false}) {
    var scope = _reachableScope(name);
    var level = 0;
    // Work that outlives a savepoint can still have an open parent.
    while (scope != null && !(omitWrapper && scope.isBaseline)) {
      if (!scope.isClosed) {
        level++;
      }
      scope = scope._parent;
    }
    return level;
  }

  /// Dialect of [name] (or the default connection) without connecting.
  SqlDialect dialectOf([String? name]) {
    final connection = config.connections[name ?? config.defaultConnection];
    if (connection == null) {
      throw ConfigException(
        'Database connection [${name ?? config.defaultConnection}] is not configured.',
      );
    }
    return switch (connection.driver) {
      'sqlite' => SqlDialect.sqlite,
      'pgsql' || 'postgres' || 'postgresql' => SqlDialect.postgres,
      'mysql' => SqlDialect.mysql,
      'mariadb' => SqlDialect.mariadb,
      final other => throw UnsupportedError(
        'Unknown database driver [$other].',
      ),
    };
  }

  /// Query grammar for [name] (or the default connection).
  QueryGrammar grammarFor([String? name]) =>
      QueryGrammar.forDialect(dialectOf(name));

  /// Payloads sent with [notify] on [channel], when the connection delivers
  /// notifications (PostgreSQL's `LISTEN`); `null` otherwise, so callers
  /// poll instead. The stream holds a connection of its own until its
  /// listener cancels.
  Future<Stream<String>?> notifications(
    String channel, {
    String? connection,
  }) async {
    final driver = await this.connection(connection);
    return driver is NotifyingDriver ? driver.listen(channel) : null;
  }

  /// Wakes the [notifications] listeners of [channel], on every machine
  /// connected to the database (PostgreSQL's `NOTIFY`; inside a transaction
  /// it is sent at commit). Nothing on databases without notifications.
  Future<void> notify(
    String channel, [
    String payload = '',
    String? connection,
  ]) async {
    if (dialectOf(connection) == .postgres) {
      await select('SELECT pg_notify(?, ?)', [channel, payload], connection);
    }
  }

  /// Starts a fluent query on [table].
  QueryBuilder table(String table, {String? connection}) =>
      QueryBuilder(this, table, connection: connection);

  /// A raw SQL expression (never bound; use `?` for embedded bindings).
  RawExpression raw(String sql, [List<Object?> bindings = const []]) =>
      RawExpression(sql, [...bindings]);

  /// Runs a raw query. [bindings] may be a `List` (`?` placeholders) or a
  /// `Map` (`:name` placeholders); see [SqlBindings].
  Future<List<Map<String, Object?>>> select(
    String sql, [
    Object? bindings = const <Object?>[],
    String? connection,
  ]) => _bound(
    sql,
    bindings,
    connection,
    (executor, sql, values) => executor.select(sql, values),
  );

  /// Runs a raw statement and returns the affected row count.
  Future<int> statement(
    String sql, [
    Object? bindings = const <Object?>[],
    String? connection,
  ]) => _bound(
    sql,
    bindings,
    connection,
    (executor, sql, values) => executor.execute(sql, values),
  );

  /// Runs [sql] unprepared, as Laravel's `DB::unprepared`: several
  /// statements in one call (a SQL script), or one the server cannot
  /// prepare. [select], [statement] and [insertGetId] run one statement
  /// and refuse more on every built-in driver. Nothing is bound: never
  /// build [sql] from input.
  Future<void> unprepared(String sql, [String? connection]) async =>
      UnpreparedExecutor.run(await executor(connection), sql);

  /// Runs a raw insert and returns the generated id.
  Future<Object?> insertGetId(
    String sql, [
    Object? bindings = const <Object?>[],
    String? connection,
  ]) => _bound(
    sql,
    bindings,
    connection,
    (executor, sql, values) => executor.insertGetId(sql, values),
  );

  /// [run] with the executor of [connection], and [sql] and [bindings] as its
  /// dialect wants them: at once when it is open.
  Future<T> _bound<T>(
    String sql,
    Object? bindings,
    String? connection,
    Future<T> Function(QueryExecutor executor, String sql, List<Object?> values)
    run,
  ) {
    Future<T> on(QueryExecutor executor) {
      final (expanded, values) = _expand(sql, bindings, executor.dialect);
      return run(executor, expanded, values);
    }

    final executor = readyExecutor(connection);
    if (executor == null) {
      return this.executor(connection).then(on);
    }
    try {
      return on(executor);
    } catch (error, stack) {
      // The bindings do not fit: told like every other error of a query.
      return Future<T>.error(error, stack);
    }
  }

  (String, List<Object?>) _expand(
    String sql,
    Object? bindings,
    SqlDialect dialect,
  ) {
    final grammar = QueryGrammar.forDialect(dialect);
    return SqlBindings.expand(
      sql,
      bindings ?? const <Object?>[],
      grammar.parameter,
      dialect: dialect,
    );
  }

  /// The shortest wait before retrying a transaction that hit a deadlock.
  static const Duration retryBaseDelay = Duration(milliseconds: 2);

  /// The longest wait between retries.
  static const Duration retryMaxDelay = Duration(milliseconds: 250);
  static final math.Random _retryRandom = math.Random();

  /// The next wait of a retry, decorrelated jitter: anywhere from the base
  /// to three times [previous]. Fifty isolates that collided do not collide
  /// again on the same microsecond.
  static Duration retryDelay(Duration previous, math.Random random) {
    final base = retryBaseDelay.inMicroseconds;
    final span = previous.inMicroseconds * 3 - base;
    final next = base + random.nextInt(span < 1 ? 1 : span);
    return Duration(
      microseconds: next < retryMaxDelay.inMicroseconds
          ? next
          : retryMaxDelay.inMicroseconds,
    );
  }

  /// Runs [body] in a transaction on [connection] (default when `null`).
  /// Nested calls create a savepoint that is released or rolled back with
  /// the nested callback, also when a transaction on another connection is
  /// open between the two. With [attempts] > 1, deadlocks and serialization
  /// failures retry the whole transaction, after a short random wait.
  /// If a child savepoint cannot roll back, catching its error does not
  /// let this level commit. It rolls back and throws a [StateError].
  ///
  /// Await every nested call. A [body] that returns while one is still open
  /// (or waits for its turn) rolls back too and throws a [StateError] that
  /// names the savepoint, because the nested work has no outcome yet.
  ///
  /// To roll back, throw. A [body] that sent a `ROLLBACK` as SQL and returns
  /// gets a [StateError] that names the statement, and is not run again.
  ///
  /// With a [timeout], a body still running when it passes is given up: its
  /// transaction (or savepoint) rolls back, the connection goes back to the
  /// pool, the call throws [TransactionTimeoutException] (not retried), and
  /// any later query of that body throws it too instead of running. A query
  /// already waiting in the database (on a row lock, say) ends only when the
  /// database lets it go, so pair this with the database's own lock timeout.
  /// On SQLite, which runs one transaction at a time, it also ends the wait for
  /// those before this one; the body then has the whole [timeout] again.
  /// The cancel of the current [CancellationToken] gives the body up in the
  /// same way, with [OperationCancelledException].
  Future<T> transaction<T>(
    Future<T> Function() body, {
    String? connection,
    int attempts = 1,
    Duration? timeout,
  }) async {
    if (timeout != null && timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'must be positive');
    }
    final connectionName = connection ?? config.defaultConnection;
    if (_activeScope(connection) case final parent?) {
      if (_obstacles.isNotEmpty) {
        await _meetObstacles(connectionName);
      }
      return _savepoint(parent, body, timeout);
    }
    // A transaction on another connection this one runs inside.
    final caller = Zone.current;
    final around = caller[_scopeKey] as _TransactionScope?;
    final driver = await this.connection(connection);
    var wait = retryBaseDelay;
    for (var attempt = 1; ; attempt++) {
      // Before the wait for a connection that would then do nothing.
      CancellationToken.current?.throwIfCancelled();
      _ensureNotGivenUp('BEGIN');
      _TransactionScope? attemptScope;
      final T result;
      final probe = PoolWaitProbe();
      final watch = Stopwatch();
      final watched = _transactionListeners.isNotEmpty;
      var begun = false;
      var reached = false;
      Future<T> work(QueryExecutor tx) {
        reached = true;
        if (watched) {
          begun = true;
          _notifyTransaction(
            DbTransactionBeginning(
              connectionName,
              1,
              poolWait: probe.waited,
              poolWaitMeasured: probe.measured,
            ),
          );
          watch.start();
        }
        final scope = _TransactionScope(tx, this, connectionName, around)
          ..calledIn = caller;
        attemptScope = scope;
        return _bounded(
          () => runZoned<Future<T>>(
            _checkedBody(body, scope),
            zoneValues: <Object?, Object?>{
              transactionKey: scope.executor,
              _scopeKey: scope,
              TransactionLevel.zoneKey: scope,
              depthKey: 1,
              afterCommitKey: scope.commits,
              afterRollbackKey: scope.rollbacks,
              if (timeout != null) CancellationToken.limitKey: true,
            },
          ),
          timeout,
          scope,
        ).whenComplete(scope.close);
      }

      // SQLite has one connection, and no pool whose wait has a limit.
      Future<T> begin() => driver is SqliteDriver
          ? driver.transaction<T>(work, timeout: timeout)
          : driver.transaction<T>(work);
      final run = _obstacles.isEmpty
          ? begin
          : () => _meetObstacles(connectionName).then((_) => begin());
      final mark = WaitMark.enter(WaitKind.transaction, connectionName);
      try {
        try {
          result = await (watched ? probe.run(run) : run());
        } finally {
          mark?.leave();
        }
      } catch (error, stack) {
        // Rolled back: what the body did for this attempt is undone (a
        // unique lock taken at dispatch), before any retry runs the body
        // again. Their errors are logged; the transaction's is the one the
        // caller sees.
        final isOwn = !_isOfAnother(connectionName, error);
        final hasEnded = attemptScope?.hasEnded ?? false;
        final again =
            attempt < attempts &&
            isOwn &&
            _isRetryable(driver, error) &&
            // Its work is there already, or may be: also when its body caught
            // the error that said so.
            !hasEnded &&
            !(attemptScope?.traffic.apart.isUnknown ?? false) &&
            !isAfterCommit(error);
        if (!(attemptScope?.isAllOpen ?? true)) {
          // The statement whose error this is did not know: it was on another
          // connection than what is saved, or failed before that ended.
          _noteLater(error);
        }
        if (hasEnded || isUnknownCommit(error)) {
          // A transaction around this one does not take it back either.
          _noteAround(
            around,
            (apart) => hasEnded ? apart.isSaved = true : apart.isUnknown = true,
          );
        }
        if (attemptScope == null) {
          _noteConnection(error, connectionName);
        }
        if (attemptScope case final scope?) {
          _noteEnd(scope, error);
          scope
            ..isUnknown =
                scope._hasReturned &&
                isOwn &&
                isUnknownCommit(error) &&
                !_isOfAnother(connectionName, _endedBy(error))
            ..rolledBack();
          await scope.finish();
          if (again) {
            await _undone(scope.traffic);
          }
        }
        // No connection, no BEGIN: nothing to pair a rollback with.
        if (begun) {
          _notifyRolledBack(
            DbTransactionRolledBack(connectionName, 1, watch.elapsed, error),
          );
        }
        if (!again) {
          if (reached &&
              !(error is Exception &&
                  _endErrors[error] == connectionName &&
                  _isLeftOpen(attemptScope))) {
            // Of the body, which may have had it from a transaction on another
            // connection, or of a transaction that may be saved: no outage
            // that a caller tries again after.
            rethrow;
          }
          final told = _explained(driver, connectionName, error);
          if (reached) {
            _endErrors[told] = connectionName;
          }
          Error.throwWithStackTrace(told, stack);
        }
        _logger?.warning(
          'Transaction attempt $attempt failed with a retryable error; retrying.',
        );
        // Wall clock: a frozen test clock must not slow the retry, and a
        // delay needs no connection, so the others get theirs meanwhile.
        if (!Clock.isFaked) {
          wait = retryDelay(wait, _retryRandom);
          await Future<void>.delayed(wait);
        }
        continue;
      }
      final scope = attemptScope!;
      if (scope.traffic.hasWritten) {
        _noteAround(around, (apart) => apart.isSaved = true);
      }
      scope.committed();
      await scope.finish();
      // Committed. The listeners and callbacks run outside the retry
      // above: one that fails with a deadlock or busy error (a query of its
      // own) must not run the body, and its writes, a second time. A
      // listener that throws still lets the callbacks run.
      try {
        if (watched) {
          _notifyTransaction(
            DbTransactionCommitted(connectionName, 1, watch.elapsed),
          );
        }
      } on Object catch (error) {
        _noteLater(error);
        rethrow;
      } finally {
        final mark = scope.commits.isEmpty
            ? null
            : WaitMark.enter(WaitKind.afterCommit, connectionName);
        try {
          await _runAfterCommitCallbacks(scope.commits);
        } finally {
          mark?.leave();
        }
      }
      return result;
    }
  }

  /// Completes at the next event, when everything that could go on has.
  static Future<void> _nextEvent() {
    final next = Completer<void>();
    // Of the root: a zone of a test may hold its timers back.
    Zone.root.createTimer(Duration.zero, next.complete);
    return next.future;
  }

  /// The errors of [isAfterCommit].
  static final Expando<bool> _laterErrors = Expando<bool>();

  /// Whether [error] is of work that ran after a commit, or of a transaction
  /// in which something was saved on another connection: to run it again would
  /// write that twice.
  @internal
  static bool isAfterCommit(Object error) => causesOf(error).any(
    (one) => (one is Exception || one is Error) && (_laterErrors[one] ?? false),
  );

  /// An [Error] too: a transaction whose body went on after it was lost ends
  /// with one ([LostTransaction]).
  static void _noteLater(Object error) {
    SavedApart.everywhere((apart) => apart.isLate = true);
    if (error is Exception || error is Error) {
      _laterErrors[error] = true;
    }
  }

  /// The errors transactions ended with once their body was through, with the
  /// name of the connection.
  final Expando<String> _endErrors = Expando<String>();

  /// The errors of a connection that did not open, or of a transaction that
  /// did not begin, with the name of the connection: no statement has them.
  final Expando<String> _beginErrors = Expando<String>();

  void _noteConnection(Object error, String connectionName) {
    if (error is Exception) {
      _beginErrors[error] ??= connectionName;
    }
  }

  /// Notes [error] as one of the end of [scope], unless its body threw it.
  void _noteEnd(_TransactionScope scope, Object error) {
    if (error is Exception &&
        (scope._hasReturned || scope._thrown != null) &&
        !identical(error, scope._thrown)) {
      _endErrors[error] ??= scope.connectionName;
    }
  }

  /// Whether a transaction, nested or not, failed with [error] when its body
  /// had ended: at `COMMIT`, or because the connection was gone by then. Not
  /// an error the body threw, nor one from after the transaction.
  @internal
  bool isEndOfTransaction(Object error) =>
      error is Exception && _endErrors[error] != null;

  /// Whether the driver of [scope] knows that nothing of it is saved unless its
  /// `COMMIT` was sent: an [UnknownCommitException] says that, which is no
  /// outage to any driver.
  static bool _isLeftOpen(_TransactionScope? scope) =>
      scope != null && scope.connection is OpenTransaction && scope.isAllOpen;

  /// Waits for the savepoints of a failed attempt whose rollback, callbacks
  /// included, has not ended: a body can end before them when it does not wait
  /// for them all, and the next attempt needs what they give back (the lock of
  /// a unique job). Not for ever: a callback may wait for that attempt.
  Future<void> _undone(_Traffic traffic) => traffic.rollbacks.isEmpty
      ? Future<void>.value()
      : Future.wait([for (final one in traffic.rollbacks) one.future])
            .timeout(
              callbackWaitLimit,
              onTimeout: () {
                _logger?.warning(
                  'A transaction is tried again while rollback callbacks of '
                  'its last attempt still run; what they give back is missing.',
                );
                return const [];
              },
            )
            .then<void>((_) {});

  /// A savepoint under the current level. Savepoints on one connection form
  /// a stack, so siblings started together (`Future.wait`) run one after
  /// another; each gets its own scope for its own children.
  /// What [work] (a transaction's body) gives, which this calls, or
  /// [TransactionTimeoutException] once [timeout] passes without it: [scope]
  /// is then closed first, so the body's later queries fail rather than run
  /// on a connection that has rolled back and gone back to the pool. The
  /// error thrown inside the driver's transaction (or the savepoint) is what
  /// rolls it back. The cancel of the zone's [CancellationToken] does the
  /// same: a body that waits on something else than a query must not keep its
  /// connection and row locks until that ends.
  ///
  /// Nobody waits for the body then. An error it still throws is logged,
  /// unless it only says that the transaction was given up.
  Future<T> _bounded<T>(
    Future<T> Function() work,
    Duration? timeout,
    _TransactionScope scope,
  ) {
    final token = CancellationToken.current;
    if (timeout == null &&
        token == null &&
        !scope.inCallback &&
        scope.call == null) {
      return work();
    }
    final done = Completer<T>();
    Timer? timer;
    CancellationListener? cancelled;
    void settle(void Function() complete) {
      timer?.cancel();
      cancelled?.remove();
      if (!done.isCompleted) {
        complete();
      }
    }

    void giveUp(Object error) => settle(() {
      scope
        ..givenUp = true
        ..close(error);
      done.completeError(error, StackTrace.current);
    });
    scope.giveUp = giveUp;
    final watch = Stopwatch();
    if (timeout != null) {
      watch.start();
      // A Timer, not Clock: a frozen test clock must not stop the guard.
      timer = Timer(
        timeout,
        () => giveUp(TransactionTimeoutException(timeout)),
      );
    }
    cancelled = token?.onCancel(
      () => giveUp(OperationCancelledException(token.reason)),
    );
    // Last: the body may end the one that called it, and so itself, before it
    // gives a future (a `Completer.sync`).
    work().then(
      (value) {
        if (timeout != null && watch.elapsed > timeout) {
          // A body that was busy all the time let no timer run.
          giveUp(TransactionTimeoutException(timeout));
        } else {
          settle(() => done.complete(value));
        }
      },
      onError: (Object error, StackTrace stack) {
        final givenUp = done.isCompleted;
        settle(() => done.completeError(error, stack));
        if (givenUp &&
            error is! OperationCancelledException &&
            error is! TransactionTimeoutException &&
            !identical(error, scope._closedBy)) {
          _logger?.error(
            'The body of a transaction that was given up failed',
            error: error,
            stackTrace: stack,
          );
        }
      },
    );
    return done.future;
  }

  /// [body] between two checks of the zone's [CancellationToken]: work that
  /// was given up (a job past its timeout) neither starts a transaction nor
  /// commits one; the [OperationCancelledException] rolls it back instead.
  /// A nested transaction still open when [body] returns rolls it back too,
  /// once the framework's own work ([holdOpen]) has ended.
  ///
  /// A body on one connection may be ended by one on another, at any point.
  /// There is none at which its caller would not hear of it:
  ///
  ///  - Before [body] is called, while `BEGIN` or `SAVEPOINT` is under way,
  ///    there is no function yet that gives it up. The end closes the scope,
  ///    and the check here, in the same turn as the call, finds that.
  ///  - From the call on there is that function: [_bounded] sets it before it
  ///    calls this. Only a level that nothing but its own connection can end
  ///    has none; its caller is a body that ends with it.
  ///
  /// Nor is there one between the end of [body] and that of the savepoints it
  /// left open on other connections, at which one of them could be released:
  ///
  ///  - What was called before is ended in the turn in which this hears that
  ///    [body] is through, before any wait, and the savepoint asks
  ///    ([_TransactionScope.ensureCalled]) in the turn that sends its
  ///    `RELEASE`. One sent earlier is of a savepoint whose body was through
  ///    before [body] was: from there to the `RELEASE` are more turns than
  ///    from the end of [body] to this.
  ///  - What is called after that is refused ([_Inside.begin]), whether this
  ///    level is still open for work of its own or not.
  Future<T> Function() _checkedBody<T>(
    Future<T> Function() body,
    _TransactionScope scope,
  ) => () async {
    final token = CancellationToken.current;
    token?.throwIfCancelled();
    // The body that called it may have ended while it began, and so may the
    // level that it is a savepoint of.
    if (scope._parent == null) {
      scope.around?.ensureNotGivenUp('BEGIN');
    } else {
      scope
        ..ensureOpen('SAVEPOINT')
        ..ensureCalled('SAVEPOINT');
    }
    final T result;
    try {
      result = await body();
    } catch (error) {
      scope
        .._thrown = error
        ..endInside();
      rethrow;
    }
    // Before the wait below: what the body left open on another connection is
    // over now, however long its own work takes.
    scope
      .._hasReturned = true
      ..endInside();
    final openAtReturn = scope._pending > 0;
    Stopwatch? waited; // One limit for all of it, from here.
    // A nested call of the application may be what that work waits behind,
    // and may never end: not waited for, but refused below.
    var mayFollow = false;
    while (scope._pending == 0 && !scope.isClosed) {
      if (scope._held.isNotEmpty) {
        mayFollow = true;
        try {
          await scope._held.first.ended(waited ??= Stopwatch()..start());
        } on Object catch (error) {
          scope.close(error);
          rethrow;
        }
      } else if (scope._statements > 0) {
        // Success has everything the body began, failure has nothing.
        mayFollow = true;
        scope._waited = waited ??= Stopwatch()..start();
        await (scope._quiet ??= Completer<void>()).future;
      } else if (mayFollow) {
        // What waited for that goes on now: the insert after the select of an
        // `updateOrInsert`, the push of a dispatch.
        mayFollow = false;
        await _nextEvent();
      } else if (scope._parent == null && scope.connection is SeenEnds) {
        final driver = scope.connection as SeenEnds;
        // Null but for a body that caught an error of a certain kind.
        final asked = driver.settleEnds();
        if (asked == null) {
          scope.traffic.see(driver.ends);
          break;
        }
        await asked;
        mayFollow = true;
      } else {
        break;
      }
    }
    // A failed child rollback closed this level even if the body
    // caught the error. Only check on success so an uncaught error
    // reaches the driver and the retry classifier unchanged.
    scope.ensureOpen('COMMIT');
    token?.throwIfCancelled();
    if (scope._lost ?? scope._failedInDriver
        case (final error, final stackTrace)?) {
      scope.close(error);
      Error.throwWithStackTrace(error, stackTrace);
    }
    for (final (unheard, error, stackTrace) in scope._failed) {
      if (unheard()) {
        scope.close(error);
        Error.throwWithStackTrace(error, stackTrace);
      }
    }
    if (scope._pending > 0) {
      // Its writes would commit with this level while its callbacks (jobs,
      // cache invalidations) count as rolled back. Closed with the error,
      // so the nested transaction reports the same cause.
      final nested =
          'a nested transaction '
          '(savepoint ${_savepointName(scope.depth + 1)})';
      final what = openAtReturn
          ? 'its body returned while $nested was still open'
          : '$nested, called after its body had returned, was still open';
      final error = StateError(
        'The transaction was rolled back: $what. Await every DB.transaction '
        'inside DB.transaction.',
      );
      scope.close(error);
      throw error;
    }
    if (scope._parent == null && scope.traffic.hasEnded) {
      if (scope.traffic.unsaved case final statement?) {
        final error = StateError(
          'The body of DB.transaction ended the transaction itself, with '
          '$statement, so its work may be lost, all of it or a part. Look what '
          'is saved before you run it again. Return from the body to commit, '
          'and throw in it to roll back.',
        );
        scope.close(error);
        throw error;
      }
      if (scope.connection case final SqliteDriver driver) {
        driver.bodyHasSaved = true;
      }
    }
    // In the same turn as the check: late work must not open one now.
    scope.close();
    return result;
  };

  /// The zone around every transaction the current one runs in, open or
  /// ended, up to the wrapper of [rollbackAfter]: for work that a body
  /// starts but that is no part of its transaction (the background refresh
  /// of the cache). Its queries wait where they need the connection.
  @internal
  static Zone get outsideTransactions {
    var zone = Zone.current;
    var scope = zone[_scopeKey] as _TransactionScope?;
    while (scope != null && !scope.isBaseline) {
      zone = scope.calledIn;
      scope = zone[_scopeKey] as _TransactionScope?;
    }
    return zone;
  }

  /// The zone around the transactions of the current one that have committed
  /// or rolled back: for work begun in one that goes on after it (a timer).
  /// One that is still ending counts as open.
  @internal
  static Zone get outsideEndedTransactions {
    var zone = Zone.current;
    var scope = zone[_scopeKey] as _TransactionScope?;
    while (scope != null && !scope.isBaseline && scope.outcome != null) {
      zone = scope.calledIn;
      scope = zone[_scopeKey] as _TransactionScope?;
    }
    return zone;
  }

  /// Runs [callback], what is left to do after the commit or the failure of
  /// work in this zone, where its queries work: outside the transactions
  /// around it that are over ([_TransactionScope.isOver]). What else the
  /// application put around the work (a container scope, a zone of its own)
  /// stays around it.
  ///
  /// One that is broken (a savepoint of it could not roll back) runs no query
  /// either, but its body goes on, holds the connection, and may wait for this
  /// call: [callback] then runs when that transaction has ended, and this
  /// returns before. [failure] is what the log says if it fails there.
  ///
  /// With [queries], the connections that [callback] works on, it waits only
  /// for a broken transaction on one of these, and runs now otherwise: outside
  /// one whose body has ended, also while its `COMMIT` is on its way.
  @internal
  static Future<void> afterwards(
    FutureOr<void> Function() callback, {
    String failure = _rollbackFailure,
    List<(DatabaseManager, String?)>? queries,
  }) async {
    var zone = Zone.current;
    var scope = zone[_scopeKey] as _TransactionScope?;
    final left = <_TransactionScope>[];
    while (scope != null &&
        !scope.isBaseline &&
        (scope.isOver ||
            queries != null && scope._isEnded && !scope.isBrokenOn(queries))) {
      left.add(scope);
      zone = scope.endedIn ?? scope.calledIn;
      scope = zone[_scopeKey] as _TransactionScope?;
    }
    if (scope != null &&
        !scope.isBaseline &&
        scope.isClosed &&
        (queries == null || scope.isBrokenOn(queries))) {
      return scope.handOver(callback, failure, queries);
    }
    if (left.isEmpty) {
      return await callback();
    }
    final keys = <Object>[
      transactionKey,
      _scopeKey,
      TransactionLevel.zoneKey,
      depthKey,
      _heldKey,
      afterCommitKey,
      afterRollbackKey,
      for (final level in left)
        if (level._parent case final parent?) (_queueKey, parent),
      // SQLite has one connection, and the transaction may not have ended there
      // yet: a query now waits for that. The other drivers' keys mean nothing
      // on a connection of the pool that the transaction does not hold.
      SqliteDriver.zoneKey,
    ];
    await Zone.current
        .fork(zoneValues: {for (final key in keys) key: zone[key]})
        .run(() async => callback());
  }

  static const String _rollbackFailure =
      'A transaction rollback callback failed';

  /// Runs [work] of the framework that an application need not, or cannot,
  /// await (a dispatch, one insert of the database cache), so that the
  /// transaction it runs in waits for it: a body that returns meanwhile
  /// neither commits without it nor rolls back over a savepoint of its own.
  /// Only for work that ends by itself and runs no code of the application.
  ///
  /// With [orFail], work that takes longer than ten seconds after the body
  /// returned rolls the transaction back with a [StateError] of that text,
  /// instead of committing without it. With [unheard], work that fails rolls
  /// it back with its own error if that returns true once the body has
  /// returned: nothing awaits the work, so nothing else would tell the
  /// application. With [isPart], for work whose caller cannot say so, it is
  /// as with a query: one that fails once the body has returned rolls it
  /// back. Work within such work follows the rule of that. Outside a
  /// transaction [work] just runs. The transaction is that on [connection],
  /// or with [innermost] the one [afterCommit] takes.
  @internal
  Future<T> holdOpen<T>(
    Future<T> Function() work, {
    String? connection,
    bool innermost = false,
    String? orFail,
    bool Function()? unheard,
    bool isPart = false,
  }) {
    final scope =
        (innermost ? _innermost : _reachableScope(connection))?.callbackScope;
    if (scope == null || scope.isClosed) {
      return work();
    }
    final isNoted = unheard != null || isPart && !scope._isInHeldWork;
    final held = _HeldWork(orFail);
    scope._held.add(held);
    Future<T> noted() async {
      try {
        return await work();
      } on Object catch (error, stackTrace) {
        if (unheard != null) {
          if (!scope._isOfGivenUp) {
            scope._failed.add((unheard, error, stackTrace));
          }
        } else {
          await scope._noteLost(() => error, stackTrace);
        }
        rethrow;
      }
    }

    // Work that throws at once, before it gives a future, has ended too.
    return runZoned(
      () => Future<T>.sync(isNoted ? noted : work),
      zoneValues: {_heldKey: _HeldIn(scope)},
    ).whenComplete(() {
      scope._held.remove(held);
      held._done.complete();
    });
  }

  /// [body] in a transaction, for statements the framework sends for what the
  /// application sees as one query. In an open transaction they are a
  /// savepoint, and still follow the rule of a query: a body that returns
  /// without awaiting them has them if they succeed, and rolls back with
  /// their error if they fail. [sql] names them in an error.
  @internal
  Future<T> transactionOfQuery<T>(
    String sql,
    Future<T> Function() body, {
    String? connection,
  }) {
    final scope = _activeScope(connection);
    if (scope == null) {
      return transaction(body, connection: connection);
    }
    return scope.sendSavepoint(
      sql,
      (started) => runZoned(
        () => transaction(() {
          started();
          return body();
        }, connection: connection),
        zoneValues: {_heldKey: _HeldIn(scope)},
      ),
    );
  }

  /// Keeps the transactions of this zone open until the next event, that on
  /// the default connection and the one [afterCommit] takes: for work that
  /// only code of the application stands before, which may take no time.
  @internal
  void holdForNextEvent() {
    if (inTransaction) {
      unawaited(holdOpen(_nextEvent));
    }
    if (callbacksWaitElsewhere(null)) {
      unawaited(holdOpen(_nextEvent, innermost: true));
    }
  }

  /// Runs [work] that is not a query and ends by itself (files deleted on a
  /// disk), as work of the transaction around it: that one is not idle
  /// meanwhile ([callbackWaitLimit]).
  @internal
  Future<T> asActivity<T>(
    Future<T> Function() work, {
    String? connection,
  }) async {
    final traffic = _activeScope(connection)?.traffic?..begin();
    try {
      return await work();
    } finally {
      traffic?.end();
    }
  }

  /// How long an idle transaction of a callback may hold up other work
  /// ([_CallbackTurn]). Set by tests only.
  @internal
  static Duration callbackWaitLimit = _HeldWork._limit;

  static String _savepointName(int depth) => 'daravel_sp_$depth';

  Future<T> _savepoint<T>(
    _TransactionScope parent,
    Future<T> Function() body,
    Duration? timeout,
  ) async {
    final caller = Zone.current;
    // The parent, unless a transaction on another connection is between.
    final around = caller[_scopeKey]! as _TransactionScope;
    final inside = identical(around, parent) || around.isBaseline
        ? null
        : _Inside(parent, parent._isHeldWork);
    _TransactionScope? child;
    Completer<void>? undone;
    Future<T> run(_SavepointQueue queue) async {
      // The level this savepoint would live in has ended (timed out, or its
      // body returned without awaiting this call): a SAVEPOINT now would
      // run outside any transaction, or in the one around it, and commit.
      parent
        ..ensureOpen('SAVEPOINT')
        ..ensureReachable('SAVEPOINT')
        ..tellLost();
      inside?.ensureGoesOn('SAVEPOINT');
      CancellationToken.current?.throwIfCancelled();
      final tx = parent.connection;
      final guarded = _guarded(tx, parent.connectionName, parent);
      final scope =
          _TransactionScope(tx, this, parent.connectionName, around, parent)
            ..calledIn = caller
            ..inCallback = queue.outer != null;
      final depth = scope.depth;
      final name = _savepointName(depth);
      child = scope;
      inside?.scope = scope;
      scope.call = inside;
      queue.open = scope;
      scope.traffic.touch();
      try {
        // This and what ends it below: quick, and never cut half-way.
        await CancellationToken.uncancellable(
          () => parent.asLevel(() => SavepointExecutor.set(guarded, name)),
        );
      } catch (error) {
        scope.rolledBack();
        // PostgreSQL leaves this level aborted on a statement error.
        // There is no child savepoint to roll back to for recovery.
        if (tx.dialect == SqlDialect.postgres) {
          parent.close(
            _TransactionGone(
              'The transaction can no longer be used: creating '
              'savepoint $name failed ($error)',
              parent.connectionName,
              error,
            ),
          );
        }
        rethrow;
      }
      final watch = Stopwatch()..start();
      final T result;
      try {
        // Inside: a listener that throws rolls the savepoint back.
        _notifyTransaction(
          DbTransactionBeginning(parent.connectionName, depth),
        );
        result = await _bounded(
          () => runZoned<Future<T>>(
            _checkedBody(body, scope),
            zoneValues: <Object?, Object?>{
              transactionKey: scope.executor,
              _scopeKey: scope,
              TransactionLevel.zoneKey: scope,
              depthKey: depth,
              afterCommitKey: scope.commits,
              afterRollbackKey: scope.rollbacks,
              if (timeout != null || inside != null || scope.inCallback)
                CancellationToken.limitKey: true,
            },
          ),
          timeout,
          scope,
        ).whenComplete(scope.close);
        // If the parent ended, it rolled back and took the savepoint with
        // it.
        parent.ensureOpen('RELEASE SAVEPOINT');
        scope.ensureCalled('RELEASE SAVEPOINT');
        await CancellationToken.uncancellable(
          () => parent.asLevel(() => SavepointExecutor.release(guarded, name)),
        );
        parent.ensureOpen('RELEASE SAVEPOINT');
      } catch (error) {
        _noteEnd(scope, error);
        scope.rolledBack();
        parent.traffic.rollbacks.add(undone = Completer<void>());
        // A parent that ended took the savepoint with it.
        if (!parent.isClosed) {
          try {
            await CancellationToken.uncancellable(
              () =>
                  parent.asLevel(() => SavepointExecutor.rollbackTo(tx, name)),
            );
          } on Object catch (rollbackError) {
            // The database ended the transaction itself (SQLite on
            // SQLITE_FULL), or the connection broke: the levels above are
            // gone too, so their later queries must fail rather than run
            // outside a transaction. The body's error is still the one
            // the caller sees.
            parent.close(
              _TransactionGone(
                'The transaction can no longer be used: rolling back '
                'savepoint $name failed ($rollbackError) after: $error',
                parent.connectionName,
                // That something may be saved, here or on another connection,
                // outweighs that all of this is gone.
                isUnknownCommit(error)
                    ? _endedBy(error)
                    : guarded.explain(
                        'ROLLBACK TO SAVEPOINT $name',
                        const [],
                        rollbackError,
                      ),
              ),
            );
          }
        }
        _notifyRolledBack(
          DbTransactionRolledBack(
            parent.connectionName,
            depth,
            watch.elapsed,
            error,
          ),
        );
        rethrow;
      }
      if (parent.isBaseline) {
        scope.committed();
      } else {
        scope.released();
      }
      // Outside: the savepoint is released, and a listener that throws finds
      // none to roll back to.
      _notifyTransaction(
        DbTransactionCommitted(parent.connectionName, depth, watch.elapsed),
      );
      return result;
    }

    if (inside != null) {
      parent.ensureReachable('SAVEPOINT');
      inside.begin(around);
    }
    // The callbacks run before the next savepoint of the parent starts: it
    // may need what they give back (the lock of a unique job).
    final whole = parent.runChild(
      (queue, callbacks) async {
        final T result;
        try {
          result = await run(queue);
        } finally {
          if (child case final child? when child.hasCallbacks) {
            await callbacks(child.finish);
          } else {
            child?.endedIn = Zone.current;
          }
          if (undone case final undone?) {
            parent.traffic.rollbacks.remove(undone);
            undone.complete();
          }
          // Also when a listener of the commit threw.
          if (child?.outcome == _Outcome.committed &&
              child!.commits.isNotEmpty) {
            await callbacks(() => _runAfterCommitCallbacks(child!.commits));
          }
        }
        return result;
      },
      held: parent._isHeldWork,
      inside: inside,
    );
    return inside == null
        ? whole
        : whole.whenComplete(() {
            for (
              _TransactionScope? level = around;
              level != null && !identical(level, parent);
              level = level.around
            ) {
              level.inside.remove(inside);
            }
          });
  }

  /// Runs [callback] after the innermost transaction of this zone commits, on
  /// whatever connection it is (Laravel's `DB::afterCommit`). Registrations
  /// between body end and COMMIT wait for the outcome. After commit, late
  /// work runs the callback immediately in the transaction caller's zone
  /// and receives any error. A rollback or timeout discards it.
  ///
  /// The callback runs in the transaction around that one, if there is any
  /// (on another connection): what it registers or writes there follows that
  /// one. When that one is over by then (its timeout passed), it runs outside
  /// it; when that one is broken but its body goes on (a savepoint could not
  /// roll back), once it has ended, and [transaction] does not wait for it.
  ///
  /// A released savepoint follows its parent. Await every child transaction:
  /// a parent whose body returns over an open one rolls back ([transaction]).
  ///
  /// Outside a transaction or directly inside an open [rollbackAfter]
  /// wrapper, the callback runs immediately. An application transaction
  /// inside the wrapper fires its callbacks when its savepoint is released,
  /// as [afterRollback] says for a savepoint.
  Future<void> afterCommit(FutureOr<void> Function() callback) =>
      _afterCommit(_innermost, callback);

  /// [afterCommit] for work that follows rows of [connection] (the default
  /// one when `null`): it waits for the transaction those are part of, also
  /// when one on another connection is open inside it, and for no other.
  @internal
  Future<void> afterCommitOn(
    String? connection,
    FutureOr<void> Function() callback,
  ) async {
    final scope = _activeScope(connection)?..ensureReachable('afterCommit');
    return _afterCommit(scope, callback);
  }

  /// [afterCommit] with a name for [callback], [what] it does, in the log when
  /// it fails.
  @internal
  Future<void> afterCommitTo(String what, FutureOr<void> Function() callback) =>
      _afterCommit(_innermost, callback, what);

  /// What the callbacks of [afterCommitTo] do.
  static final Expando<String> _tasks = Expando();

  /// What the log says when an after-commit callback that does [what] failed.
  static String _commitFailure(String? what) =>
      'An after-commit callback failed${what == null ? '' : ': $what'}';

  Future<void> _afterCommit(
    _TransactionScope? active,
    FutureOr<void> Function() callback, [
    String? what,
  ]) async {
    final scope = active?.callbackScope;
    Future<void> run() => afterwards(callback, failure: _commitFailure(what));
    if (scope == null || (scope.isBaseline && !scope.isClosed)) {
      await callback();
    } else if (scope.outcome == _Outcome.committed && scope.endedIn != null) {
      // As for an on-time callback, queries belong to the caller of
      // transaction(), not to the expired executor of the body.
      // Settle the error in that zone too, then raise it in the
      // awaiter's zone (which may have its own runZonedGuarded).
      final result = scope.endedIn!.run(() => SharedResult<void>(run));
      try {
        await result.value;
      } on Object catch (error) {
        _noteLater(error);
        rethrow;
      }
    } else if (scope.outcome != _Outcome.rolledBack) {
      _tasks[run] = what;
      scope.commits.add(run);
    } else {
      _logger?.debug(
        'Dropped an after-commit callback: the transaction it was registered '
        'from has rolled back.',
      );
    }
  }

  /// Runs [callback] after the innermost transaction of this zone, on whatever
  /// connection it is, rolls back this level, in the caller's zone (for a
  /// savepoint, in one inside it), before [transaction] returns or retries,
  /// and before the next savepoint of the level around it starts. Use it to
  /// undo work outside the database, such as taking a unique job lock. A released savepoint passes its callbacks
  /// to its parent. A commit drops them. A child still open when its parent
  /// ends rolls back with it.
  ///
  /// A registration during rollback waits for cleanup. After rollback,
  /// late registration starts the callback immediately in a usable caller
  /// zone, without waiting for it. Outside a transaction or directly inside
  /// [rollbackAfter] it does nothing. Callback errors are logged and the
  /// remaining callbacks still run. The original rollback error is preserved.
  ///
  /// When the transaction around this one is over by then (its timeout
  /// passed), the callback runs outside it. When it is broken (a savepoint of
  /// it, this one or another, could not roll back), the callback runs once
  /// that one has ended, which is after [transaction] has returned or tried
  /// again: the body goes on and holds the connection, and [callback] may need
  /// it. The lock of a unique job does not wait for that, unless its store
  /// works on that connection.
  ///
  /// A callback that waits for the next savepoint of the level never ends.
  /// A query of the level does not wait for callbacks, but it does wait for a
  /// savepoint called before it. A transaction that a callback started, and
  /// that is still open but has run no query for ten seconds while work
  /// outside the callback waits for it, rolls back with a [StateError]: it
  /// may be waiting for that work.
  void afterRollback(FutureOr<void> Function() callback) =>
      _afterRollback(_innermost, callback);

  /// [afterRollback] for work that follows rows of [connection], as
  /// [afterCommitOn].
  @internal
  void afterRollbackOn(
    String? connection,
    FutureOr<void> Function() callback,
  ) => _afterRollback(
    _activeScope(connection)?..ensureReachable('afterRollback'),
    callback,
  );

  /// [afterRollback] for a [callback] that does not wait for a broken
  /// transaction: it hands over itself what has to ([afterwards]).
  @internal
  void afterRollbackAtOnce(FutureOr<void> Function() callback) {
    _atOnce[callback] = true;
    afterRollback(callback);
  }

  /// [afterRollbackAtOnce] as [afterRollbackOn].
  @internal
  void afterRollbackAtOnceOn(
    String? connection,
    FutureOr<void> Function() callback,
  ) {
    _atOnce[callback] = true;
    afterRollbackOn(connection, callback);
  }

  /// The callbacks of [afterRollbackAtOnce].
  static final Expando<bool> _atOnce = Expando();

  void _afterRollback(
    _TransactionScope? active,
    FutureOr<void> Function() callback,
  ) {
    final scope = active?.callbackScope;
    if (scope == null || scope.isBaseline) {
      return;
    }
    if (scope.outcome == _Outcome.rolledBack) {
      scope.lateRollback(callback);
    } else if (scope.outcome == null) {
      scope.rollbacks.add(callback);
    }
  }

  /// Runs [committed] once every transaction around the current zone has
  /// committed, whatever its connection, or [rolledBack] once one of them has
  /// not, or nobody knows ([isRollbackUnknown]): exactly one of the two, and
  /// neither may throw. Outside a transaction, or directly inside
  /// [rollbackAfter], [committed] runs now.
  @internal
  static Future<void> afterOutcome({
    required Future<void> Function() committed,
    required Future<void> Function() rolledBack,
  }) async {
    // The innermost level of each transaction: it ends as those above it do.
    // They need not end in order: a savepoint of one may be inside another.
    final transactions = <_Traffic>{};
    final open = <_TransactionScope>[];
    Zone? outside;
    var level = Zone.current[_scopeKey] as _TransactionScope?;
    for (; level != null; level = level.around) {
      if (!transactions.add(level.traffic)) {
        continue;
      }
      final scope = level.callbackScope;
      if (scope.isBaseline) {
        continue;
      }
      if (scope.outcome == _Outcome.rolledBack) {
        return scope.lateRollback(rolledBack);
      }
      if (scope.outcome == _Outcome.committed && scope.endedIn != null) {
        outside = scope.endedIn;
      } else {
        open.add(scope);
      }
    }
    if (open.isEmpty) {
      return outside == null ? committed() : outside.run(committed);
    }
    var left = open.length;
    var isTold = false;
    for (final scope in open) {
      scope.commits.add(() async {
        if (--left == 0 && !isTold) {
          isTold = true;
          // Again: this zone may be inside one that has ended.
          await afterOutcome(committed: committed, rolledBack: rolledBack);
        }
      });
      scope.rollbacks.add(() async {
        if (!isTold) {
          isTold = true;
          await rolledBack();
        }
      });
    }
  }

  static const Symbol _unknownKey = #daravel.txUnknown;

  /// In a callback of [afterRollback] or [afterOutcome]: whether nobody knows
  /// that it was a rollback ([UnknownCommitException]). The work may be there,
  /// or appear yet, while the server is still at its COMMIT.
  @internal
  static bool get isRollbackUnknown => Zone.current[_unknownKey] == true;

  /// Whether nobody knows if what [error] ended is saved: it is an
  /// [UnknownCommitException] or an [UnknownWriteException], or was caused by
  /// one.
  @internal
  static bool isUnknownCommit(Object? error) =>
      error != null &&
      causesOf(error).any(
        (one) => one is UnknownWriteException || one is UnknownCommitException,
      );

  /// Also in cancelled work, whose transaction rolls back because of that.
  Future<void> _runRollbackCallbacks(
    List<FutureOr<void> Function()> callbacks, {
    required bool isUnknown,
  }) async {
    for (final callback in callbacks) {
      // The zone of an unknown outcome is the outer one: a callback that is
      // handed over to a broken transaction takes it along.
      Future<void> run() => afterwards(
        callback,
        queries: _atOnce[callback] == true ? const [] : null,
      );
      try {
        await CancellationToken.uncancellable(
          isUnknown == isRollbackUnknown
              ? run
              : () => runZoned(run, zoneValues: {_unknownKey: isUnknown}),
        );
      } on Object catch (error, stackTrace) {
        _logger?.error(_rollbackFailure, error: error, stackTrace: stackTrace);
      }
    }
    callbacks.clear();
  }

  /// Runs every after-commit callback even when one throws: each error is
  /// logged, and the first is rethrown to the caller of `transaction()`
  /// once all have run. Laravel stops at the first (`executeCallbacks` is a
  /// plain `foreach`); with unique locks taken at dispatch that would leave
  /// the next job unpushed and its lock held until `uniqueFor`. A cancel
  /// does not stop them either: the transaction has committed.
  Future<void> _runAfterCommitCallbacks(
    List<FutureOr<void> Function()> callbacks,
  ) async {
    (Object, StackTrace)? first;
    for (final callback in callbacks) {
      try {
        await CancellationToken.uncancellable(callback);
      } on Object catch (error, stackTrace) {
        _logger?.error(
          _commitFailure(_tasks[callback]),
          error: error,
          stackTrace: stackTrace,
        );
        first ??= (error, stackTrace);
      }
    }
    callbacks.clear();
    if (first case (final error, final stackTrace)) {
      _noteLater(error);
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// Runs [body] in a transaction that is always rolled back (Laravel
  /// `RefreshDatabase`). Application transactions inside become savepoints
  /// and their after-commit callbacks fire when they "commit", as they
  /// would without the wrapper. [inTransaction] and [transactionLevel]
  /// count this transaction; [inApplicationTransaction] and
  /// [applicationTransactionLevel] do not.
  ///
  /// A [body] that ends the transaction itself (a script with a `COMMIT`, on
  /// MySQL and MariaDB also a `CREATE TABLE`) and returns gets a [StateError]:
  /// what it wrote may be saved, and nothing here takes that back.
  Future<T> rollbackAfter<T>(
    Future<T> Function() body, {
    String? connection,
  }) async {
    if (_activeScope(connection) != null) {
      throw StateError('rollbackAfter cannot be nested inside a transaction.');
    }
    final connectionName = connection ?? config.defaultConnection;
    final around = Zone.current[_scopeKey] as _TransactionScope?;
    final driver = await this.connection(connection);
    late T result;
    _TransactionScope? baseline;
    try {
      await driver.transaction<void>((tx) {
        final scope = _TransactionScope(tx, this, connectionName, around)
          ..isBaseline = true;
        baseline = scope;
        return runZoned<Future<void>>(
          () async {
            result = await body();
            if (tx case final SeenEnds driver) {
              await driver.settleEnds();
              scope.traffic.see(driver.ends);
            }
            // After a ROLLBACK of its own nothing is left to take back.
            final isUndone = scope.traffic._end == BodyEnd.rolledBack;
            if (scope.hasEnded && (scope._hasSaved || !isUndone)) {
              throw StateError(
                'What ran in DB.rollbackAfter (a test of refreshDatabase) '
                'ended its transaction itself, with '
                '${isUndone ? 'a statement that saves, before its ROLLBACK' : scope.traffic._reason ?? 'a statement of its own'}, so '
                'what it wrote may be saved and is not rolled back. Look what '
                'is left in the database. Run such a test outside that '
                'transaction, on a database of its own.',
              );
            }
            throw const _RollbackSignal();
          },
          zoneValues: <Object?, Object?>{
            transactionKey: scope.executor,
            _scopeKey: scope,
            TransactionLevel.zoneKey: scope,
            depthKey: 1,
            afterCommitKey: scope.commits,
            baselineKey: scope.commits,
          },
        ).whenComplete(scope.close);
      });
    } on _RollbackSignal {
      return result;
    } finally {
      await baseline?.finish();
    }
    return result;
  }

  /// Whether [error], thrown by a statement on [connection], is one a retry
  /// may clear: a deadlock or serialization failure, SQLite busy or locked
  /// (what `transaction(attempts:)` retries). For a statement run alone,
  /// such as a queue row's delete after its job ran.
  Future<bool> isRetryable(Object error, {String? connection}) async =>
      _isRetryable(await this.connection(connection), error);

  /// Whether the open transaction on [connection] cannot go on after [error],
  /// which a query of it threw: PostgreSQL refuses every query after any
  /// error, SQLite rolls back at some by itself (`SQLITE_FULL`), and at a
  /// deadlock or a lock timeout `transaction(attempts:)` starts it again. To
  /// be asked in the zone of the transaction, by what would go on otherwise.
  @internal
  Future<bool> endsTransaction(Object error, {String? connection}) async {
    final driver = await this.connection(connection);
    return error is QueryException && driver.dialect == SqlDialect.postgres ||
        driver is SqliteDriver && driver.rolledBackItself ||
        _isRetryable(driver, error) ||
        !transactionUsableOn(connection);
  }

  /// Whether [error], thrown by a query on [connection], is the database
  /// refusing a value as its column's type (a data exception, SQLSTATE
  /// class 22: PostgreSQL's, or a driver's [DataExceptionErrors]). Route
  /// model binding answers `404` for it.
  Future<bool> isDataException(Object error, {String? connection}) async {
    if (error is DatabaseUnreachableException ||
        error is UnknownWriteException) {
      // It read no value, and asking its driver may be one more try to connect.
      return false;
    }
    final cause = error is QueryException ? error.previous : error;
    return PostgresDriver.isDataException(cause) ||
        switch (await this.connection(connection)) {
          final DataExceptionErrors errors => errors.isDataException(cause),
          _ => false,
        };
  }

  /// Whether [error], thrown by a query on [connection], is the database
  /// refusing the text of a bound value as the type of the column it is
  /// compared with (PostgreSQL's [PostgresDriver.refusedValueCodes], or a
  /// driver's [RefusedValueErrors]). Narrower than [isDataException]: an
  /// error the query's own expressions raise on a row is none.
  /// `cursorPaginate()` reads a cursor refused this way as no cursor.
  Future<bool> isRefusedValue(Object error, {String? connection}) async {
    if (error is DatabaseUnreachableException ||
        error is UnknownWriteException) {
      return false; // As above.
    }
    final cause = error is QueryException ? error.previous : error;
    return PostgresDriver.isRefusedValue(cause) ||
        switch (await this.connection(connection)) {
          final RefusedValueErrors errors => errors.isRefusedValue(cause),
          _ => false,
        };
  }

  /// The first of [tables] that [error], thrown by a query of this manager,
  /// says does not exist (a driver's [MissingTableErrors]); null when it says
  /// anything else.
  @internal
  String? missingTable(Object? error, Iterable<String> tables) {
    final cause = error is TransactionFailure ? error.cause : error;
    if (cause is! QueryException) {
      return null;
    }
    return switch (_connections[cause.connectionName]) {
      final MissingTableErrors errors =>
        tables
            .where((table) => errors.isMissingTableError(cause.previous, table))
            .firstOrNull,
      _ => null,
    };
  }

  /// Logs, as a warning, that `cursorPaginate()` answered the first page
  /// because the database refused a value of the cursor ([error] is that
  /// statement's failure, on [connection]), so the failure leaves a trace
  /// although no exception reaches the application.
  ///
  /// The record names the connection, the database's code of the error
  /// (PostgreSQL's SQLSTATE, or a driver's [RefusedValueErrors.errorCode])
  /// and the ordered [columns] of the query. It holds nothing the client
  /// sent and does not grow with it: not the database's message, which
  /// quotes the refused value, not the statement, its bindings or the
  /// cursor. The code and the columns are cut at a fixed length.
  Future<void> reportRefusedCursorValue(
    QueryException error, {
    required List<String> columns,
    String? connection,
  }) async {
    final logger = _logger;
    if (logger == null) {
      return;
    }
    final cause = error.previous;
    final code =
        PostgresDriver.errorCode(cause) ??
        switch (await this.connection(connection)) {
          final RefusedValueErrors errors => errors.errorCode(cause),
          _ => null,
        };
    logger.warning(
      'A cursor value the database refused; the first page was returned.',
      {
        'connection': error.connectionName,
        'code': _cut(code ?? 'unknown', 32),
        'columns': _cut(columns.join(', '), 256),
      },
    );
  }

  /// [text], or its first [length] characters and `...`.
  static String _cut(String text, int length) =>
      text.length <= length ? text : '${text.substring(0, length)}...';

  /// Whether [error] came from a connection other than [name]. Trying a
  /// transaction on [name] again does not help the one the error ended; the
  /// attempts of that one decide.
  bool _isOfAnother(String name, Object error) {
    final failure = error is TransactionFailure ? error.cause : error;
    final from = switch (failure) {
      QueryException(:final connectionName) => connectionName,
      _TransactionGone(:final connectionName) => connectionName,
      final Exception error => _endErrors[error] ?? _beginErrors[error],
      _ => null,
    };
    return from != null && from != name;
  }

  /// What the driver threw. A package may wrap the statement failure with more
  /// context.
  static Object _causeOf(Object error) {
    final ended = _endedBy(error);
    return ended is QueryException ? ended.previous : ended;
  }

  /// The error of the query, or of the driver, that [error] is around.
  static Object _endedBy(Object error) {
    final failure = error is TransactionFailure ? error.cause : error;
    return failure is _TransactionGone ? failure.cause : failure;
  }

  static bool _isRetryable(DatabaseDriver driver, Object error) {
    if (isUnknownCommit(error)) {
      return false; // Its work may be there already.
    }
    final cause = _causeOf(error);
    return driver.dialect == SqlDialect.postgres &&
            PostgresDriver.isRetryable(cause) ||
        switch (driver) {
          final RetryableErrors retryable => retryable.isRetryableError(cause),
          _ => false,
        };
  }

  /// Whether any connection has been opened.
  bool get hasOpenConnections => _connections.isNotEmpty;

  /// How long [closeAll] waits for one connection by default.
  static const Duration closeTimeout = Duration(seconds: 10);

  /// Closes every open connection, each within [timeout]: a driver that
  /// throws or takes longer (a pool waiting for an abandoned transaction)
  /// is logged and left behind, and the others are still closed. The first
  /// error is rethrown once all were tried; a timeout is only logged.
  ///
  /// A connection still opening is not waited for: it is closed as soon as
  /// it is open, and who asked for it gets a [StateError], also
  /// one who asks only then. Any other opens as usual afterwards, unless
  /// they are refused ([refuseConnections]), as once the application has
  /// shut down.
  Future<void> closeAll({Duration timeout = closeTimeout}) async {
    _closes++;
    final drivers = List<DatabaseDriver>.of(_connections.values);
    _connections.clear();
    for (final driver in drivers) {
      _closing[driver] = false;
    }
    (Object, StackTrace)? failure;
    for (final driver in drivers) {
      final failed = await _close(driver, timeout);
      failure ??= failed;
    }
    if (failure case (final error, final stack)) {
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Takes what a close could not do in place of the log, once that has
  /// closed itself (`Application.shutdown`).
  @internal
  void Function(String message)? onCloseWarning;

  /// Closes [driver] within [timeout], and returns its failure.
  Future<(Object, StackTrace)?> _close(
    DatabaseDriver driver,
    Duration timeout,
  ) async {
    _closing[driver] = false;
    final warn = onCloseWarning ?? _logger?.warning;
    try {
      // Inside the try: a close that throws at once is a failure like
      // another, and the next drivers are still closed.
      final closed = driver.close();
      // A close that outlives the timeout still ends: the driver is
      // dropped then, or, while it still lists a session (a PostgreSQL
      // LISTEN connection), once it lists none ([openSessions]).
      unawaited(
        closed.then<void>((_) {
          if (driver is SessionTerminatingDriver &&
              driver.sessionIds().isNotEmpty) {
            _closing[driver] = true;
          } else {
            _closing.remove(driver);
          }
        }, onError: (_) {}),
      );
      await closed.timeout(timeout);
      if (config.logConnections) {
        _logger?.debug(
          'Database connection ${_described(driver.name)} closed.',
        );
      }
    } on TimeoutException {
      warn?.call(
        'Database connection [${driver.name}] did not close within '
        '$timeout; leaving it behind.',
      );
    } on Object catch (error, stack) {
      warn?.call(
        'Database connection [${driver.name}] failed to close: $error',
      );
      return (error, stack);
    }
    return null;
  }

  /// How many times [closeAll] was called: one still opening compares it.
  int _closes = 0;

  String? _refusal;

  /// The drivers of a database server, built in or registered for these
  /// names: a connection of one with the database `:memory:` is refused.
  static const Set<String> _serverDrivers = {
    'pgsql',
    'postgres',
    'postgresql',
    'mysql',
    'mariadb',
  };

  /// Makes every later attempt to open a connection throw a [StateError]
  /// that says [reason] (`Application.bootForInspection`: tooling that
  /// boots the application to read its registrations must not connect;
  /// `Application.shutdown`: nothing would close them any more).
  /// Connections already open are not touched.
  void refuseConnections(String reason) => _refusal = reason;

  DatabaseDriver _createDriver(String name) {
    final refusal = _refusal;
    if (refusal != null) {
      throw StateError('Database connection [$name] refused: $refusal');
    }
    final connection = config.connections[name];
    if (connection == null) {
      throw ConfigException('Database connection [$name] is not configured.');
    }
    // `:memory:` is SQLite's: on a server connection it is most likely
    // testEnv's default left in place, and the server named in `.env`
    // would be reached with its credentials before the name failed. It is
    // refused everywhere (a production `.env`, `adopt`, an extra
    // connection), and the message says the SQLite way back is for tests
    // only. Refused here,
    // before any driver (a registered one too, as package:daravel_mysql's)
    // is made. Other drivers, an in-process one registered under its own
    // name, may use `:memory:` as they like.
    if (_serverDrivers.contains(connection.driver) &&
        connection.database == ':memory:') {
      throw ConfigException(
        'Database connection ${_described(name)} has the database '
        "`:memory:`, SQLite's in-memory name, which a ${connection.driver} "
        'server does not serve, so it was refused before connecting. Give '
        'it a real database (DB_DATABASE, and DB_HOST). In a test, where '
        'testEnv() sets DB_DATABASE=:memory:, DB_URL=sqlite::memory: '
        'instead runs every built-in connection on SQLite in memory, as '
        'testEnv did before 1.29.',
      );
    }
    final custom = _driverFactories[connection.driver];
    if (custom != null) {
      return custom(name, connection);
    }
    switch (connection.driver) {
      // Built in for now; a later 1.x minor release moves them to
      // package:daravel_sqlite and package:daravel_postgres, registered
      // like MySQL.
      case 'sqlite':
        return SqliteDriver.fromConfig(name, connection);
      case final driver when DatabaseConfig.postgresDrivers.contains(driver):
        return PostgresDriver.fromConfig(name, connection);
      case 'mysql' || 'mariadb':
        throw UnsupportedError(
          'The ${connection.driver} driver is in package:daravel_mysql: add '
          'it to pubspec.yaml and register it in bootstrap/app.dart with '
          ".withDatabaseDriver('${connection.driver}', MySqlDriver.fromConfig).",
        );
      default:
        throw UnsupportedError(
          'Database driver [${connection.driver}] is not available; register '
          'one with ApplicationBuilder.withDatabaseDriver.',
        );
    }
  }
}

/// A transaction that ended under a savepoint. MySQL says why at the
/// savepoint's rollback (a deadlock), and `attempts:` retries for that.
/// Not an [Exception] (no [TransactionFailure]): a later query of the body
/// would throw it wrapped in a [QueryException].
final class _TransactionGone extends StateError implements LostTransaction {
  _TransactionGone(super.message, this.connectionName, this.cause);

  final String connectionName;
  @override
  final Object cause;
}

/// Internal: with a [_TransactionScope], the zone key of the queue that
/// scope's callbacks use ([_TransactionScope.runChild]).
const Object _queueKey = #daravelCallbackQueue;

/// Internal: forces [DatabaseManager.rollbackAfter] to roll back.
final class _RollbackSignal implements Exception {
  const _RollbackSignal();
}

enum _Outcome { committed, rolledBack, released }

/// What the zone of such work has: the level that waits for it, and the one
/// that waits for the work it is part of, on another connection.
final class _HeldIn {
  _HeldIn(this.level)
    : outer = Zone.current[DatabaseManager._heldKey] as _HeldIn?;

  final _TransactionScope level;
  final _HeldIn? outer;
}

/// Work a transaction waits for ([DatabaseManager.holdOpen]).
final class _HeldWork {
  _HeldWork(this._orFail);

  static const Duration _limit = Duration(seconds: 10);

  final String? _orFail;
  final Completer<void> _done = Completer<void>();

  /// Completes when the work has ended, however it did; with [_orFail], it
  /// fails once [waited] passes the limit.
  Future<void> ended(Stopwatch waited) => switch (_orFail) {
    null => _done.future,
    final message => _done.future.timeout(
      waited.elapsed < _limit ? _limit - waited.elapsed : Duration.zero,
      onTimeout: () => throw StateError(message),
    ),
  };
}

/// A call of [DatabaseManager.transaction] that makes a savepoint of [parent],
/// inside a body on another connection, from the call on: it may still wait
/// for its turn.
final class _Inside {
  /// [ofQuery] is whether the call is one of the framework, for a query of the
  /// application.
  _Inside(this.parent, this.ofQuery);

  final _TransactionScope parent;
  final bool ofQuery;

  /// The level, once it has begun.
  _TransactionScope? scope;

  /// What [parent] waits for once the call has ended with the body around it:
  /// the rollback of the savepoint. Not a call its own body left open.
  _HeldWork? leaving;

  /// Whether the call has ended.
  bool isOver = false;

  /// The level whose body made the call and has ended before it.
  _TransactionScope? _endedBy;

  final _HeldIn? _held = Zone.current[DatabaseManager._heldKey] as _HeldIn?;

  /// Whether [level] waits for the call, or for work that it is part of: it
  /// then goes on when the body of [level] has returned.
  bool isWaitedForBy(_TransactionScope level) {
    var held = _held;
    while (held != null && !identical(held.level, level)) {
      held = held.outer;
    }
    return held != null;
  }

  /// Has the levels from [around] to [parent] end the call with their bodies.
  /// Throws when one of these has ended already, also while its level waits for
  /// something that the call is no part of.
  void begin(_TransactionScope around) {
    final levels = <_TransactionScope>[];
    for (
      _TransactionScope? level = around;
      level != null && !identical(level, parent);
      level = level.around
    ) {
      if ((level._hasReturned || level._thrown != null) &&
          !ofQuery &&
          !isWaitedForBy(level)) {
        level.throwEnded('SAVEPOINT');
      }
      levels.add(level);
    }
    for (final level in levels) {
      level.inside.add(this);
    }
  }

  /// Throws for [sql], a statement of the savepoint, once the call was ended.
  void ensureGoesOn(String sql) => _endedBy?.throwEnded(sql);

  /// Ends it: the body of [level], which made the call, has ended.
  void end(_TransactionScope level) {
    // A query that the body left behind is finished.
    if (isOver || leaving != null || ofQuery && !level._isGivenUp) {
      return;
    }
    _endedBy = level;
    if (!ofQuery) {
      parent
        .._pending -= 1
        .._held.add(leaving = _HeldWork(null));
    }
    final scope = this.scope;
    if (scope == null) {
      return; // It does not begin any more ([_TransactionScope.ensureCalled]).
    }
    final error =
        level._closedBy ??
        StateError(
          'The transaction was rolled back: the body of the transaction on '
          'connection "${level.connectionName}" that called it has ended. '
          'Await every DB.transaction inside DB.transaction.',
        );
    // Also one that is closed: it may be broken, with a body that goes on.
    // Does nothing once the body is through.
    final giveUp = scope.giveUp;
    if (giveUp != null) {
      giveUp(error);
    } else if (!scope.isClosed) {
      scope
        ..givenUp = true
        ..close(error);
    }
  }
}

/// One transaction or savepoint level on a [connection].
///
/// Its [executor] (what the zone hands to queries) stops working when the
/// level ends, so a query that outlives it (a missing `await`) fails
/// instead of running outside the transaction. Child savepoints run one at
/// a time ([runChild]), and queries of this level wait while a child is
/// open, so none lands inside a savepoint that is then rolled back.
final class _TransactionScope implements GivenUpLevel {
  _TransactionScope(
    this.connection,
    this.owner,
    this.connectionName,
    this.around, [
    this._parent,
  ]) : depth = (_parent?.depth ?? 0) + 1 {
    executor = _ScopedExecutor(this);
    _parent?._open.add(this);
    if (!identical(around, _parent)) {
      for (var level = around; level != null; level = level.around) {
        level.traffic.hasOthersInside = true;
      }
    }
  }

  /// The driver's transaction executor (shared by every level).
  final QueryExecutor connection;

  /// The manager and connection the transaction runs on: queries of
  /// another connection (or another manager) never join it.
  final DatabaseManager owner;
  final String connectionName;
  final _TransactionScope? _parent;

  /// The innermost level of the zone it was called in, on whatever connection
  /// or manager: for a savepoint its parent, or one that runs inside that.
  final _TransactionScope? around;

  /// The call it comes from, when a body on another connection made that.
  _Inside? call;

  /// The savepoints that the body of this level began, itself or in one inside
  /// it, of levels around it on another connection: they end with that body
  /// ([close]).
  final Set<_Inside> inside = {};

  /// 1 for a transaction, one more for each savepoint inside it.
  final int depth;

  /// This level or the nearest around it that is on [connection] of [manager].
  _TransactionScope? levelOn(DatabaseManager manager, String connection) {
    _TransactionScope? level = this;
    while (level != null &&
        !(identical(level.owner, manager) &&
            level.connectionName == connection)) {
      level = level.around;
    }
    return level;
  }

  /// Whether the body has ended for good: given up, returned or failed, or a
  /// level around it on the connection did. One that is only closed may be
  /// broken, and its body goes on.
  bool get _isEnded =>
      _closed &&
      !isBaseline &&
      (endedIn != null ||
          givenUp ||
          _hasReturned ||
          _thrown != null ||
          (_parent?._isEnded ?? false));

  bool get _isGivenUp => givenUp || (_parent?._isGivenUp ?? false);

  /// The first level from this one to [until], which is left out, whose body
  /// has ended. What the framework still
  /// sends for a query that a body left behind ([ofQuery]) is part of that
  /// query, which is finished unless the body was given up.
  _TransactionScope? firstEnded(
    _TransactionScope until, {
    bool ofQuery = false,
  }) {
    _TransactionScope? level = this;
    _TransactionScope? ended;
    while (level != null && !identical(level, until)) {
      if (ended == null &&
          level._isEnded &&
          (level._isGivenUp || !ofQuery && !(until._isHeldWork))) {
        ended = level;
      }
      level = level.around;
    }
    // Not in a zone of [until] at all: its executor was handed on.
    return identical(level, until) ? ended : null;
  }

  /// The level inside this one, on another connection, that the current zone
  /// belongs to and whose body has ended: nothing of it may come here.
  _TransactionScope? get endedInside => traffic.hasOthersInside
      ? (Zone.current[DatabaseManager._scopeKey] as _TransactionScope?)
            ?.firstEnded(this)
      : null;

  /// Whether the zone is that of a body inside this level that was given up:
  /// what fails there is no failure of this level.
  bool get _isOfGivenUp => endedInside?._isGivenUp ?? false;

  /// Throws for [sql] when the zone is that of a body inside this level that
  /// has ended ([endedInside]).
  void ensureReachable(String sql) => endedInside?.throwEnded(sql);

  Never throwEnded(String sql) => throw _closedBy ?? _finished(sql);

  /// Throws for [sql], a statement of this savepoint, when the body on another
  /// connection that called it has ended.
  void ensureCalled(String sql) {
    if (call case final call?) {
      call.ensureGoesOn(sql);
      around!.firstEnded(call.parent, ofQuery: call.ofQuery)?.throwEnded(sql);
    }
  }

  /// Throws for [sql], which this level or one inside it asks of a connection
  /// without a transaction, when the body was given up, unless it is what that
  /// must still do ([_sparesWork]). A transaction on another connection inside
  /// such a body has an outcome of its own, and goes on.
  void ensureNotGivenUp(String sql) {
    _TransactionScope? level = this;
    while (level != null) {
      if (level._isGivenUp && !level._sparesWork) {
        level.throwEnded(sql);
      }
      if (level._parent == null) {
        return;
      }
      level = level.around;
    }
  }

  /// Whether the current zone does what the body of this level must still do
  /// when it is given up ([CancellationToken.uncancellable]): a lock given
  /// back, a half made row deleted.
  bool get _sparesWork {
    final from = CancellationToken.uncancellableFrom;
    var level = from?[DatabaseManager._scopeKey] as _TransactionScope?;
    while (level != null && !identical(level, this)) {
      level = level.around;
    }
    return level != null;
  }

  @override
  void throwIfGivenUp() => ensureNotGivenUp('a query on another connection');

  /// Runs [statement] so that the driver finds this level in the zone
  /// ([TransactionLevel.current]): the innermost one may be on another
  /// connection.
  Future<R> asLevel<R>(Future<R> Function() statement) {
    return identical(TransactionLevel.current, this)
        ? statement()
        : runZoned(statement, zoneValues: {TransactionLevel.zoneKey: this});
  }

  /// The queries of the whole transaction.
  late final _Traffic traffic = _parent?.traffic ?? _Traffic(this);

  /// Whether its body has ended the transaction with SQL of its own.
  bool get hasEnded =>
      traffic.hasEnded ||
      switch (connection) {
        final OpenTransaction open => open.hasEnded,
        _ => false,
      };

  /// Whether nothing of it is saved before its own `COMMIT`, as far as its
  /// driver knows, and nothing within it on another connection either.
  bool get isAllOpen =>
      !traffic.apart.outlastsRollback &&
      switch (connection) {
        final OpenTransaction open => open.isStillOpen,
        _ => !traffic.hasEnded,
      };

  /// Whether a callback of a savepoint started this one, and the function
  /// that then ends its body with an error ([DatabaseManager._bounded]).
  bool inCallback = false;
  void Function(Object error)? giveUp;

  /// Whether the body was given up (its timeout, a cancel): nothing waits for
  /// it, and the transaction ends without it.
  bool givenUp = false;

  /// Whether the level holds nothing up any more: it has ended, or was given
  /// up. One that is only closed may be broken ([DatabaseManager._savepoint]),
  /// and its body runs on.
  bool get isOver => endedIn != null || givenUp || (_parent?.isOver ?? false);

  /// Whether this level, or one around it, holds one of [connections] although
  /// it is closed.
  bool isBrokenOn(List<(DatabaseManager, String?)> connections) {
    _TransactionScope? level = this;
    while (level != null) {
      if (level.isClosed && !level.isOver) {
        for (final (db, name) in connections) {
          if (identical(db, level.owner) &&
              level.connectionName == (name ?? db.config.defaultConnection)) {
            return true;
          }
        }
      }
      level = level.around;
    }
    return false;
  }

  /// What waits for this level to end ([handOver]).
  final List<Future<void> Function()> _handedOver = [];

  /// Runs [callback] once this level, which is closed, has ended; its error is
  /// logged as [failure].
  void handOver(
    FutureOr<void> Function() callback,
    String failure,
    List<(DatabaseManager, String?)>? queries,
  ) {
    // The body of a savepoint may never end when the level around it has.
    var level = this;
    while (level._parent?.isClosed == true) {
      level = level._parent!;
    }
    final zone = Zone.current;
    final work = Scope.current;
    final context = work == null || work.disposed ? null : Context.carried;
    Future<void> run() => CancellationToken.uncancellable(
      () => DatabaseManager.afterwards(
        callback,
        failure: failure,
        queries: queries,
      ),
    );
    level._handedOver.add(
      () => zone.run(() async {
        try {
          // The body can have ended the scope of this work since, and a scope
          // that has ended refuses what a push of a job needs.
          await (work == null || !work.disposed
              ? run()
              : work.container.runScoped<void>(work.name, (_) {
                  Context.current.hydrate(context);
                  return run();
                }));
        } on Object catch (error, stackTrace) {
          owner._logger?.error(failure, error: error, stackTrace: stackTrace);
        }
      }),
    );
  }

  /// The zone `transaction()` was called in (not set for a test baseline).
  late final Zone calledIn;
  late final QueryExecutor executor;
  bool _closed = false;
  Object? _closedBy;
  final _SavepointQueue _children = _SavepointQueue();

  /// Whether callbacks had a queue of their own here. Until then no zone has
  /// one, and a query need not look.
  bool _hadCallbacks = false;

  /// The queue for a query or savepoint of the current zone: that of the
  /// callbacks it belongs to while they run, else this level's own.
  _SavepointQueue get _queue {
    if (!_hadCallbacks) {
      return _children;
    }
    var queue = Zone.current[(_queueKey, this)] as _SavepointQueue?;
    while (queue != null && queue.ended) {
      queue = queue.outer;
    }
    return queue ?? _children;
  }

  // The executor closes when the body returns. The driver can still
  // fail COMMIT, so registrations remain pending until the outcome is
  // known. A released savepoint follows its parent even for late work.
  final commits = <FutureOr<void> Function()>[];
  final rollbacks = <FutureOr<void> Function()>[];
  bool isBaseline = false;
  _Outcome? outcome;
  Zone? endedIn;

  /// How many of [commits] and of [rollbacks] belong to work that the body has
  /// saved with a `COMMIT` as SQL: a `ROLLBACK` behind that does not take it
  /// back.
  int _savedCommits = 0;
  int _savedRollbacks = 0;

  /// The [rollbacks] of work that it has rolled back with a `ROLLBACK` as SQL,
  /// also when what it did after that is saved.
  final _undone = <FutureOr<void> Function()>[];

  /// Whether the body has saved something with SQL of its own.
  bool _hasSaved = false;

  /// The body has ended the transaction with SQL, and with it the work whose
  /// callbacks were registered since the end before.
  void workEnded({required bool isSaved}) {
    _hasSaved = _hasSaved || isSaved;
    if (outcome != null) {
      return;
    }
    if (!isSaved) {
      commits.length = _savedCommits;
      _undone.addAll(rollbacks.skip(_savedRollbacks));
      rollbacks.length = _savedRollbacks;
    }
    _savedCommits = commits.length;
    _savedRollbacks = rollbacks.length;
  }

  /// Whether it counts as rolled back, but its COMMIT had no answer.
  bool isUnknown = false;

  _TransactionScope get callbackScope =>
      outcome == _Outcome.released ? _parent!.callbackScope : this;

  void committed() {
    outcome = _Outcome.committed;
    rollbacks.clear();
    _parent?._open.remove(this);
  }

  void released() {
    final parent = _parent!;
    outcome = _Outcome.released;
    parent._open.remove(this);
    parent.commits.addAll(commits);
    // A rollback of the enclosing level still undoes this work (ACK 245).
    parent.rollbacks.addAll(rollbacks);
    commits.clear();
    rollbacks.clear();
  }

  void rolledBack([Object? error]) {
    close(error);
    outcome = _Outcome.rolledBack;
    commits.clear();
    _parent?._open.remove(this);
  }

  // Rollback callbacks of the children still open when this level ended.
  // They run when it finishes, without waiting for the child's body (which
  // may never resume).
  List<FutureOr<void> Function()>? _abandoned;

  /// Whether this savepoint has callbacks to run, those after a commit (in a
  /// test baseline) included: one may wait for work of the body that registers
  /// another, which then belongs in their queue ([endedIn], from [finish]).
  bool get hasCallbacks =>
      _abandoned != null ||
      _handedOver.isNotEmpty ||
      switch (outcome) {
        _Outcome.rolledBack => rollbacks.isNotEmpty,
        _Outcome.committed => commits.isNotEmpty,
        _ => false,
      };

  // Called once the driver has returned, or the statement that ended the
  // savepoint (in its turn, see [runChild]), in the zone whose executor is
  // safe for callbacks to use.
  Future<void> finish() async {
    endedIn = Zone.current;
    if (_abandoned case final callbacks?) {
      _abandoned = null;
      await owner._runRollbackCallbacks(callbacks, isUnknown: isUnknown);
    }
    // None is added any more: the level is over.
    for (final run in _handedOver) {
      await run();
    }
    _handedOver.clear();
    if (_undone.isNotEmpty) {
      await owner._runRollbackCallbacks(_undone, isUnknown: false);
    }
    if (outcome == _Outcome.rolledBack && rollbacks.isNotEmpty) {
      await owner._runRollbackCallbacks(rollbacks, isUnknown: isUnknown);
    }
  }

  void lateRollback(FutureOr<void> Function() callback) {
    // The savepoint's caller may itself have ended, for example when
    // it abandoned this child. Find the first usable caller.
    var level = this;
    while (level._parent?.isClosed == true) {
      level = level._parent!;
    }
    final zone = level.endedIn;
    if (zone == null) {
      // A timeout or abandonment can decide the outcome before the
      // driver finishes. Cleanup must still wait for that boundary.
      (level._abandoned ??= []).add(callback);
    } else {
      zone.run(
        () => unawaited(
          owner._runRollbackCallbacks([callback], isUnknown: isUnknown),
        ),
      );
    }
  }

  /// Child savepoints still open: they end with this level.
  final Set<_TransactionScope> _open = <_TransactionScope>{};

  /// Whether the level has ended.
  bool get isClosed => _closed;

  /// Closes the level and every savepoint still open under it; [error] (a
  /// timeout) is what a later query of any of them throws.
  void close([Object? error]) {
    _closedBy ??= error;
    if (!_closed) {
      _close(error);
    }
    // Also when it was closed before: a broken level has a body that goes on.
    if (_isEnded) {
      endInside();
    }
  }

  /// Ends the savepoints on other connections that the body of this level,
  /// which has ended, left open. While the level itself is open it still waits
  /// for work of its own: what is part of that goes on, and may yet be given
  /// up with the level.
  void endInside() {
    if (inside.isEmpty) {
      return;
    }
    for (final one in List.of(inside)) {
      if (_closed || !(one.ofQuery || one.isWaitedForBy(this))) {
        inside.remove(one);
        one.end(this);
      }
    }
  }

  void _close(Object? error) {
    _closed = true;
    for (final turn in _waiting) {
      // Later: a query goes on at once, and so may the code that awaits it.
      scheduleMicrotask(turn.complete);
    }
    _waiting.clear();
    if (error != null || isBaseline) {
      // A timeout, a failed savepoint or the end of the test wrapper
      // already rules out commit, even before the driver returns.
      outcome = _Outcome.rolledBack;
    }
    for (final child in List<_TransactionScope>.of(_open)) {
      // A broken level ends later, and has its children no more by then.
      inside.addAll(child.inside);
      child.inside.clear();
      child.rolledBack(_closedBy);
      final abandoned = _abandoned ??= [];
      if (child._abandoned case final descendants?) {
        abandoned.addAll(descendants);
        child._abandoned = null;
      }
      abandoned.addAll(child.rollbacks);
      child.rollbacks.clear();
      _handedOver.addAll(child._handedOver);
      child._handedOver.clear();
      if (child.call != null) {
        // The body that waits for it, on another connection, goes on.
        child.giveUp?.call(child._closedBy ?? _finished('SAVEPOINT'));
      }
    }
    _open.clear();
  }

  /// Throws when the level has ended: its timeout, or a [StateError] for
  /// [sql], a statement that outlived it.
  void ensureOpen(String sql) {
    if (_closed) {
      final closedBy = _closedBy;
      if (closedBy != null) {
        throw closedBy;
      }
      throw _finished(sql);
    }
  }

  static StateError _finished(String sql) => StateError(
    'A query ran after its transaction finished; await every query '
    'inside DB.transaction: $sql',
  );

  /// Child transactions called and not ended, held work included.
  int _running = 0;

  /// The calls that wait for their turn, for [close] to end the wait. A
  /// listener on one future of the level would stay until the level ends,
  /// for each savepoint of a long import.
  final Set<Completer<void>> _waiting = {};

  /// Child transactions called and not ended, one waiting for its turn in
  /// [runChild] included, those of [_held] work left out.
  int _pending = 0;

  /// The framework's own work this level waits for before it ends
  /// ([DatabaseManager.holdOpen]).
  final Set<_HeldWork> _held = {};

  /// Held work that failed: whether the application still has not asked for
  /// its outcome, and the error.
  final List<(bool Function() unheard, Object, StackTrace)> _failed = [];

  /// When the child savepoints called so far have ended, or this level has:
  /// behind one that hangs, a call would wait for ever although the level's
  /// timeout passed. Check that the level is open afterwards.
  Future<void> _turnOf(_SavepointQueue queue) {
    if (_running == 0) {
      return queue.last;
    }
    return _orClosed(queue.last, Completer<void>());
  }

  /// Completes [turn] when [before] has completed or this level has ended.
  Future<void> _orClosed(Future<void> before, Completer<void> turn) {
    if (_closed) {
      turn.complete();
      return turn.future;
    }
    _waiting.add(turn);
    unawaited(
      before.then((_) {
        if (_waiting.remove(turn)) {
          turn.complete();
        }
      }),
    );
    return turn.future;
  }

  /// Runs a savepoint, [body], when those queued before it have ended.
  ///
  /// [body] runs its callbacks with the function it is given, once the
  /// statement that ends the savepoint has run. The savepoints queued after
  /// it wait for them; queries do not ([send]). So what the callbacks ask of
  /// this level gets a queue apart: in the level's it would wait for those
  /// savepoints, and so for itself.
  Future<T> runChild<T>(
    Future<T> Function(
      _SavepointQueue queue,
      Future<void> Function(Future<void> Function()) callbacks,
    )
    body, {
    bool held = false,
    _Inside? inside,
  }) {
    final queue = _queue;
    final turn = _turnOf(queue);
    final done = Completer<void>();
    // Sync: the queries that waited are sent before a callback, or the next
    // savepoint, can open a savepoint they would land in.
    final free = Completer<void>.sync();
    queue
      ..last = done.future
      ..free = free
      ..callbacks?.savepointWaits();
    _running++;
    if (!held) {
      _pending++;
    }
    _CallbackTurn? apart;
    void closed() {
      if (!free.isCompleted) {
        queue.open = null;
        free.complete();
      }
    }

    void end() {
      closed();
      apart?.end();
      _running--;
      done.complete();
    }

    return turn
        .then(
          (_) => body(queue, (callbacks) {
            closed();
            _hadCallbacks = true;
            final own = apart ??= _CallbackTurn(this, queue, done.future);
            return runZoned(
              callbacks,
              zoneValues: {(_queueKey, this): own.queue},
            );
          }),
        )
        .whenComplete(() {
          inside?.isOver = true;
          if (inside?.leaving case final work?) {
            _held.remove(work);
            work._done.complete();
          } else if (!held) {
            _pending--;
          }
          // The turn lasts until the savepoints that callbacks began and did
          // not await have ended; the caller does not wait for those.
          final own = apart;
          own == null ? end() : unawaited(_endOf(own.queue).whenComplete(end));
        });
  }

  /// Ends the [queue] of callbacks once its savepoints have ended, or this
  /// level has: what comes later belongs in the queue around it.
  Future<void> _endOf(_SavepointQueue queue) async {
    for (Future<void>? seen; !identical(seen, queue.last);) {
      seen = queue.last;
      await _turnOf(queue);
    }
    queue.ended = true;
  }

  /// Runs a query, [run], of this level when the savepoints called before it
  /// have ended. Their callbacks may still run, and may wait for it.
  ///
  /// Nothing may come between the end of that wait and [run]: a savepoint
  /// could open there.
  ///
  /// The body need not wait for a query, but the level does: one that fails
  /// once the body has returned has nobody else to tell, and what was to be
  /// kept with it must not be.
  Future<R> send<R>(
    String sql,
    List<Object?> bindings,
    Future<R> Function() run, {
    bool isScript = false,
  }) async {
    _ensureTakes(sql);
    _statements++;
    try {
      final queue = _queue;
      if (queue.untilFree case final free?) {
        final waiting = Stopwatch()..start();
        queue
          ..queries.add(waiting)
          ..callbacks?.waitedFor();
        _behind++;
        try {
          await _orClosed(free, Completer<void>.sync());
        } finally {
          _behind--;
          queue.queries.remove(waiting);
        }
        ensureOpen(sql);
        // One called by a body that has returned meanwhile is finished.
        if (_isOfGivenUp) {
          ensureReachable(sql);
        }
      }
      traffic.begin();
      try {
        final result = await asLevel(run);
        traffic.noteEnd(sql, connection, isScript: isScript);
        return result;
      } catch (_) {
        traffic.noteEnd(sql, connection, isScript: isScript, hasFailed: true);
        rethrow;
      } finally {
        traffic.end();
      }
    } catch (error, stack) {
      if (!_isInHeldWork) {
        await _noteLost(
          () => owner
              ._guarded(connection, connectionName, this)
              .explain(sql, bindings, error),
          stack,
        );
      }
      rethrow;
    } finally {
      _statementEnded();
    }
  }

  /// [send] for a query of the application that takes a savepoint of its own,
  /// which [run] opens. It calls the function it is given when it has begun.
  Future<R> sendSavepoint<R>(
    String sql,
    Future<R> Function(void Function() started) run,
  ) async {
    _ensureTakes(sql);
    _statements++;
    _behind++;
    var waits = true;
    void started() {
      if (waits) {
        waits = false;
        _behind--;
      }
    }

    try {
      return await run(started);
    } catch (error, stack) {
      if (!_isInHeldWork) {
        await _noteLost(() => error, stack);
      }
      rethrow;
    } finally {
      started();
      _statementEnded();
    }
  }

  /// Throws when the level takes no query, [sql], any more.
  void _ensureTakes(String sql) {
    ensureOpen(sql);
    ensureReachable(sql);
    if (_isLate && !_isHeldWork) {
      final error = _finished(sql);
      _lost ??= (error, StackTrace.current);
      throw error;
    }
    if (hasFailed && !_isHeldWork) {
      tellLost();
      throw StateError(
        'The transaction has failed: a query that its body left behind did. '
        'Nothing more of it is sent: $sql',
      );
    }
  }

  /// Throws the error of a query that a body inside this one, which goes on,
  /// has left behind: it hears of it at the next thing it asks.
  void tellLost() {
    if (_hasReturned) {
      return;
    }
    for (_TransactionScope? level = this; level != null;) {
      if (level._lost case (final error, final stack)?) {
        Error.throwWithStackTrace(error, stack);
      }
      level = level._parent;
    }
  }

  void _statementEnded() {
    // One behind a savepoint that nobody may end is not waited for: the level
    // fails for that savepoint.
    if (--_statements == 0 || _pending > 0 && _statements == _behind) {
      _quiet?.complete();
      _quiet = null;
    }
  }

  /// Notes [error], of something the body began, when the body has returned
  /// without waiting for it. It may have failed at once: by the next event a
  /// body that does not wait has returned, and one that waits cannot have.
  Future<void> _noteLost(Object Function() error, StackTrace stack) async {
    if (!_isAbandoned && !_closed) {
      await DatabaseManager._nextEvent();
    }
    if (_isAbandoned && !_closed && !_isOfGivenUp) {
      _lost ??= (error(), stack);
    }
  }

  @override
  bool get isLeftBehind => _isAbandoned && !_isInHeldWork;

  /// Whether the body that began the work of this zone has ended without it:
  /// that of this level has returned, or that of one inside it, on whatever
  /// connection, has returned or thrown.
  bool get _isAbandoned {
    if (_hasReturned) {
      return true;
    }
    var level = Zone.current[DatabaseManager._scopeKey] as _TransactionScope?;
    var ended = false;
    while (level != null && !identical(level, this)) {
      ended = ended || level._hasReturned || level._thrown != null;
      level = level.around;
    }
    return level != null && ended;
  }

  @override
  void failed(Object error, StackTrace stackTrace) =>
      _failedInDriver ??= (error, stackTrace);

  @override
  bool get hasFailed =>
      _lost != null || _failedInDriver != null || (_parent?.hasFailed ?? false);

  /// The first failure as the driver told it, before [_lost] has it.
  (Object, StackTrace)? _failedInDriver;

  /// Whether the current zone does work the level waits for by itself, which
  /// has its own rule for errors ([DatabaseManager.holdOpen]).
  bool get _isHeldWork {
    var held = Zone.current[DatabaseManager._heldKey] as _HeldIn?;
    while (held != null && !identical(held.level, this)) {
      held = held.outer;
    }
    return held != null;
  }

  /// [_isHeldWork], also when a level inside this one, on another connection,
  /// is what waits for the work: that one has the rule for its errors.
  bool get _isInHeldWork {
    for (
      var held = Zone.current[DatabaseManager._heldKey] as _HeldIn?;
      held != null;
      held = held.outer
    ) {
      _TransactionScope? level = held.level;
      while (level != null && !identical(level, this)) {
        level = level.around;
      }
      if (level != null) {
        return true;
      }
    }
    return false;
  }

  /// Queries of this level that have not ended, and how many of those wait
  /// for a savepoint to end.
  int _statements = 0;
  int _behind = 0;
  Completer<void>? _quiet;

  /// Whether the body has returned. What it left behind may still ask for
  /// more while the level waits for it, but not for ever ([_isLate]).
  bool _hasReturned = false;
  bool get _isLate =>
      (_waited?.elapsed ?? Duration.zero) > DatabaseManager.callbackWaitLimit;

  /// How long the level has waited for it.
  Stopwatch? _waited;

  /// What the body threw instead.
  Object? _thrown;

  /// The first query that failed after that, as its caller was told.
  (Object, StackTrace)? _lost;
}

/// The queries of a transaction and its savepoints, and what counts as one
/// ([DatabaseManager.asActivity]): how long none has run.
final class _Traffic {
  _Traffic(this._transaction);

  /// The level of the transaction itself.
  final _TransactionScope _transaction;

  /// The level on another connection the transaction runs in, if any.
  _TransactionScope? get around => _transaction.around;

  /// What a rollback of the transaction does not take back.
  final SavedApart apart = SavedApart();

  /// Whether it has written, when that is asked for ([around]).
  bool hasWritten = false;

  void noteWrite(String sql, SqlDialect dialect) =>
      hasWritten = hasWritten || DatabaseManager._writes(sql, dialect);

  /// Whether its body has ended the transaction with SQL of its own, also when
  /// another one is open by now.
  bool get hasEnded => _end != null;

  /// What it did that with, when the last end is not known to have saved what
  /// was open; null else.
  String? get unsaved => _end == BodyEnd.saved ? null : _reason;
  BodyEnd? _end;
  String? _reason;

  /// Of a driver that does not see it: what the texts say.
  BodyEnds? _read;

  /// Whether its body is a migration's, which may end its own transaction, as a
  /// dump with a `COMMIT` in it does.
  bool _isOfMigration = false;

  /// Notes what [sql], which ran on [connection] or failed there, did to the
  /// transaction. What its driver sees counts, and the text for the rest.
  void noteEnd(
    String sql,
    QueryExecutor connection, {
    required bool isScript,
    bool hasFailed = false,
  }) {
    if (connection case final SeenEnds driver) {
      see(driver.ends);
      return;
    }
    if (Zone.current[#daravelMigration] != null) {
      return;
    }
    final open = connection is OpenTransaction
        ? connection as OpenTransaction
        : null;
    if (open != null && hasFailed && !open.hasEnded) {
      return;
    }
    final ends = _read ??= BodyEnds(connection.dialect);
    ends.ran(sql, isScript: isScript, isOpen: null, hasFailed: hasFailed);
    if (open != null &&
        open.hasEnded &&
        !hasFailed &&
        ends.last == BodyEnd.none) {
      // The text does not tell that it ended, as a procedure's does not. Where
      // it does, another one may be open by now (`COMMIT AND CHAIN`), of which
      // [OpenTransaction.hasEnded] says nothing.
      ends.answered(isOpen: false);
    }
    see(ends);
  }

  /// Notes the last of [ends].
  void see(BodyEnds ends) {
    if (ends.last == BodyEnd.none || _isOfMigration) {
      return;
    }
    if (Zone.current[#daravelMigration] != null) {
      _isOfMigration = true;
      return;
    }
    _end = ends.last;
    _reason = ends.reason;
    final first = ends.takeFirst();
    if (first != BodyEnd.none) {
      _transaction.workEnded(isSaved: first == BodyEnd.saved);
    }
  }

  /// The savepoints that roll back, until their callbacks have run.
  final Set<Completer<void>> rollbacks = {};

  /// Whether a transaction or savepoint on another connection was ever begun
  /// inside. Until then no query need look for one that has ended.
  bool hasOthersInside = false;

  int _running = 0;
  final Stopwatch _since = Stopwatch()..start();

  void begin() => _running++;

  void end() {
    _running--;
    touch();
  }

  void touch() => _since.reset();

  Duration get idle => _running > 0 ? Duration.zero : _since.elapsed;
}

/// Savepoints of one level, one after the other: on a connection they form a
/// stack.
final class _SavepointQueue {
  _SavepointQueue([this.outer]);

  /// For the queue of callbacks: the one their savepoint is in.
  final _SavepointQueue? outer;

  /// Completes when the savepoints queued so far have ended, their callbacks
  /// included.
  Future<void> last = Future<void>.value();

  /// Completes when the statement that ends the last savepoint has run.
  Completer<void>? free;

  /// The savepoint of this queue that is open on the connection.
  _TransactionScope? open;

  /// The callbacks that run now, of a savepoint in this queue.
  _CallbackTurn? callbacks;

  /// How long each query that waits for a savepoint has waited, the first
  /// one first.
  final Set<Stopwatch> queries = {};

  /// The savepoint open on the connection, in this queue or in one of the
  /// callbacks that run.
  _TransactionScope? get openNow {
    for (_SavepointQueue? queue = this; queue != null;) {
      if (queue.open case final open?) {
        return open;
      }
      queue = queue.callbacks?.queue;
    }
    return null;
  }

  /// What a query has to wait for, so that it lands in no savepoint of this
  /// queue or of the callbacks that run; null when none is open or queued.
  Future<void>? get untilFree {
    for (_SavepointQueue? queue = this; queue != null;) {
      if (queue.free case final free? when !free.isCompleted) {
        return free.future;
      }
      queue = queue.callbacks?.queue;
    }
    return null;
  }

  /// Whether nothing may be queued any more.
  bool ended = false;
}

/// The callbacks of one savepoint, while other work of the level waits: the
/// next savepoint for them, a query for a savepoint they opened.
///
/// A transaction they started, awaited or not, may itself wait for that work:
/// then neither would ever end. Dart does not tell what a future waits for,
/// so one that is open and has run no query for
/// [DatabaseManager.callbackWaitLimit], while other work has waited as long,
/// is rolled back with an error.
final class _CallbackTurn {
  /// [turn] is that of the savepoint.
  _CallbackTurn(this._level, this._around, Future<void> turn)
    : queue = _SavepointQueue(_around) {
    _around.callbacks = this;
    if (!identical(_around.last, turn)) {
      savepointWaits();
    }
  }

  final _TransactionScope _level;
  final _SavepointQueue _around;

  /// The savepoints of the callbacks.
  final _SavepointQueue queue;
  Timer? _limit;

  /// How long the next savepoint has waited for the callbacks.
  Stopwatch? _savepoint;

  void savepointWaits() {
    _savepoint ??= Stopwatch()..start();
    waitedFor();
  }

  /// Something waits: the next savepoint, or a query of the level.
  void waitedFor() =>
      _limit ??= Timer(DatabaseManager.callbackWaitLimit, _check);

  void end() {
    _limit?.cancel();
    _limit = null;
    _around.callbacks = null;
  }

  void _check() {
    _limit = null;
    final limit = DatabaseManager.callbackWaitLimit;
    final waited = [
      ?_savepoint?.elapsed,
      ?_around.queries.firstOrNull?.elapsed,
    ].fold(Duration.zero, (a, b) => a > b ? a : b);
    if (_level.isClosed || waited == Duration.zero) {
      return;
    }
    if (waited < limit) {
      // What waited when the time began to run has gone on.
      _limit = Timer(limit - waited, _check);
      return;
    }
    final open = queue.openNow;
    final idle = open?.traffic.idle ?? Duration.zero;
    if (open != null && idle >= limit) {
      open.giveUp?.call(
        StateError(
          'The transaction was rolled back: a callback of a savepoint started '
          'it, and it ran no query for ${limit.inSeconds} seconds while other '
          'work of the transaction around it waited for it to end. Do not '
          'wait for that work inside it.',
        ),
      );
    }
    _limit = Timer(idle < limit ? limit - idle : limit, _check);
  }
}

final class _ScopedExecutor implements ColumnSelect, UnpreparedExecutor {
  _ScopedExecutor(this._scope);

  final _TransactionScope _scope;

  @override
  SqlDialect get dialect => _scope.connection.dialect;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) =>
      _scope.send(sql, bindings, () => _scope.connection.select(sql, bindings));

  @override
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> bindings,
  ) => _scope.send(
    sql,
    bindings,
    () => ColumnSelect.run(_scope.connection, sql, bindings),
  );

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _scope.send(
    sql,
    bindings,
    () => _scope.connection.execute(sql, bindings),
  );

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _scope.send(
    sql,
    bindings,
    () => _scope.connection.insertGetId(sql, bindings),
  );

  @override
  Future<void> unprepared(String sql) => _scope.send(
    sql,
    const <Object?>[],
    () => UnpreparedExecutor.run(_scope.connection, sql),
    isScript: true,
  );
}

/// Query time of one scope, and which duration handlers already fired.
final class _QueryTime {
  Duration total = Duration.zero;
  final Set<_DurationHandler> fired = <_DurationHandler>{};
}

/// A `whenQueryingForLongerThan` registration; its identity marks it as
/// fired in a scope.
final class _DurationHandler {
  _DurationHandler(this.threshold, this.handler);

  final Duration threshold;
  final void Function(QueryExecuted event) handler;
}

/// One registration of [DatabaseManager.listenPoolWaits].
final class _WaitListener {
  const _WaitListener(this.listener, {required this.onlyCounts});

  final void Function(Duration waited) listener;
  final bool onlyCounts;
}
