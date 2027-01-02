import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';

import '../foundation/cancellation.dart';
import '../foundation/one_line_error.dart';
import '../foundation/wait_marks.dart';
import 'column_rows.dart';
import 'query/sql_effect.dart';
import 'savepoint_executor.dart';

/// SQL dialects known to the framework.
enum SqlDialect {
  /// SQLite, through `package:sqlite3`.
  sqlite,

  /// PostgreSQL, through `package:postgres`.
  postgres,

  /// MySQL (`daravel_mysql`).
  mysql,

  /// MariaDB (`daravel_mysql`); MySQL's grammar with MariaDB's vectors.
  mariadb;

  /// MySQL or MariaDB: the same grammar, but for what MariaDB adds.
  bool get isMySqlFamily => this == mysql || this == mariadb;
}

/// Executes parameterized SQL. Bindings use `?` placeholders in Tier 0; the
/// dialect-aware grammar (ADR-005) takes over placeholder emission in S5.
abstract interface class QueryExecutor {
  /// The SQL dialect of this connection.
  SqlDialect get dialect;

  /// Runs a query and returns the rows as column → value maps.
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]);

  /// Runs a statement and returns the number of affected rows.
  Future<int> execute(String sql, [List<Object?> bindings = const <Object?>[]]);

  /// Runs an insert and returns the generated primary key.
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]);
}

/// A connection to a database server or file.
abstract interface class DatabaseDriver implements QueryExecutor {
  /// Connection name as configured (`sqlite`, `pgsql`, ...).
  String get name;

  /// Whether the connection is open.
  bool get isConnected;

  /// Opens the connection; called before the first query.
  Future<void> connect();

  /// Closes the connection and its pool.
  Future<void> close();

  /// Runs [body] inside a transaction; rolls back when it throws.
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body);
}

/// A driver that delivers notifications between connections to the same
/// database (PostgreSQL's `LISTEN` / `NOTIFY`), so other processes and
/// machines can be woken instead of polling.
abstract interface class NotifyingDriver implements DatabaseDriver {
  /// Payloads notified on [channel], from a connection of its own (a pooled
  /// one would drop the subscription); closed when the listener cancels.
  Stream<String> listen(String channel);
}

/// A driver whose server sessions can be ended from another connection
/// (PostgreSQL's `pg_terminate_backend`, MySQL's `KILL CONNECTION`).
///
/// Killing an isolate does not close its sockets while the process lives:
/// a connection it left inside a transaction stays open on the server,
/// still holding its locks. A supervisor that kills a worker isolate asks
/// the worker for its [sessionIds] beforehand (through
/// `DatabaseManager.openSessions`) and ends them afterwards with
/// [terminateSession] on a driver of its own, so the server rolls their
/// transactions back at once.
abstract interface class SessionTerminatingDriver implements DatabaseDriver {
  /// The sessions this driver holds open: the server's id of each (a
  /// PostgreSQL backend pid, a MySQL connection id) with what tells that
  /// session from a later one given the same id.
  List<String> sessionIds();

  /// Ends the server session [id] (from [sessionIds] of a driver on the same
  /// server), rolling back its transaction, only while the id still names
  /// that session. `false` when the server knows no such session, or the id
  /// names another one now; throws [SessionReassignedException] when the
  /// session now serves another client, or when the user may not end it.
  ///
  /// [proceed], when given, is asked once a connection to run on has been
  /// acquired, right before the session is ended: `false` ends nothing and
  /// returns `false` (its caller gave up, or is closing).
  Future<bool> terminateSession(String id, {bool Function()? proceed});
}

/// Thrown by [SessionTerminatingDriver.terminateSession] when the id
/// names a session that now serves another client: the server session is
/// the one reported, but not its client any more, as when a pooler such
/// as PgBouncer hands its server connections to whichever client needs
/// one. Nothing was ended, and the other ids of that connection are no
/// safer to end.
final class SessionReassignedException implements Exception {
  /// What changed hands.
  const SessionReassignedException(this.message);

  /// What changed hands.
  final String message;

  @override
  String toString() => 'SessionReassignedException: $message';
}

/// A query that ran (Laravel's `QueryExecuted`), passed to
/// `DatabaseManager.listen` / `DB.listen` listeners: SQL with its bindings,
/// duration and connection. For debugging, slow-query logging, N+1
/// detection and inspection tools.
final class QueryExecuted {
  /// A query that ran, as `DB.listen` reports it.
  const QueryExecuted({
    required this.sql,
    required this.bindings,
    required this.time,
    required this.connectionName,
    this.poolWait = Duration.zero,
    this.poolWaitMeasured = false,
  });

  /// The SQL, with placeholders.
  final String sql;

  /// The bound values.
  final List<Object?> bindings;

  /// Time in the database, without [poolWait].
  final Duration time;

  /// The connection it ran on.
  final String connectionName;

  /// Time spent waiting for a free connection. Zero inside a transaction,
  /// which holds its connection, and on SQLite. A high value with a low
  /// [time] means the pool is too small, not that the database is slow.
  final Duration poolWait;

  /// Whether a pooled driver measured [poolWait]. False inside a
  /// transaction and on a driver without a pool (SQLite), where [poolWait]
  /// is zero without having waited for anything.
  final bool poolWaitMeasured;

  @override
  String toString() =>
      'QueryExecuted($connectionName, ${time.inMicroseconds} µs: $sql)';
}

/// The life of a transaction, for `DB.listenTransactions`. [depth] is 1 for
/// `BEGIN` and above that for a savepoint, as `transactionLevel()`.
sealed class TransactionEvent {
  /// An event of the transaction at [depth] (1 for the outer one) on
  /// [connectionName].
  const TransactionEvent(this.connectionName, this.depth);

  /// The connection of the transaction.
  final String connectionName;

  /// The nesting level: 1 for the outer transaction, more for savepoints.
  final int depth;
}

/// A transaction or savepoint is starting.
final class DbTransactionBeginning extends TransactionEvent {
  /// Reports a transaction beginning on [connectionName] at [depth].
  const DbTransactionBeginning(
    super.connectionName,
    super.depth, {
    this.poolWait = Duration.zero,
    this.poolWaitMeasured = false,
  });

  /// The wait for a connection; zero for a savepoint, which has one.
  final Duration poolWait;

  /// Whether a pooled driver measured [poolWait]. False for a savepoint
  /// and on a driver without a pool (SQLite).
  final bool poolWaitMeasured;
}

/// A transaction or savepoint committed.
final class DbTransactionCommitted extends TransactionEvent {
  /// Reports a commit after [elapsed].
  const DbTransactionCommitted(super.connectionName, super.depth, this.elapsed);

  /// How long the transaction ran.
  final Duration elapsed;
}

/// A transaction or savepoint rolled back.
final class DbTransactionRolledBack extends TransactionEvent {
  /// Reports a rollback after [elapsed], caused by [error].
  const DbTransactionRolledBack(
    super.connectionName,
    super.depth,
    this.elapsed,
    this.error,
  );

  /// How long the transaction ran.
  final Duration elapsed;

  /// The error that rolled it back.
  final Object error;
}

/// A driver with a connection pool that says how it is used right now:
/// `db_pool_connections` and `db_pool_waiting` on /metrics (#689).
abstract interface class PoolReportingDriver implements DatabaseDriver {
  /// The pool now; null while it is not open, or when the driver does not
  /// count it (no metrics registry).
  PoolUsage? poolUsage();
}

/// How a connection pool is used, at one moment.
final class PoolUsage {
  /// [inUse] connections lent out, [idle] ones open and free (null when
  /// the driver cannot see them) and [waiting] queries or transactions
  /// that asked for a connection and have none yet.
  const PoolUsage({
    required this.inUse,
    required this.waiting,
    this.idle,
    this.readsSentAgain,
  });

  /// Connections lent to a query or a transaction.
  final int inUse;

  /// Connections open and free; null when the pool does not say
  /// (PostgreSQL's).
  final int? idle;

  /// Queries and transactions waiting for a connection.
  final int waiting;

  /// How many reads that shared a connection were sent once more, on another,
  /// since the driver exists: they took long and were stopped for those behind
  /// them, or PostgreSQL had ended the first connection before it came to them.
  /// Null when the driver shares none (`DB_PGSQL_SHARED_READS`,
  /// `DB_MYSQL_SHARED_READS`).
  final int? readsSentAgain;
}

/// Bound by the application while /metrics is enabled: the function a
/// pooled driver of a connection reports each wait for a connection to
/// (`db_pool_wait_seconds`, #689). `PostgresDriver.fromConfig` takes it
/// from the container. The framework's own wiring, not public API.
@internal
final class PoolWaitMetrics {
  /// Waits reported through [forConnection].
  const PoolWaitMetrics(this.forConnection);

  /// The function the driver of [connection] reports its waits to.
  final void Function(Duration waited) Function(String connection)
  forConnection;
}

/// A pooled driver that says itself how long each query waited for its
/// connection. A server asks for that all the time (`HTTP_MAX_QUEUE_DELAY`);
/// of a driver without this it learns it from an event of every query
/// ([PoolWaitProbe]), which costs more.
abstract interface class PoolWaitTeller {
  /// Called after each query that succeeded outside a transaction, with the
  /// time it waited, once its connection has been given back; null when nobody
  /// asks.
  abstract void Function(Duration waited)? queryWaited;
}

/// Filled by a pooled driver with the time a query waited for a connection.
/// It sits in the zone of a query only while a listener wants the number.
final class PoolWaitProbe {
  static final Object _key = Object();

  /// Whether one ever ran: until then no zone has one, and to find that out a
  /// query would look through every zone around it.
  static bool _ran = false;

  /// The probe of the running query, if any.
  static PoolWaitProbe? get current =>
      _ran ? Zone.current[_key] as PoolWaitProbe? : null;

  Duration _waited = Duration.zero;
  bool _measured = false;

  /// The time the query waited for a pooled connection.
  Duration get waited => _waited;

  /// Set by the driver once it has the connection.
  set waited(Duration value) {
    _waited = value;
    _measured = true;
  }

  /// Whether a driver set [waited]: one without a pool never does.
  bool get measured => _measured;

  /// Runs [body] with this probe in its zone.
  Future<T> run<T>(Future<T> Function() body) {
    _ran = true;
    return runZoned(body, zoneValues: {_key: this});
  }

  /// Runs [body] where no query has a probe: a query that [body] starts would
  /// else write its wait into that of the query around it.
  @internal
  static void outside(void Function() body) =>
      current == null ? body() : runZoned(body, zoneValues: {_key: null});
}

/// Wraps an executor to report every query to [listeners]. Only used while
/// listeners are registered, so queries cost nothing extra otherwise.
///
/// What a listener throws is a [ListenerFailure].
final class ListeningQueryExecutor implements ColumnSelect, UnpreparedExecutor {
  /// Reports the queries of [inner] on [connectionName] to [listeners].
  ListeningQueryExecutor(
    this.inner,
    this.connectionName,
    this.listeners, {
    this._before,
  });

  /// Run before each query, as part of its time
  /// ([DatabaseManager.obstruct]).
  final Future<void> Function()? _before;

  /// The wrapped executor.
  final QueryExecutor inner;

  /// The connection name reported.
  final String connectionName;

  /// The `DB.listen` callbacks.
  final List<void Function(QueryExecuted event)> listeners;

  @override
  SqlDialect get dialect => inner.dialect;

  Future<T> _timed<T>(
    String sql,
    List<Object?> bindings,
    Future<T> Function() run,
  ) async {
    final watch = Stopwatch()..start();
    final probe = PoolWaitProbe();
    final before = _before;
    final result = await probe.run(
      before == null ? run : () => before().then((_) => run()),
    );
    final event = QueryExecuted(
      sql: sql,
      bindings: bindings,
      time: watch.elapsed - probe.waited,
      connectionName: connectionName,
      poolWait: probe.waited,
      poolWaitMeasured: probe.measured,
    );
    try {
      for (final listener in List.of(listeners)) {
        listener(event);
      }
    } on Object catch (error, stack) {
      Error.throwWithStackTrace(ListenerFailure(error), stack);
    }
    return result;
  }

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _timed(sql, bindings, () => inner.select(sql, bindings));

  @internal
  @override
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> bindings,
  ) => _timed(sql, bindings, () => ColumnSelect.run(inner, sql, bindings));

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _timed(sql, bindings, () => inner.execute(sql, bindings));

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _timed(sql, bindings, () => inner.insertGetId(sql, bindings));

  @override
  Future<void> unprepared(String sql) =>
      _timed(sql, const <Object?>[], () => UnpreparedExecutor.run(inner, sql));
}

/// A transaction error that wraps a database failure. The transaction
/// retry policy classifies [cause] as if it had been thrown directly.
abstract interface class TransactionFailure implements Exception {
  /// The original [QueryException] or driver error.
  Object get cause;
}

/// The connection was lost while the `COMMIT` of a transaction was on its way,
/// before the server had answered: the database has all of the transaction or
/// nothing of it, and nobody knows which. `DB.transaction` throws it as an
/// error of the class the driver has for a lost connection, and does not run
/// its body again. Look into the database before you do: a row that is there
/// is final, one that is missing can still appear while the server is at its
/// `COMMIT`.
abstract interface class UnknownCommitException implements Exception {
  /// What ended the connection.
  Object get cause;
}

/// Internal: the error of a transaction that the database ended under its
/// body. No application error implements it.
@internal
abstract interface class LostTransaction {
  /// What the database ended it with: a [QueryException] or a driver error.
  Object get cause;
}

/// A driver that recognises its own transient errors (deadlocks, lock
/// timeouts), so `DB.transaction(attempts: n)` retries them.
abstract interface class RetryableErrors {
  /// Whether [error] is transient (a deadlock or lock timeout) and the
  /// transaction may be retried.
  bool isRetryableError(Object error);
}

/// A driver that recognises its database server being out of reach among its
/// errors, so they surface as [DatabaseUnreachableException] and a request
/// that meets one is answered `503`: refused, reset or lost connections, a
/// server that is starting or stopping, one that takes no more connections.
///
/// Not a mistake of the configuration, which no wait repairs: a password the
/// server refuses, a database it does not know, a host name nobody knows.
///
/// A driver throws the [DatabaseUnreachableException] of a statement it never
/// sent (no connection could be opened for it) itself. Every other error may
/// belong to a statement the server got, and a write outside a transaction is
/// then an [UnknownWriteException]. A `COMMIT` that got no answer is an
/// [UnknownCommitException], never one of these.
abstract interface class UnreachableErrors {
  /// Whether [error], of a statement or of opening the connection, says that
  /// the server cannot be reached.
  bool isUnreachable(Object error);

  /// Whether [error] is the server's own word that it ended the statement and
  /// nothing of it is left. A connection that is lost says nothing; when in
  /// doubt it is false.
  bool hasEnded(Object error);

  /// Whether the statement that ended with [error] may still run on the
  /// server, or have run: it was given up when its time was over, and the
  /// server did not answer that either. Asked only of an error that is not
  /// [isUnreachable].
  bool mayStillRun(Object error);

  /// [isUnreachable] for what the socket says, the same for every server.
  ///
  /// [wasReached] says whether this driver has been connected before. A name
  /// that does not resolve and a socket file that is not there are mistakes
  /// of the configuration until then; after it they were right, and a
  /// stopped container takes its name with it. The process having no file
  /// descriptor left, or not being allowed to connect, never says anything
  /// about the server.
  static bool ofSocket(Object error, {required bool wasReached}) {
    // EPERM, EACCES, ENFILE, EMFILE; WSAEACCES, WSAEMFILE.
    const ownFault = {1, 13, 23, 24, 10013, 10024};
    switch (error) {
      case SocketException(:final message, :final osError):
        final code = osError?.errorCode;
        if (message.startsWith('Failed host lookup') || code == 2) {
          return wasReached;
        }
        return !ownFault.contains(code);
      case OSError(:final errorCode):
        // What `dart:io` throws, bare, for a connection that was reset the
        // moment it was made; `package:postgres` hands it on.
        return !ownFault.contains(errorCode);
      case HandshakeException(:final message):
        // It had agreed to TLS. Any other failure is about a certificate.
        return message.startsWith('Connection terminated during handshake');
      default:
        return false;
    }
  }
}

/// A driver that recognises a value its database refused to read as the
/// column's type (a data exception, SQLSTATE class 22), so route model
/// binding answers `404` for it instead of `500`. PostgreSQL's is built in.
abstract interface class DataExceptionErrors {
  /// Whether [error] is the database refusing a value as its column's type.
  bool isDataException(Object error);
}

/// A driver that recognises its database refusing the text of a bound
/// value as the type of the column it is compared with (a word for an
/// integer or a date column). Narrower than [DataExceptionErrors]: an error
/// an expression of the query raises on a row (a division by zero) is none.
/// `cursorPaginate()` reads a cursor whose value is refused this way as no
/// cursor. PostgreSQL's is built in.
abstract interface class RefusedValueErrors {
  /// Whether [error] is the database refusing a bound value's text as its
  /// column's type.
  bool isRefusedValue(Object error);

  /// The database's own code of [error] (an SQLSTATE, an error number), or
  /// null when it is not one of the database's errors. It is what a log
  /// line names instead of the error's message, which can quote a value.
  String? errorCode(Object error);
}

/// A driver that recognises its database reporting that a table is not
/// there, so that a log line can say how to make it. The built-in drivers go
/// by the database's own code, not by the wording of its message.
abstract interface class MissingTableErrors {
  /// Whether [error] says that [table] itself does not exist, and not a
  /// column, a schema, or another table a view or a trigger uses. Always
  /// false for a [table] of another schema or database (`audit.log`): some
  /// databases report a schema that is not there with the same code.
  bool isMissingTableError(Object error, String table);
}

/// An executor that runs SQL as it is, unprepared (`DB.unprepared`,
/// Laravel's `DB::unprepared`): several statements in one call, and
/// statements a server cannot prepare. `select`, `statement` and
/// `insertGetId` run one statement and refuse more on every built-in
/// driver. Nothing is bound here, so never build the SQL from input. Every
/// executor of the built-in drivers implements it; a driver of another
/// package may not.
abstract interface class UnpreparedExecutor {
  /// Runs [sql] unprepared; it may hold several statements.
  Future<void> unprepared(String sql);

  /// [executor]'s [unprepared], or an [UnsupportedError] for an executor
  /// that has none.
  static Future<void> run(QueryExecutor executor, String sql) =>
      switch (executor) {
        final UnpreparedExecutor unprepared => unprepared.unprepared(sql),
        _ => throw UnsupportedError(
          'This database driver (${executor.runtimeType}) cannot run '
          'unprepared SQL.',
        ),
      };
}

/// SQL text a driver refused for its shape before the database saw it
/// (SQLite's; MySQL's NUL check). Through `DB` and the `DatabaseManager`
/// it arrives wrapped in a [QueryException] (its [QueryException.previous]);
/// a driver called directly throws it as is.
sealed class SqlTextException implements Exception {
  const SqlTextException(this.message);

  /// What was refused.
  final String message;

  @override
  String toString() => '$runtimeType: $message';
}

/// SQL holding several statements where `select`, `statement` or
/// `insertGetId` run one (SQLite's; MySQL and PostgreSQL refuse it with
/// their own syntax error). Run a script with `DB.unprepared`.
final class MultipleStatementsException extends SqlTextException {
  /// The SQL was refused for [message].
  const MultipleStatementsException(super.message);
}

/// SQL holding no statement (empty, blanks, a comment, `;`) given
/// bindings, or to `select` (SQLite's). Without bindings, `statement` and
/// `insertGetId` treat it as nothing to do.
final class NoStatementException extends SqlTextException {
  /// The SQL was refused for [message].
  const NoStatementException(super.message);
}

/// SQL holding a NUL character (code unit 0), refused before it reaches
/// SQLite: `package:sqlite3` looped for ever on it in `select`, and
/// `sqlite3_exec` silently stopped at it.
final class NulInSqlException extends SqlTextException {
  /// The SQL was refused for [message].
  const NulInSqlException(super.message);
}

/// A driver that recognises a unique index or primary key refusing a row
/// among its errors (Laravel's `isUniqueConstraintError`), so it surfaces
/// as [UniqueConstraintViolationException].
abstract interface class QueryErrors {
  /// Whether [error] is a unique index or primary key refusing a row.
  bool isUniqueConstraintError(Object error);
}

/// A query the database refused (Laravel's `QueryException`): the driver's
/// error ([previous]) with the connection and the SQL.
///
/// Unlike Laravel's, the message keeps the `?` placeholders and only the
/// first line of the driver's error (SQLite's next lines repeat the SQL with
/// its parameters): the values, which may be password hashes or personal
/// data, are in [bindings], away from logs and error trackers. The
/// database's own words may still name a conflicting value (MySQL's
/// `Duplicate entry '...'`, PostgreSQL's detail), as in Laravel.
class QueryException implements Exception, OneLineError {
  /// The error [previous] of [sql] with [bindings] on [connectionName].
  QueryException(this.connectionName, this.sql, this.bindings, this.previous);

  /// The connection the query ran on.
  final String connectionName;

  /// The SQL, with placeholders.
  final String sql;

  /// The bound values; kept out of [message].
  final List<Object?> bindings;

  /// The driver's own error (`SqliteException`, `ServerException`,
  /// `MySQLServerException`, ...).
  final Object previous;

  /// The driver's first line of error, with the connection and the SQL.
  @override
  String get message =>
      '${'$previous'.split('\n').first.trim()} '
      '(Connection: $connectionName, SQL: $sql)';

  @override
  String toString() => '$runtimeType: $message';
}

/// A row a unique index or primary key refused (Laravel's
/// `UniqueConstraintViolationException`): two requests registering the
/// same email at once, say. As in Laravel it is a server error unless
/// caught; `createOrFirst` and `firstOrCreate` catch it for you.
final class UniqueConstraintViolationException extends QueryException {
  /// A refused row; see [QueryException].
  UniqueConstraintViolationException(
    super.connectionName,
    super.sql,
    super.bindings,
    super.previous,
  );
}

/// No connection of the pool became free within the connect timeout
/// (`DB_CONNECT_TIMEOUT`): every connection is held by a query or a
/// transaction. Distinct from a slow query; raise `DB_POOL_SIZE` or keep
/// transactions short (`DB.transaction(timeout:)`). [sql] is empty when
/// the connection was wanted for a transaction. A request that does not
/// catch it is answered `503` with `Retry-After`.
///
/// Also when the pool has no connection and the database server refuses it
/// one ([PoolExhaustedException.refused]): then `DB_POOL_SIZE` is too large
/// rather than too small.
final class PoolExhaustedException extends QueryException {
  /// The pool of [connectionName] had no free connection for [waited].
  PoolExhaustedException(
    String connectionName,
    this.waited, {
    String sql = '',
    List<Object?> bindings = const <Object?>[],
  }) : super(
         connectionName,
         sql,
         bindings,
         TimeoutException(
           'No connection of the pool became free within $waited',
           waited,
         ),
       );

  /// The pool of [connectionName] has no connection, and the server has none
  /// left to give (`max_connections`): it answered with [refusal].
  PoolExhaustedException.refused(
    String connectionName,
    Object refusal, {
    String sql = '',
    List<Object?> bindings = const <Object?>[],
  }) : waited = Duration.zero,
       super(connectionName, sql, bindings, _NoConnectionLeft(refusal));

  /// How long the caller waited for a connection.
  final Duration waited;
}

/// The database server cannot be reached: it refused the connection, closed
/// it under the statement, is starting or stopping, or takes no more
/// connections. [previous] is the driver's error, and [sql] is empty when the
/// connection was wanted for a transaction. A request that does not catch it
/// is answered `503` with `Retry-After`.
///
/// Nothing has happened: the statement was never sent, the server says that it
/// ended it, it only reads, or its transaction is rolled back. A write outside
/// a transaction whose connection was lost after it was sent is an
/// [UnknownWriteException]. It is about this statement: work after a commit
/// (`DB.afterCommit`) can throw it out of `DB.transaction`, whose rows are
/// saved then, and the answer is a `500`. The `COMMIT` of `DB.transaction` whose
/// answer never came throws an [UnknownCommitException]: nobody can say whether
/// the transaction happened either, so nothing may invite to try it again.
///
/// Not for a mistake of the configuration (a wrong password, an unknown
/// database, a host name that does not exist); SQLite has no server and never
/// throws it.
final class DatabaseUnreachableException extends QueryException {
  /// The server of [connectionName] could not be reached for [sql].
  DatabaseUnreachableException(
    String connectionName,
    Object previous, {
    String sql = '',
    List<Object?> bindings = const <Object?>[],
  }) : super(connectionName, sql, bindings, previous);

  @override
  String get message => sql.isEmpty
      ? '${'$previous'.split('\n').first.trim()} '
            '(Connection: $connectionName)'
      : super.message;
}

/// The connection to the database was lost after a statement was sent, and
/// nobody can say whether it ran: a write outside a transaction (or a
/// `COMMIT` in SQL of one's own) may have happened; or it was lost in a
/// transaction of which something may be saved, or in which something was on
/// another connection. [previous] is the driver's error.
///
/// A [DatabaseUnreachableException] says that nothing happened and that the
/// client may try again; this one does not. A request that does not catch it
/// is answered `500` without `Retry-After`, for a client or a proxy that
/// repeats a `POST` would write twice. Look whether the write is there, or put
/// it into `DB.transaction`, where only the `COMMIT` can be in doubt.
final class UnknownWriteException extends QueryException {
  /// [sql] was sent on [connectionName], and its answer never came.
  UnknownWriteException(
    super.connectionName,
    super.sql,
    super.bindings,
    super.previous,
  );

  @override
  String get message =>
      'The connection was lost, and the statement may have '
      'run: ${super.message}';
}

const String _tooManyAdvice =
    'All pools together want more connections than the server has: lower '
    'DB_POOL_SIZE, APP_ISOLATES or APP_PROCESSES, or raise its '
    'max_connections. dartisan doctor does the sum for one server; other '
    'servers, queue workers and a deploy that runs two versions come on top.';

/// What a driver logs when the database server refused the pool of
/// [connectionName] another connection with [refusal], and the pool goes on
/// with the [connections] it has of the [wanted] it may open.
String fullServerWarning(
  String connectionName,
  Object refusal, {
  required int connections,
  required int wanted,
}) =>
    '[$connectionName] The database server refused another connection '
    '($refusal). This pool goes on with $connections of $wanted for now, and '
    'queries wait for these. $_tooManyAdvice';

/// A server that has no connection left to give, in its own words.
final class _NoConnectionLeft implements Exception {
  _NoConnectionLeft(this.refusal);

  final Object refusal;

  @override
  String toString() =>
      'The database server refused this pool a connection '
      '(${'$refusal'.split('\n').first.trim()}). '
      '$_tooManyAdvice';
}

/// What is still to be done behind the answer to a query, before its caller is
/// told: [value] with a result, [error] with what failed.
@internal
final class QueryEnding<T> {
  QueryEnding(this.value, this.error);

  final T Function(T value) value;
  final Never Function(Object error, StackTrace stack) error;

  /// Whether the driver does it, and the future it gave is the caller's.
  bool isTaken = false;
}

/// A driver that waits for the answer to a query with a callback of its own,
/// and can do what comes behind it there, without a future in between. For the
/// drivers of the framework.
@internal
abstract interface class EndsQueries {
  /// Set for the query that is asked next, and only while it is asked. Who
  /// takes it says so ([QueryEnding.isTaken]) before the call returns; else
  /// whoever set it does it. It is that of the query's own type: who takes it
  /// asks for a `QueryEnding<int>` and the like by name.
  set ending(QueryEnding<Object?>? ending);
}

/// Wraps an executor so a failing query throws [QueryException], or
/// [UniqueConstraintViolationException] when [errors] recognises one, as
/// Laravel's `runQueryCallback` does, or, when [unreachable] says that the
/// server is gone, [DatabaseUnreachableException] or, for a write that may have
/// happened, [UnknownWriteException]. The exception is thrown with the
/// driver's stack trace, or, when the driver failed without one, with the
/// trace of the call that ran the query.
final class QueryExceptionExecutor
    implements ColumnSelect, UnpreparedExecutor, SavepointExecutor {
  /// Wraps [inner], recognising unique violations through [errors] and a
  /// server that is gone through [unreachable].
  QueryExceptionExecutor(
    this.inner,
    this.connectionName,
    this._errors, {
    this._unreachable,
    this._isInTransaction,
  }) : manager = null,
       _driver = null,
       _onUnknown = null,
       _onDone = null;

  /// The executor of a connection of [manager].
  @internal
  QueryExceptionExecutor.of(
    this.manager,
    this.inner,
    this.connectionName,
    this._driver, {
    this._isInTransaction,
    this._onUnknown,
    this._onDone,
  }) : _errors = null,
       _unreachable = null;

  /// The `DatabaseManager` whose connection this is, when one made it.
  @internal
  final Object? manager;

  /// The wrapped executor.
  final QueryExecutor inner;

  /// The connection name reported in errors.
  final String connectionName;

  /// The driver's error classifier, when it has one.
  QueryErrors? get errors => switch (_driver) {
    final QueryErrors driver => driver,
    _ => _errors,
  };
  final QueryErrors? _errors;

  /// The driver of [manager]'s connection. What it can recognise is asked for
  /// when a query fails, not for each one.
  final Object? _driver;

  /// The driver, when it recognises a server that is out of reach.
  UnreachableErrors? get unreachable => switch (_driver) {
    final UnreachableErrors driver => driver,
    _ => _unreachable,
  };
  final UnreachableErrors? _unreachable;

  @override
  SqlDialect get dialect => inner.dialect;

  /// Whether the transaction [inner] runs in is still open, and so goes with
  /// its connection; null for none.
  final bool Function()? _isInTransaction;

  /// Told a statement that may have run without an answer, and one that ran,
  /// also when it failed on its way.
  final void Function(String sql)? _onUnknown;
  final void Function(String sql, SqlDialect dialect)? _onDone;

  /// The error of [sql] as its caller gets it: [error], when it is none of the
  /// query itself.
  @internal
  Object explain(String sql, List<Object?> bindings, Object error) =>
      error is! Exception ||
          error is QueryException ||
          error is TransactionTimeoutException ||
          error is OperationCancelledException
      ? error
      : errors?.isUniqueConstraintError(error) ?? false
      ? UniqueConstraintViolationException(connectionName, sql, bindings, error)
      : !(unreachable?.isUnreachable(error) ?? false)
      ? _refused(sql, bindings, error)
      : _leftNothing(sql, error)
      ? DatabaseUnreachableException(
          connectionName,
          error,
          sql: sql,
          bindings: bindings,
        )
      : _unknown(sql, bindings, error);

  QueryException _refused(String sql, List<Object?> bindings, Object error) {
    if (unreachable != null &&
        unreachable!.mayStillRun(error) &&
        !_leftNothing(sql, error)) {
      _onUnknown?.call(sql);
    }
    return QueryException(connectionName, sql, bindings, error);
  }

  UnknownWriteException _unknown(
    String sql,
    List<Object?> bindings,
    Object error,
  ) {
    _onUnknown?.call(sql);
    return UnknownWriteException(connectionName, sql, bindings, error);
  }

  /// Whether it is certain that [sql], which was sent and failed with [error],
  /// a server that is gone, changed nothing.
  bool _leftNothing(String sql, Object error) =>
      switch (_isInTransaction?.call()) {
        true when SqlEffect.leavesTransactionOpen(sql, dialect) => true,
        // The transaction has committed before, and with it what a second try
        // would write again, even when this statement only reads.
        false => false,
        _ =>
          SqlEffect.onlyReads(sql, dialect) ||
              unreachable!.hasEnded(error) &&
                  SqlEffect.isAllOrNothing(sql, dialect),
      };

  // One future for a query. An error is thrown on at once, never a turn later:
  // of two queries that fail together, whoever awaits the first must be able
  // to listen to the second in time.
  Future<T> _guarded<T>(
    String sql,
    List<Object?> bindings,
    Future<T> Function() run,
  ) {
    WaitMark? mark;
    // Leads a trace taken in `onError` on to who awaits the query. Null while
    // the driver is asked: it may fail before it gives its future.
    @pragma('vm:awaiter-link')
    Future<T>? told;
    T value(T result) {
      mark?.leave();
      _onDone?.call(sql, dialect);
      return result;
    }

    Never failed(Object error, StackTrace stack) =>
        _failed(sql, bindings, mark, error, stack, told);
    // Only for a driver that can take it.
    QueryEnding<T>? ending;
    final Future<T> running;
    try {
      // Work that was given up (a job past its timeout) starts nothing more.
      CancellationToken.current?.throwIfCancelled();
      mark = WaitMark.enter(WaitKind.query, connectionName);
      if (inner case final EndsQueries driver) {
        driver.ending = ending = QueryEnding<T>(value, failed);
        try {
          running = run();
        } finally {
          driver.ending = null;
        }
      } else {
        running = run();
      }
    } catch (error, stack) {
      return Future<T>.sync(
        () => _failed(sql, bindings, mark, error, stack, null),
      );
    }
    return told = ending != null && ending.isTaken
        ? running
        : running.then(value, onError: failed);
  }

  /// Throws what the caller of a query that failed with [error] is told.
  /// [told] is the future of that caller: the closure that calls this has to
  /// hold it, for the trace. Nobody reads it here, and a native binary leaves
  /// such a parameter out, unless the method is an entry point.
  @pragma('vm:entry-point')
  Never _failed(
    String sql,
    List<Object?> bindings,
    WaitMark? mark,
    Object error,
    StackTrace stack,
    Future<Object?>? told,
  ) {
    // Before the mark goes: a driver stops a query the moment the time of its
    // work is up. When that is found out here first, it was this query that
    // the work waited for.
    if (CancellationToken.current case final work? when !work.isCancelled) {
      try {
        work.throwIfCancelled();
      } on OperationCancelledException {
        // Told below, for an error that is none of the work itself.
      }
    }
    mark?.leave();
    if (error is ListenerFailure) {
      _onDone?.call(sql, dialect);
      Error.throwWithStackTrace(error.error, stack);
    }
    if (error is! Exception ||
        error is QueryException ||
        // Not the query's failure: the transaction it was part of timed out.
        error is TransactionTimeoutException ||
        // Nor this: the work it was part of was given up.
        error is OperationCancelledException) {
      Error.throwWithStackTrace(error, stack);
    }
    // Before the next line: that a write may have happened is noted here.
    final explained = explain(sql, bindings, error);
    // What a script did before the statement that failed is saved as well.
    if (_onDone != null &&
        explained is! DatabaseUnreachableException &&
        explained is! PoolExhaustedException &&
        SqlEffect.failsInPart(sql, dialect)) {
      _onDone(sql, dialect);
    }
    // Stopped by the driver because the work ran out of time, or failed
    // in work given up meanwhile: whatever it says, nobody waits for it.
    CancellationToken.current?.throwIfCancelled();
    Error.throwWithStackTrace(
      explained,
      // A driver that completes a query from a socket callback may fail it
      // without a stack trace, and the exception would then say which SQL
      // failed but not which code ran it: the trace of this call, with the
      // callers awaiting it, stands in.
      identical(stack, StackTrace.empty) ? StackTrace.current : stack,
    );
  }

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _guarded(sql, bindings, () => inner.select(sql, bindings));

  @internal
  @override
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> bindings,
  ) => _guarded(sql, bindings, () => ColumnSelect.run(inner, sql, bindings));

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _guarded(sql, bindings, () => inner.execute(sql, bindings));

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _guarded(sql, bindings, () => inner.insertGetId(sql, bindings));

  @override
  Future<void> unprepared(String sql) => _guarded(
    sql,
    const <Object?>[],
    () => UnpreparedExecutor.run(inner, sql),
  );

  @internal
  @override
  Future<void> savepoint(String name) => _guarded(
    'SAVEPOINT $name',
    const <Object?>[],
    () => SavepointExecutor.set(inner, name),
  );

  @internal
  @override
  Future<void> releaseSavepoint(String name) => _guarded(
    'RELEASE SAVEPOINT $name',
    const <Object?>[],
    () => SavepointExecutor.release(inner, name),
  );

  @internal
  @override
  Future<void> rollbackToSavepoint(String name) => _guarded(
    'ROLLBACK TO SAVEPOINT $name',
    const <Object?>[],
    () => SavepointExecutor.rollbackTo(inner, name),
  );
}

/// What a listener threw of a query that has run: no failure of the query. Its
/// caller is told [error] itself.
@internal
final class ListenerFailure implements Exception {
  /// Around what the listener threw.
  ListenerFailure(this.error);

  /// What it threw.
  final Object error;
}

/// A transaction (or savepoint) still running when its `timeout` passed
/// ([DatabaseManager.transaction]): it was rolled back, and later queries
/// of its body throw this too.
final class TransactionTimeoutException extends TimeoutException {
  /// A transaction given up after [timeout].
  TransactionTimeoutException(Duration timeout)
    : super(
        'The database transaction did not finish within $timeout; it was '
        'rolled back.',
        timeout,
      );
}
