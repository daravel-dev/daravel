import 'dart:collection';

import 'query_executor.dart';

/// Optional path for a page that will be encoded immediately. An executor
/// without it keeps its usual select, including any value conversions.
abstract interface class ColumnSelect implements QueryExecutor {
  /// Reads an explicitly projected page for immediate JSON encoding.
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

/// A private page of cells. The paginator only needs the length. The UTF-8
/// writer reads [names] and [rows] directly, without a map per row.
final class ColumnRows extends ListBase<Map<String, Object?>> {
  ColumnRows(this.names, this.rows);

  final List<String> names;
  final List<List<Object?>> rows;

  @override
  int get length => rows.length;

  @override
  Map<String, Object?> operator [](int index) =>
      Map<String, Object?>.fromIterables(names, rows[index]);

  @override
  set length(int value) => throw UnsupportedError('Read-only rows');

  @override
  void operator []=(int index, Map<String, Object?> value) =>
      throw UnsupportedError('Read-only rows');
}
