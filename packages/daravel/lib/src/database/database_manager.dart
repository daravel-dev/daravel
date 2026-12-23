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
import 'database_config.dart';
import 'postgres_driver.dart';
import 'query/query_ast.dart';
import 'query/query_builder.dart';
import 'query/query_grammar.dart';
import 'query_executor.dart';
import 'savepoint_executor.dart';
import 'sql_bindings.dart';
import 'sqlite_driver.dart';
import 'transaction_level.dart';

/// Manages named connections, Zone-aware transactions with savepoints and
/// raw SQL binding expansion (BLUEPRINT_V2 §5.6, ADR-005).
///
/// `DB.transaction(() async { ... })` stores the transaction executor in a
/// child zone; every query issued inside the callback — directly, via the
/// query builder, models or validation rules — resolves [executor] and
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

  /// Zone key of the active transaction level (its lock and executor).
  static const Symbol _scopeKey = TransactionLevel.zoneKey;

  // Paired with the connection name, these per-manager zone keys let the
  // level readers see past transactions on other connections. Routing
  // still uses only _scopeKey.
  final Object _levelKey = Object();
  final Object _wrapperKey = Object();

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
    _queryListeners = [..._queryListeners, listener];
    return () => _queryListeners = [
      for (final other in _queryListeners)
        if (!identical(other, listener)) other,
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
    _transactionListeners = [..._transactionListeners, listener];
    return () => _transactionListeners = [
      for (final other in _transactionListeners)
        if (!identical(other, listener)) other,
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
    final existing = scope.get<_QueryTime>();
    if (existing != null) {
      return existing;
    }
    final time = _QueryTime();
    scope.put<_QueryTime>(time);
    return time;
  }

  /// Reports [event] to listeners, captures and duration handlers. Runs in
  /// the zone of the query.
  void _dispatch(QueryExecuted event) {
    final listeners = _queryListeners;
    if (listeners.isNotEmpty) {
      _outsideHeldWork(() {
        for (final listener in listeners) {
          listener(event);
        }
      });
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
          _outsideHeldWork(() => entry.handler(event));
        }
      }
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
    final ready = readyExecutor(name);
    if (ready != null) {
      return Future<QueryExecutor>.value(ready);
    }
    final connectionName = name ?? config.defaultConnection;
    return connection(name).then(
      (executor) =>
          _guarded(_observed(executor, connectionName), connectionName),
    );
  }

  /// What [executor] gives when nothing has to be waited for: in a
  /// transaction, or on a connection that is open. Null else, and then
  /// [executor] opens it.
  @internal
  QueryExecutor? readyExecutor([String? name]) {
    final connectionName = name ?? config.defaultConnection;
    final scope = _activeScope(name);
    final executor = scope?.executor ?? _connections[connectionName];
    return executor == null
        ? null
        : _guarded(
            _observed(executor, connectionName),
            connectionName,
            scope?.connection,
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

  /// [executor] turning driver errors into [QueryException]s; [transaction] is
  /// the driver's executor of the transaction it runs in, if any.
  QueryExceptionExecutor _guarded(
    QueryExecutor executor,
    String connectionName, [
    QueryExecutor? transaction,
  ]) => executor is QueryExceptionExecutor
      ? executor
      : QueryExceptionExecutor.of(
          this,
          executor,
          connectionName,
          switch (_connections[connectionName]) {
            final QueryErrors errors => errors,
            _ => null,
          },
          unreachable: switch (_connections[connectionName]) {
            final UnreachableErrors errors => errors,
            _ => null,
          },
          isInTransaction: switch (transaction) {
            null => null,
            final OpenTransaction open => () => open.isStillOpen,
            _ => () => true,
          },
        );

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
      _activeScope(connection)?.callbackScope.isClosed == false;

  /// Whether [afterCommit] has an open transaction body to wait for in this
  /// zone, on whatever connection.
  @internal
  bool get callbacksWait => _innermost?.callbackScope.isClosed == false;

  /// Whether [afterCommit] would wait in this zone for a transaction that rows
  /// of [connection] (the default one when `null`) are not part of: the
  /// innermost is on another connection. See [afterCommitOn].
  @internal
  bool callbacksWaitElsewhere(String? connection) =>
      _innermost != null && _activeScope(connection) == null;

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
    final scope = _activeScope(connection);
    return scope != null && !scope.isClosed;
  }

  /// Whether the current zone runs inside a transaction of this manager on
  /// [connection] (the default connection when `null`): the innermost one,
  /// as [inTransactionOn] sees, or one around a transaction on another
  /// connection. A new transaction on such a connection would wait for the
  /// one around it, which waits for this zone: on SQLite, for ever.
  bool holdsTransactionOn([String? connection]) {
    final name = connection ?? config.defaultConnection;
    var scope = Zone.current[_scopeKey] as _TransactionScope?;
    while (scope != null) {
      if (identical(scope.owner, this) &&
          scope.connectionName == name &&
          !scope.isClosed) {
        return true;
      }
      scope = scope._parent ?? scope.enclosing;
    }
    return false;
  }

  /// The transaction of the current zone when it runs on [name] (the
  /// default connection when `null`) of this manager.
  _TransactionScope? _activeScope(String? name) {
    final scope = Zone.current[_scopeKey];
    return scope is _TransactionScope &&
            identical(scope.owner, this) &&
            scope.connectionName == (name ?? config.defaultConnection)
        ? scope
        : null;
  }

  /// The innermost transaction of the current zone on this manager, whatever
  /// its connection: the one a callback belongs to, as in Laravel, whose
  /// `DatabaseTransactionsManager` holds those of every connection and gives
  /// a callback to the last.
  _TransactionScope? get _innermost {
    var scope = Zone.current[_scopeKey] as _TransactionScope?;
    while (scope != null && !identical(scope.owner, this)) {
      scope = scope._parent ?? scope.enclosing;
    }
    return scope;
  }

  /// Current savepoint depth (0 outside, 1 in the outer transaction).
  int get transactionDepth => Zone.current[depthKey] as int? ?? 0;

  /// How many transaction levels are open on [connection] (the default
  /// connection when `null`) in the current zone: 0 outside, 1 in a
  /// transaction, one more for each savepoint inside it (Laravel's
  /// `DB::transactionLevel()`). As in Laravel, the transaction of
  /// [rollbackAfter] (refreshDatabase's) counts:
  /// [applicationTransactionLevel] leaves it out.
  int transactionLevel({String? connection}) =>
      _countLevels(connection ?? config.defaultConnection);

  /// [transactionLevel] without the transaction of [rollbackAfter]: 0 in
  /// the body of a refreshDatabase test, 1 inside its first [transaction].
  /// Outside such a wrapper, the same as [transactionLevel]. For code that
  /// must own its transaction and checks it is not a savepoint of a
  /// caller's ([inApplicationTransaction]).
  int applicationTransactionLevel({String? connection}) =>
      _countLevels(connection ?? config.defaultConnection, omitWrapper: true);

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
        // A released savepoint has the outcome of its parent, the next one.
        final outcome = scope.isClosed ? scope.outcome : null;
        if (outcome != .committed && outcome != .released) {
          return true;
        }
      }
      scope = scope._parent ?? scope.enclosing;
    }
    return false;
  }

  int _countLevels(String name, {bool omitWrapper = false}) {
    final wrapper = omitWrapper ? Zone.current[(_wrapperKey, name)] : null;
    var scope = Zone.current[(_levelKey, name)] as _TransactionScope?;
    var level = 0;
    // Work that outlives a savepoint can still have an open parent.
    while (scope != null && !identical(scope, wrapper)) {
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
      RawExpression(sql, bindings);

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
  /// the nested callback. With [attempts] > 1, deadlocks and serialization
  /// failures retry the whole transaction, after a short random wait.
  /// If a child savepoint cannot roll back, catching its error does not
  /// let this level commit. It rolls back and throws a [StateError].
  ///
  /// Await every nested call. A [body] that returns while one is still open
  /// (or waits for its turn) rolls back too and throws a [StateError] that
  /// names the savepoint, because the nested work has no outcome yet.
  ///
  /// With a [timeout], a body still running when it passes is given up: its
  /// transaction (or savepoint) rolls back, the connection goes back to the
  /// pool, the call throws [TransactionTimeoutException] (not retried), and
  /// any later query of that body throws it too instead of running. A query
  /// already waiting in the database (on a row lock, say) ends only when the
  /// database lets it go, so pair this with the database's own lock timeout.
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
    if (_activeScope(connection) != null) {
      if (_obstacles.isNotEmpty) {
        await _meetObstacles(connectionName);
      }
      return _savepoint(body, timeout);
    }
    // A transaction on another connection this one runs inside.
    final caller = Zone.current;
    final enclosing = caller[_scopeKey] as _TransactionScope?;
    final driver = await this.connection(connection);
    var wait = retryBaseDelay;
    for (var attempt = 1; ; attempt++) {
      // Before the wait for a connection that would then do nothing.
      CancellationToken.current?.throwIfCancelled();
      _TransactionScope? attemptScope;
      final T result;
      final probe = PoolWaitProbe();
      final watch = Stopwatch();
      final watched = _transactionListeners.isNotEmpty;
      var begun = false;
      var reached = false;
      Future<T> begin() => driver.transaction<T>((tx) {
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
        final scope = _TransactionScope(tx, this, connectionName)
          ..enclosing = enclosing
          ..calledIn = caller;
        attemptScope = scope;
        return _bounded(
          runZoned<Future<T>>(
            _checkedBody(body, scope),
            zoneValues: <Object?, Object?>{
              transactionKey: scope.executor,
              _scopeKey: scope,
              (_levelKey, connectionName): scope,
              depthKey: 1,
              afterCommitKey: scope.commits,
              afterRollbackKey: scope.rollbacks,
            },
          ),
          timeout,
          scope,
        ).whenComplete(scope.close);
      });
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
        final again = attempt < attempts && _isRetryable(driver, error);
        if (attemptScope case final scope?) {
          _noteEnd(scope, error);
          scope
            ..isUnknown = scope._hasReturned && isUnknownCommit(error)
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
              !(isEndOfTransaction(error) && _isLeftOpen(attemptScope))) {
            // Of the body, or of a transaction that may be saved: no outage
            // that a caller tries again after.
            rethrow;
          }
          final told = _explained(driver, connectionName, error);
          if (reached) {
            _endErrors[told] = true;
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
      } on Exception catch (error) {
        _laterErrors[error] = true;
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

  /// The errors of work that ran once its transaction had committed.
  static final Expando<bool> _laterErrors = Expando<bool>();

  /// Whether [error] is of work that ran after a commit: the transaction is
  /// saved, and to run it again would write its rows twice.
  @internal
  static bool isAfterCommit(Object error) =>
      error is Exception && (_laterErrors[error] ?? false);

  /// The errors transactions ended with once their body was through.
  final Expando<bool> _endErrors = Expando<bool>();

  /// Notes [error] as one of the end of [scope], unless its body threw it.
  void _noteEnd(_TransactionScope scope, Object error) {
    if (error is Exception &&
        (scope._hasReturned || scope._thrown != null) &&
        !identical(error, scope._thrown)) {
      _endErrors[error] = true;
    }
  }

  /// Whether a transaction, nested or not, failed with [error] when its body
  /// had ended: at `COMMIT`, or because the connection was gone by then. Not
  /// an error the body threw, nor one from after the transaction.
  @internal
  bool isEndOfTransaction(Object error) =>
      error is Exception && (_endErrors[error] ?? false);

  /// Whether the server still had the transaction of [scope] when it was last
  /// heard of, so that nothing of it is saved unless its `COMMIT` was sent: an
  /// [UnknownCommitException] says that, which is no outage to any driver.
  static bool _isLeftOpen(_TransactionScope? scope) =>
      switch (scope?.connection) {
        final OpenTransaction open => open.isStillOpen,
        _ => false,
      };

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
  /// [work] (a transaction's body), or [TransactionTimeoutException] once
  /// [timeout] passes without it: [scope] is then closed first, so the
  /// body's later queries fail rather than run on a connection that has
  /// rolled back and gone back to the pool. The error thrown inside the
  /// driver's transaction (or the savepoint) is what rolls it back. The
  /// cancel of the zone's [CancellationToken] does the same: a body that
  /// waits on something else than a query must not keep its connection and
  /// row locks until that ends.
  ///
  /// Nobody waits for the body then. An error it still throws is logged,
  /// unless it only says that the transaction was given up.
  Future<T> _bounded<T>(
    Future<T> work,
    Duration? timeout,
    _TransactionScope scope,
  ) {
    final token = CancellationToken.current;
    if (timeout == null && token == null && !scope.inCallback) {
      return work;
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
    if (timeout != null) {
      // A Timer, not Clock: a frozen test clock must not stop the guard.
      timer = Timer(
        timeout,
        () => giveUp(TransactionTimeoutException(timeout)),
      );
    }
    cancelled = token?.onCancel(
      () => giveUp(OperationCancelledException(token.reason)),
    );
    work.then(
      (value) => settle(() => done.complete(value)),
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
  Future<T> Function() _checkedBody<T>(
    Future<T> Function() body,
    _TransactionScope scope,
  ) => () async {
    final token = CancellationToken.current;
    token?.throwIfCancelled();
    final T result;
    try {
      result = await body();
    } catch (error) {
      scope._thrown = error;
      rethrow;
    }
    scope._hasReturned = true;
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
          '(savepoint ${_savepointName(transactionDepth + 1)})';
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
  /// for a broken transaction on one of these, and runs now otherwise.
  @internal
  static Future<void> afterwards(
    FutureOr<void> Function() callback, {
    String failure = _rollbackFailure,
    List<(DatabaseManager, String?)>? queries,
  }) async {
    var zone = Zone.current;
    var scope = zone[_scopeKey] as _TransactionScope?;
    final left = <_TransactionScope>[];
    while (scope != null && !scope.isBaseline && scope.isOver) {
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
      depthKey,
      _heldKey,
      afterCommitKey,
      afterRollbackKey,
      // One for all SQLite connections. The other drivers have a key for each
      // connection, and what it holds means nothing once that is given back.
      SqliteDriver.transactionZoneKey,
      for (final level in left) ...[
        (level.owner._levelKey, level.connectionName),
        if (level._parent case final parent?) (_queueKey, parent),
      ],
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
        (innermost ? _innermost : _activeScope(connection))?.callbackScope;
    if (scope == null || scope.isClosed) {
      return work();
    }
    final isNoted = unheard != null || isPart && !scope._isHeldWork;
    final held = _HeldWork(orFail);
    scope._held.add(held);
    Future<T> noted() async {
      try {
        return await work();
      } on Object catch (error, stackTrace) {
        if (unheard != null) {
          scope._failed.add((unheard, error, stackTrace));
        } else {
          await scope._noteLost(() => error, stackTrace);
        }
        rethrow;
      }
    }

    return runZoned(
      isNoted ? noted : work,
      zoneValues: {_heldKey: scope},
    ).whenComplete(() {
      scope._held.remove(held);
      held._done.complete();
    });
  }

  /// Keeps the transaction of this zone open until the next event: for work
  /// that only code of the application stands before, which may take no time.
  @internal
  void holdForNextEvent() {
    if (inTransaction) {
      unawaited(holdOpen(_nextEvent));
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

  Future<T> _savepoint<T>(Future<T> Function() body, Duration? timeout) async {
    final caller = Zone.current;
    final parent = caller[_scopeKey]! as _TransactionScope;
    _TransactionScope? child;
    Completer<void>? undone;
    Future<T> run(_SavepointQueue queue) async {
      // The level this savepoint would live in has ended (timed out, or its
      // body returned without awaiting this call): a SAVEPOINT now would
      // run outside any transaction, or in the one around it, and commit.
      parent.ensureOpen('SAVEPOINT');
      CancellationToken.current?.throwIfCancelled();
      final tx = parent.connection;
      final guarded = _guarded(tx, parent.connectionName, tx);
      final depth = transactionDepth + 1;
      final name = _savepointName(depth);
      final scope = _TransactionScope(tx, this, parent.connectionName, parent)
        ..calledIn = caller
        ..inCallback = queue.outer != null;
      child = scope;
      queue.open = scope;
      scope.traffic.touch();
      try {
        // This and what ends it below: quick, and never cut half-way.
        await CancellationToken.uncancellable(
          () => SavepointExecutor.set(guarded, name),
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
          runZoned<Future<T>>(
            _checkedBody(body, scope),
            zoneValues: <Object?, Object?>{
              transactionKey: scope.executor,
              _scopeKey: scope,
              (_levelKey, parent.connectionName): scope,
              depthKey: depth,
              afterCommitKey: scope.commits,
              afterRollbackKey: scope.rollbacks,
            },
          ),
          timeout,
          scope,
        ).whenComplete(scope.close);
        // If the parent ended, it rolled back and took the savepoint with
        // it.
        parent.ensureOpen('RELEASE SAVEPOINT');
        await CancellationToken.uncancellable(
          () => SavepointExecutor.release(guarded, name),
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
              () => SavepointExecutor.rollbackTo(tx, name),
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
                // That a write may be there outweighs that all is gone.
                error is UnknownWriteException
                    ? error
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

    // The callbacks run before the next savepoint of the parent starts: it
    // may need what they give back (the lock of a unique job).
    return parent.runChild((queue, callbacks) async {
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
        if (child?.outcome == _Outcome.committed && child!.commits.isNotEmpty) {
          await callbacks(() => _runAfterCommitCallbacks(child!.commits));
        }
      }
      return result;
    }, held: identical(Zone.current[_heldKey], parent));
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
  /// one when `null`): it waits for a transaction on that connection only. A
  /// query on another one than the innermost transaction's is not part of any,
  /// so the rows are there already.
  @internal
  Future<void> afterCommitOn(
    String? connection,
    FutureOr<void> Function() callback,
  ) => _afterCommit(_activeScope(connection), callback);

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
      await result.value;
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
  ) => _afterRollback(_activeScope(connection), callback);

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
  /// not, or nobody knows ([isRollbackUnknown]): exactly one of the two, and neither may throw. Outside a
  /// transaction, or directly inside [rollbackAfter], [committed] runs now.
  @internal
  static Future<void> afterOutcome({
    required Future<void> Function() committed,
    required Future<void> Function() rolledBack,
  }) async {
    final scope =
        (Zone.current[_scopeKey] as _TransactionScope?)?.callbackScope;
    if (scope == null || scope.isBaseline) {
      return committed();
    }
    // In the zone of the caller of this transaction, which may be in another.
    Future<void> next() =>
        afterOutcome(committed: committed, rolledBack: rolledBack);
    if (scope.outcome == _Outcome.rolledBack) {
      scope.lateRollback(rolledBack);
    } else if (scope.outcome == _Outcome.committed && scope.endedIn != null) {
      await scope.endedIn!.run(next);
    } else {
      scope.commits.add(next);
      scope.rollbacks.add(rolledBack);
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
  static bool isUnknownCommit(Object? error) {
    if (error == null) {
      return false;
    }
    final ended = _endedBy(error);
    return ended is UnknownWriteException ||
        _causeOf(ended) is UnknownCommitException;
  }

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
      if (error is Exception) {
        _laterErrors[error] = true;
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// Runs [body] in a transaction that is always rolled back (Laravel
  /// `RefreshDatabase`). Application transactions inside become savepoints
  /// and their after-commit callbacks fire when they "commit", as they
  /// would without the wrapper. [inTransaction] and [transactionLevel]
  /// count this transaction; [inApplicationTransaction] and
  /// [applicationTransactionLevel] do not.
  Future<T> rollbackAfter<T>(
    Future<T> Function() body, {
    String? connection,
  }) async {
    if (_activeScope(connection) != null) {
      throw StateError('rollbackAfter cannot be nested inside a transaction.');
    }
    final connectionName = connection ?? config.defaultConnection;
    final enclosing = Zone.current[_scopeKey] as _TransactionScope?;
    final driver = await this.connection(connection);
    late T result;
    _TransactionScope? baseline;
    try {
      await driver.transaction<void>((tx) {
        final scope = _TransactionScope(tx, this, connectionName)
          ..enclosing = enclosing
          ..isBaseline = true;
        baseline = scope;
        return runZoned<Future<void>>(
          () async {
            result = await body();
            throw const _RollbackSignal();
          },
          zoneValues: <Object?, Object?>{
            transactionKey: scope.executor,
            _scopeKey: scope,
            (_levelKey, connectionName): scope,
            (_wrapperKey, connectionName): scope,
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
    return PostgresDriver.isRetryable(cause) ||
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
  _TransactionGone(super.message, this.cause);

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

/// One transaction or savepoint level on a [connection].
///
/// Its [executor] (what the zone hands to queries) stops working when the
/// level ends, so a query that outlives it (a missing `await`) fails
/// instead of running outside the transaction. Child savepoints run one at
/// a time ([runChild]), and queries of this level wait while a child is
/// open, so none lands inside a savepoint that is then rolled back.
final class _TransactionScope implements TransactionLevel {
  _TransactionScope(
    this.connection,
    this.owner,
    this.connectionName, [
    this._parent,
  ]) {
    executor = _ScopedExecutor(this);
    _parent?._open.add(this);
  }

  /// The driver's transaction executor (shared by every level).
  final QueryExecutor connection;

  /// The manager and connection the transaction runs on: queries of
  /// another connection (or another manager) never join it.
  final DatabaseManager owner;
  final String connectionName;
  final _TransactionScope? _parent;

  /// The queries of the whole transaction.
  late final _Traffic traffic = _parent?.traffic ?? _Traffic();

  /// Whether a callback of a savepoint started this one, and the function
  /// that then ends its body with an error ([DatabaseManager._bounded]).
  bool inCallback = false;
  void Function(Object error)? giveUp;

  /// For a transaction (not a savepoint): the one of the zone it began in,
  /// on another connection or manager, if any.
  _TransactionScope? enclosing;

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
      level = level._parent ?? level.enclosing;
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
    final context = work == null || work.disposed
        ? null
        : Context.current.dehydrate();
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

  /// The queue for a query or savepoint of the current zone: that of the
  /// callbacks it belongs to while they run, else this level's own.
  _SavepointQueue get _queue {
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
    if (_closed) {
      return;
    }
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
            final own = apart ??= _CallbackTurn(this, queue, done.future);
            return runZoned(
              callbacks,
              zoneValues: {(_queueKey, this): own.queue},
            );
          }),
        )
        .whenComplete(() {
          if (!held) {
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
    Future<R> Function() run,
  ) async {
    ensureOpen(sql);
    if (_isLate && !_isHeldWork) {
      final error = _finished(sql);
      _lost ??= (error, StackTrace.current);
      throw error;
    }
    if (hasFailed && !_isHeldWork) {
      throw StateError(
        'The transaction has failed: a query that its body left behind did. '
        'Nothing more of it is sent: $sql',
      );
    }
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
      }
      traffic.begin();
      try {
        return await run();
      } finally {
        traffic.end();
      }
    } catch (error, stack) {
      if (!_isHeldWork) {
        await _noteLost(
          () => owner
              ._guarded(connection, connectionName, connection)
              .explain(sql, bindings, error),
          stack,
        );
      }
      rethrow;
    } finally {
      // One behind a savepoint that nobody may end is not waited for: the
      // level fails for that savepoint.
      if (--_statements == 0 || _pending > 0 && _statements == _behind) {
        _quiet?.complete();
        _quiet = null;
      }
    }
  }

  /// Notes [error], of something the body began, when the body has returned
  /// without waiting for it. It may have failed at once: by the next event a
  /// body that does not wait has returned, and one that waits cannot have.
  Future<void> _noteLost(Object Function() error, StackTrace stack) async {
    if (!_hasReturned && !_closed) {
      await DatabaseManager._nextEvent();
    }
    if (_hasReturned && !_closed) {
      _lost ??= (error(), stack);
    }
  }

  @override
  bool get isLeftBehind => _hasReturned && !_isHeldWork;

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
  bool get _isHeldWork =>
      identical(Zone.current[DatabaseManager._heldKey], this);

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
  /// The savepoints that roll back, until their callbacks have run.
  final Set<Completer<void>> rollbacks = {};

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
