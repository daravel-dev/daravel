import 'dart:collection';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'query_executor.dart';
import 'result_buffer.dart';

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
  int? indexOf(Object? name) =>
      identical(name, _lastName) ? _lastPlace : _placeOf(name);

  // The name asked for last: a loop over the rows asks for one all the time.
  Object? _lastName;
  int? _lastPlace;

  int? _placeOf(Object? name) {
    final place = _places[name];
    _lastName = name;
    return _lastPlace = place;
  }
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
///
/// The cells are a list of values, or a row of a [ResultBuffer], whose values
/// are made when they are read.
final class RowMap extends MapBase<String, Object?> {
  /// The row of [cells] under [_columns]; nobody writes to [cells].
  RowMap(this._columns, List<Object?> cells) : _cells = cells, _row = 0;

  /// The [row] of [buffer].
  RowMap.at(ResultBuffer buffer, int row)
    : _columns = buffer.columns,
      _buffer = buffer,
      _row = row;

  final ColumnTable _columns;

  /// The values read, null when none was. Those of [_buffer] that were not
  /// read yet are the buffer itself, which no cell holds.
  List<Object?>? _cells;
  ResultBuffer? _buffer;
  final int _row;

  /// The map it became by a write.
  Map<String, Object?>? _own;

  /// The columns while the row is as it was read, or null.
  @internal
  ColumnTable? get columns => _own == null ? _columns : null;

  /// The buffer with the bytes of the cells, whose row [row] this is, or
  /// null once there are values only.
  @internal
  ResultBuffer? get buffer => _buffer;

  /// See [buffer].
  @internal
  int get row => _row;

  /// Another view of the row as it was read, which a write to this one does
  /// not change ([columns] is not null).
  @internal
  RowMap view() => switch (_buffer) {
    null => RowMap(_columns, _cells!),
    final buffer => RowMap.at(buffer, _row).._cells = _cells,
  };

  /// The value of the cell at [index], as it was read.
  @internal
  Object? cell(int index) {
    final buffer = _buffer;
    if (buffer == null) {
      return _cells![index];
    }
    if (buffer.isPlainNumber(index)) {
      // As cheap to read again as to keep: a key, mostly.
      return buffer.value(_row, index);
    }
    final cells = _cells ??= List<Object?>.filled(
      _columns.names.length,
      buffer,
    );
    final known = cells[index];
    // Kept: a list or bytes have to be the same object each time.
    return identical(known, buffer)
        ? cells[index] = buffer.value(_row, index)
        : known;
  }

  /// All of them. The buffer is let go.
  List<Object?> get _values {
    final buffer = _buffer;
    if (buffer == null) {
      return _cells!;
    }
    final cells = [for (var i = 0; i < _columns.names.length; i++) cell(i)];
    _buffer = null;
    return _cells = cells;
  }

  Map<String, Object?> get _writable {
    if (_own case final own?) {
      return own;
    }
    final cells = _values;
    return _own = {
      for (var i = 0; i < cells.length; i++) _columns.names[i]: cells[i],
    };
  }

  @override
  Object? operator [](Object? key) {
    if (_own case final own?) {
      return own[key];
    }
    final index = _columns.indexOf(key);
    return index == null ? null : cell(index);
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
  Iterable<Object?> get values => _own?.values ?? _values;

  @override
  Iterable<MapEntry<String, Object?>> get entries {
    if (_own case final own?) {
      return own.entries;
    }
    final cells = _values;
    return Iterable<MapEntry<String, Object?>>.generate(
      cells.length,
      (i) => MapEntry(_columns.names[i], cells[i]),
    );
  }

  @override
  void forEach(void Function(String key, Object? value) action) {
    if (_own case final own?) {
      return own.forEach(action);
    }
    final names = _columns.names;
    final cells = _values;
    for (var i = 0; i < names.length; i++) {
      action(names[i], cells[i]);
    }
  }

  @override
  int get length => _own?.length ?? _columns.names.length;

  @override
  bool get isEmpty => length == 0;

  @override
  bool get isNotEmpty => length != 0;

  @override
  bool containsKey(Object? key) =>
      _own?.containsKey(key) ?? _columns.indexOf(key) != null;
}
