import 'package:sqlite3/sqlite3.dart';

import 'column_rows.dart';

/// A `SELECT` that a `SqliteDriver` runs again and again: its statement stays
/// prepared, and with it what its columns are.
///
/// Reading is one synchronous call from the first step to the reset, so
/// between two of them the statement holds no lock and no snapshot.
final class SqliteSelect {
  /// Takes over [_statement], which is new.
  SqliteSelect(this._statement)
    : _bound = List<Object?>.filled(_statement.parameterCount, null);

  final PreparedStatement _statement;

  /// What each parameter is bound to; a new statement has NULL everywhere.
  final List<Object?> _bound;

  /// A longer text is not left bound to a statement that waits for its next
  /// run.
  static const int _longText = 4 * 1024;
  bool _holdsLongText = false;

  /// How many rows the last run had read when it ended, by an error too.
  int rowsRead = 0;

  /// The columns, the same object until they change.
  ColumnTable? _table;
  List<String> _names = const [];

  /// Runs the statement with [values], for maps or [byPosition] as
  /// [ColumnSelect] has them. Null, with nothing run, when [values] are not
  /// as many as the parameters or one is of a rare type.
  List<Map<String, Object?>>? read(
    List<Object?> values, {
    required bool byPosition,
  }) {
    rowsRead = 0;
    if (!_bind(values)) {
      return null;
    }
    final raw = _statement.raw;
    try {
      var hasRow = raw.step();
      // Not before the first step, which compiles the statement anew when the
      // schema has changed.
      _lookAtColumns();
      final table = byPosition ? _table : null;
      if (table != null) {
        final rows = <List<Object?>>[];
        for (; hasRow; hasRow = raw.step()) {
          rows.add([for (var i = 0; i < _names.length; i++) _valueOf(i)]);
          rowsRead++;
        }
        return ColumnRows.of(table, rows);
      }
      final names = _names;
      final rows = <Map<String, Object?>>[];
      for (; hasRow; hasRow = raw.step()) {
        // The last column of a name wins, in the place of the first.
        rows.add({
          for (var i = 0; i < names.length; i++) names[i]: _valueOf(i),
        });
        rowsRead++;
      }
      return rows;
    } finally {
      _statement.reset();
      if (_holdsLongText) {
        _letGoOfTexts();
      }
    }
  }

  /// Ends the statement.
  void close() => _statement.close();

  /// Binds [values] where they are others than those of the run before.
  ///
  /// That is more than the work saved: SQLite looks at the value of a `LIMIT`
  /// while it plans, and compiles the statement again once such a parameter
  /// is bound, to the same value too.
  bool _bind(List<Object?> values) {
    final bound = _bound;
    if (values.length != bound.length) {
      return false;
    }
    final raw = _statement.raw;
    for (var i = 0; i < bound.length; i++) {
      final value = values[i];
      switch (value) {
        case int():
          if (bound[i] case final int known when known == value) {
            continue;
          }
          raw.bindInt64(i + 1, value);
        case String():
          if (bound[i] case final String known when known == value) {
            continue;
          }
          raw.bindText(i + 1, value);
          _holdsLongText = _holdsLongText || value.length > _longText;
        case null:
          if (bound[i] == null) {
            continue;
          }
          raw.bindNull(i + 1);
        case double():
          raw.bindDouble(i + 1, value);
        default:
          return false;
      }
      bound[i] = value;
    }
    // For the message of an error.
    raw.debugParameters = values;
    return true;
  }

  void _letGoOfTexts() {
    final raw = _statement.raw;
    for (var i = 0; i < _bound.length; i++) {
      if (_bound[i] is String) {
        raw.bindNull(i + 1);
        _bound[i] = null;
      }
    }
    raw.debugParameters = const [];
    _holdsLongText = false;
  }

  void _lookAtColumns() {
    final raw = _statement.raw;
    final count = raw.columnCount;
    var same = count == _names.length;
    for (var i = 0; same && i < count; i++) {
      same = raw.columnName(i) == _names[i];
    }
    if (!same) {
      _names = [for (var i = 0; i < count; i++) raw.columnName(i)];
      _table = _names.toSet().length == count ? ColumnTable(_names) : null;
    }
  }

  Object? _valueOf(int column) {
    final raw = _statement.raw;
    return switch (raw.columnType(column)) {
      SqlType.SQLITE_INTEGER => raw.columnInt64(column),
      SqlType.SQLITE_TEXT => raw.columnText(column),
      SqlType.SQLITE_FLOAT => raw.columnDouble(column),
      SqlType.SQLITE_BLOB => raw.columnBlob(column),
      _ => null,
    };
  }
}
