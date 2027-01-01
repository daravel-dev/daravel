import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Pointer;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sqlite3/sqlite3.dart';

import '../foundation/cancellation.dart';
import '../foundation/exceptions.dart';
import 'advisory_lock.dart';
import 'body_ends.dart';
import 'column_rows.dart';
import 'database_config.dart';
import 'orm/casts.dart' show formatDateTime;
import 'query_executor.dart';
import 'savepoint_executor.dart';
import 'sqlite_select.dart';
import 'statement_cache.dart';
import 'transaction_level.dart';

/// SQLite driver backed by `package:sqlite3` (synchronous FFI).
///
/// One connection per isolate; transactions are serialized with an async
/// lock because SQLite is single-writer. While a transaction is open, queries
/// from outside it (another request on the same isolate) wait until it
/// commits or rolls back, so they never join or get rolled back with it;
/// queries from inside it are recognised by a zone token. A query that
/// waits longer than [busyTimeout] for one transaction fails with
/// `SQLITE_BUSY`, as a second connection would. File databases are opened
/// in WAL mode with that busy timeout (BLUEPRINT_V2 §2.2.4), and
/// transactions begin with `BEGIN IMMEDIATE`, so one that reads and then
/// writes never finds that another isolate wrote in between.
final class SqliteDriver
    implements
        DatabaseDriver,
        ColumnSelect,
        QueryErrors,
        MissingTableErrors,
        RetryableErrors,
        AdvisoryLockingDriver,
        UnpreparedExecutor,
        SavepointExecutor,
        SeenEnds {
  /// SQLITE_CONSTRAINT_UNIQUE (2067) and SQLITE_CONSTRAINT_PRIMARYKEY
  /// (1555), as Laravel matches "UNIQUE constraint failed".
  @override
  bool isUniqueConstraintError(Object error) =>
      error is SqliteException &&
      (error.extendedResultCode == 2067 || error.extendedResultCode == 1555);

  /// Whether SQLite refused a statement for a column that is not there before
  /// it ran any of it: a trigger may say the same with rows written.
  @internal
  static bool isMissingColumn(Object error) =>
      error is SqliteException &&
      error.operation == 'preparing statement' &&
      error.message.startsWith('no such column');

  /// SQLite has no code of its own for it, only SQLITE_ERROR (1) with the
  /// message `no such table: activity_log` (`main.activity_log` when a
  /// trigger or a view asks for it).
  @override
  bool isMissingTableError(Object error, String table) =>
      error is SqliteException &&
      error.resultCode == 1 &&
      !table.contains('.') &&
      const ['', 'main.', 'temp.'].any(
        (schema) =>
            error.message.toLowerCase() ==
            'no such table: $schema$table'.toLowerCase(),
      );

  /// `SQLITE_BUSY` (5, including `SQLITE_BUSY_SNAPSHOT`, 517) and
  /// `SQLITE_LOCKED` (6): another connection held the lock past the busy
  /// timeout, so `DB.transaction(attempts: n)` runs the body again.
  @override
  bool isRetryableError(Object error) =>
      error is SqliteException &&
      (error.extendedResultCode & 0xff == 5 ||
          error.extendedResultCode & 0xff == 6);

  /// A SQLite connection on the file [path] (`:memory:` for an in-memory
  /// database), named [name].
  SqliteDriver({
    required this.path,
    this.name = 'sqlite',
    this.busyTimeout = const Duration(seconds: 5),
  });

  /// The driver for a configured connection (`DB_DATABASE` is the file), as
  /// a `DatabaseDriverFactory`:
  /// `withDatabaseDriver('sqlite', SqliteDriver.fromConfig)`. The option
  /// `busy_timeout` (milliseconds, as in Laravel) sets [busyTimeout].
  factory SqliteDriver.fromConfig(String name, ConnectionConfig connection) {
    final busy = switch (connection.options['busy_timeout']) {
      final int ms => ms,
      final String ms => int.tryParse(ms),
      _ => null,
    };
    return SqliteDriver(
      path: connection.database,
      name: name,
      busyTimeout: busy == null || busy < 0
          ? const Duration(seconds: 5)
          : Duration(milliseconds: busy),
    );
  }

  /// File path, `:memory:` or a `file:` URI.
  final String path;

  @override
  final String name;

  /// How long a statement waits for a lock: another connection's (SQLite's
  /// `busy_timeout`), or a transaction of this connection that the
  /// statement is not part of. 5 seconds by default.
  final Duration busyTimeout;

  /// Whether [path] is opened with this driver's pragmas (`busy_timeout`,
  /// WAL, `synchronous`): a file path, not `:memory:` or a `file:` URI.
  bool get _setsFilePragmas => path != ':memory:' && !path.startsWith('file:');

  /// The lock wait SQLite applies on this connection: [busyTimeout] for a
  /// file path; zero for `:memory:` and a `file:` URI, where no
  /// `busy_timeout` is set; and zero for a value `PRAGMA busy_timeout`
  /// does not take (negative, or past a 32-bit integer), which leaves the
  /// connection without one.
  Duration get appliedBusyTimeout {
    final ms = busyTimeout.inMilliseconds;
    return _setsFilePragmas && ms >= 0 && ms <= 0x7fffffff
        ? busyTimeout
        : Duration.zero;
  }

  Database? _db;
  Future<void> _transactionQueue = Future<void>.value();

  /// Zone key holding the token of the transaction a zone runs in, which
  /// knows the one around it: that may be of another SQLite file. One key for
  /// all, so that work which steps out of a transaction leaves this behind too
  /// (`DatabaseManager.afterwards`).
  @internal
  static const Symbol zoneKey = #daravel.sqliteTransaction;

  /// Token and completion of the open transaction, if any.
  _Token? _activeToken;
  Completer<void>? _activeDone;

  /// What the statements after an error at which SQLite rolled the open
  /// transaction back by itself (`INSERT OR ROLLBACK`, a full disk) are told:
  /// they would commit by themselves. And that error, which ends the
  /// transaction.
  SqliteException? _isGone;
  SqliteException? _goneBy;

  /// Whether the current zone is part of the open transaction.
  bool get _isInside {
    var token = Zone.current[zoneKey] as _Token?;
    while (token != null && !identical(token, _activeToken)) {
      token = token.around;
    }
    return token != null;
  }

  /// Waits while a transaction that the current zone is not part of is
  /// open, at most [busyTimeout] for each: a query started outside a
  /// transaction and awaited inside it would otherwise wait for ever.
  Future<void> _waitTurn() async {
    final token = CancellationToken.current;
    while (true) {
      final done = _activeDone;
      if (done == null || _isInside) {
        return;
      }
      try {
        await done.future.timeout(busyTimeout);
      } on TimeoutException {
        throw SqliteException(
          extendedResultCode: 5, // SQLITE_BUSY
          message: 'database is locked',
          explanation:
              'waited $busyTimeout for a transaction on this connection that the '
              'query is not part of (a query started outside DB.transaction '
              'and awaited inside it never gets its turn)',
        );
      }
      // Given up while it waited: its turn goes to the next.
      token?.throwIfCancelled();
      TransactionLevel.throwIfGivenUp();
    }
  }

  bool get _mustWait => _activeDone != null && !_isInside;

  /// For every statement, in the turn that runs it, whatever it waited for: one
  /// outside a transaction has no level that would refuse it.
  @pragma('vm:prefer-inline')
  void _ensureWanted() {
    if (_activeDone == null) {
      TransactionLevel.throwIfGivenUp();
    }
  }

  /// Notes that SQLite has ended the open transaction at [error].
  void _noteGone(SqliteException error) {
    if (_goneBy == null && _activeDone != null && rolledBackItself) {
      _goneBy = error;
      _isGone = SqliteException(
        // Not a constraint: this is said of statements that broke none.
        extendedResultCode: error.resultCode == 19
            ? 1
            : error.extendedResultCode,
        message:
            'SQLite has rolled the transaction back at an error before this '
            'statement: ${error.message}',
      );
    }
  }

  /// Notes that [sql] failed with [error].
  void _noteFailed(String sql, SqliteException error, {bool isScript = false}) {
    if (_activeDone != null) {
      _ends.ran(
        sql,
        isScript: isScript,
        isOpen: !rolledBackItself,
        hasFailed: true,
      );
    }
    _noteGone(error);
  }

  /// Notes that [sql] has run. In a transaction only statements of its body do:
  /// all others wait ([_mustWait]). One statement cannot end it and begin
  /// another here, so its text is not even looked at while one is open.
  void _noteRan(String sql, {bool isScript = false}) {
    if (_activeDone == null) {
      return;
    }
    final isOpen = !_opened.autocommit;
    if (isScript || !isOpen || !_ends.isOpen) {
      _ends.ran(sql, isScript: isScript, isOpen: isOpen);
    }
  }

  @internal
  @override
  BodyEnds get ends => _ends;
  final BodyEnds _ends = BodyEnds(SqlDialect.sqlite);

  @internal
  @override
  Future<void>? settleEnds() => null;

  /// Whether [error] only says that SQLite had ended the transaction before.
  bool _isOfGone(Object error) =>
      _isGone != null &&
      identical(error is QueryException ? error.previous : error, _isGone);

  @override
  SqlDialect get dialect => SqlDialect.sqlite;

  @override
  bool get isConnected => _db != null;

  @override
  Future<void> connect() async {
    if (_db != null) {
      return;
    }
    final isMemory = !_setsFilePragmas;
    if (!isMemory) {
      final parent = File(path).parent;
      if (!parent.existsSync()) {
        parent.createSync(recursive: true);
      }
    }
    final Database db;
    try {
      db = sqlite3.open(path);
    } on ArgumentError catch (error) {
      if (!'$error'.contains('dynamic library')) {
        rethrow;
      }
      // A bundle built with `dartisan build --no-sqlite` loads SQLite from
      // the operating system, which may not have it.
      throw StateError(
        'SQLite is not available: this build leaves the SQLite library out '
        '(dartisan build --no-sqlite) and the operating system has none. '
        'Install it (e.g. apt install libsqlite3-0) or build with SQLite '
        'bundled. Cause: $error',
      );
    }
    try {
      if (!isMemory) {
        // First, so that switching to WAL (and every later statement) waits
        // for another isolate or process opening the same file instead of
        // failing with SQLITE_BUSY.
        db.execute('PRAGMA busy_timeout = ${busyTimeout.inMilliseconds}');
        await _enableWal(db);
        db.execute('PRAGMA synchronous = NORMAL');
      }
      db.execute('PRAGMA foreign_keys = ON');
    } on Object {
      // A file that is not a database (SQLITE_NOTADB), one that stays busy:
      // the handle was open and never closed, keeping the file locked, and
      // each retry (the manager connects again on the next query) leaked
      // one more.
      db.close();
      rethrow;
    }
    _db = db;
  }

  /// Switches the file to WAL. The mode is stored in the file, so only the
  /// first connection has to set it; when several isolates open a new file
  /// at once, the switch answers SQLITE_BUSY without consulting the busy
  /// timeout, so it is retried briefly.
  static Future<void> _enableWal(Database db) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    var delay = const Duration(milliseconds: 5);
    while (true) {
      try {
        final mode = db.select('PRAGMA journal_mode').first.values.first;
        if ('$mode'.toLowerCase() == 'wal') {
          return;
        }
        db.execute('PRAGMA journal_mode = WAL');
        return;
      } on SqliteException catch (error) {
        final busy = error.extendedResultCode & 0xff == 5; // SQLITE_BUSY
        if (!busy || DateTime.now().isAfter(deadline)) {
          rethrow;
        }
      }
      await Future<void>.delayed(delay);
      if (delay < const Duration(milliseconds: 100)) {
        delay *= 2;
      }
    }
  }

  @override
  Future<void> close() async {
    // Before the connection: one of its statements would hold the file open.
    _known.clear();
    _db?.close();
    _db = null;
  }

  /// The lock of a second SQLite file beside the database,
  /// `<path>-<name>`, held by an open `BEGIN EXCLUSIVE` on it.
  ///
  /// SQLite has no named locks, and its write lock on the database itself
  /// would shut out the work this one guards. SQLite's own locking does for
  /// the second file what a file lock of `dart:io` does not: it also holds
  /// between two connections of one process. The operating system drops it
  /// with the process. The file stays, empty: deleting it could leave two
  /// holders, one on the deleted file and one on the next.
  ///
  /// An in-memory database has no such file: its lock is always free. A
  /// `file:` URI may name either, depending on how SQLite was built, so the
  /// open connection is asked for its file.
  ///
  /// [ConfigException] when this user may not write the lock file, also one
  /// that another user's run left behind: SQLite would open it for reading,
  /// where `BEGIN EXCLUSIVE` succeeds for everybody.
  @override
  Future<AdvisoryLock?> advisoryLock(
    String name, {
    required Duration wait,
    void Function()? onWait,
  }) async {
    AdvisoryLock.checkedName(name);
    final database = _setsFilePragmas
        ? path
        : '${_opened.select('PRAGMA database_list').first['file'] ?? ''}';
    if (database.isEmpty) {
      return AdvisoryLock(
        check: () async => true,
        release: () async {},
        keepAlive: null,
      );
    }
    // The file behind a link: two paths to one database are one lock.
    final file = File(database);
    final target =
        '${file.existsSync() ? file.resolveSymbolicLinksSync() : database}'
        '-$name';
    Never refused(SqliteException error) => throw ConfigException(
      'The lock file [$target] beside the SQLite database cannot be written '
      '(${error.message}). Let this user write to it and to its directory, '
      'or, for migrations, set DB_MIGRATION_LOCK_TIMEOUT=off to run without '
      'the lock.',
    );
    final Database lock;
    try {
      lock = sqlite3.open(target);
    } on SqliteException catch (error) {
      refused(error);
    }
    try {
      final taken = await AdvisoryLock.poll(
        () async {
          try {
            // Without a busy timeout, which would stop the isolate. The last
            // statement is refused on a file opened for reading; its change
            // is never committed, nor its journal written beside the file.
            lock
              ..execute('PRAGMA journal_mode = MEMORY')
              ..execute('BEGIN EXCLUSIVE')
              ..execute('PRAGMA user_version = 1');
            return true;
          } on SqliteException catch (error) {
            if (isRetryableError(error)) {
              return false;
            }
            refused(error);
          }
        },
        wait: wait,
        onWait: onWait,
      );
      if (!taken) {
        lock.close();
        return null;
      }
    } catch (_) {
      lock.close();
      rethrow;
    }
    return AdvisoryLock(
      check: () async => true,
      release: () async => lock.close(),
      keepAlive: null,
    );
  }

  /// [_opened] for a statement that has its turn.
  Database get _database {
    if (_isGone case final error?) {
      throw error;
    }
    return _opened;
  }

  Database get _opened {
    final db = _db;
    if (db == null) {
      throw StateError(
        'SQLite connection [$name] is not open; call connect() first.',
      );
    }
    return db;
  }

  /// Runs [body] and interrupts its statement once [limit] is over: it then
  /// fails with `SQLITE_INTERRUPT`. A statement holds this isolate until it
  /// ends, so another isolate keeps the time.
  @internal
  Future<T> interruptAfter<T>(Duration limit, Future<T> Function() body) async {
    final ended = ReceivePort();
    try {
      final timer = await Isolate.spawn(
        _interrupt,
        (_database.handle.address, limit),
        onExit: ended.sendPort,
        debugName: 'daravel sqlite limit',
      );
      try {
        return await body();
      } finally {
        // Waited for, so no interrupt meets a later statement or a closed
        // connection.
        timer.kill(priority: Isolate.immediate);
        await ended.first;
      }
    } finally {
      ended.close();
    }
  }

  static Future<void> _interrupt((int, Duration) connection) async {
    final (address, limit) = connection;
    final db = sqlite3.fromPointer(
      Pointer.fromAddress(address),
      borrowed: true,
    );
    await Future<void>.delayed(limit);
    while (true) {
      db.interrupt();
      // Again: an interrupt does nothing to a statement not begun yet.
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    if (_mustWait) {
      await _waitTurn();
    }
    _ensureWanted();
    final values = _normalize(bindings);
    if (_again(sql, values, byPosition: false) case final rows?) {
      return rows;
    }
    final result = _oneStatement(sql, () => _database.select(sql, values));
    _noteRan(sql);
    if (_isSelect(sql)) {
      _known[sql] ??= _Known();
    }
    // sqlite3 wraps each row in an unmodifiable copy when iterated as a
    // map. Read the cells by position instead. As with Row[name], the last
    // column with a given name wins, in the first column's place.
    final names = result.columnNames;
    return <Map<String, Object?>>[
      for (final cells in result.rows)
        {for (var i = 0; i < names.length; i++) names[i]: cells[i]},
    ];
  }

  @internal
  @override
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> bindings,
  ) async {
    if (_mustWait) {
      await _waitTurn();
    }
    _ensureWanted();
    final values = _normalize(bindings);
    if (_again(sql, values, byPosition: true) case final rows?) {
      return rows;
    }
    final result = _oneStatement(sql, () => _database.select(sql, values));
    _noteRan(sql);
    final names = result.columnNames;
    final known = _known[sql] ??= _Known();
    if (known.table case final table? when _sameNames(table.names, names)) {
      return ColumnRows.of(table, result.rows);
    }
    // For duplicate labels keep normal map semantics: last value wins.
    if (names.toSet().length != names.length) {
      return [for (final row in result) Map<String, Object?>.of(row)];
    }
    return ColumnRows.of(known.table = ColumnTable(names), result.rows);
  }

  /// What is known of the statements that read last, by their SQL. Each may
  /// hold a prepared statement, some kilobytes: at most twice as many.
  final StatementCache<_Known> _known = StatementCache(
    size: 128,
    dropped: (known) => known.select?.close(),
  );

  /// How many statements are kept prepared.
  @internal
  int get keptStatements =>
      _known.values.where((known) => known.select != null).length;

  /// The rows of [sql] when it has run before, on the statement kept for it;
  /// null for any other, which has not run then.
  List<Map<String, Object?>>? _again(
    String sql,
    List<Object?> values, {
    required bool byPosition,
  }) {
    final known = _known[sql];
    if (known == null) {
      return null;
    }
    final db = _database;
    // Most statements that are run twice run on; those that never come again
    // cost no memory.
    final select = known.select ??= _isSelect(sql)
        ? SqliteSelect(
            _oneStatement(
              sql,
              () => db.prepare(sql, persistent: true, checkNoTail: true),
            ),
          )
        : null;
    if (select == null) {
      return null;
    }
    final List<Map<String, Object?>>? rows;
    try {
      rows = select.read(values, byPosition: byPosition);
    } on SqliteException catch (error) {
      _known.remove(sql);
      if (error.resultCode == 1 && select.rowsRead == 0) {
        // A table or a column that is gone, mostly: a statement prepared now
        // says so in its own words. It is not run: the query has been.
        _oneStatement(sql, () => db.prepare(sql, checkNoTail: true)).close();
      }
      _noteFailed(sql, error);
      throw _asOfSelect(error);
    } on Object {
      _known.remove(sql);
      rethrow;
    }
    if (rows != null) {
      _noteRan(sql);
    }
    return rows;
  }

  /// Whether [sql] begins with the word. Only such a statement is the same
  /// each time it runs: the answer of a `PRAGMA` is compiled into it.
  static bool _isSelect(String sql) =>
      sql.length > 6 && sql.substring(0, 6).toUpperCase() == 'SELECT';

  /// [error] of a step as `Database.select` tells it.
  static SqliteException _asOfSelect(SqliteException error) =>
      error.operation != 'step'
      ? error
      : SqliteException(
          extendedResultCode: error.extendedResultCode,
          message: error.message,
          explanation: error.explanation,
          causingStatement: error.causingStatement,
          parametersToStatement: error.parametersToStatement,
          operation: 'selecting from statement',
          offset: error.offset,
        );

  static bool _sameNames(List<String> a, List<String> b) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) {
        return false;
      }
    }
    return true;
  }

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    if (_mustWait) {
      await _waitTurn();
    }
    _ensureWanted();
    final db = _database;
    // Nothing ran: 0, not the count of the statement before.
    return _runOne(db, sql, bindings) ? db.updatedRows : 0;
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    if (_mustWait) {
      await _waitTurn();
    }
    _ensureWanted();
    final db = _database;
    // Nothing ran, or no row was written (`INSERT OR IGNORE`): no id, not the
    // one of the insert before, which SQLite still tells.
    return _runOne(db, sql, bindings) && db.updatedRows > 0
        ? db.lastInsertRowId
        : null;
  }

  /// Runs [sql] with `sqlite3_exec`, several statements included
  /// (`DB.unprepared`, as `PDO::exec` does).
  ///
  /// One that fails leaves no transaction open that it has begun itself: the
  /// connection is that of every request, and what they write next would be
  /// part of it, for nobody to commit.
  @override
  Future<void> unprepared(String sql) async {
    if (_mustWait) {
      await _waitTurn();
    }
    _ensureWanted();
    _checkNoNul(sql);
    final db = _database;
    // In a DB.transaction its end does it, whatever the body has begun.
    final isAlone = _activeDone == null && db.autocommit;
    try {
      db.execute(sql);
    } on SqliteException catch (error) {
      _noteFailed(sql, error, isScript: true);
      if (isAlone) {
        _rollbackQuietly();
      }
      rethrow;
    }
    _noteRan(sql, isScript: true);
  }

  /// Runs [sql] as one prepared statement. `Database.execute` without
  /// parameters used `sqlite3_exec`, which runs every statement in [sql];
  /// now SQL holding several is refused, as `select` and every call with
  /// bindings already refused it. PDO SQLite, which Laravel uses, runs the
  /// first statement and drops the rest without a word; refusing is the
  /// safer side of that difference, and `DB.unprepared` runs a script.
  ///
  /// SQL holding no statement (empty, blanks, a comment, `;`) without
  /// bindings does nothing, as `sqlite3_exec` did; the result is whether a
  /// statement ran.
  ///
  /// With [isOwn] it sets, releases or goes back to a savepoint of
  /// `DB.transaction`.
  bool _runOne(
    Database db,
    String sql,
    List<Object?> bindings, {
    bool isOwn = false,
  }) {
    final PreparedStatement statement;
    try {
      statement = _oneStatement(sql, () => db.prepare(sql, checkNoTail: true));
    } on NoStatementException {
      if (bindings.isEmpty) {
        return false;
      }
      rethrow;
    }
    try {
      statement.execute(_normalize(bindings));
    } on SqliteException catch (error) {
      isOwn ? _noteGone(error) : _noteFailed(sql, error);
      rethrow;
    } finally {
      statement.close();
    }
    isOwn ? _noteOwn() : _noteRan(sql);
    return true;
  }

  /// Notes that a statement for a savepoint of `DB.transaction` has run. Behind an
  /// end that the body has sent it begins a transaction as well, and ends it;
  /// but that is no end by the body, whose last one stays what counts.
  void _noteOwn() {
    if (_activeDone != null) {
      _ends.isOpen = !_opened.autocommit;
    }
  }

  Future<void> _runOwn(String sql) async {
    if (_mustWait) {
      await _waitTurn();
    }
    _ensureWanted();
    _runOne(_database, sql, const [], isOwn: true);
  }

  @internal
  @override
  Future<void> savepoint(String name) => _runOwn('SAVEPOINT $name');

  @internal
  @override
  Future<void> releaseSavepoint(String name) =>
      _runOwn('RELEASE SAVEPOINT $name');

  @internal
  @override
  Future<void> rollbackToSavepoint(String name) =>
      _runOwn('ROLLBACK TO SAVEPOINT $name');

  /// Refuses [sql] holding a NUL character before `package:sqlite3` sees
  /// it: its statement loop stopped advancing at the NUL and spun for ever
  /// (`select`, and `execute` through a prepare), and `sqlite3_exec`
  /// silently ran only what came before it.
  static void _checkNoNul(String sql) {
    if (sql.contains(String.fromCharCode(0))) {
      throw const NulInSqlException(
        'SQLite refused SQL holding a NUL character.',
      );
    }
  }

  /// [body], with the `ArgumentError`s `package:sqlite3` throws for the
  /// shape of the SQL turned into exceptions the connection reports as a
  /// `QueryException` like any refused query: a second statement becomes
  /// a [MultipleStatementsException], no statement at all a
  /// [NoStatementException], and SQL holding a NUL is a
  /// [NulInSqlException] before the package sees it. The errors are
  /// recognised by their argument name and wording;
  /// statement_stacking_test.dart is what notices when an update of
  /// `package:sqlite3` changes them.
  T _oneStatement<T>(String sql, T Function() body) {
    _checkNoNul(sql);
    try {
      return body();
    } on SqliteException catch (error) {
      _noteFailed(sql, error);
      rethrow;
    } on ArgumentError catch (error) {
      if (error.name == 'sql') {
        final message = '${error.message}';
        if (message.contains('trailing')) {
          throw const MultipleStatementsException(
            'SQLite refused SQL holding several statements; run a script '
            'with DB.unprepared.',
          );
        }
        if (message.contains('Must contain')) {
          throw const NoStatementException(
            'SQLite found no statement in the SQL.',
          );
        }
      }
      rethrow;
    }
  }

  /// How many transactions are open or wait for their turn.
  int _transactions = 0;

  /// Completes with [previous], or fails when [timeout] passes or the work is
  /// cancelled before that: a transaction may be open for ever.
  static Future<void> _turnAfter(Future<void> previous, Duration? timeout) {
    final token = CancellationToken.current;
    if (timeout == null && token == null) {
      return previous;
    }
    final turn = Completer<void>();
    Timer? timer;
    CancellationListener? cancelled;
    void end([Object? error]) {
      timer?.cancel();
      cancelled?.remove();
      if (turn.isCompleted) {
        return;
      }
      error == null
          ? turn.complete()
          : turn.completeError(error, StackTrace.current);
    }

    if (timeout != null) {
      timer = Timer(timeout, () => end(TransactionTimeoutException(timeout)));
    }
    cancelled = token?.onCancel(
      () => end(OperationCancelledException(token.reason)),
    );
    unawaited(previous.then((_) => end()));
    return turn.future;
  }

  /// With a [timeout], the wait for the transactions before this one ends with
  /// a [TransactionTimeoutException] when that has passed. The [body] is not
  /// limited by it.
  @override
  Future<T> transaction<T>(
    Future<T> Function(QueryExecutor tx) body, {
    @internal Duration? timeout,
  }) {
    final previous = _transactionQueue;
    final release = Completer<void>();
    _transactionQueue = release.future;
    final cancellation = CancellationToken.current;
    var hasTurn = false;
    return (_transactions++ == 0 ? previous : _turnAfter(previous, timeout))
        .then((_) async {
          hasTurn = true;
          cancellation?.throwIfCancelled();
          // SQLite calls are synchronous, so nothing else runs between this
          // point and BEGIN: queries outside the transaction see the token
          // before the transaction has written anything.
          final token = _Token(Zone.current[zoneKey] as _Token?);
          final done = Completer<void>();
          _activeToken = token;
          _activeDone = done;
          try {
            // IMMEDIATE takes the write lock now (waiting up to the busy
            // timeout for another isolate's), not at the first write: a
            // deferred transaction that read and then wrote after another
            // connection committed failed at once with
            // SQLITE_BUSY_SNAPSHOT, and two that both read first could
            // never both upgrade.
            _database.execute('BEGIN IMMEDIATE');
            bodyHasSaved = false;
            _ends.begin();
            try {
              final result = await runZoned(
                () => body(this),
                zoneValues: <Object?, Object?>{zoneKey: token},
              );
              if (_goneBy case final error?) {
                throw error;
              }
              if (!(bodyHasSaved && _database.autocommit)) {
                _database.execute('COMMIT');
              }
              return result;
            } catch (error, stack) {
              _rollbackQuietly();
              // The body's error, not the rollback's, nor what a statement
              // after the end was told: the RELEASE of a savepoint, say.
              Error.throwWithStackTrace(
                _isOfGone(error) ? _goneBy! : error,
                stack,
              );
            }
          } finally {
            _activeToken = null;
            _activeDone = null;
            _isGone = null;
            _goneBy = null;
            done.complete();
          }
        })
        .whenComplete(() {
          _transactions--;
          if (hasTurn) {
            release.complete();
          } else {
            // Those behind it still wait for the ones before it.
            unawaited(previous.then((_) => release.complete()));
          }
        });
  }

  /// Set by the manager when the last end of the transaction that its body sent
  /// was a `COMMIT`: with none open since, there is nothing left to commit.
  @internal
  bool bodyHasSaved = false;

  /// Whether SQLite has no transaction open: asked inside [transaction], it
  /// has rolled that one back ([_rollbackQuietly]).
  @internal
  bool get rolledBackItself => _db?.autocommit ?? true;

  /// Rolls back what is still open. SQLite ends the transaction itself on
  /// some errors (`SQLITE_FULL`, `SQLITE_IOERR`, `SQLITE_NOMEM`), and a body
  /// may have ended it (a SQL dump's `COMMIT`), where a `ROLLBACK` would
  /// only throw "no transaction is active" over the error that matters.
  void _rollbackQuietly() {
    final db = _db;
    if (db == null || db.autocommit) {
      return;
    }
    try {
      db.execute('ROLLBACK');
    } on Object {
      // The original error is what the caller needs to see.
    }
  }

  static List<Object?> _normalize(List<Object?> bindings) => <Object?>[
    for (final value in bindings)
      switch (value) {
        bool() => value ? 1 : 0,
        // Laravel's Grammar::getDateFormat() (Y-m-d H:i:s), which models
        // write too: SQLite compares dates as text, so one format only.
        DateTime() => formatDateTime(value),
        Enum() => value.name,
        // JSON, as on MySQL and MariaDB (#531): package:sqlite3 refuses a
        // map and bound a List<int> as a BLOB that json_extract and the
        // json cast cannot read. Bytes go in as a Uint8List.
        Map<Object?, Object?>() ||
        List<Object?>() => value is Uint8List ? value : jsonEncode(value),
        _ => value,
      },
  ];
}

/// What a [SqliteDriver] knows of a statement that has read before.
final class _Known {
  /// The columns its rows had, until it is kept.
  ColumnTable? table;

  /// The statement itself, from its second run on.
  SqliteSelect? select;
}

/// A transaction of a [SqliteDriver], in the zone of its body.
final class _Token {
  _Token(this.around);

  /// The one that body runs in.
  final _Token? around;
}
