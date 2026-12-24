import 'dart:convert';

import 'package:meta/meta.dart';

import '../query_executor.dart';
import '../sql_bindings.dart';
import 'group_limit.dart';
import 'query_ast.dart';
import 'sql_tokens.dart';
import 'write_texts.dart';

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
  ///
  /// Where placeholders are numbered (PostgreSQL), its `?` are written
  /// `$n`, except in strings, quoted names and comments, and `??` is written
  /// as the operator `?`, as [SqlBindings.expand] reads them.
  String raw(RawExpression expression) {
    final RawExpression(:sql, bindings: values) = expression;
    if (grammar.parameter(1) != '?') {
      return _numbered(sql, values);
    }
    // Sent as it is: the server finds its own `?`.
    if (values.isEmpty) {
      return sql;
    }
    final (count, inText) = SqlBindings.countPositional(
      sql,
      mysql: grammar.dialect.isMySqlFamily,
    );
    _checkCount(sql, count, values, inText: inText);
    bindings.addAll(values.take(count));
    return sql;
  }

  static void _checkCount(
    String sql,
    int count,
    List<Object?> values, {
    required bool inText,
  }) {
    if (inText && count < values.length) {
      throw ArgumentError.value(
        sql,
        'sql',
        'It has $count placeholder(s) for ${values.length} binding(s): a ? '
            'inside a string or a comment is text',
      );
    }
  }

  String _numbered(String sql, List<Object?> values) {
    if (!sql.contains('?')) {
      return sql;
    }
    final buffer = StringBuffer();
    var index = 0;
    var inText = false;
    for (var i = 0; i < sql.length; i++) {
      final end = SqlBindings.skipText(sql, i);
      if (end > i) {
        final text = sql.substring(i, end);
        inText = inText || text.contains('?');
        buffer.write(text);
        i = end - 1;
      } else if (sql[i] != '?') {
        buffer.write(sql[i]);
      } else if (sql.startsWith('?', i + 1)) {
        buffer.write('?');
        i++;
      } else {
        buffer.write(index < values.length ? bind(values[index++]) : '?');
      }
    }
    _checkCount(sql, index, values, inText: inText);
    return '$buffer';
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
    final known = _wrapped[quoteOpen] ??= {};
    final before = known[text];
    if (before != null) {
      return before;
    }
    final wrapped = _wrapText(text);
    // A JSON selector is not only quoted: two dialects with the same quotes
    // write it differently.
    if (!text.contains('->')) {
      if (known.length >= _keptNames) {
        known.clear();
      }
      known[text] = wrapped;
    }
    return wrapped;
  }

  /// The names quoted before, by the quote: an application has few, and asks
  /// for them with every query. One that is refused is never in here.
  static final Map<String, Map<String, String>> _wrapped = {};

  /// The names kept, for an application that makes them up.
  static const int _keptNames = 1000;

  String _wrapText(String text) {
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
    return group == null
        ? _plainSelect(query, c)
        : _groupLimited(query, group, c);
  }

  /// The `SELECT` of [query]; without its orders, limit and offset unless
  /// [ordered], and with the columns [extra] gives after the selected ones.
  String _plainSelect(
    QueryAst query,
    Compilation c, {
    bool ordered = true,
    String Function()? extra,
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
    if (extra != null) {
      buffer.write(', ${extra()}');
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

  /// [query] with the bounds of [group] for each parent: its rows, as
  /// written, numbered per parent by the names they have, those of each
  /// parent numbered past the group's offset and up to its offset + limit
  /// kept, in the order of their number (Laravel's `compileGroupLimit`).
  /// The query's own limit and offset are the group's (`getPerParent`
  /// moves them there), so it has none of its own left.
  ///
  /// Numbered over the rows rather than beside the selection: a window
  /// cannot read the select list's aliases, and writing an alias's
  /// expression again would evaluate it again (`random()`), nest a window
  /// function, or bind a parameter a grouped query does not recognise as
  /// the one it groups by. A `DISTINCT` query is made distinct first: a
  /// row number would make every row distinct.
  String _groupLimited(QueryAst query, GroupLimit group, Compilation c) {
    final projection = Projection(query.columns, group.table, dialect: dialect);
    for (final name in projection.outputs) {
      if (name.startsWith(GroupLimit.reservedPrefix)) {
        throw UnsupportedError(
          'An eager-load constraint with a limit or offset cannot select '
          '[$name]: names starting with ${GroupLimit.reservedPrefix} are '
          'reserved for the columns it adds.',
        );
      }
    }
    // Orders the rows do not hold, selected under a reserved name.
    final hidden = <Object>[];
    String hide(Object expression, String what) {
      if (query.distinct) {
        throw UnsupportedError(
          'A DISTINCT eager-load constraint with a limit or offset orders by '
          'what it selects, made distinct first; it does not select $what.',
        );
      }
      hidden.add(expression);
      return GroupLimit.orderColumn(hidden.length - 1);
    }

    final orders = <String>[];
    for (final order in query.orders) {
      if (order.raw case final raw?) {
        for (final (expression, direction) in _rawOrders(raw)) {
          final sql = projection.folded(expression.sql.trim());
          // A name of the rows on its own: ranked by it, as the database
          // reads an output name in an `ORDER BY`.
          final name =
              projection.outputOf(sql) ??
              hide(
                _withoutAliases(expression, sql, projection, raw.sql),
                'the raw order (${raw.sql})',
              );
          orders.add('${_numbered(name)} $direction');
        }
        continue;
      }
      final column = order.column;
      final name = switch (column) {
        final String name =>
          projection.outputOf(name) ??
              hide(
                _bareName.hasMatch(name) ? '${group.table}.$name' : name,
                '[$name]',
              ),
        _ => hide(column, '[$column]'),
      };
      orders.add('${_numbered(name)} ${order.direction}');
    }
    if (query.groups.isEmpty) {
      final key =
          projection.outputOf(group.key) ??
          (query.distinct ? null : hide(group.key, '[${group.key}]'));
      if (key != null) {
        orders.add('${_numbered(key)} ${_tieDirection(query.orders)}');
      }
    }
    final rows = _plainSelect(
      query,
      c,
      ordered: false,
      extra: hidden.isEmpty
          ? null
          : () => [
              for (final (i, expression) in hidden.indexed)
                '${expression is RawExpression ? c.raw(expression) : wrap(expression)} '
                    'AS ${_quote(GroupLimit.orderColumn(i))}',
            ].join(', '),
    );
    final source = _quote(GroupLimit.sourceAlias);
    final row = _quote(GroupLimit.rowNumberColumn);
    final order = orders.isEmpty ? '' : ' ORDER BY ${orders.join(', ')}';
    final numbered =
        'SELECT $source.*, ROW_NUMBER() OVER (PARTITION BY '
        '${_numbered(group.partition)}$order) AS $row FROM '
        '($rows$_computedOnce) AS $source';
    final GroupLimit(:limit, :offset) = group;
    final bounds = [
      if (offset != null) '$row > ${c.bind(offset)}',
      if (limit != null) '$row <= ${c.bind((offset ?? 0) + limit)}',
    ];
    return 'SELECT * FROM ($numbered) AS ${_quote(GroupLimit.tableAlias)} '
        'WHERE ${bounds.join(' AND ')} ORDER BY $row';
  }

  /// Ends the rows a group limit numbers so the database computes them
  /// once: merged into the numbering query, an alias's expression would be
  /// evaluated again where it is read (SQLite does, with `random()`). A
  /// derived table with an offset (MySQL: a limit) is not merged.
  String get _computedOnce => switch (dialect) {
    .sqlite => ' LIMIT -1 OFFSET 0',
    .postgres => ' OFFSET 0',
    .mysql || .mariadb => ' LIMIT 18446744073709551615',
  };

  /// [expression], a part of the raw order [sql] ([folded] as the database
  /// reads it), when it uses no alias of [projection]: it is selected
  /// beside the aliases, which the select list cannot read (PostgreSQL and
  /// MySQL refuse it).
  static RawExpression _withoutAliases(
    RawExpression expression,
    String folded,
    Projection projection,
    String sql,
  ) {
    for (final name in Projection.namesIn(folded)) {
      if (projection.aliases.contains(name)) {
        throw UnsupportedError(
          'An eager-load constraint with a limit or offset cannot order by '
          'the raw expression ($sql), which uses the alias [$name] of its '
          'selection: order by the alias on its own, or repeat what it '
          'selects.',
        );
      }
    }
    return expression;
  }

  /// The column [name] of the rows a group limit numbers.
  String _numbered(String name) => wrap('${GroupLimit.sourceAlias}.$name');

  static final RegExp _bareName = RegExp(r'^\w+$');

  static final RegExp _rawDirection = RegExp(
    r'^(.*?)(?:\s+(asc|desc))?(?:\s+nulls\s+(first|last))?\s*$',
    caseSensitive: false,
    dotAll: true,
  );

  /// The expressions of a raw order, each with its direction (ascending
  /// when it has none) and its share of the bindings.
  List<(RawExpression, String)> _rawOrders(RawExpression raw) {
    final numbered = parameter(1) != '?';
    final orders = <(RawExpression, String)>[];
    var bound = 0;
    for (final part in Projection.parts(raw.sql)) {
      final match = _rawDirection.firstMatch(part.trim())!;
      final sql = match[1]!;
      final count = numbered
          ? SqlBindings.countNumbered(sql)
          : SqlBindings.countPositional(sql, mysql: dialect.isMySqlFamily).$1;
      final end = bound + count > raw.bindings.length
          ? raw.bindings.length
          : bound + count;
      final nulls = match[3];
      orders.add((
        RawExpression(sql, raw.bindings.sublist(bound, end)),
        '${(match[2] ?? 'ASC').toUpperCase()}'
            '${nulls == null ? '' : ' NULLS ${nulls.toUpperCase()}'}',
      ));
      bound = end;
    }
    return orders;
  }

  /// The direction of the tiebreak on [GroupLimit.key]: the last order's,
  /// ascending after a raw one or without any.
  static String _tieDirection(List<OrderClause> orders) {
    final last = orders.lastOrNull;
    return last == null || last.raw != null ? 'ASC' : last.direction;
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
          '${switch (value) {
            final RawExpression raw => c.raw(raw),
            final QueryAst query => _subSelect(query, false, c),
            _ => c.bind(_operand(column, value)),
          }}'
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
    if (_texts case final texts?
        when !ignore && rows.length == 1 && WriteTexts.haveNoSql(rows.first)) {
      final sql = texts.insert(
        table,
        rows.first,
        null,
        () => _compileInsert(table, rows, ignore: false).sql,
      );
      if (sql != null) {
        return CompiledQuery(sql, [...rows.first.values]);
      }
    }
    return _compileInsert(table, rows, ignore: ignore);
  }

  CompiledQuery _compileInsert(
    String table,
    List<Map<String, Object?>> rows, {
    required bool ignore,
  }) {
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
    if (_texts case final texts?
        when supportsReturning && WriteTexts.haveNoSql(row)) {
      final sql = texts.insert(
        table,
        row,
        idColumn,
        () => _returning(
          _compileInsert(table, [row], ignore: false),
          table,
          idColumn,
        ).sql,
      );
      if (sql != null) {
        return CompiledQuery(sql, [...row.values]);
      }
    }
    final base = compileInsert(table, [row]);
    return supportsReturning ? _returning(base, table, idColumn) : base;
  }

  CompiledQuery _returning(CompiledQuery insert, String table, String column) =>
      CompiledQuery('${insert.sql} RETURNING ${wrap(column)}', insert.bindings);

  /// The texts this grammar keeps ([WriteTexts]). Only the framework's own
  /// have any: another may write the same dialect in its own way.
  WriteTexts? get _texts => null;

  /// The insert-or-update of rows on conflict of the unique columns.
  CompiledQuery compileUpsert(
    String table,
    List<Map<String, Object?>> rows,
    List<String> uniqueBy,
    List<String> update,
  );

  /// The `UPDATE` of [query]'s rows with [values]: the rows the query
  /// describes, as [compileDelete].
  ///
  /// Over a join only the columns of the query's own table are written
  /// (MySQL could write another's): a bare name is one of its, and one of
  /// another table is an [UnsupportedError].
  CompiledQuery compileUpdate(QueryAst query, Map<String, Object?> values) =>
      compileUpdateOf(null, query, values);

  /// [compileUpdate] of the rows [locked], what the statement of
  /// [compileWriteLock] returned, whatever [query] would pick by now; of
  /// [query]'s when null.
  @internal
  CompiledQuery compileUpdateOf(
    List<Object?>? locked,
    QueryAst query,
    Map<String, Object?> values,
  ) {
    final texts = _texts;
    final key = texts == null || locked != null ? null : KeyCondition.of(query);
    final sql = key == null || values.isEmpty || !WriteTexts.haveNoSql(values)
        ? null
        : texts!.update(
            query.table,
            values,
            key,
            () => _compileUpdateOf(null, query, values).sql,
          );
    return sql == null
        ? _compileUpdateOf(locked, query, values)
        : CompiledQuery(sql, [...values.values, key!.value]);
  }

  CompiledQuery _compileUpdateOf(
    List<Object?>? locked,
    QueryAst query,
    Map<String, Object?> values,
  ) {
    _refuseUnwritable(query);
    final c = Compilation(this);
    final table = _writeTable(query, c);
    final json = <String, List<(List<String>, Object?)>>{};
    final sets = <String>[];
    for (final MapEntry(key: name, :value) in values.entries) {
      final key = query.joins.isEmpty ? name : _ownColumn(query, name);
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
    return CompiledQuery(
      'UPDATE $table SET ${sets.join(', ')}'
      '${_writeWhere(query, c, 'NO KEY UPDATE', locked)}',
      c.bindings,
    );
  }

  /// [name], a column (or a JSON path) that an update of [query] over a join
  /// writes: with its table on MySQL, where a bare one may be ambiguous,
  /// and without it on the others, which take none.
  String _ownColumn(QueryAst query, String name) {
    final arrow = name.indexOf('->');
    final column = arrow < 0 ? name : name.substring(0, arrow);
    final dot = column.lastIndexOf('.');
    final table = query.tableName;
    if (dot >= 0 && column.substring(0, dot).trim() != table) {
      throw UnsupportedError(
        'An update over a join writes the columns of its own table ($table), '
        'not [$name], and nothing was written.',
      );
    }
    final bare = name.substring(dot + 1);
    return dialect.isMySqlFamily ? '$table.$bare' : bare;
  }

  /// The `DELETE` of [query]'s rows: those of its own table that a select
  /// with its wheres, joins, limit and offset returns. What it holds that
  /// changes these rows and that the statement cannot say is an
  /// [UnsupportedError].
  CompiledQuery compileDelete(QueryAst query) => compileDeleteOf(null, query);

  /// [compileDelete] of the rows [locked], as [compileUpdateOf].
  @internal
  CompiledQuery compileDeleteOf(List<Object?>? locked, QueryAst query) {
    final texts = _texts;
    final key = texts == null || locked != null ? null : KeyCondition.of(query);
    if (key == null) {
      return _compileDeleteOf(locked, query);
    }
    return CompiledQuery(
      texts!.delete(query.table, key, () => _compileDeleteOf(null, query).sql),
      [key.value],
    );
  }

  CompiledQuery _compileDeleteOf(List<Object?>? locked, QueryAst query) {
    _refuseUnwritable(query);
    final c = Compilation(this);
    final own = dialect.isMySqlFamily && query.joins.isNotEmpty
        ? '${wrap(query.tableName)} '
        : '';
    return CompiledQuery(
      'DELETE ${own}FROM ${_writeTable(query, c)}'
      '${_writeWhere(query, c, 'UPDATE', locked)}',
      c.bindings,
    );
  }

  /// On PostgreSQL the statement to run before an update (a [delete] when
  /// so) of a [query] with a join, a limit or an offset, in the same
  /// transaction: it locks the rows and returns their addresses in one row,
  /// an array for each column of [_address]. Null where the write needs none.
  ///
  /// The write finds a row by its `ctid`, which changes with each version.
  /// Alone, it would pass over a row that another transaction changed while
  /// it waited: `where('id', 1).limit(1).increment('n')`, run twice at once,
  /// would count once. A statement after the wait sees the new version, and
  /// the lock keeps its address until the transaction ends.
  @internal
  CompiledQuery? compileWriteLock(QueryAst query, {required bool delete}) {
    if (dialect != SqlDialect.postgres || !_narrowed(query)) {
      return null;
    }
    _refuseUnwritable(query);
    final c = Compilation(this);
    final (rows, names) = _picked(
      query,
      c,
      delete ? 'UPDATE' : 'NO KEY UPDATE',
    );
    final arrays = [
      for (final name in names)
        "coalesce(array_agg($name)::text, '{}') AS $name",
    ];
    return CompiledQuery(
      'WITH $rows SELECT ${arrays.join(', ')} FROM $_pickedName',
      c.bindings,
    );
  }

  /// Throws for what [query] holds that an update or a delete would drop
  /// although it changes which rows are meant. An order without a limit,
  /// the selected columns, a `DISTINCT` of every row and the lock of the
  /// rows written (which the write takes itself) do not.
  void _refuseUnwritable(QueryAst query) {
    final bounded = query.limit != null || query.offset != null;
    final joined = query.joins.isNotEmpty;
    final byAlias = bounded && _ordersByAlias(query);
    final what = query.fromSubQuery != null
        ? 'fromSub()'
        : query.groups.isNotEmpty
        ? 'groupBy()'
        : query.havings.isNotEmpty
        ? 'having()'
        : query.unions.isNotEmpty
        ? 'union()'
        : query.distinct && bounded
        ? 'distinct() with a limit or offset'
        : query.lock != LockMode.none && joined
        ? 'a row lock with a join'
        : dialect == SqlDialect.postgres &&
              query.joins.any((join) => join.type == JoinType.right)
        ? 'rightJoin() on PostgreSQL'
        : dialect.isMySqlFamily && query.offset != null
        ? 'offset() on MySQL and MariaDB'
        : dialect.isMySqlFamily && query.limit != null && joined
        ? 'limit() with a join on MySQL and MariaDB'
        : dialect.isMySqlFamily && byAlias
        ? 'an order by a selected alias on MySQL and MariaDB'
        : byAlias && query.columns.any(_isAggregate)
        ? 'an order by a selected alias beside an aggregate'
        : bounded && query.orders.any(_isOrdinal)
        ? 'an order by the number of a selected column'
        : null;
    if (what != null) {
      throw UnsupportedError(
        'An update or delete cannot honour $what, and nothing was written. '
        "Read the keys of the rows first (pluck('id')) and write those "
        "(whereIn('id', keys)).",
      );
    }
  }

  static final RegExp _aggregate = RegExp(
    r'\b(avg|count|max|min|sum|total|\w+_agg|\w*group_\w+)\s*\(',
    caseSensitive: false,
  );

  static final RegExp _subquery = RegExp(r'\bselect\b', caseSensitive: false);

  /// Whether [column] may make one row of all, which has no address; an
  /// aggregate in a subquery does not.
  static bool _isAggregate(Object column) =>
      column is RawExpression &&
      _aggregate.hasMatch(column.sql) &&
      !_subquery.hasMatch(column.sql);

  // A number alone is a position with a sign or in parentheses too, also
  // written as `0x1`.
  static final RegExp _ordinal = RegExp(
    r'^[\s(+-]*(?:0x[0-9a-f_]+|[\d_]+)[\s)]*(?:(?<![\w.])\w.*)?$',
    caseSensitive: false,
    dotAll: true,
  );

  /// [sql] with a blank for each comment.
  static String _withoutComments(String sql) {
    if (!sql.contains('--') && !sql.contains('/*')) {
      return sql;
    }
    final out = StringBuffer();
    for (var i = 0; i < sql.length;) {
      final end = SqlBindings.skipText(sql, i);
      final comment = end > i && (sql[i] == '-' || sql[i] == '/');
      final next = end > i ? end : i + 1;
      out.write(comment ? ' ' : sql.substring(i, next));
      i = next;
    }
    return '$out';
  }

  /// Whether [order] is by a position in the select list (`1 desc`), which
  /// a write does not have.
  static bool _isOrdinal(OrderClause order) => switch (order) {
    OrderClause(:final raw?) => Projection.parts(
      _withoutComments(raw.sql),
    ).any(_ordinal.hasMatch),
    OrderClause(column: RawExpression(:final sql)) => _ordinal.hasMatch(
      _withoutComments(sql),
    ),
    _ => false,
  };

  /// Whether an update or a delete of [query] needs more than its wheres.
  static bool _narrowed(QueryAst query) =>
      query.joins.isNotEmpty || query.limit != null || query.offset != null;

  /// The table an update or a delete of [query] writes; on MySQL with its
  /// joins (Laravel's `compileUpdateWithJoins`, `compileDeleteWithJoins`).
  String _writeTable(QueryAst query, Compilation c) {
    if (!_narrowed(query)) {
      return wrap(query.table);
    }
    final joins = dialect.isMySqlFamily
        ? query.joins.map((join) => _join(join, c)).join()
        : '';
    return '${_from(query, c)}$joins';
  }

  /// What follows the table, or the values, of an update or a delete, which
  /// takes the row lock [lock] on PostgreSQL, or writes the [locked] rows.
  String _writeWhere(
    QueryAst query,
    Compilation c,
    String lock,
    List<Object?>? locked,
  ) {
    if (_narrowed(query) && !dialect.isMySqlFamily) {
      final address = _address(query).map(wrap).join(', ');
      if (locked case [final tables, final rows]) {
        return ' WHERE ($address) IN (SELECT * FROM unnest('
            '${c.bind(tables)}::text::oid[], ${c.bind(rows)}::text::tid[]))';
      }
      final (rows, names) = _picked(query, c, lock);
      return ' WHERE ($address) IN (WITH $rows SELECT ${names.join(', ')} '
          'FROM $_pickedName)';
    }
    final where = _wheres(query.wheres, c);
    final order = query.limit == null || query.orders.isEmpty
        ? ''
        : ' ORDER BY ${query.orders.map((o) => _order(o, c)).join(', ')}';
    return '${where.isEmpty ? '' : ' WHERE $where'}$order'
        '${compileLimitOffset(query.limit, null, c)}';
  }

  /// Whether an order of [query] reads an alias it selects (a `withCount`
  /// column), in any letter case.
  static bool _ordersByAlias(QueryAst query) {
    final aliases = {
      for (final name in Projection(query.columns, query.tableName).aliases)
        name.toLowerCase(),
    };
    return query.orders.any((order) {
      final sql = switch (order) {
        OrderClause(:final raw?) => raw.sql,
        OrderClause(column: RawExpression(:final sql)) => sql,
        _ => '${order.column}',
      };
      return Projection.namesIn(sql.toLowerCase()).any(aliases.contains);
    });
  }

  /// Where a row of [query]'s table is, which tells it from every other,
  /// as Laravel's `rowid` and `ctid`. On SQLite [QueryAst.rowAddress], as a
  /// table may have a column named `rowid`; on PostgreSQL the `tableoid` too, as the
  /// partitions of a table repeat each other's `ctid`.
  List<String> _address(QueryAst query) => [
    for (final column
        in dialect == SqlDialect.sqlite
            ? [query.rowAddress]
            : ['tableoid', 'ctid'])
      '${query.tableName}.$column',
  ];

  /// On SQLite the query for the columns that hide the address of a row of
  /// [query]'s table, when a write of [query] needs it: a column has the
  /// name before the address does. Null for any other write.
  @internal
  CompiledQuery? compileAddressColumns(QueryAst query) {
    if (dialect != SqlDialect.sqlite || !_narrowed(query)) {
      return null;
    }
    final names = query.table
        .split(RegExp(r'\s+as\s+', caseSensitive: false))
        .first
        .trim()
        .split('.');
    return CompiledQuery(
      'SELECT lower(name) AS name FROM pragma_table_xinfo(?'
      "${names.length > 1 ? ', ?' : ''}) "
      "WHERE lower(name) IN ('_rowid_', 'rowid', 'oid')",
      [names.last, if (names.length > 1) names.first],
    );
  }

  /// The name of the rows of [_picked].
  String get _pickedName => _quote('${GroupLimit.reservedPrefix}picked');

  /// The addresses of the rows [query] selects, as an entry of a `WITH` and
  /// the names of its columns, on SQLite and PostgreSQL: they have no join,
  /// order or limit in a write. PostgreSQL locks the rows ([lock]) as it
  /// picks them: one that another transaction changes meanwhile is looked
  /// at again, and the next is taken when it no longer matches. Without the
  /// lock two workers would pick the same rows.
  ///
  /// A `WITH` is computed once: from a plain subquery the rows of a random
  /// order or of a locking select could be picked again for each row of the
  /// table, more than the limit in all.
  (String, List<String>) _picked(QueryAst query, Compilation c, String lock) {
    final sqlite = dialect == SqlDialect.sqlite;
    final address = _address(query);
    final names = [
      for (var i = 0; i < address.length; i++)
        '${GroupLimit.reservedPrefix}row_$i',
    ];
    final pick = query.clone()
      ..distinct = false
      ..lock = LockMode.none;
    if (query.limit == null && query.offset == null) {
      pick.orders.clear();
    } else if (sqlite) {
      // SQLite takes no offset without a limit.
      pick.limit ??= -1;
    }
    final ordersByAlias = _ordersByAlias(pick);
    pick.columns
      ..clear()
      ..addAll([
        for (final (i, column) in address.indexed) '$column as ${names[i]}',
        if (ordersByAlias) ...query.columns,
      ]);
    final locked = sqlite
        ? ''
        : ' FOR $lock OF ${_quote(query.tableName.split('.').last)}';
    return (
      '$_pickedName AS (${_select(pick, c)}$locked)',
      [...names.map(_quote)],
    );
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

  @override
  WriteTexts? get _texts => WriteTexts.of(dialect);

  /// With the table before the column: SQLite reads a quoted name alone that
  /// is no column as a string, and would give back the name. Not its alias,
  /// which SQLite does not know there.
  @override
  CompiledQuery _returning(CompiledQuery insert, String table, String column) =>
      column.contains('.')
      ? super._returning(insert, table, column)
      : CompiledQuery(
          '${insert.sql} RETURNING '
          '${wrap(QueryAst.withoutAlias(table).split('.').last)}.'
          '${wrap(column)}',
          insert.bindings,
        );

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
    // With its path, not through `json_extract`, which gives a string as
    // bare text that is no JSON.
    final (target, path) = column.contains('->')
        ? _jsonParts(column)
        : (wrap(column), const <String>[]);
    final json = path.isEmpty
        ? target
        : "$target, '${QueryGrammar.jsonPath(path)}'";
    final candidate = value is Map || value is List
        ? jsonDecode(jsonEncode(value))
        : value;
    // NULL where there is nothing to look in, as PostgreSQL and MySQL
    // answer: neither the condition nor its negation holds then.
    return '${not ? 'NOT ' : ''}CASE WHEN ${wrap(column)} IS NOT NULL '
        'THEN ${_contains(json, 'json_type($json)', candidate, 0, c)} END';
  }

  /// Whether the JSON at [json] (a value, or a document and a path) of the
  /// JSON type [type] holds [candidate], as PostgreSQL's `@>` reads it: a
  /// value among its elements, every element of a list, every key of a map
  /// with what it holds. [depth] names the `json_each` of each level.
  String _contains(
    String json,
    String type,
    Object? candidate,
    int depth,
    Compilation c,
  ) {
    final each = '"__daravel_json_$depth"';
    String any(String condition) =>
        'EXISTS (SELECT 1 FROM json_each($json) AS $each WHERE $condition)';
    String matches(Object? value) => switch (value) {
      null => "$each.type = 'null'",
      Map() ||
      List() => _contains('$each.value', '$each.type', value, depth + 1, c),
      // By type too: `json_each` gives true as 1, and a list as its text.
      final bool flag => "$each.type = '$flag'",
      num() =>
        "$each.value = ${c.bind(value)} AND $each.type IN ('integer', 'real')",
      String() => "$each.value = ${c.bind(value)} AND $each.type = 'text'",
      _ => '$each.value = ${c.bind(value)}',
    };
    // A CASE, so that text which is no JSON of its own is never read as it.
    String all(String expected, List<String> conditions) => conditions.isEmpty
        ? "$type = '$expected'"
        : "CASE WHEN $type = '$expected' "
              'THEN ${conditions.join(' AND ')} ELSE 0 END';
    return switch (candidate) {
      final Map<Object?, Object?> map => all('object', [
        for (final MapEntry(:key, :value) in map.entries)
          any('$each.key = ${c.bind('$key')} AND ${matches(value)}'),
      ]),
      final List<Object?> list => all('array', [
        for (final value in list) any(matches(value)),
      ]),
      // `json_each` lists the values of an object too, which holds none.
      _ => "$type <> 'object' AND ${any(matches(candidate))}",
    };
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

  @override
  WriteTexts? get _texts => WriteTexts.of(dialect);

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
      // Quoted: a bare `null` in an array literal is NULL.
      final keys = _keys(path).map((key) => '"$key"').join(',');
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
  String parameter(int index) =>
      index <= _first.length ? _first[index - 1] : '\$$index';

  /// The placeholders of nearly every statement, a page of 50 included.
  static final List<String> _first = List.unmodifiable([
    for (var i = 1; i <= 100; i++) '\$$i',
  ]);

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

  @override
  WriteTexts? get _texts =>
      // It can be made with the name of a dialect it does not write.
      dialect.isMySqlFamily ? WriteTexts.of(dialect) : null;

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
