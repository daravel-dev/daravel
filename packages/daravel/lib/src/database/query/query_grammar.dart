import 'dart:convert';

import 'package:meta/meta.dart';

import '../query_executor.dart';
import 'group_limit.dart';
import 'query_ast.dart';
import 'sql_tokens.dart';

/// SQL text plus its ordered bindings, ready for a driver.
final class CompiledQuery {
  /// [sql] with its [bindings] in placeholder order.
  const CompiledQuery(this.sql, this.bindings);

  /// The SQL, with the dialect's placeholders.
  final String sql;

  /// The values of the placeholders, in order.
  final List<Object?> bindings;

  @override
  String toString() => '$sql  $bindings';
}

/// Accumulates bindings while compiling and emits dialect placeholders.
final class Compilation {
  /// A compilation for [grammar], collecting bindings as it goes.
  Compilation(this.grammar);

  /// The grammar compiling.
  final QueryGrammar grammar;

  /// The bindings collected so far.
  final List<Object?> bindings = <Object?>[];

  /// Registers [value] and returns its placeholder (`?` or `$n`).
  String bind(Object? value) {
    bindings.add(value);
    return grammar.parameter(bindings.length);
  }

  /// Inlines a raw expression, appending its bindings in order.
  String raw(RawExpression expression) {
    if (expression.bindings.isEmpty) {
      return expression.sql;
    }
    // Raw fragments use `?`; renumber for dialects with indexed placeholders.
    final buffer = StringBuffer();
    var index = 0;
    for (var i = 0; i < expression.sql.length; i++) {
      final char = expression.sql[i];
      if (char == '?' && index < expression.bindings.length) {
        buffer.write(bind(expression.bindings[index++]));
      } else {
        buffer.write(char);
      }
    }
    return buffer.toString();
  }
}

/// Compiles a [QueryAst] into SQL for one dialect (ADR-005). Placeholders
/// are emitted while compiling, never rewritten textually afterwards.
abstract class QueryGrammar {
  /// Grammars are stateless; `QueryGrammar.forDialect` picks one.
  const QueryGrammar();

  static final RegExp _alias = RegExp(
    r'^(.+?)\s+as\s+(.+)$',
    caseSensitive: false,
  );

  /// The dialect it writes for.
  SqlDialect get dialect;

  /// Placeholder for the [index]-th (1-based) binding.
  String parameter(int index);

  /// Opening/closing identifier quotes.
  String get quoteOpen => '"';

  /// The character that closes a quoted identifier.
  String get quoteClose => '"';

  /// Whether `INSERT ... RETURNING` is supported.
  bool get supportsReturning => true;

  /// Whether savepoints are supported, for nested transactions.
  bool get supportsSavepoints => true;

  /// Picks the grammar for [dialect].
  static QueryGrammar forDialect(SqlDialect dialect) => switch (dialect) {
    .sqlite => const SqliteQueryGrammar(),
    .postgres => const PostgresQueryGrammar(),
    .mysql => const MySqlQueryGrammar(),
    .mariadb => const MySqlQueryGrammar(SqlDialect.mariadb),
  };

  /// Quotes `table.column`, `column as alias`, `table.*` or `*`. Invalid
  /// characters throw instead of being interpolated (never trust input).
  String wrap(Object identifier) {
    if (identifier is RawExpression) {
      return identifier.sql;
    }
    final text = '$identifier';
    // A bare name needs neither alias parsing nor a split and join.
    if (text == '*') {
      return text;
    }
    if (_isIdentifier(text)) {
      return '$quoteOpen$text$quoteClose';
    }
    final alias = _alias.firstMatch(text);
    if (alias != null) {
      return '${wrap(alias.group(1)!)} AS ${_quote(alias.group(2)!.trim())}';
    }
    if (text.contains('->')) {
      return _wrapJson(text);
    }
    return text
        .split('.')
        .map((part) => part == '*' ? '*' : _quote(part))
        .join('.');
  }

  static final RegExp _jsonSegment = RegExp(r'^[A-Za-z0-9_\-]+(\[\d+\])*$');

  /// `meta->a->b` as column and path. Path parts go into the SQL as text,
  /// so anything but a plain key throws, as an identifier does.
  (String, List<String>) _jsonParts(String selector) {
    final parts = selector.split('->').map((p) => p.trim()).toList();
    final path = parts.sublist(1);
    if (!path.every(_jsonSegment.hasMatch)) {
      throw ArgumentError.value(selector, 'identifier', 'Invalid JSON path');
    }
    return (wrap(parts.first), path);
  }

  String _wrapJson(String selector) {
    final (column, path) = _jsonParts(selector);
    return jsonSelector(column, path);
  }

  Object? _operand(Object column, Object? value) =>
      column is String && column.contains('->') ? jsonOperand(value) : value;

  /// [value] as the text a [jsonSelector] gives, where the dialect compares
  /// strictly.
  Object? jsonOperand(Object? value) => value;

  /// The operator of a case-sensitive `whereLike` (`NOT` with [not]):
  /// `LIKE`, which PostgreSQL compares by case. Laravel 12's
  /// `whereLike` grammars.
  @internal
  String caseSensitiveLike({required bool not}) => not ? 'NOT LIKE' : 'LIKE';

  /// [pattern] as the binding of [caseSensitiveLike]'s operator: the
  /// same here.
  @internal
  String caseSensitiveLikePattern(String pattern) => pattern;

  /// The left side of a case-insensitive `whereLike`, from the wrapped
  /// [column]: `LOWER(column)`, compared with the pattern
  /// [caseInsensitiveLikePattern] lowers.
  @internal
  String caseInsensitiveLikeColumn(String column) => 'LOWER($column)';

  /// [pattern] as the binding of a case-insensitive `whereLike`: in lower
  /// case here.
  @internal
  String caseInsensitiveLikePattern(String pattern) => pattern.toLowerCase();

  /// The right side of a case-insensitive `whereLike`, from its
  /// [placeholder] (`?`), bound to [caseInsensitiveLikePattern]: the
  /// placeholder alone here.
  @internal
  String caseInsensitiveLikeOperand(String placeholder) => placeholder;

  /// Reads a JSON path as text.
  String jsonSelector(String column, List<String> path);

  /// [column] with [values], path to value, written into it.
  String jsonUpdate(
    String column,
    List<(List<String>, Object?)> values,
    Compilation c,
  );

  /// `$."a"."b"[0]`: the path of SQLite and MySQL.
  static String jsonPath(List<String> path) {
    final buffer = StringBuffer(r'$');
    for (final segment in path) {
      final bracket = segment.indexOf('[');
      final key = bracket == -1 ? segment : segment.substring(0, bracket);
      buffer.write('."$key"');
      if (bracket != -1) {
        buffer.write(segment.substring(bracket));
      }
    }
    return buffer.toString();
  }

  // The same ASCII rule for bare names, aliases and qualified parts.
  // Only the first character excludes digits.
  static bool _isIdentifier(String text) {
    if (text.isEmpty) {
      return false;
    }
    for (var i = 0; i < text.length; i++) {
      final unit = text.codeUnitAt(i);
      if (unit == 0x5F || // _
          (unit >= 0x41 && unit <= 0x5A) || // A-Z
          (unit >= 0x61 && unit <= 0x7A) || // a-z
          (i > 0 && unit >= 0x30 && unit <= 0x39)) {
        continue;
      }
      return false;
    }
    return true;
  }

  String _quote(String part) {
    final trimmed = part.trim();
    if (!_isIdentifier(trimmed)) {
      throw ArgumentError.value(part, 'identifier', 'Invalid SQL identifier');
    }
    return '$quoteOpen$trimmed$quoteClose';
  }

  // ---------------------------------------------------------------------------
  // SELECT
  // ---------------------------------------------------------------------------

  /// The `SELECT` statement of [query].
  CompiledQuery compileSelect(QueryAst query) {
    final c = Compilation(this);
    final sql = _select(query, c);
    return CompiledQuery(sql, c.bindings);
  }

  String _select(QueryAst query, Compilation c) {
    final group = query.groupLimit;
    if (group == null) {
      return _plainSelect(query, c);
    }
    if (query.distinct) {
      // Made distinct first: a row number would make every row distinct.
      final inner = _plainSelect(query, c, ordered: false);
      final source = _quote(GroupLimit.sourceAlias);
      return _groupLimited(
        'SELECT $source.*, ${_distinctRowNumber(query, group)} '
        'FROM ($inner) AS $source',
        query,
        group,
        c,
      );
    }
    return _groupLimited(
      _plainSelect(
        query,
        c,
        ordered: false,
        window: () => _rowNumber(query, group, c),
      ),
      query,
      group,
      c,
    );
  }

  /// The `SELECT` of [query]; without its orders, limit and offset unless
  /// [ordered], and with the column [window] gives after the selected ones.
  String _plainSelect(
    QueryAst query,
    Compilation c, {
    bool ordered = true,
    String Function()? window,
  }) {
    final buffer = StringBuffer('SELECT ');
    if (query.distinct) {
      buffer.write('DISTINCT ');
    }
    final aggregate = query.aggregate;
    if (aggregate != null) {
      final column = aggregate.column is RawExpression
          ? c.raw(aggregate.column as RawExpression)
          : wrap(aggregate.column);
      buffer.write(
        '${aggregate.function.toUpperCase()}(${query.distinct ? 'DISTINCT ' : ''}$column) AS ${_quote('aggregate')}',
      );
    } else if (query.columns.isEmpty) {
      buffer.write('*');
    } else {
      buffer.write(query.columns.map((col) => _column(col, c)).join(', '));
    }
    if (window != null) {
      buffer.write(', ${window()}');
    }
    buffer.write(' FROM ${_from(query, c)}');
    for (final join in query.joins) {
      buffer.write(_join(join, c));
    }
    final where = _wheres(query.wheres, c);
    if (where.isNotEmpty) {
      buffer.write(' WHERE $where');
    }
    if (query.groups.isNotEmpty) {
      buffer.write(
        ' GROUP BY ${query.groups.map((g) => g is RawExpression ? c.raw(g) : wrap(g)).join(', ')}',
      );
    }
    if (query.havings.isNotEmpty) {
      buffer.write(' HAVING ${_havings(query.havings, c)}');
    }
    if (query.unions.isNotEmpty) {
      final base = buffer.toString();
      buffer
        ..clear()
        ..write(wrapUnion(base));
      for (final union in query.unions) {
        buffer.write(
          ' UNION ${union.all ? 'ALL ' : ''}${wrapUnion(_select(union.query, c))}',
        );
      }
    }
    if (!ordered) {
      return buffer.toString();
    }
    if (query.orders.isNotEmpty && query.aggregate == null) {
      buffer.write(
        ' ORDER BY ${query.orders.map((o) => _order(o, c)).join(', ')}',
      );
    }
    buffer.write(compileLimitOffset(query.limit, query.offset, c));
    buffer.write(lockClause(query.lock));
    return buffer.toString();
  }

  /// One entry of a select list.
  String _column(Object column, Compilation c) => switch (column) {
    RawExpression() => c.raw(column),
    SubSelect(:final query, :final alias, :final exists) =>
      '${_subSelect(query, exists, c)} AS ${_quote(alias)}',
    _ => wrap(column),
  };

  String _subSelect(QueryAst query, bool exists, Compilation c) =>
      '${exists ? 'EXISTS' : ''}(${_select(query, c)})';

  static final RegExp _rawAlias = RegExp(
    r'^(.+?)\s+as\s+["`]?(\w+)["`]?\s*$',
    caseSensitive: false,
    dotAll: true,
  );

  /// The expressions [columns] select under an alias, by alias: a window
  /// cannot read the select list's aliases, so its orders use these.
  Map<String, Object> _aliases(List<Object> columns) {
    final aliases = <String, Object>{};
    for (final column in columns) {
      switch (column) {
        case SubSelect(:final alias):
          aliases[alias] = column;
        case RawExpression(:final sql, :final bindings):
          final match = _rawAlias.firstMatch(sql);
          // One expression only: `a, b AS c` is left as written.
          if (match != null && _singleExpression(match[1]!)) {
            aliases[match[2]!] = RawExpression(match[1]!, bindings);
          }
        case String():
          final match = _alias.firstMatch(column);
          if (match != null) {
            aliases[match.group(2)!.trim()] = match.group(1)!;
          }
      }
    }
    return aliases;
  }

  /// Whether [sql] has no comma outside parentheses and quotes.
  static bool _singleExpression(String sql) {
    var depth = 0;
    String? quote;
    for (final char in sql.split('')) {
      if (quote != null) {
        if (char == quote) {
          quote = null;
        }
      } else if (char == "'" || char == '"' || char == '`') {
        quote = char;
      } else if (char == '(') {
        depth++;
      } else if (char == ')') {
        depth--;
      } else if (char == ',' && depth == 0) {
        return false;
      }
    }
    return true;
  }

  /// The direction of the tiebreak on [GroupLimit.key]: the last order's,
  /// ascending after a raw one or without any.
  static String _tieDirection(List<OrderClause> orders) {
    final last = orders.lastOrNull;
    return last == null || last.raw != null ? 'ASC' : last.direction;
  }

  /// The row number of [group]: per value of its column, in the query's
  /// orders, then by its key. Aliases of the select list are replaced by
  /// what they select and bare names are read from the related table, as
  /// the query's own `ORDER BY` would read them from its rows.
  String _rowNumber(QueryAst query, GroupLimit group, Compilation c) {
    final aliases = _aliases(query.columns);
    final orders = [
      for (final order in query.orders) _windowOrder(order, aliases, group, c),
      if (group.key case final key?)
        '${wrap(key)} ${_tieDirection(query.orders)}',
    ];
    return _windowOver(wrap(group.column), orders);
  }

  /// [order] inside the window of [group].
  String _windowOrder(
    OrderClause order,
    Map<String, Object> aliases,
    GroupLimit group,
    Compilation c,
  ) {
    if (order.raw case final raw?) {
      return c.raw(raw);
    }
    final column = switch (order.column) {
      final String name when aliases.containsKey(name) =>
        switch (aliases[name]!) {
          SubSelect(:final query, :final exists) => _subSelect(
            query,
            exists,
            c,
          ),
          final RawExpression expression => c.raw(expression),
          final Object source => wrap(source),
        },
      final String name when _bareName.hasMatch(name) => wrap(
        '${group.table}.$name',
      ),
      final RawExpression expression => c.raw(expression),
      final Object column => wrap(column),
    };
    return '$column ${order.direction}';
  }

  static final RegExp _bareName = RegExp(r'^\w+$');

  /// The row number of a `DISTINCT` query's [group], over its distinct
  /// rows: the partition, orders and key by the names they have there.
  String _distinctRowNumber(QueryAst query, GroupLimit group) {
    final aliases = _aliases(query.columns);
    final source = GroupLimit.sourceAlias;
    String output(Object column) {
      if (column is! String) {
        throw UnsupportedError(
          'A DISTINCT eager-load constraint with a limit or offset orders '
          'by column names; it was given $column.',
        );
      }
      final name = aliases.containsKey(column)
          ? column
          : column.split('.').last;
      return wrap('$source.$name');
    }

    final orders = [
      for (final order in query.orders)
        if (order.raw != null)
          throw UnsupportedError(
            'A DISTINCT eager-load constraint with a limit or offset orders '
            'by column names, not by raw SQL (${order.raw!.sql}).',
          )
        else
          '${output(order.column)} ${order.direction}',
      if (group.key != null)
        '${wrap('$source.${group.keyOutput}')} ${_tieDirection(query.orders)}',
    ];
    return _windowOver(wrap('$source.${group.outputColumn}'), orders);
  }

  String _windowOver(String partition, List<String> orders) {
    final order = orders.isEmpty ? '' : ' ORDER BY ${orders.join(', ')}';
    return 'ROW_NUMBER() OVER (PARTITION BY $partition$order) '
        'AS ${_quote(GroupLimit.rowNumberColumn)}';
  }

  /// [numbered] rows of [query], keeping those of each parent numbered past
  /// the group's offset and up to its offset + limit, in the order of their
  /// number (Laravel's `compileGroupLimit`); the query's own limit and
  /// offset, when it has any, bound the whole.
  String _groupLimited(
    String numbered,
    QueryAst query,
    GroupLimit group,
    Compilation c,
  ) {
    final row = _quote(GroupLimit.rowNumberColumn);
    final GroupLimit(:limit, :offset) = group;
    final bounds = [
      if (offset != null) '$row > ${c.bind(offset)}',
      if (limit != null) '$row <= ${c.bind((offset ?? 0) + limit)}',
    ];
    return 'SELECT * FROM ($numbered) AS ${_quote(GroupLimit.tableAlias)} '
        'WHERE ${bounds.join(' AND ')} ORDER BY $row'
        '${compileLimitOffset(query.limit, query.offset, c)}';
  }

  String _from(QueryAst query, Compilation c) {
    final sub = query.fromSubQuery;
    if (sub != null) {
      return '(${_select(sub, c)}) AS ${_quote(query.tableAlias ?? query.table)}';
    }
    final alias = query.tableAlias;
    return alias == null
        ? wrap(query.table)
        : '${wrap(query.table)} AS ${_quote(alias)}';
  }

  String _join(JoinClause join, Compilation c) {
    final keyword = switch (join.type) {
      .inner => 'INNER JOIN',
      .left => 'LEFT JOIN',
      .right => 'RIGHT JOIN',
      .cross => 'CROSS JOIN',
    };
    final sub = join.subQuery;
    final target = sub != null
        ? '(${_select(sub, c)}) AS ${_quote(join.alias ?? join.table)}'
        : join.alias == null
        ? wrap(join.table)
        : '${wrap(join.table)} AS ${_quote(join.alias!)}';
    if (join.conditions.isEmpty) {
      return ' $keyword $target';
    }
    final buffer = StringBuffer(' $keyword $target ON ');
    for (var i = 0; i < join.conditions.length; i++) {
      final cond = join.conditions[i];
      if (i > 0) {
        buffer.write(' ${SqlTokens.boolean(cond.boolean)} ');
      }
      final first = cond.first is RawExpression
          ? c.raw(cond.first as RawExpression)
          : wrap(cond.first);
      final second = cond.isValue ? c.bind(cond.second) : wrap(cond.second!);
      buffer.write('$first ${SqlTokens.operator(cond.operator)} $second');
    }
    return buffer.toString();
  }

  String _wheres(List<WhereClause> wheres, Compilation c) {
    final buffer = StringBuffer();
    for (var i = 0; i < wheres.length; i++) {
      final where = wheres[i];
      if (i > 0) {
        buffer.write(' ${SqlTokens.boolean(where.boolean)} ');
      }
      buffer.write(_where(where, c));
    }
    return buffer.toString();
  }

  String _where(WhereClause where, Compilation c) => switch (where) {
    BasicWhere(:final column, :final operator, :final value, :final escaped) =>
      '${column is RawExpression ? c.raw(column) : wrap(column)} '
          '${SqlTokens.compiledOperator(operator)} '
          '${value is RawExpression ? c.raw(value) : c.bind(_operand(column, value))}'
          "${escaped ? " ESCAPE '${BasicWhere.likeEscape}'" : ''}",
    ColumnWhere(:final first, :final operator, :final second) =>
      '${wrap(first)} ${SqlTokens.operator(operator)} ${wrap(second)}',
    InWhere(:final column, :final values, :final subQuery, :final not) => _in(
      column,
      values,
      subQuery,
      not,
      c,
    ),
    NullWhere(:final column, :final not) =>
      '${wrap(column)} IS ${not ? 'NOT ' : ''}NULL',
    BetweenWhere(:final column, :final from, :final to, :final not) =>
      '${wrap(column)} ${not ? 'NOT ' : ''}BETWEEN ${c.bind(from)} AND ${c.bind(to)}',
    NestedWhere(:final wheres, :final not) =>
      '${not ? 'NOT ' : ''}(${_wheres(wheres, c)})',
    ExistsWhere(:final subQuery, :final not) =>
      '${not ? 'NOT ' : ''}EXISTS (${_select(subQuery, c)})',
    RawWhere(:final sql, :final bindings) => c.raw(
      RawExpression(sql, bindings),
    ),
    DatePartWhere(:final column, :final part, :final operator, :final value) =>
      '${datePart(part, wrap(column))} ${SqlTokens.operator(operator)} '
          '${c.bind(value)}',
    JsonWhere(
      :final column,
      :final kind,
      :final operator,
      :final value,
      :final not,
    ) =>
      jsonWhere(column, kind, SqlTokens.operator(operator), value, not, c),
  };

  String _in(
    String column,
    List<Object?> values,
    QueryAst? subQuery,
    bool not,
    Compilation c,
  ) {
    if (subQuery != null) {
      return '${wrap(column)} ${not ? 'NOT ' : ''}IN (${_select(subQuery, c)})';
    }
    if (values.isEmpty) {
      return not ? '1 = 1' : '0 = 1';
    }
    return '${wrap(column)} ${not ? 'NOT ' : ''}IN (${values.map(c.bind).join(', ')})';
  }

  String _havings(List<HavingClause> havings, Compilation c) {
    final buffer = StringBuffer();
    for (var i = 0; i < havings.length; i++) {
      final having = havings[i];
      if (i > 0) {
        buffer.write(' ${SqlTokens.boolean(having.boolean)} ');
      }
      final raw = having.raw;
      if (raw != null) {
        buffer.write(c.raw(raw));
      } else {
        final column = having.column is RawExpression
            ? c.raw(having.column! as RawExpression)
            : wrap(having.column!);
        buffer.write(
          '$column ${SqlTokens.operator(having.operator!)} '
          '${c.bind(having.value)}',
        );
      }
    }
    return buffer.toString();
  }

  String _order(OrderClause order, Compilation c) {
    final raw = order.raw;
    if (raw != null) {
      return c.raw(raw);
    }
    final column = order.column is RawExpression
        ? c.raw(order.column as RawExpression)
        : wrap(order.column);
    return '$column ${order.direction}';
  }

  /// `LIMIT`/`OFFSET` fragment (MySQL needs a limit when offset is given).
  String compileLimitOffset(int? limit, int? offset, Compilation c) {
    final buffer = StringBuffer();
    if (limit != null) {
      buffer.write(' LIMIT ${c.bind(limit)}');
    }
    if (offset != null) {
      buffer.write(' OFFSET ${c.bind(offset)}');
    }
    return buffer.toString();
  }

  /// The row lock clause for [mode].
  String lockClause(LockMode mode) => switch (mode) {
    .none => '',
    .forUpdate => ' FOR UPDATE',
    .shared => ' FOR SHARE',
  };

  /// Wraps one side of a `UNION` (SQLite cannot parenthesize selects).
  String wrapUnion(String sql) => '($sql)';

  /// Expression extracting [part] from a column (`date`, `year`...).
  String datePart(String part, String column);

  /// JSON where fragment (`contains` / `length`).
  String jsonWhere(
    String column,
    String kind,
    String operator,
    Object? value,
    bool not,
    Compilation c,
  );

  // ---------------------------------------------------------------------------
  // INSERT / UPDATE / DELETE
  // ---------------------------------------------------------------------------

  /// The `INSERT` of [rows] into [table]; `ignore` skips rows a unique
  /// constraint refuses.
  CompiledQuery compileInsert(
    String table,
    List<Map<String, Object?>> rows, {
    bool ignore = false,
  }) {
    if (rows.isEmpty) {
      throw ArgumentError('insert() requires at least one row.');
    }
    final c = Compilation(this);
    final columns = rows.first.keys.toList();
    for (final (index, row) in rows.indexed) {
      if (row.length != columns.length || !columns.every(row.containsKey)) {
        throw ArgumentError(
          'insert(): row $index has the columns '
          '${row.keys.join(', ')}, not ${columns.join(', ')}. Every row must '
          'name the same columns.',
        );
      }
    }
    final values = rows
        .map(
          (row) => '(${columns.map((col) => _value(row[col], c)).join(', ')})',
        )
        .join(', ');
    final sql =
        '${insertKeyword(ignore)} INTO ${wrap(table)} (${columns.map(wrap).join(', ')}) VALUES $values';
    return CompiledQuery(sql, c.bindings);
  }

  /// The insert keyword: `INSERT`, or the dialect's ignoring form.
  String insertKeyword(bool ignore) => ignore ? 'INSERT OR IGNORE' : 'INSERT';

  /// Insert returning the generated id (`RETURNING` when supported).
  CompiledQuery compileInsertGetId(
    String table,
    Map<String, Object?> row,
    String idColumn,
  ) {
    final base = compileInsert(table, [row]);
    if (!supportsReturning) {
      return base;
    }
    return CompiledQuery(
      '${base.sql} RETURNING ${wrap(idColumn)}',
      base.bindings,
    );
  }

  /// The insert-or-update of rows on conflict of the unique columns.
  CompiledQuery compileUpsert(
    String table,
    List<Map<String, Object?>> rows,
    List<String> uniqueBy,
    List<String> update,
  );

  /// The `UPDATE` of [query]'s rows with [values].
  CompiledQuery compileUpdate(QueryAst query, Map<String, Object?> values) {
    final c = Compilation(this);
    final json = <String, List<(List<String>, Object?)>>{};
    final sets = <String>[];
    for (final MapEntry(:key, :value) in values.entries) {
      if (key.contains('->')) {
        final (column, path) = _jsonParts(key);
        (json[column] ??= []).add((path, value));
      } else {
        sets.add('${wrap(key)} = ${_value(value, c)}');
      }
    }
    // One assignment per column: a second one would be refused, or lost.
    for (final MapEntry(:key, :value) in json.entries) {
      sets.add('$key = ${jsonUpdate(key, value, c)}');
    }
    final buffer = StringBuffer(
      'UPDATE ${wrap(query.table)} SET ${sets.join(', ')}',
    );
    final where = _wheres(query.wheres, c);
    if (where.isNotEmpty) {
      buffer.write(' WHERE $where');
    }
    return CompiledQuery(buffer.toString(), c.bindings);
  }

  /// The `DELETE` of [query]'s rows.
  CompiledQuery compileDelete(QueryAst query) {
    final c = Compilation(this);
    final buffer = StringBuffer('DELETE FROM ${wrap(query.table)}');
    final where = _wheres(query.wheres, c);
    if (where.isNotEmpty) {
      buffer.write(' WHERE $where');
    }
    return CompiledQuery(buffer.toString(), c.bindings);
  }

  /// The statement emptying [table].
  CompiledQuery compileTruncate(String table) =>
      CompiledQuery('DELETE FROM ${wrap(table)}', const <Object?>[]);

  /// The query returning whether [query] has a row.
  CompiledQuery compileExists(QueryAst query) {
    final inner = compileSelect(query);
    return CompiledQuery(
      'SELECT EXISTS(${inner.sql}) AS ${_quote('exists')}',
      inner.bindings,
    );
  }

  String _value(Object? value, Compilation c) =>
      value is RawExpression ? c.raw(value) : c.bind(value);

  /// Dialect name for `value` in upserts (`excluded.col` / `VALUES(col)`).
  String excludedValue(String column) => 'excluded.${wrap(column)}';
}

/// SQLite grammar: `?` placeholders, `INSERT OR IGNORE`, `ON CONFLICT`.
final class SqliteQueryGrammar extends QueryGrammar {
  /// The SQLite grammar.
  const SqliteQueryGrammar();

  /// `GLOB`, which compares by case where SQLite's `LIKE` does not.
  @internal
  @override
  String caseSensitiveLike({required bool not}) => not ? 'NOT GLOB' : 'GLOB';

  /// The `LIKE` pattern as a `GLOB` one, as Laravel's
  /// `SQLiteGrammar::prepareWhereLikeBinding` writes it: `*` and `?` in
  /// brackets to match themselves, `%` as `*` and `_` as `?`. Nothing
  /// else changes: a backslash escapes nothing and `[` opens a class.
  @internal
  @override
  String caseSensitiveLikePattern(String pattern) => pattern.replaceAllMapped(
    RegExp('[*?%_]'),
    (m) => switch (m[0]) {
      '*' => '[*]',
      '?' => '[?]',
      '%' => '*',
      _ => '?',
    },
  );

  /// The [column] as given, as Laravel 12 and 13 write a case-insensitive
  /// `whereLike` on SQLite: plain `LIKE`, which ignores the case of the
  /// ASCII letters `A` to `Z` only. SQLite's `LOWER()` folds the same
  /// letters, so lowering the pattern in Dart (which folds `É` to `é`)
  /// would stop a value with `É` from matching itself (#755).
  @internal
  @override
  String caseInsensitiveLikeColumn(String column) => column;

  /// [pattern] as given (see [caseInsensitiveLikeColumn]).
  @internal
  @override
  String caseInsensitiveLikePattern(String pattern) => pattern;

  @override
  String jsonSelector(String column, List<String> path) =>
      "json_extract($column, '${QueryGrammar.jsonPath(path)}')";

  @override
  String jsonUpdate(
    String column,
    List<(List<String>, Object?)> values,
    Compilation c,
  ) {
    // Through json() so that true, a map and a string keep their JSON type.
    final pairs = values.map(
      (v) =>
          "'${QueryGrammar.jsonPath(v.$1)}', json(${c.bind(jsonEncode(v.$2))})",
    );
    return "json_set(ifnull($column, '{}'), ${pairs.join(', ')})";
  }

  @override
  SqlDialect get dialect => SqlDialect.sqlite;

  @override
  String wrapUnion(String sql) => 'SELECT * FROM ($sql)';

  @override
  String parameter(int index) => '?';

  @override
  String lockClause(LockMode mode) => '';

  @override
  String datePart(String part, String column) => switch (part) {
    'date' => "strftime('%Y-%m-%d', $column)",
    'year' => "CAST(strftime('%Y', $column) AS INTEGER)",
    'month' => "CAST(strftime('%m', $column) AS INTEGER)",
    'day' => "CAST(strftime('%d', $column) AS INTEGER)",
    'time' => "strftime('%H:%M:%S', $column)",
    _ => throw ArgumentError.value(part, 'part', 'Unknown date part'),
  };

  @override
  String jsonWhere(
    String column,
    String kind,
    String operator,
    Object? value,
    bool not,
    Compilation c,
  ) {
    if (kind == 'length') {
      return 'json_array_length(${wrap(column)}) $operator ${c.bind(value)}';
    }
    return '${not ? 'NOT ' : ''}EXISTS (SELECT 1 FROM json_each(${wrap(column)}) WHERE json_each.value = ${c.bind(value)})';
  }

  @override
  CompiledQuery compileUpsert(
    String table,
    List<Map<String, Object?>> rows,
    List<String> uniqueBy,
    List<String> update,
  ) {
    final base = compileInsert(table, rows);
    final sets = update
        .map((col) => '${wrap(col)} = ${excludedValue(col)}')
        .join(', ');
    final action = update.isEmpty ? 'DO NOTHING' : 'DO UPDATE SET $sets';
    return CompiledQuery(
      '${base.sql} ON CONFLICT (${uniqueBy.map(wrap).join(', ')}) $action',
      base.bindings,
    );
  }
}

/// PostgreSQL grammar: `$n` placeholders, `RETURNING`, `ON CONFLICT`.
final class PostgresQueryGrammar extends QueryGrammar {
  /// The PostgreSQL grammar: `$1` placeholders and `RETURNING`.
  const PostgresQueryGrammar();

  // `->>` is text, and PostgreSQL has no implicit cast from a number.
  @override
  Object? jsonOperand(Object? value) =>
      value is num || value is bool ? '$value' : value;

  static Iterable<String> _keys(List<String> path) => path.expand(
    (segment) => segment.split(RegExp(r'[\[\]]')).where((p) => p.isNotEmpty),
  );

  @override
  String jsonSelector(String column, List<String> path) {
    final keys = _keys(path).toList();
    final buffer = StringBuffer(column);
    for (final (index, key) in keys.indexed) {
      buffer.write(index == keys.length - 1 ? '->>' : '->');
      buffer.write(int.tryParse(key) != null ? key : "'$key'");
    }
    return buffer.toString();
  }

  @override
  String jsonUpdate(
    String column,
    List<(List<String>, Object?)> values,
    Compilation c,
  ) {
    var sql = "coalesce($column::jsonb, '{}'::jsonb)";
    for (final (path, value) in values) {
      final keys = _keys(path).join(',');
      sql = "jsonb_set($sql, '{$keys}', ${c.bind(jsonEncode(value))}::jsonb)";
    }
    return sql;
  }

  /// [pattern] as given: [caseInsensitiveLikeOperand] lowers it in SQL.
  @internal
  @override
  String caseInsensitiveLikePattern(String pattern) => pattern;

  /// `LOWER(?)`, so the pattern is lowered by the same `LOWER()` as the
  /// column, under the database's collation. Lowered in Dart, which folds
  /// `É` to `é`, it missed a value with `É` under a libc locale whose
  /// `LC_CTYPE` is `C`, where `LOWER()` folds `A` to `Z` only (#765).
  @internal
  @override
  String caseInsensitiveLikeOperand(String placeholder) =>
      'LOWER($placeholder)';

  @override
  SqlDialect get dialect => SqlDialect.postgres;

  @override
  String parameter(int index) => '\$$index';

  @override
  String insertKeyword(bool ignore) => 'INSERT';

  @override
  CompiledQuery compileInsert(
    String table,
    List<Map<String, Object?>> rows, {
    bool ignore = false,
  }) {
    final base = super.compileInsert(table, rows);
    return ignore
        ? CompiledQuery('${base.sql} ON CONFLICT DO NOTHING', base.bindings)
        : base;
  }

  @override
  String datePart(String part, String column) => switch (part) {
    'date' => '$column::date',
    'time' => '$column::time',
    _ => 'EXTRACT($part FROM $column)',
  };

  @override
  String jsonWhere(
    String column,
    String kind,
    String operator,
    Object? value,
    bool not,
    Compilation c,
  ) {
    if (kind == 'length') {
      return 'jsonb_array_length((${wrap(column)})::jsonb) $operator ${c.bind(value)}';
    }
    final candidate = c.bind(jsonEncode(value));
    return '${not ? 'NOT ' : ''}((${wrap(column)})::jsonb @> $candidate::jsonb)';
  }

  @override
  CompiledQuery compileUpsert(
    String table,
    List<Map<String, Object?>> rows,
    List<String> uniqueBy,
    List<String> update,
  ) {
    final base = compileInsert(table, rows);
    final sets = update
        .map((col) => '${wrap(col)} = ${excludedValue(col)}')
        .join(', ');
    final action = update.isEmpty ? 'DO NOTHING' : 'DO UPDATE SET $sets';
    return CompiledQuery(
      '${base.sql} ON CONFLICT (${uniqueBy.map(wrap).join(', ')}) $action',
      base.bindings,
    );
  }

  @override
  CompiledQuery compileTruncate(String table) => CompiledQuery(
    'TRUNCATE TABLE ${wrap(table)} RESTART IDENTITY CASCADE',
    const <Object?>[],
  );
}

/// MySQL/MariaDB grammar: backtick quoting, `?` placeholders, no RETURNING.
final class MySqlQueryGrammar extends QueryGrammar {
  /// The MySQL grammar, or MariaDB's with [dialect]: backtick quoting and
  /// `ON DUPLICATE KEY UPDATE`.
  const MySqlQueryGrammar([this.dialect = SqlDialect.mysql]);

  /// `LIKE BINARY`, which compares bytes where the column's collation
  /// (`utf8mb4_unicode_ci` by default) ignores case.
  @internal
  @override
  String caseSensitiveLike({required bool not}) =>
      not ? 'NOT LIKE BINARY' : 'LIKE BINARY';

  // `json_unquote` gives 'true', which the driver's 1 would not match.
  @override
  Object? jsonOperand(Object? value) => value is bool ? '$value' : value;

  @override
  String jsonSelector(String column, List<String> path) =>
      "json_unquote(json_extract($column, '${QueryGrammar.jsonPath(path)}'))";

  static String _jsonValue(String placeholder) =>
      "json_extract($placeholder, '${QueryGrammar.jsonPath(const [])}')";

  /// Laravel's `compileJsonUpdateColumn`.
  @override
  String jsonUpdate(
    String column,
    List<(List<String>, Object?)> values,
    Compilation c,
  ) {
    final pairs = values.map((v) {
      final value = switch (v.$2) {
        final bool flag => '$flag',
        // MariaDB has no `cast(? as json)`; both read this as JSON.
        final List<Object?> list => _jsonValue(c.bind(jsonEncode(list))),
        final Map<Object?, Object?> map => _jsonValue(c.bind(jsonEncode(map))),
        final other => c.bind(other),
      };
      return "'${QueryGrammar.jsonPath(v.$1)}', $value";
    });
    // JSON_SET on NULL is NULL, which would lose the write.
    return "json_set(coalesce($column, '{}'), ${pairs.join(', ')})";
  }

  @override
  final SqlDialect dialect;

  @override
  String parameter(int index) => '?';

  @override
  String get quoteOpen => '`';

  @override
  String get quoteClose => '`';

  @override
  bool get supportsReturning => false;

  @override
  String insertKeyword(bool ignore) => ignore ? 'INSERT IGNORE' : 'INSERT';

  @override
  String lockClause(LockMode mode) => switch (mode) {
    .none => '',
    .forUpdate => ' FOR UPDATE',
    .shared => ' LOCK IN SHARE MODE',
  };

  @override
  String compileLimitOffset(int? limit, int? offset, Compilation c) {
    if (limit == null && offset != null) {
      return ' LIMIT 18446744073709551615 OFFSET ${c.bind(offset)}';
    }
    return super.compileLimitOffset(limit, offset, c);
  }

  @override
  String datePart(String part, String column) => switch (part) {
    'date' => 'DATE($column)',
    'time' => 'TIME($column)',
    _ => '${part.toUpperCase()}($column)',
  };

  @override
  String jsonWhere(
    String column,
    String kind,
    String operator,
    Object? value,
    bool not,
    Compilation c,
  ) {
    // A path is an argument here: `json_unquote` would give text, not JSON.
    final (target, path) = column.contains('->')
        ? _jsonParts(column)
        : (wrap(column), const <String>[]);
    final at = path.isEmpty ? '' : ", '${QueryGrammar.jsonPath(path)}'";
    if (kind == 'length') {
      return 'JSON_LENGTH($target$at) $operator ${c.bind(value)}';
    }
    // `prepareBindingForJsonContains`: a JSON document, not a value.
    final candidate = c.bind(jsonEncode(value));
    return '${not ? 'NOT ' : ''}JSON_CONTAINS($target, $candidate$at)';
  }

  @override
  String excludedValue(String column) => 'VALUES(${wrap(column)})';

  @override
  CompiledQuery compileUpsert(
    String table,
    List<Map<String, Object?>> rows,
    List<String> uniqueBy,
    List<String> update,
  ) {
    final base = compileInsert(table, rows);
    if (update.isEmpty) {
      final key = wrap(uniqueBy.first);
      return CompiledQuery(
        '${base.sql} ON DUPLICATE KEY UPDATE $key = $key',
        base.bindings,
      );
    }
    final sets = update
        .map((col) => '${wrap(col)} = ${excludedValue(col)}')
        .join(', ');
    return CompiledQuery(
      '${base.sql} ON DUPLICATE KEY UPDATE $sets',
      base.bindings,
    );
  }

  @override
  CompiledQuery compileTruncate(String table) =>
      CompiledQuery('TRUNCATE TABLE ${wrap(table)}', const <Object?>[]);
}
