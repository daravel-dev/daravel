import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:postgres/postgres.dart' as pg;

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
