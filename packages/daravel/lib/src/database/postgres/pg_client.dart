import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:postgres/postgres.dart' as pg;

import '../../foundation/cancellation.dart';
import '../../foundation/clock.dart';
import '../body_ends.dart';
import '../column_rows.dart';
import '../postgres_infinity.dart';
import '../query/transaction_effect.dart';
import '../query_executor.dart' show SqlDialect;
import '../statement_cache.dart';
import 'pg_errors.dart' show isPoolerInDoubt, lostByPooler, unknownCommit;

/// Runs statements on one PostgreSQL session: what the driver needs of a
/// client. [PackagePool] gives it over `package:postgres`, `PgWirePool` over
/// Daravel's own connection.
///
/// A `timeout` counts from the call; past it the statement is cancelled on
/// the server, and it fails with a [TimeoutException]. A `timeout` that is the
/// time a `work` had left comes with it: past it `PgWirePool` asks again, for
/// what a request leaves behind when it has answered in time has no limit.
/// One that still waits then for the statement before it is never sent, and
/// fails with a [pg.PgException].
abstract interface class PgSession {
  /// The rows of [sql], each value as the driver gives it.
  Future<List<Map<String, Object?>>> select(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  });

  /// The rows of [sql] as `ColumnSelect.selectColumns` gives them.
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  });

  /// Runs [sql] and gives the number of rows its command tag names.
  Future<int> execute(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  });

  /// The first value of the first row of [sql], null without one.
  Future<Object?> value(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  });

  /// Runs [sql] with the simple protocol, several statements included.
  Future<void> script(String sql, {Duration? timeout, CancellationToken? work});
}

/// A session inside a transaction that sets its savepoints in its own way: with
/// the statement that comes next, where that is safe.
abstract interface class PgSavepoints {
  /// `SAVEPOINT` [name].
  Future<void> savepoint(String name);

  /// `RELEASE SAVEPOINT` [name].
  Future<void> release(String name);

  /// `ROLLBACK TO SAVEPOINT` [name], which is there as well after it; with
  /// [isDone] it need not be, and is not sent for that.
  Future<void> rollbackTo(String name, {bool isDone = false});
}

/// One connection.
abstract interface class PgConnection implements PgSession {
  /// Whether statements can still be sent.
  bool get isOpen;

  /// Completes when the connection has ended.
  Future<void> get closed;

  /// The same object for the same connection, always.
  Object get identity;

  /// Tells the process id of the backend that `pg_backend_pid()` gave. When
  /// it is the one the connection was opened with, nothing stands between that
  /// could hand the next statement to another backend.
  void backendIs(int pid);

  /// Whether it prepares statements by name and keeps them.
  bool get keepsStatements;

  /// Tells that the session has every statement planned for its values because
  /// the driver has set it so, and nobody else.
  void plansEachTime();

  /// Whether no transaction is open, or failed and not rolled back.
  bool get isIdle;

  /// Runs [body] between `BEGIN` and `COMMIT`; any error rolls back.
  Future<T> transaction<T>(Future<T> Function(PgSession tx) body);

  /// Whether something of the body of [transaction] may be saved before it is
  /// committed: a statement within it ended it (a `COMMIT` of the
  /// application), also when another one is open by now, or was sent and may
  /// have, and its answer has not come. The `COMMIT` or `ROLLBACK` of
  /// [transaction] itself does not count.
  bool get mayHaveSaved;

  /// Whether it has ended, and not only may have by a text that cannot be read.
  bool get hasEndedTransaction;

  /// How its body ended it last.
  BodyEnds get ends;
}

/// A pool of connections.
abstract interface class PgPool {
  /// Runs [body] on a connection no other caller has meanwhile. One that is
  /// closed or not idle afterwards is dropped.
  Future<T> withConnection<T>(Future<T> Function(PgConnection connection) body);

  /// Closes the connections once they are free, with [force] at once.
  Future<void> close({bool force = false});
}

/// How a client connects.
final class PgSettings {
  /// Connects to [endpoint] as the driver is configured.
  const PgSettings({
    required this.endpoint,
    required this.sslMode,
    required this.securityContext,
    required this.connectTimeout,
    required this.queryTimeout,
    required this.applicationName,
    required this.maxConnections,
    required this.onOpen,
    this.keptStatements = 0,
    this.sharedReads = 0,
    this.requireAuth,
  });

  final pg.Endpoint endpoint;
  final pg.SslMode sslMode;
  final SecurityContext? securityContext;
  final Duration connectTimeout;
  final Duration queryTimeout;
  final String applicationName;
  final int maxConnections;

  /// How many statements a connection prepares by name and keeps; 0 for none.
  /// Only `PgWirePool` does.
  final int keptStatements;

  /// How many short reads may use one connection at once; less than 2 for one
  /// at a time. Only `PgWirePool` shares.
  final int sharedReads;

  /// How the server may ask for the password (`PgAuthPolicy.accepted`). Only
  /// `PgWirePool` asks.
  final Set<String>? requireAuth;

  /// Runs on every new connection, and again after a session was reset.
  final Future<void> Function(PgConnection connection) onOpen;
}

/// The message of the [TimeoutException] of a statement whose time was over
/// and whose cancel the server did not answer either: it may still run.
const String pgNotCancelled = 'Query timed out and could not be canceled.';

/// How a client begins to say that the server was ready without a word of what
/// became of the statement: it may be done.
const String pgNoAnswer = 'The server did not say that the statement is done';

/// The message of the [TimeoutException] of a read that shared its connection
/// and whose time was over: the server goes on with it.
const String pgNotAsked =
    'Query timed out. It shared its connection, so the server was not asked to '
    'cancel it.';

/// The message of the [TimeoutException] when no connection became free
/// within the connect timeout, in both clients.
const String pgPoolTimeout = 'Failed to acquire pool lock.';

/// The message of the [TimeoutException] when a connection was not logged in
/// within the connect timeout, in both clients.
const String pgConnectTimeout = 'Failed to acquire connection.';

/// PostgreSQL's types that arrive as something else than what PDO gives.
abstract final class PgOid {
  static const int date = 1082, timestamp = 1114, timestamptz = 1184;
  static const int cidr = 650, inet = 869, macaddr = 829, macaddr8 = 774;
}

/// A binary `inet`, `cidr` or `macaddr[8]` value as PostgreSQL prints it:
/// `10.0.0.1`, `2001:db8::1/64`, `10.0.0.0/8`, `08:00:2b:01:02:03`.
String pgNetworkText(List<int> bytes, int oid) {
  if (oid == PgOid.macaddr || oid == PgOid.macaddr8) {
    return [for (final byte in bytes) byte.toRadixString(16).padLeft(2, '0')]
        .join(':');
  }
  // family, netmask bits, is_cidr, address length, address.
  final raw = Uint8List.fromList(bytes.sublist(4));
  final bits = bytes[1];
  final address = InternetAddress.fromRawAddress(raw).address;
  return oid == PgOid.cidr || bits != raw.length * 8
      ? '$address/$bits'
      : address;
}

/// The bindings of a statement as `package:postgres` sends them best.
List<Object?> pgParameters(List<Object?> bindings) => [
  for (final value in bindings)
    switch (value) {
      // As text: package:postgres puts quotes around a single date, which a
      // date type reads past and a text column kept.
      DateTime() => dateParameter(value),
      Enum() => value.name,
      // A typed float8 goes out in binary, where Infinity and NaN are plain
      // values; untyped, package:postgres sends them as text.
      double() when !value.isFinite => pg.TypedValue(pg.Type.double, value),
      // Only a Uint8List means bytes. Untyped, package:postgres sends it as
      // `\x...` text, which is a bytea only where the server infers one
      // from a column; typed, it goes out as a bytea everywhere. A plain
      // List<int> stays an array, for int[] columns and `= ANY(?)`.
      Uint8List() => pg.TypedValue(pg.Type.byteArray, value),
      List<Object?>() => _utcDates(value) ?? value,
      _ => value,
    },
];

/// [bindings] of a statement that waits for its connection: what it is given now
/// stays, whatever its caller does with the list, or with bytes, a list or a
/// map in it.
List<Object?> pgOwned(List<Object?> bindings) =>
    List<Object?>.generate(bindings.length, (i) => _owned(bindings[i]));

Object? _owned(Object? value) => switch (value) {
  null || String() || num() || bool() => value,
  // Before a list: only this is sent as bytes.
  Uint8List() => Uint8List.fromList(value),
  Map<String, Object?>() => {
    for (final MapEntry(:key, :value) in value.entries) key: _owned(value),
  },
  Map<Object?, Object?>() => {
    for (final MapEntry(:key, :value) in value.entries) key: _owned(value),
  },
  pg.TypedValue(:final type, value: final inner?) => pg.TypedValue(
    type,
    _owned(inner)!,
  ),
  // Its type says which array it is.
  List<int>() => value.toList(),
  List<double>() => value.toList(),
  List<bool>() => value.toList(),
  List<String>() => value.toList(),
  List<DateTime>() => value.toList(),
  List<Object?>() => [for (final item in value) _owned(item)],
  _ => value,
};

/// A list of dates as an array of what each would be alone, in UTC; null
/// when [list] is another one, or goes out like that by itself.
///
/// `package:postgres` writes a local [DateTime] in a list with its wall
/// clock and offset, and a `timestamp` or `date` ignores the offset. It
/// refuses a list of another class, such as the [DatabaseDateTime]s of rows,
/// and one of several, such as `[date, 'infinity']` read from an array.
List<Object?>? _utcDates(List<Object?> list) {
  if (list is List<String?> || list is List<num?>) {
    return null;
  }
  var dates = false;
  var plain = true;
  var texts = false;
  for (final item in list) {
    switch (item) {
      case null:
        break;
      case DateTime():
        dates = true;
        plain &= item.isUtc && item.runtimeType == DateTime;
      case final String text when isOutsideDateTime(text):
        texts = true;
      default:
        return null;
    }
  }
  if (!dates || plain && !texts) {
    return null;
  }
  return [
    for (final item in list)
      if (item is! DateTime)
        item
      else if (texts)
        dateParameter(item)
      else
        DateTime.fromMicrosecondsSinceEpoch(
          item.microsecondsSinceEpoch,
          isUtc: true,
        ),
  ];
}

/// [PgPool] over `package:postgres`.
final class PackagePool implements PgPool {
  /// Opens connections as [settings] says, the first one on demand.
  PackagePool(PgSettings settings, this._dateText)
    : _pool = pg.Pool<Object?>.withEndpoints(
        [settings.endpoint],
        settings: pg.PoolSettings(
          maxConnectionCount: settings.maxConnections,
          sslMode: settings.sslMode,
          securityContext: settings.securityContext,
          connectTimeout: settings.connectTimeout,
          queryTimeout: settings.queryTimeout,
          applicationName: settings.applicationName,
          // Taken by the driver when a statement fails, not on every one.
          ignoreStackTraces: true,
          typeRegistry: postgresTypes,
          onOpen: (connection) =>
              settings.onOpen(PackageConnection(connection, _dateText)),
        ),
      );

  final pg.Pool<Object?> _pool;
  final PgDateText _dateText;
  final StatementCache<PackageColumns> _columns = StatementCache();

  /// Those that wait for a connection. Each has a place in the queue of
  /// [_pool] too, which no one can leave: what that is given, a connection or
  /// an error, is for the one that took it. When that one was cancelled, the
  /// connection is for the first here, whose own place is then left over, and
  /// so on: the others move up, and the last places come when nobody waits. So
  /// whoever waits has a place there, and an end.
  final ListQueue<_PackageWaiter> _waiters = ListQueue<_PackageWaiter>();

  /// The places taken in [_pool], in use or waiting, and the connections it
  /// was seen to have: with fewer places taken than that, one is free.
  int _places = 0;
  final Set<Object> _seen = HashSet<Object>.identity();

  @override
  Future<T> withConnection<T>(
    Future<T> Function(PgConnection connection) body,
  ) async {
    final token = CancellationToken.current?..throwIfCancelled();
    if (_waiters.isEmpty && _places < _seen.length) {
      _places++;
      try {
        return await _pool.withConnection((connection) {
          token?.throwIfCancelled(); // The pool takes a few turns also then.
          return body(_connectionOf(connection));
        });
      } finally {
        _places--;
      }
    }
    final waiter = _PackageWaiter();
    _waiters.add(waiter);
    final listener = token?.onCancel(() {
      if (_waiters.remove(waiter)) {
        // Not while the token calls its listeners.
        scheduleMicrotask(
          () => waiter.turn.completeError(
            OperationCancelledException(token.reason),
            StackTrace.empty,
          ),
        );
      }
    });
    unawaited(_takePlace(waiter));
    final _PackageLoan loan;
    try {
      loan = await waiter.turn.future;
    } finally {
      listener?.remove();
    }
    final T result;
    try {
      result = await body(_connectionOf(loan.connection));
    } catch (error, stack) {
      // [_pool] judges by it whether the connection is still good.
      loan.over.completeError(error, stack);
      await loan.isBack.future;
      rethrow;
    }
    loan.over.complete();
    if (await loan.isBack.future case AsyncError(
      :final error,
      :final stackTrace,
    )) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    return result;
  }

  PackageConnection _connectionOf(pg.Connection connection) =>
      PackageConnection(connection, _dateText, columns: _columns);

  /// Queues in [_pool] for [own], and lends what comes to the first that waits
  /// when that one does not any more. An error of the pool is for [own] alone.
  Future<void> _takePlace(_PackageWaiter own) async {
    _places++;
    _PackageLoan? loan;
    try {
      await _pool.withConnection<void>((connection) async {
        if (_seen.add(connection)) {
          connection.closed
              .whenComplete(() => _seen.remove(connection))
              .ignore();
        }
        final isOwn = _waiters.remove(own);
        if (isOwn || _waiters.isNotEmpty) {
          final lent = loan = _PackageLoan(connection);
          (isOwn ? own : _waiters.removeFirst()).turn.complete(lent);
          await lent.over.future;
        }
      });
      loan?.isBack.complete();
    } catch (error, stack) {
      if (loan case final lent?) {
        lent.isBack.complete(AsyncError(error, stack));
      } else if (_waiters.remove(own)) {
        own.turn.completeError(error, stack);
      }
    } finally {
      _places--;
    }
  }

  @override
  Future<void> close({bool force = false}) => _pool.close(force: force);
}

/// One that waits for a connection of a [PackagePool].
final class _PackageWaiter {
  /// Nothing comes between the hand-over and whoever waits for it.
  final Completer<_PackageLoan> turn = Completer<_PackageLoan>.sync();
}

/// The use of a connection of a [PackagePool].
final class _PackageLoan {
  _PackageLoan(this.connection);

  final pg.Connection connection;

  /// Completes when the borrower is through, with its error if it failed.
  /// Awaited where the loan was made.
  final Completer<void> over = Completer<void>();

  /// Completes when the pool has the connection back, or has closed it, with
  /// what went wrong. Never with an error: the borrower may run in another
  /// error zone than the one that queued for it, and would wait for ever.
  final Completer<AsyncError?> isBack = Completer<AsyncError?>();
}

/// `PostgresDriver.dateText`.
typedef PgDateText = String Function(DateTime date, int oid);

/// The columns of a statement's result as `package:postgres` gives them, and
/// what follows from them.
final class PackageColumns {
  PackageColumns(List<pg.ResultSchemaColumn> columns)
    : names = [
        for (final (i, column) in columns.indexed) column.columnName ?? '[$i]',
      ],
      types = [for (final column in columns) column.typeOid];

  final List<String> names;
  final List<int> types;

  /// The type of each column that is read further ([_PackageSession._textTypes]),
  /// 0 for the others; null when there is none.
  late final List<int>? texts = types.any(_PackageSession._textTypes.contains)
      ? [
          for (final type in types)
            _PackageSession._textTypes.contains(type) ? type : 0,
        ]
      : null;

  /// The names, or null when two of them are the same.
  late final ColumnTable? table = names.toSet().length == names.length
      ? ColumnTable(names)
      : null;

  /// Whether a result with [columns] has these.
  bool fits(List<pg.ResultSchemaColumn> columns) {
    if (columns.length != names.length) {
      return false;
    }
    for (var i = 0; i < columns.length; i++) {
      final column = columns[i];
      if (column.typeOid != types[i] ||
          (column.columnName ?? '[$i]') != names[i]) {
        return false;
      }
    }
    return true;
  }
}

/// Who is told of the statements of a transaction.
abstract interface class _Watch {
  void sent(String sql, {required bool isScript});
  void answered(String sql, {required bool isScript, Object? error});
}

final class _PackageSession implements PgSession {
  _PackageSession(this._session, this._dateText, this._columns, [this._watch]);

  /// Told each statement of a transaction, before it is sent and after.
  final _Watch? _watch;

  final pg.Session _session;
  final PgDateText _dateText;
  final StatementCache<PackageColumns> _columns;

  Future<pg.Result> _run(
    String sql,
    List<Object?> parameters,
    Duration? timeout,
  ) => _watched(
    sql,
    isScript: false,
    () => _session.execute(
      pg.Sql(sql),
      parameters: pgParameters(parameters),
      timeout: timeout,
    ),
  );

  static Future<pg.Result> _sent(Future<pg.Result> Function() send) =>
      send().onError<pg.ServerException>(
        (error, stack) => Error.throwWithStackTrace(lostByPooler(error), stack),
        test: isPoolerInDoubt,
      );

  Future<pg.Result> _watched(
    String sql,
    Future<pg.Result> Function() send, {
    required bool isScript,
  }) {
    final watch = _watch;
    if (watch == null) {
      return _sent(send);
    }
    watch.sent(sql, isScript: isScript);
    return _sent(send).then(
      (result) {
        watch.answered(sql, isScript: isScript);
        return result;
      },
      onError: (Object error, StackTrace stack) {
        watch.answered(sql, isScript: isScript, error: error);
        Error.throwWithStackTrace(error, stack);
      },
    );
  }

  @override
  Future<List<Map<String, Object?>>> select(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  }) async => _maps(await _run(sql, parameters, timeout));

  @override
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  }) async {
    final result = await _run(sql, parameters, timeout);
    final schema = result.schema.columns;
    var columns = _columns[sql];
    if (columns == null || !columns.fits(schema)) {
      _columns[sql] = columns = PackageColumns(schema);
    }
    final table = columns.table;
    // For duplicate labels keep normal map semantics: last value wins.
    if (table == null) {
      return _maps(result);
    }
    final texts = columns.texts;
    return ColumnRows.of(table, [for (final row in result) _cells(row, texts)]);
  }

  /// The values of [row] as [select] gives them; [texts] is
  /// [PackageColumns.texts].
  List<Object?> _cells(pg.ResultRow row, List<int>? texts) {
    final cells = List<Object?>.of(row, growable: false);
    if (texts != null) {
      for (var i = 0; i < cells.length; i++) {
        final type = texts[i];
        if (type != 0) {
          cells[i] = _readText(cells[i], type);
        }
      }
    }
    return cells;
  }

  List<Map<String, Object?>> _maps(pg.Result result) {
    final text = <String, int>{};
    for (final column in result.schema.columns) {
      final name = column.columnName ?? '';
      // Of two with one name the last gives the value, and so its type.
      _textTypes.contains(column.typeOid)
          ? text[name] = column.typeOid
          : text.remove(name);
    }
    // `ResultRow.toColumnMap` for the first row; a later one starts as a
    // copy of it, in one block, and every value is written over, so no
    // hash table grows (#750).
    final names = [
      for (final (i, column) in result.schema.columns.indexed)
        column.columnName ?? '[$i]',
    ];
    Map<String, Object?>? first;
    final rows = <Map<String, Object?>>[];
    for (final row in result) {
      final map = first == null
          ? <String, Object?>{}
          : Map<String, Object?>.of(first);
      for (var i = 0; i < names.length; i++) {
        map[names[i]] = row[i];
      }
      _readTexts(map, text);
      first ??= map;
      rows.add(map);
    }
    return rows;
  }

  static const Set<int> _textTypes = {
    PgOid.date,
    PgOid.timestamp,
    PgOid.timestamptz,
    PgOid.cidr,
    PgOid.inet,
    PgOid.macaddr,
    PgOid.macaddr8,
  };

  void _readTexts(Map<String, Object?> map, Map<String, int> columns) {
    for (final MapEntry(:key, :value) in columns.entries) {
      map[key] = _readText(map[key], value);
    }
  }

  /// [value] of the type [oid] as the application gets it: another one for the
  /// [_textTypes] alone.
  Object? _readText(Object? value, int oid) => switch (value) {
    final DateTime date => DatabaseDateTime(date, _dateText(date, oid)),
    // A network type. A date that is no DateTime is a text already
    // ([postgresTypes]).
    final pg.UndecodedBytes raw =>
      raw.isBinary ? pgNetworkText(raw.bytes, oid) : raw.asString,
    _ => value,
  };

  @override
  Future<int> execute(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  }) async => (await _run(sql, parameters, timeout)).affectedRows;

  @override
  Future<Object?> value(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  }) async {
    final result = await _run(sql, parameters, timeout);
    if (result.isEmpty || result.first.isEmpty) {
      return null;
    }
    final value = result.first.first;
    final type = result.schema.columns.first.typeOid;
    return _textTypes.contains(type) ? _readText(value, type) : value;
  }

  @override
  Future<void> script(
    String sql, {
    Duration? timeout,
    CancellationToken? work,
  }) async {
    // A String, not pg.Sql: no placeholder parsing, sent as it is.
    await _watched(
      sql,
      isScript: true,
      () => _session.execute(
        sql,
        queryMode: pg.QueryMode.simple,
        ignoreRows: true,
        timeout: timeout,
      ),
    );
  }
}

/// [PgConnection] over a connection of `package:postgres`; equal to another
/// one over the same.
final class PackageConnection extends _PackageSession
    implements PgConnection, _Watch {
  /// Over a connection, with dates as the [PgDateText] writes them.
  PackageConnection(
    pg.Connection connection,
    PgDateText dateText, {
    StatementCache<PackageColumns>? columns,
  }) : _connection = connection,
       super(connection, dateText, columns ?? StatementCache(size: 8));

  final pg.Connection _connection;

  @override
  bool get isOpen => _connection.isOpen;

  @override
  // Its own fails when the socket was reset, which the statement that waited
  // has been told: whoever only waits for the end would leave that unheard.
  Future<void> get closed => _connection.closed.onError((_, _) {});

  @override
  bool get isIdle => _connection.transactionStatus == pg.TransactionStatus.idle;

  @override
  bool get mayHaveSaved => _mayHaveSaved || !_isBodyOver && isIdle;
  bool _mayHaveSaved = false;
  bool _isBodyOver = false;

  @override
  bool get hasEndedTransaction => _hasEnded || !_isBodyOver && isIdle;
  bool _hasEnded = false;

  /// Before each statement of the body, which begins when BEGIN has its answer:
  /// from then on an idle connection has ended it. That a transaction is open
  /// does not take away what the text of a statement before may have done: this
  /// client tells no tags.
  @override
  void sent(String sql, {required bool isScript}) => _note(sql, isScript);

  @override
  void answered(String sql, {required bool isScript, Object? error}) {
    _note(sql, isScript);
    ends.ran(
      sql,
      isScript: isScript,
      isOpen: !isIdle,
      isFailed: _connection.transactionStatus == pg.TransactionStatus.error,
      hasFailed: error != null,
      // A deferred constraint, or a conflict of serializable transactions.
      mayBeOfCommit:
          error is pg.ServerException &&
          ((error.code ?? '').startsWith('23') ||
              (error.code ?? '').startsWith('40')),
    );
  }

  void _note(String sql, bool isScript) {
    final effect = TransactionEffect.of(
      sql,
      SqlDialect.postgres,
      isScript: isScript,
    );
    _mayHaveSaved = mayHaveSaved || effect.maySave;
    _hasEnded = hasEndedTransaction || effect.commits;
  }

  @override
  final BodyEnds ends = BodyEnds(SqlDialect.postgres);

  @override
  Object get identity => _connection;

  @override
  void backendIs(int pid) {}

  @override
  bool get keepsStatements => false;

  @override
  void plansEachTime() {}

  @override
  Future<T> transaction<T>(Future<T> Function(PgSession tx) body) async {
    var commits = false;
    _mayHaveSaved = _hasEnded = _isBodyOver = false;
    ends.begin();
    try {
      return await _connection.runTx((session) async {
        final T result;
        try {
          result = await body(
            _PackageSession(session, _dateText, _columns, this),
          );
        } finally {
          _mayHaveSaved = mayHaveSaved;
          _hasEnded = hasEndedTransaction;
          _isBodyOver = true;
        }
        // One that has failed is sent a ROLLBACK.
        commits =
            isOpen &&
            _connection.transactionStatus != pg.TransactionStatus.error;
        return result;
      });
    } catch (error) {
      final isRefusal =
          error is pg.ServerException &&
          error.severity == pg.Severity.error &&
          !isPoolerInDoubt(error);
      if (commits && !isRefusal) {
        throw unknownCommit(error);
      }
      rethrow;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is PackageConnection && identical(other._connection, _connection);

  @override
  int get hashCode => identityHashCode(_connection);
}
