import 'package:meta/meta.dart';

import '../query_executor.dart';
import 'query_ast.dart';

/// The SQL of the writes compiled before, for one dialect: an application
/// has few, and sends them again and again with other values.
///
/// Only a write whose text follows from names alone is kept: an insert of
/// one row, and an update or a delete of the rows with one key. A value
/// that is SQL itself ([RawExpression]) or a JSON path makes a text of its
/// own, so the grammar compiles those each time. A kept text is asked for by
/// all it is made of: the dialect, the table as written, the columns in their
/// order, the column returned and the columns of the condition.
///
/// So is the count that `exists` and `unique` ask for in front of a write.
@internal
final class WriteTexts {
  WriteTexts._();

  static final Map<SqlDialect, WriteTexts> _of = {};

  /// Those of [dialect].
  static WriteTexts of(SqlDialect dialect) => _of[dialect] ??= WriteTexts._();

  /// The texts kept for a table and one sort of write. A model with many
  /// columns can be updated in any mix of them.
  static const int perTable = 16;

  /// The tables kept, for an application that makes up their names.
  static const int tables = 500;

  final Map<String, List<_Kept>> _inserts = {};
  final Map<String, List<_Kept>> _updates = {};
  final Map<String, List<_Kept>> _deletes = {};
  final Map<String, List<_Kept>> _counts = {};

  /// Forgets every text of every dialect.
  @visibleForTesting
  static void clear() => _of.clear();

  /// The texts kept for all dialects.
  @visibleForTesting
  static int get length => [
    for (final texts in _of.values)
      for (final sort in [
        texts._inserts,
        texts._updates,
        texts._deletes,
        texts._counts,
      ])
        for (final kept in sort.values) kept.length,
  ].fold(0, (sum, length) => sum + length);

  /// The insert of [columns] into [table] returning [returning], from [compile]
  /// when it is not known; null with a JSON path among the columns, as for
  /// [update]. No value of either may be SQL itself ([bindingsOf]).
  String? insert(
    String table,
    List<String> columns,
    String? returning,
    String Function() compile,
  ) => _text(_inserts, table, columns, returning, null, compile);

  /// The update of [table] that sets [columns] where [key].
  String? update(
    String table,
    List<String> columns,
    KeyCondition key,
    String Function() compile,
  ) => _text(_updates, table, columns, key.column, key.isNull, compile);

  /// The delete from [table] where [key].
  String delete(String table, KeyCondition key, String Function() compile) =>
      _text(_deletes, table, const [], key.column, key.isNull, compile)!;

  /// The count of the rows of [table] with a value in [column], but for those
  /// with another in [except]. No value of either may be null or SQL itself.
  String? count(
    String table,
    String column,
    String? except,
    String Function() compile,
  ) => _text(
    _counts,
    table,
    except == null ? const [] : [except],
    column,
    null,
    compile,
  );

  /// The bindings of a write of [values], with the value of [key] after them;
  /// null when one of them is SQL itself. Its columns go to [columns], a list
  /// of their number made for it.
  static List<Object?>? bindingsOf(
    Map<String, Object?> values,
    List<String> columns, [
    KeyCondition? key,
  ]) {
    final count = values.length;
    final bindings = List<Object?>.filled(
      key == null ? count : count + 1,
      key?.value,
      growable: true,
    );
    var isPlain = true;
    var i = 0;
    // Once, and not by an iterator: each row written comes through here.
    values.forEach((column, value) {
      if (value is RawExpression) {
        isPlain = false;
      }
      columns[i] = column;
      bindings[i++] = value;
    });
    return isPlain ? bindings : null;
  }

  static String? _text(
    Map<String, List<_Kept>> sort,
    String table,
    List<String> columns,
    String? column,
    String? isNull,
    String Function() compile,
  ) {
    final kept = sort[table];
    if (kept != null) {
      for (final text in kept) {
        if (text.column == column &&
            text.isNull == isNull &&
            _same(text.columns, columns)) {
          return text.sql;
        }
      }
    }
    // The names of a kept text were looked at when it was made.
    if (!columns.every(KeyCondition.isPlain)) {
      return null;
    }
    // One that is refused throws here, and is never kept.
    final sql = compile();
    if (kept != null) {
      if (kept.length >= perTable) {
        kept.clear();
      }
      kept.add(_Kept(columns, column, isNull, sql));
    } else {
      if (sort.length >= tables) {
        sort.clear();
      }
      sort[table] = [_Kept(columns, column, isNull, sql)];
    }
    return sql;
  }

  static bool _same(List<String> kept, List<String> columns) {
    if (kept.length != columns.length) {
      return false;
    }
    for (var i = 0; i < kept.length; i++) {
      if (kept[i] != columns[i]) {
        return false;
      }
    }
    return true;
  }
}

final class _Kept {
  _Kept(this.columns, this.column, this.isNull, this.sql);

  /// The columns written, in order.
  final List<String> columns;

  /// The column returned by an insert, or compared by another write.
  final String? column;

  /// The second column of the condition, which must be null.
  final String? isNull;

  final String sql;
}

/// `column = ?`, and for a soft-deleting model `AND deleted_at IS NULL`: the
/// condition of a write by key.
@internal
final class KeyCondition {
  const KeyCondition._(this.column, this.isNull, this.value);

  /// The column compared.
  final String column;

  /// The column that must be null, if any.
  final String? isNull;

  /// The value of [column].
  final Object? value;

  /// The condition of [query] when it is one of these and nothing else of the
  /// query changes the statement; null otherwise.
  static KeyCondition? of(QueryAst query) {
    if (query.fromSubQuery != null ||
        query.joins.isNotEmpty ||
        query.groups.isNotEmpty ||
        query.havings.isNotEmpty ||
        query.unions.isNotEmpty ||
        query.limit != null ||
        query.offset != null) {
      return null;
    }
    final String? isNull;
    switch (query.wheres) {
      case [_]:
        isNull = null;
      case [_, NullWhere(:final column, not: false, boolean: 'AND')]
          when isPlain(column):
        isNull = column;
      default:
        return null;
    }
    return switch (query.wheres.first) {
      BasicWhere(
        :final String column,
        operator: '=',
        :final value,
        escaped: false,
      )
          when isPlain(column) &&
              value is! RawExpression &&
              value is! QueryAst =>
        KeyCondition._(column, isNull, value),
      _ => null,
    };
  }

  /// Whether [column] is not a JSON path, whose text and value the dialects
  /// make in ways of their own.
  static bool isPlain(String column) => !column.contains('->');
}
