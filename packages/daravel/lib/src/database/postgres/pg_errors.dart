import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:postgres/postgres.dart' as pg;

import '../query_executor.dart' show UnknownCommitException;

/// Whether [error] is the server saying that it has no connection left to
/// give: its own limit (`max_connections`), or one of the role or database.
bool hasNoConnectionLeft(Object error) =>
    error is pg.ServerException && error.code == '53300';

/// An error the server sent, as `package:postgres` gives it: the driver, the
/// ORM and applications ask for its class and its `code`.
base class PgServerError implements pg.ServerException {
  PgServerError._(this._fields)
    : severity = _severityOf(_fields[0x56] ?? _fields[0x53]);

  /// The error of the ErrorResponse whose fields are `bytes[start..end)`, in
  /// the class of its SQLSTATE.
  factory PgServerError.read(Uint8List bytes, int start, int end) {
    final fields = <int, String>{};
    var at = start;
    while (at < end && bytes[at] != 0) {
      final id = bytes[at++];
      var stop = at;
      while (stop < end && bytes[stop] != 0) {
        stop++;
      }
      fields[id] = _utf8.convert(bytes, at, stop);
      at = stop + 1;
    }
    return switch (fields[0x43]) {
      '23505' => PgUniqueViolation._(fields),
      '23503' => PgForeignKeyViolation._(fields),
      '57014' => PgStatementCancelled._(fields),
      _ => PgServerError._(fields),
    };
  }

  static const _utf8 = Utf8Decoder(allowMalformed: true);

  /// By the letter of the field (PostgreSQL manual, "Error and Notice Message
  /// Fields").
  final Map<int, String> _fields;

  int? _number(int field) => int.tryParse(_fields[field] ?? '');

  @override
  final pg.Severity severity;

  static pg.Severity _severityOf(String? name) => switch (name) {
    'ERROR' => .error,
    'FATAL' => .fatal,
    'PANIC' => .panic,
    'WARNING' => .warning,
    'NOTICE' => .notice,
    'DEBUG' => .debug,
    'INFO' => .info,
    'LOG' => .log,
    _ => .unknown,
  };

  /// Whether the server ends the connection with this error.
  @override
  bool get willAbortConnection => endsConnection(this);

  /// Whether these are the last words of a PostgreSQL process that was told to
  /// end (`pg_terminate_backend`, a shutdown), and not those of a pooler, which
  /// cannot say what became of the statements it had passed on.
  bool get isEndOfSession =>
      severity == pg.Severity.fatal &&
      code == '57P01' &&
      routineName == 'ProcessInterrupts';

  @override
  String get message => _fields[0x4D] ?? 'Server error.';
  @override
  String? get code => _fields[0x43];
  @override
  String? get detail => _fields[0x44];
  @override
  String? get hint => _fields[0x48];
  @override
  int? get position => _number(0x50);
  @override
  int? get internalPosition => _number(0x70);
  @override
  String? get internalQuery => _fields[0x71];
  @override
  String? get trace => _fields[0x57];
  @override
  String? get schemaName => _fields[0x73];
  @override
  String? get tableName => _fields[0x74];
  @override
  String? get columnName => _fields[0x63];
  @override
  String? get dataTypeName => _fields[0x64];
  @override
  String? get constraintName => _fields[0x6E];
  @override
  String? get fileName => _fields[0x46];
  @override
  int? get lineNumber => _number(0x4C);
  @override
  String? get routineName => _fields[0x52];

  @override
  String toString() {
    final text = StringBuffer('$severity $code: $message');
    void add(String name, String? value) {
      if (value != null) {
        text.write(' $name $value');
      }
    }

    add('detail:', detail);
    add('hint:', hint);
    add('table:', tableName);
    add('column:', columnName);
    add('constraint', constraintName);
    return text.toString();
  }
}

/// Whether [error] leaves its connection unusable.
bool endsConnection(Object error) =>
    error is pg.PgException &&
    (error.severity == pg.Severity.fatal ||
        error.severity == pg.Severity.panic);

/// What PgBouncer (1.7 to 1.26) says to a client whose statement it has not
/// handed on, as it begins: the client waits for a server connection, or is
/// refused one, or its statement is.
const List<String> _notHandedOn = [
  'client_idle_timeout',
  'idle transaction timeout',
  'invalid server parameter',
  'pause failed',
  'pgbouncer cannot connect to server',
  'PQexec disallowed',
  'prepared statement did not exist',
  'prepared statement name is already in use',
  // Not `query timeout`, of one that runs.
  'query_timeout',
  'query_wait_timeout',
  'server login failed: ',
  'server login has been failing',
  'server shutting down',
  // It ran, and has begun a transaction that ends with the connection.
  'transaction blocks not allowed in statement pooling mode',
];

/// Whether [error] answers a statement that PgBouncer may have handed on, and
/// whose fate it cannot tell: `server conn crashed?`, `query timeout`, and
/// every word of its own that is not known to come before.
///
/// PostgreSQL names the routine in each error, PgBouncer sends nothing but the
/// severity, the code and the message. Its own code is 08P01; any other is
/// that of a server that refused it a connection.
bool isPoolerInDoubt(Object error) =>
    error is pg.ServerException &&
    error.code == '08P01' &&
    error.routineName == null &&
    !_notHandedOn.any(error.message.startsWith);

/// Whether the words of a PgBouncer that lost its server in the middle of a
/// message are in `bytes[start..end)`: it has handed on the first part, and its
/// own error follows where the rest should be. Which words, nobody is told: a
/// value of the answer can look the same.
bool isPoolerWithin(Uint8List bytes, int start, int end) =>
    RegExp('(?:FATAL|ERROR)\x00C08P01\x00M[^\x00]*\x00\x00')
        .hasMatch(latin1.decode(Uint8List.sublistView(bytes, start, end)));

/// [error], for which [isPoolerInDoubt], as the lost connection that it is.
pg.PgException lostByPooler(Object error) => pg.PgException(
  'The underlying socket to Postgres has been closed unexpectedly by a pooler: '
  '$error',
);

/// What the caller of a statement is told that would have been sent once more,
/// had the connection not ended: nothing of it has run.
const String pgNotSentAgain =
    'The connection was lost before the statement could be sent again';

/// SQLSTATE 23505.
final class PgUniqueViolation extends PgServerError
    implements pg.UniqueViolationException {
  PgUniqueViolation._(super.fields) : super._();
}

/// SQLSTATE 23503.
final class PgForeignKeyViolation extends PgServerError
    implements pg.ForeignKeyViolationException {
  PgForeignKeyViolation._(super.fields) : super._();
}

/// SQLSTATE 57014: a statement cancelled, by the time limit of this client or
/// by somebody else. A [TimeoutException] too, as in `package:postgres`.
final class PgStatementCancelled extends PgServerError
    implements TimeoutException {
  PgStatementCancelled._(super.fields) : super._();

  @override
  Duration? get duration => null;
}

/// [cause], which ended the connection while `COMMIT` was on its way, as an
/// [UnknownCommitException] that is still of its class.
Exception unknownCommit(Object cause) => switch (cause) {
  final PgServerError error => _LostByServer(error),
  final TimeoutException error => _LostByTime(error),
  _ => _Lost(cause),
};

String _unknown(Object cause) =>
    'The connection was lost during COMMIT, so whether the transaction is '
    'committed is unknown: '
    '${cause is pg.PgException ? cause.message : cause}';

final class _Lost extends pg.PgException implements UnknownCommitException {
  _Lost(this.cause) : super(_unknown(cause));

  @override
  final Object cause;
}

final class _LostByTime extends TimeoutException
    implements UnknownCommitException {
  _LostByTime(TimeoutException this.cause)
    : super(_unknown('${cause.message}'), cause.duration);

  @override
  final Object cause;
}

final class _LostByServer extends PgServerError
    implements UnknownCommitException {
  _LostByServer(PgServerError this.cause) : super._(cause._fields);

  @override
  final Object cause;

  @override
  String get message => _unknown(cause);
}
