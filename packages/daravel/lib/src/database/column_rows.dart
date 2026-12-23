import 'dart:collection';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'query_executor.dart';

/// Optional path for rows that are read by position: a page that is encoded
/// at once, and the models of a query. An executor without it keeps its
/// usual select, including any value conversions.
abstract interface class ColumnSelect implements QueryExecutor {
  /// Reads the rows of [sql] as [ColumnRows], or as ordinary maps where the
  /// result has no such form (two columns of one name).
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> bindings,
  );

  /// Preserve the ordinary select through other drivers and transaction scopes.
  static Future<List<Map<String, Object?>>> run(
    QueryExecutor executor,
    String sql,
    List<Object?> bindings,
  ) => executor is ColumnSelect
      ? executor.selectColumns(sql, bindings)
      : executor.select(sql, bindings);
}

/// The column names of a result, each once, and where each stands in a row.
///
/// A driver gives the same table for every execution of a statement while
/// its columns do not change: what the models work out for the columns (the
/// JSON keys, the casts) is then worked out once. It is kept with the
/// definition, found by the identity of the table, and never in here: a model
/// holds its table and can be sent to another isolate.
final class ColumnTable {
  /// A table of [names], which hold no name twice, read as [kinds] says when
  /// the rows are a `ResultBuffer`.
  ColumnTable(List<String> names, [this.kinds])
    : names = List<String>.unmodifiable(names),
      assert(
        kinds == null || names.length == kinds.length,
        'one kind for each name',
      );

  /// The names, in the order of the cells of a row.
  final List<String> names;

  /// A `CellKind` for each column, or null where the cells are values.
  final Uint8List? kinds;

  late final Map<String, int> _places = {
    for (var i = 0; i < names.length; i++) names[i]: i,
  };

  /// Whether a pivot table's column is among them, which a model keeps
  /// apart from its attributes.
  late final bool hasPivot = names.any((name) => name.startsWith('pivot_'));

  /// The place of [name] in a row, or null.
  @pragma('vm:prefer-inline')
  int? indexOf(Object? name) => _places[name];
}

/// The rows of a result as lists of cells under one [ColumnTable]. Whoever
/// knows the form reads [columns] and [rows] directly, without a map per
/// row; to anyone else it is the list of maps a select gives.
final class ColumnRows extends ListBase<Map<String, Object?>> {
  /// Rows of [names]; every list of [rows] is its row's own.
  ColumnRows(List<String> names, List<List<Object?>> rows)
    : this.of(ColumnTable(names), rows);

  /// Rows of [columns]; every list of [rows] is its row's own.
  ColumnRows.of(this.columns, this.rows);

  /// The columns of every row.
  final ColumnTable columns;

  /// The cells of each row, in the order of [columns].
  final List<List<Object?>> rows;

  /// The column names.
  List<String> get names => columns.names;

  @override
  int get length => rows.length;

  @override
  Map<String, Object?> operator [](int index) => RowMap(columns, rows[index]);

  @override
  set length(int value) => throw UnsupportedError('Read-only rows');

  @override
  void operator []=(int index, Map<String, Object?> value) =>
      throw UnsupportedError('Read-only rows');
}

/// One row of a result as a map: its cells, with the names of the
/// [ColumnTable] all the rows share. It hashes nothing until a key is read
/// and copies nothing until it is written to; from then on it is an
/// ordinary map of its own.
final class RowMap extends MapBase<String, Object?> {
  /// The row of [cells] under [_columns]; nobody writes to [cells].
  RowMap(this._columns, this._cells);

  final ColumnTable _columns;
  final List<Object?> _cells;

  /// The map it became by a write.
  Map<String, Object?>? _own;

  /// The columns while the row is as it was read, or null.
  @internal
  ColumnTable? get columns => _own == null ? _columns : null;

  /// The cells while the row is as it was read ([columns] is not null).
  @internal
  List<Object?> get cells => _cells;

  Map<String, Object?> get _writable => _own ??= {
    for (var i = 0; i < _cells.length; i++) _columns.names[i]: _cells[i],
  };

  @override
  Object? operator [](Object? key) {
    if (_own case final own?) {
      return own[key];
    }
    final index = _columns.indexOf(key);
    return index == null ? null : _cells[index];
  }

  @override
  void operator []=(String key, Object? value) => _writable[key] = value;

  @override
  Object? remove(Object? key) => _own == null && _columns.indexOf(key) == null
      ? null
      : _writable.remove(key);

  @override
  void clear() => _writable.clear();

  @override
  Iterable<String> get keys => _own?.keys ?? _columns.names;

  @override
  Iterable<Object?> get values => _own?.values ?? _cells;

  @override
  Iterable<MapEntry<String, Object?>> get entries =>
      _own?.entries ??
      Iterable<MapEntry<String, Object?>>.generate(
        _cells.length,
        (i) => MapEntry(_columns.names[i], _cells[i]),
      );

  @override
  void forEach(void Function(String key, Object? value) action) {
    if (_own case final own?) {
      return own.forEach(action);
    }
    final names = _columns.names;
    for (var i = 0; i < names.length; i++) {
      action(names[i], _cells[i]);
    }
  }

  @override
  int get length => _own?.length ?? _cells.length;

  @override
  bool get isEmpty => length == 0;

  @override
  bool get isNotEmpty => length != 0;

  @override
  bool containsKey(Object? key) =>
      _own?.containsKey(key) ?? _columns.indexOf(key) != null;
}
