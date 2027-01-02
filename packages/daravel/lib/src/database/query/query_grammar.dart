import 'dart:convert';

import 'package:meta/meta.dart';

import '../query_executor.dart';
import '../sql_bindings.dart';
import 'group_limit.dart';
import 'query_ast.dart';
import 'select_texts.dart';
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

  /// The statement so far, in order: a [String] as it is written, or an [int]
  /// for a list of placeholders ([_bindAll]). The text is made of these and
  /// of nothing else, which is what lets [SelectTexts] find it by them.
  ///
  /// Of one length, with [_count] used: enough for nearly every statement,
  /// and short enough for the fast allocation of the VM.
  List<Object?> _pieces = List.filled(24, null);
  int _count = 0;

  /// Whether the text may be asked for again: not with SQL of the
  /// application that [raw] inlines, which may be another each time.
  ///
  /// It only leaves room for others: a text is right with it or without. So
  /// a [RawExpression] that [QueryGrammar.wrap] writes may be kept, as a
  /// piece like any other; only a [JoinCondition] made by hand, not by the
  /// builder, has one there, as its second side.
  bool _again = true;

  void _write(String text) => _add(text);

  void _add(Object piece) {
    if (_count == _pieces.length) {
      _pieces = List.filled(_count * 4, null)..setRange(0, _count, _pieces);
    }
    _pieces[_count++] = piece;
  }

  /// Writes the placeholders of [values] with `, ` between them. As one
  /// piece where they are `?` or `$n`: how many there are, and above it the
  /// number of the first, or 0 when they have none; not with a
  /// [RawExpression] among them.
  void _bindAll(List<Object?> values) {
    if (!grammar._keepsSelects || values.any(_isSql)) {
      for (var i = 0; i < values.length; i++) {
        if (i > 0) {
          _write(', ');
        }
        _write(grammar._value(values[i], this));
      }
      return;
    }
    final first = bindings.length + 1;
    final numbered = grammar.parameter(first) != '?';
    _add((numbered ? first * _listBound : 0) + values.length);
    bindings.addAll(values);
  }

  static bool _isSql(Object? value) => value is RawExpression;

  /// More values than a list can have.
  static const int _listBound = 0x100000000;

  /// What [write] writes, as a text of its own that is no piece of this.
  String _taken(void Function() write) {
    final from = _count;
    write();
    final text = _render(_pieces, from, _count);
    _count = from;
    return text;
  }

  /// The whole statement.
  CompiledQuery _finish() => CompiledQuery(
    _again && grammar._keepsSelects
        ? SelectTexts.of(_pieces, _count, _render)
        : _render(_pieces, 0, _count),
    bindings,
  );

  /// The text of [pieces] from [start] to [end]. Static, as nothing else may
  /// have a say in it: a text is kept for its pieces, whichever grammar
  /// wrote them.
  static String _render(List<Object?> pieces, int start, int end) {
    final buffer = StringBuffer();
    for (var at = start; at < end; at++) {
      final piece = pieces[at];
      if (piece is int) {
        final first = piece ~/ _listBound;
        final count = piece % _listBound;
        for (var i = 0; i < count; i++) {
          if (i > 0) {
            buffer.write(', ');
          }
          buffer.write(
            first == 0 ? '?' : PostgresQueryGrammar._placeholder(first + i),
          );
        }
      } else {
        buffer.write(piece);
      }
    }
    return '$buffer';
  }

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
    _again = false;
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
    final known = _names;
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

  /// Those with the quotes of this grammar.
  Map<String, String> get _names => _wrapped[quoteOpen] ??= {};

  static final Map<String, String> _quotedNames = _wrapped['"'] ??= {};
  static final Map<String, String> _backtickedNames = _wrapped['`'] ??= {};

  /// The names kept, for an application that makes them up.
  static const int _keptNames = 1000;

  String _wrapText(String text) {
    // A bare name needs neither alias parsing nor a split and join.
    if (text == '*') {
      return text;
    }
    if (isIdentifier(text)) {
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

  /// The paths above those of [values], the shorter first, by the value they
  /// are made before: PostgreSQL and MySQL write nothing below an object that
  /// is not there, and say nothing of it. None from an item of a list on,
  /// which is found by its number and not made.
  ///
  /// All are made before the first value, but those that lie in a value
  /// written earlier: they can be made after that alone, which replaces what
  /// the column holds there. Each is made once, and again only after a value
  /// that replaces it.
  static List<List<List<String>>> _jsonParents(
    List<(List<String>, Object?)> values,
  ) {
    final parents = [for (final _ in values) <List<String>>[]];
    final there = <String>{};
    for (final (index, (path, _)) in values.indexed) {
      for (final parent in _parentsOf(path)) {
        if (there.add(parent.join('->'))) {
          parents[_within(parent, values.take(index)) ? index : 0].add(parent);
        }
      }
      final written = path.join('->');
      there
        ..removeWhere((other) => other.startsWith('$written->'))
        ..add(written);
    }
    return parents;
  }

  static Iterable<List<String>> _parentsOf(List<String> path) sync* {
    for (var i = 1; i < path.length; i++) {
      if (path[i - 1].contains('[') ||
          path[i].startsWith('[') ||
          int.tryParse(path[i]) != null) {
        return;
      }
      yield path.sublist(0, i);
    }
  }

  /// Whether [path] is below that of one of [written].
  static bool _within(
    List<String> path,
    Iterable<(List<String>, Object?)> written,
  ) {
    for (final (above, _) in written) {
      if (above.length < path.length &&
          [for (var i = 0; i < above.length; i++) above[i] == path[i]]
              .every((same) => same)) {
        return true;
      }
    }
    return false;
  }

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

  /// The same ASCII rule for bare names, aliases and qualified parts.
  /// Only the first character excludes digits.
  @internal
  static bool isIdentifier(String text) {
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
    if (!isIdentifier(trimmed)) {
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
    _select(query, c);
    return c._finish();
  }

  /// Whether [SelectTexts] keeps the selects of this grammar. Only those of
  /// the framework's own: nobody knows what another writes, or how often.
  bool get _keepsSelects => false;

  void _select(QueryAst query, Compilation c) {
    final group = query.groupLimit;
    if (group == null) {
      _plainSelect(query, c);
    } else {
      _groupLimited(query, group, c);
    }
  }

  /// Writes [items] with `, ` between them.
  static void _list<T>(
    List<T> items,
    Compilation c,
    void Function(T item, Compilation c) write,
  ) {
    for (var i = 0; i < items.length; i++) {
      if (i > 0) {
        c._write(', ');
      }
      write(items[i], c);
    }
  }

  /// Writes [column], a name or a [RawExpression].
  void _name(Object column, Compilation c) =>
      c._write(column is RawExpression ? c.raw(column) : wrap(column));

  /// The `SELECT` of [query]; without its orders, limit and offset unless
  /// [ordered], and with the columns [extra] writes after the selected ones.
  void _plainSelect(
    QueryAst query,
    Compilation c, {
    bool ordered = true,
    void Function()? extra,
  }) {
    if (query.unions.isEmpty) {
      _rows(query, c, extra);
    } else {
      _union(query, c, extra);
    }
    if (!ordered) {
      return;
    }
    if (query.orders.isNotEmpty && query.aggregate == null) {
      c._write(' ORDER BY ');
      _list(query.orders, c, _order);
    }
    _limitOffset(query.limit, query.offset, c);
    if (query.lock != LockMode.none || !_keepsSelects) {
      c._write(lockClause(query.lock));
    }
  }

  void _union(QueryAst query, Compilation c, void Function()? extra) {
    c._again = false;
    c._write(
      wrapUnion(
        c._taken(() {
          _rows(query, c, extra);
          if (query.firstOrders.isNotEmpty) {
            c._write(' ORDER BY ');
            _list(query.firstOrders, c, _order);
          }
          _limitOffset(query.firstLimit, query.firstOffset, c);
        }),
      ),
    );
    for (final union in query.unions) {
      c._write(union.all ? ' UNION ALL ' : ' UNION ');
      c._write(wrapUnion(c._taken(() => _select(union.query, c))));
    }
  }

  /// [_plainSelect] up to its unions.
  void _rows(QueryAst query, Compilation c, void Function()? extra) {
    c._write(query.distinct ? 'SELECT DISTINCT ' : 'SELECT ');
    final aggregate = query.aggregate;
    if (aggregate != null) {
      c
        .._write(aggregate.function.toUpperCase())
        .._write(query.distinct ? '(DISTINCT ' : '(');
      _name(aggregate.column, c);
      c
        .._write(') AS ')
        .._write(wrap('aggregate'));
    } else if (query.columns.isEmpty) {
      c._write('*');
    } else {
      _list(query.columns, c, _column);
    }
    if (extra != null) {
      c._write(', ');
      extra();
    }
    c._write(' FROM ');
    _from(query, c);
    for (final join in query.joins) {
      _join(join, c);
    }
    _whereClause(query.wheres, c);
    if (query.groups.isNotEmpty) {
      c._write(' GROUP BY ');
      _list(query.groups, c, _name);
    }
    if (query.havings.isNotEmpty) {
      c._write(' HAVING ');
      _havings(query.havings, c);
    }
  }

  /// One entry of a select list.
  void _column(Object column, Compilation c) {
    if (column is SubSelect) {
      _subSelect(column.query, c, column.exists ? 'EXISTS(' : '(');
      c
        .._write(' AS ')
        .._write(_quote(column.alias));
    } else {
      _name(column, c);
    }
  }

  /// [query] in parentheses, the first of them in [open].
  void _subSelect(QueryAst query, Compilation c, String open) {
    c._write(open);
    _select(query, c);
    c._write(')');
  }

  /// [query] with the bounds of [group] for each parent: its rows, as
  /// written, numbered per parent by the names they have, those of each
  /// parent numbered past the group's offset and up to its offset + limit
  /// kept, in the order of their number (Laravel's `compileGroupLimit`).
  /// The query's own limit and offset are the group's (`readPerParent`
  /// moves them there), so it has none of its own left.
  ///
  /// Numbered over the rows rather than beside the selection: a window
  /// cannot read the select list's aliases, and writing an alias's
  /// expression again would evaluate it again (`random()`), nest a window
  /// function, or bind a parameter a grouped query does not recognise as
  /// the one it groups by. A `DISTINCT` query is made distinct first: a
  /// row number would make every row distinct.
  void _groupLimited(QueryAst query, GroupLimit group, Compilation c) {
    c._again = false;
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
    final source = _quote(GroupLimit.sourceAlias);
    final row = _quote(GroupLimit.rowNumberColumn);
    final order = orders.isEmpty ? '' : ' ORDER BY ${orders.join(', ')}';
    c._write(
      'SELECT * FROM (SELECT $source.*, ROW_NUMBER() OVER (PARTITION BY '
      '${_numbered(group.partition)}$order) AS $row FROM (',
    );
    _plainSelect(
      query,
      c,
      ordered: false,
      extra: hidden.isEmpty
          ? null
          : () {
              for (final (i, expression) in hidden.indexed) {
                if (i > 0) {
                  c._write(', ');
                }
                _name(expression, c);
                c._write(' AS ${_quote(GroupLimit.orderColumn(i))}');
              }
            },
    );
    final GroupLimit(:limit, :offset) = group;
    final bounds = [
      if (offset != null) '$row > ${c.bind(offset)}',
      if (limit != null) '$row <= ${c.bind((offset ?? 0) + limit)}',
    ];
    c._write(
      '$_computedOnce) AS $source) AS ${_quote(GroupLimit.tableAlias)} '
      'WHERE ${bounds.join(' AND ')} ORDER BY $row',
    );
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

  void _from(QueryAst query, Compilation c) {
    final sub = query.fromSubQuery;
    if (sub != null) {
      _subSelect(sub, c, '(');
    } else {
      c._write(wrap(query.table));
    }
    final alias = query.tableAlias ?? (sub == null ? null : query.table);
    if (alias != null) {
      c
        .._write(' AS ')
        .._write(_quote(alias));
    }
  }

  void _join(JoinClause join, Compilation c) {
    c._write(switch (join.type) {
      .inner => ' INNER JOIN ',
      .left => ' LEFT JOIN ',
      .right => ' RIGHT JOIN ',
      .cross => ' CROSS JOIN ',
    });
    final sub = join.subQuery;
    if (sub != null) {
      _subSelect(sub, c, '(');
    } else {
      c._write(wrap(join.table));
    }
    final alias = join.alias ?? (sub == null ? null : join.table);
    if (alias != null) {
      c
        .._write(' AS ')
        .._write(_quote(alias));
    }
    for (var i = 0; i < join.conditions.length; i++) {
      final cond = join.conditions[i];
      c._write(i == 0 ? ' ON ' : _connector(cond.boolean));
      final operator = SqlTokens.operator(cond.operator);
      // As `where` does: `= NULL` and `<> NULL` hold for no row.
      if (cond.isValue && cond.second == null) {
        final not = switch (operator) {
          '=' || 'IS' || '<=>' => false,
          '<>' || 'IS NOT' => true,
          _ => null,
        };
        if (not != null) {
          if (cond.first case final String column) {
            nullCheck(column, c, not: not);
          } else {
            _name(cond.first, c);
            c._write(not ? ' IS NOT NULL' : ' IS NULL');
          }
          continue;
        }
      }
      _compared(cond.first, operator, c);
      _operator(operator, c);
      c._write(
        cond.isValue
            ? _value(_operand(cond.first, cond.second), c)
            : wrap(cond.second!),
      );
    }
  }

  /// Writes [column], a name or a [RawExpression], to compare it with
  /// [operator].
  void _compared(Object column, String operator, Compilation c) =>
      _name(column, c);

  /// Writes whether [column], a name or a JSON selector, is null.
  @internal
  void nullCheck(String column, Compilation c, {required bool not}) {
    c
      .._write(wrap(column))
      .._write(not ? ' IS NOT NULL' : ' IS NULL');
  }

  /// ` AND ` or ` OR `.
  static String _connector(String boolean) =>
      SqlTokens.boolean(boolean) == 'AND' ? ' AND ' : ' OR ';

  /// Writes the checked [operator] with a space on each side.
  void _operator(String operator, Compilation c) {
    if (operator == '=') {
      c._write(' = ');
    } else {
      c
        .._write(' ')
        .._write(_spelled(operator))
        .._write(' ');
    }
  }

  /// The checked [operator] as this database has it: `<=>`, equal or both
  /// null (Laravel's `whereNullSafeEquals`), is one of MySQL.
  String _spelled(String operator) =>
      operator == '<=>' ? 'IS NOT DISTINCT FROM' : operator;

  /// ` WHERE ` and [wheres]; nothing when they write nothing.
  void _whereClause(List<WhereClause> wheres, Compilation c) {
    if (wheres.isEmpty) {
      return;
    }
    c._write(' WHERE ');
    final from = c._count;
    _wheres(wheres, c);
    // `whereRaw('')` alone.
    if (c._count == from + 1 && c._pieces[from] == '') {
      c._count = from - 1;
    }
  }

  void _wheres(List<WhereClause> wheres, Compilation c) {
    for (var i = 0; i < wheres.length; i++) {
      final where = wheres[i];
      if (i > 0) {
        c._write(_connector(where.boolean));
      }
      _where(where, c);
    }
  }

  void _where(WhereClause where, Compilation c) {
    switch (where) {
      case BasicWhere(
        :final column,
        :final operator,
        :final value,
        :final escaped,
      ):
        final compared = SqlTokens.compiledOperator(operator);
        _compared(column, compared, c);
        _operator(compared, c);
        switch (value) {
          case final RawExpression raw:
            c._write(c.raw(raw));
          case final QueryAst query:
            _subSelect(query, c, '(');
          default:
            c._write(_value(_operand(column, value), c));
        }
        if (escaped) {
          c._write(" ESCAPE '${BasicWhere.likeEscape}'");
        }
      case ColumnWhere(:final first, :final operator, :final second):
        c._write(wrap(first));
        _operator(SqlTokens.operator(operator), c);
        c._write(wrap(second));
      case InWhere(:final column, :final values, :final subQuery, :final not):
        if (subQuery == null && values.isEmpty) {
          c._write(not ? '1 = 1' : '0 = 1');
          return;
        }
        c
          .._write(wrap(column))
          .._write(not ? ' NOT IN (' : ' IN (');
        if (subQuery != null) {
          _select(subQuery, c);
        } else {
          c._bindAll(values);
        }
        c._write(')');
      case NullWhere(:final column, :final not):
        nullCheck(column, c, not: not);
      case BetweenWhere(:final column, :final from, :final to, :final not):
        c
          .._write(wrap(column))
          .._write(not ? ' NOT BETWEEN ' : ' BETWEEN ')
          .._write(_value(from, c))
          .._write(' AND ')
          .._write(_value(to, c));
      case NestedWhere(:final wheres, :final not):
        c._write(not ? 'NOT (' : '(');
        _wheres(wheres, c);
        c._write(')');
      case ExistsWhere(:final subQuery, :final not):
        _subSelect(subQuery, c, not ? 'NOT EXISTS (' : 'EXISTS (');
      case RawWhere(:final sql, :final bindings):
        c._write(c.raw(RawExpression(sql, bindings)));
      case DatePartWhere(
        :final column,
        :final part,
        :final operator,
        :final value,
      ):
        c._write(datePart(part, wrap(column)));
        _operator(SqlTokens.operator(operator), c);
        c._write(_value(value, c));
      case JsonWhere(
        :final column,
        :final kind,
        :final operator,
        :final value,
        :final not,
      ):
        // On SQLite its text follows the value.
        c
          .._again = false
          .._write(
            jsonWhere(
              column,
              kind,
              _spelled(SqlTokens.operator(operator)),
              value,
              not,
              c,
            ),
          );
    }
  }

  void _havings(List<HavingClause> havings, Compilation c) {
    for (var i = 0; i < havings.length; i++) {
      final having = havings[i];
      if (i > 0) {
        c._write(_connector(having.boolean));
      }
      final raw = having.raw;
      if (raw != null) {
        c._write(c.raw(raw));
      } else {
        _name(having.column!, c);
        _operator(SqlTokens.operator(having.operator!), c);
        c._write(_value(_operand(having.column!, having.value), c));
      }
    }
  }

  void _order(OrderClause order, Compilation c) {
    final raw = order.raw;
    if (raw != null) {
      c._write(c.raw(raw));
      return;
    }
    _name(order.column, c);
    switch (order.direction) {
      case 'ASC':
        c._write(' ASC');
      case 'DESC':
        c._write(' DESC');
      case final direction:
        c._write(' $direction');
    }
  }

  /// [compileLimitOffset], in pieces where the grammar is known to write
  /// nothing else.
  void _limitOffset(int? limit, int? offset, Compilation c) {
    if (!_keepsSelects || (limit == null && offset != null)) {
      c._write(compileLimitOffset(limit, offset, c));
      return;
    }
    if (limit != null) {
      c
        .._write(' LIMIT ')
        .._write(c.bind(limit));
    }
    if (offset != null) {
      c
        .._write(' OFFSET ')
        .._write(c.bind(offset));
    }
  }

  /// `LIMIT`/`OFFSET` fragment (MySQL and SQLite need a limit when offset is
  /// given).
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
    if (_texts case final texts? when !ignore && rows.length == 1) {
      final row = rows.first;
      final columns = List.filled(row.length, '');
      if (WriteTexts.bindingsOf(row, columns) case final bindings?) {
        final sql = texts.insert(
          table,
          columns,
          null,
          () => _compileInsert(table, rows, ignore: false).sql,
        );
        if (sql != null) {
          return CompiledQuery(sql, bindings);
        }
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
    if (_texts case final texts? when supportsReturning) {
      final columns = List.filled(row.length, '');
      if (WriteTexts.bindingsOf(row, columns) case final bindings?) {
        final sql = texts.insert(
          table,
          columns,
          idColumn,
          () => _returning(
            _compileInsert(table, [row], ignore: false),
            table,
            idColumn,
          ).sql,
        );
        if (sql != null) {
          return CompiledQuery(sql, bindings);
        }
      }
    }
    if (!supportsReturning) {
      return compileInsert(table, [row]);
    }
    // One with texts was asked for its own just now. Another may write its
    // inserts in its own way.
    final insert = _texts == null
        ? compileInsert(table, [row])
        : _compileInsert(table, [row], ignore: false);
    return _returning(insert, table, idColumn);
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
    final columns = List.filled(key == null ? 0 : values.length, '');
    final bindings = columns.isEmpty
        ? null
        : WriteTexts.bindingsOf(values, columns, key);
    final sql = bindings == null
        ? null
        : texts!.update(
            query.table,
            columns,
            key!,
            () => _compileUpdateOf(null, query, values).sql,
          );
    return sql == null
        ? _compileUpdateOf(locked, query, values)
        : CompiledQuery(sql, bindings!);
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
      final key = query.joins.isNotEmpty
          ? _ownColumn(query, name)
          : dialect.isMySqlFamily
          ? name
          : _bareColumn(query, name);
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

  /// [name], a column (or a JSON path), without the table of [query] before
  /// it: the `SET` of PostgreSQL and SQLite takes none (Laravel's
  /// `compileUpdateColumns`).
  static String _bareColumn(QueryAst query, String name) {
    final arrow = name.indexOf('->');
    return arrow < 0
        ? query.ownColumn(name)
        : '${query.ownColumn(name.substring(0, arrow))}'
              '${name.substring(arrow)}';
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
    if (dialect != SqlDialect.postgres || !isNarrowed(query)) {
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
    // First: what the others advise, to read the keys, has every row here.
    if (query.wheres.length == 1 && _isEmptyRaw(query.wheres.single)) {
      throw UnsupportedError(
        "An update or delete with whereRaw('') as its only condition would be "
        'of every row, and nothing was written. Give it the condition that was '
        'meant, or leave the whereRaw() out when every row is.',
      );
    }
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

  /// A condition without text. Every row is read by it alone, but a write
  /// would be of every row where one was meant.
  static bool _isEmptyRaw(WhereClause where) =>
      where is RawWhere && where.sql.isEmpty;

  static final RegExp _aggregate = RegExp(
    r'\b(avg|count|max|min|sum|total|\w+_agg|\w*group_\w+)\s*\(',
    caseSensitive: false,
  );

  static final RegExp _subquery = RegExp(r'\bselect\b', caseSensitive: false);

  static final RegExp _aggregateCall = RegExp(
    r'(?:avg|count|max|min|sum|total|\w*agg|\w*group_\w+|bool_and|bool_or'
    r'|every|bit_and|bit_or|bit_xor|std|stddev\w*|variance|var_\w+|corr'
    r'|covar_\w+|regr_\w+|mode|percentile_\w+)\s*\(',
    caseSensitive: false,
  );

  // SQLite's `max(a, b)` and `min(a, b)` are functions of one row.
  static final RegExp _ofSeveral = RegExp(
    r'^(?:max|min)\s*\(',
    caseSensitive: false,
  );

  static final RegExp _selects = RegExp(
    r'\(\s*(?:select|with)\b',
    caseSensitive: false,
  );

  static final RegExp _word = RegExp(r'\w');

  // What stands between an aggregate and its `OVER`.
  static final RegExp _behindCall = RegExp(
    r'\s*(?:(over)\b|(?:filter|within\s+group|ignore|respect|nulls)\b)',
    caseSensitive: false,
  );

  /// Whether [column] makes one row of all, also of none: it holds an
  /// aggregate outside its subqueries that is no window function. Its
  /// comments and strings are read as [dialect] writes them.
  @internal
  static bool givesOneRow(Object column, {SqlDialect? dialect}) {
    if (column is! RawExpression) {
      return false;
    }
    final sql = Projection.withoutComments(column.sql, dialect: dialect);
    if (!_aggregateCall.hasMatch(sql)) {
      return false;
    }
    final skip = dialect?.isMySqlFamily ?? false
        ? SqlBindings.skipMySqlText
        : SqlBindings.skipText;
    for (var i = 0; i < sql.length; i++) {
      final text = skip(sql, i);
      if (text > i) {
        i = text - 1;
      } else if (_selects.matchAsPrefix(sql, i) != null) {
        i = _closing(sql, i, skip);
      } else if (i == 0 || !_word.hasMatch(sql[i - 1])) {
        final call = _aggregateCall.matchAsPrefix(sql, i);
        if (call != null) {
          final close = _closing(sql, call.end - 1, skip);
          if (!_isWindow(sql, close + 1, skip) &&
              !(dialect == SqlDialect.sqlite &&
                  _ofSeveral.hasMatch(call[0]!) &&
                  Projection.parts(sql.substring(call.end, close)).length >
                      1)) {
            return true;
          }
          // An aggregate may be in the arguments of either.
          i = call.end - 1;
        }
      }
    }
    return false;
  }

  static bool _isWindow(
    String sql,
    int behind,
    int Function(String sql, int start) skip,
  ) {
    var at = behind;
    while (true) {
      final match = _behindCall.matchAsPrefix(sql, at);
      if (match == null || match[1] != null) {
        return match != null;
      }
      at = match.end;
      final open = sql.indexOf('(', at);
      if (open >= 0 && sql.substring(at, open).trim().isEmpty) {
        at = _closing(sql, open, skip) + 1;
      }
    }
  }

  /// The place of the parenthesis that closes the one at [open], or the last;
  /// [skip] passes over a string.
  static int _closing(
    String sql,
    int open,
    int Function(String sql, int start) skip,
  ) {
    var depth = 0;
    for (var i = open; i < sql.length; i++) {
      final text = skip(sql, i);
      if (text > i) {
        i = text - 1;
      } else if (sql[i] == '(') {
        depth++;
      } else if (sql[i] == ')' && --depth == 0) {
        return i;
      }
    }
    return sql.length - 1;
  }

  /// Whether [column] may make one row of all, which has no address; an
  /// aggregate in a subquery does not.
  bool _isAggregate(Object column) =>
      givesOneRow(column, dialect: dialect) ||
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

  /// Whether [order] is by a position in the select list (`1 desc`), which
  /// a write does not have.
  bool _isOrdinal(OrderClause order) => switch (order) {
    OrderClause(:final raw?) => Projection.parts(
      Projection.withoutComments(raw.sql, dialect: dialect),
      backslashEscapes: dialect.isMySqlFamily,
    ).any(_ordinal.hasMatch),
    OrderClause(column: RawExpression(:final sql)) => _ordinal.hasMatch(
      Projection.withoutComments(sql, dialect: dialect),
    ),
    _ => false,
  };

  /// Whether an update or a delete of [query] needs more than its wheres.
  @internal
  static bool isNarrowed(QueryAst query) =>
      query.joins.isNotEmpty || query.limit != null || query.offset != null;

  /// The table an update or a delete of [query] writes; on MySQL with its
  /// joins (Laravel's `compileUpdateWithJoins`, `compileDeleteWithJoins`).
  String _writeTable(QueryAst query, Compilation c) {
    if (!isNarrowed(query)) {
      return wrap(query.table);
    }
    return c._taken(() {
      _from(query, c);
      if (dialect.isMySqlFamily) {
        for (final join in query.joins) {
          _join(join, c);
        }
      }
    });
  }

  /// What follows the table, or the values, of an update or a delete, which
  /// takes the row lock [lock] on PostgreSQL, or writes the [locked] rows.
  String _writeWhere(
    QueryAst query,
    Compilation c,
    String lock,
    List<Object?>? locked,
  ) {
    if (isNarrowed(query) && !dialect.isMySqlFamily) {
      final address = _address(query).map(wrap).join(', ');
      if (locked case [final tables, final rows]) {
        return ' WHERE ($address) IN (SELECT * FROM unnest('
            '${c.bind(tables)}::text::oid[], ${c.bind(rows)}::text::tid[]))';
      }
      final (rows, names) = _picked(query, c, lock);
      return ' WHERE ($address) IN (WITH $rows SELECT ${names.join(', ')} '
          'FROM $_pickedName)';
    }
    return c._taken(() {
      _whereClause(query.wheres, c);
      if (query.limit != null) {
        if (query.orders.isNotEmpty) {
          c._write(' ORDER BY ');
          _list(query.orders, c, _order);
        }
        _limitOffset(query.limit, null, c);
      }
    });
  }

  /// Whether an order of [query] reads an alias it selects (a `withCount`
  /// column), in any letter case.
  bool _ordersByAlias(QueryAst query) {
    final aliases = {
      for (final name in Projection(
        query.columns,
        query.tableName,
        dialect: dialect,
      ).aliases)
        name.toLowerCase(),
    };
    return query.orders.any((order) {
      final sql = switch (order) {
        OrderClause(:final raw?) => raw.sql,
        OrderClause(column: RawExpression(:final sql)) => sql,
        _ => '${order.column}',
      };
      return Projection.namesIn(
        Projection.withoutComments(sql, dialect: dialect).toLowerCase(),
      ).any(aliases.contains);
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
    if (dialect != SqlDialect.sqlite || !isNarrowed(query)) {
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
      '$_pickedName AS (${c._taken(() => _select(pick, c))}$locked)',
      [...names.map(_quote)],
    );
  }

  /// The statement emptying [table].
  CompiledQuery compileTruncate(String table) =>
      CompiledQuery('DELETE FROM ${wrap(table)}', const <Object?>[]);

  /// The query returning whether [query] has a row.
  CompiledQuery compileExists(QueryAst query) {
    if (!_keepsSelects) {
      // Another grammar may write its selects in a way of its own.
      final CompiledQuery(:sql, :bindings) = compileSelect(query);
      return CompiledQuery(
        'SELECT EXISTS($sql) AS ${_quote('exists')}',
        bindings,
      );
    }
    final c = Compilation(this).._write('SELECT ');
    _column(SubSelect(query, 'exists', exists: true), c);
    return c._finish();
  }

  /// [value] bound, or the SQL of a [RawExpression] as it is, as Laravel's
  /// `Grammar::parameter()`.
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
  Map<String, String> get _names => QueryGrammar._quotedNames;

  @override
  bool get _keepsSelects => true;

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
    final pairs = values.map((v) {
      final value = switch (v.$2) {
        final RawExpression raw => c.raw(raw),
        final other => 'json(${c.bind(jsonEncode(other))})',
      };
      return "'${QueryGrammar.jsonPath(v.$1)}', $value";
    });
    return "json_set(ifnull($column, '{}'), ${pairs.join(', ')})";
  }

  @override
  SqlDialect get dialect => SqlDialect.sqlite;

  @override
  String _spelled(String operator) => operator == '<=>' ? 'IS' : operator;

  @override
  String compileLimitOffset(int? limit, int? offset, Compilation c) {
    if (limit == null && offset != null) {
      return ' LIMIT -1 OFFSET ${c.bind(offset)}';
    }
    return super.compileLimitOffset(limit, offset, c);
  }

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
    // With its path, not through `json_extract`, which gives a string as
    // bare text that is no JSON.
    final (target, path) = column.contains('->')
        ? _jsonParts(column)
        : (wrap(column), const <String>[]);
    final json = path.isEmpty
        ? target
        : "$target, '${QueryGrammar.jsonPath(path)}'";
    if (kind == 'length') {
      return 'json_array_length($json) $operator ${_value(value, c)}';
    }
    final candidate = value is Map || value is List
        ? jsonDecode(jsonEncode(value))
        : value;
    // NULL where there is nothing to look in, as PostgreSQL and MySQL
    // answer: neither the condition nor its negation holds then.
    return '${not ? 'NOT ' : ''}CASE WHEN json_type($json) IS NOT NULL '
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
      _ => '$each.value = ${_value(value, c)}',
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
  Map<String, String> get _names => QueryGrammar._quotedNames;

  @override
  bool get _keepsSelects => true;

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
    // [sql] with the [parents] that [from] does not have.
    String made(String sql, String from, List<List<String>> parents) {
      for (final parent in parents) {
        final keys = parent.map((key) => '"$key"').join(',');
        final own = parent.map((key) => "->'$key'").join();
        sql = "jsonb_set($sql, '{$keys}', coalesce($from$own, '{}'::jsonb))";
      }
      return sql;
    }

    final parents = QueryGrammar._jsonParents(values);
    var sql = made(
      "coalesce($column::jsonb, '{}'::jsonb)",
      '$column::jsonb',
      parents.first,
    );
    for (final (index, (path, value)) in values.indexed) {
      if (index > 0 && parents[index].isNotEmpty) {
        // Named, not repeated: it would double with each parent, and a raw
        // value in it be worked out as often. The offset keeps it apart.
        sql =
            '(select ${made('v', 'v', parents[index])} '
            'from (select $sql as v offset 0) as made)';
      }
      // Quoted: a bare `null` in an array literal is NULL.
      final keys = _keys(path).map((key) => '"$key"').join(',');
      sql = "jsonb_set($sql, '{$keys}', ${_jsonb(value, c)})";
    }
    return sql;
  }

  /// [value] as a `jsonb`, which a [RawExpression] has to be itself.
  String _jsonb(Object? value, Compilation c) => value is RawExpression
      ? c.raw(value)
      : '${c.bind(jsonEncode(value))}::jsonb';

  /// A number, a date or a uuid has no `LIKE` here: its text is compared,
  /// as in Laravel's `whereBasic`. What a JSON path gives is text already.
  @override
  void _compared(Object column, String operator, Compilation c) {
    super._compared(column, operator, c);
    if (operator != '=' && operator.contains('LIKE') && column is String) {
      c._write(_text(column));
    }
  }

  /// The cast of the [column] to text; none for a JSON path.
  static String _text(String column) => column.contains('->') ? '' : '::text';

  /// The text of [column] in lower case, as [_compared].
  @internal
  @override
  String caseInsensitiveLikeColumn(String column) =>
      'LOWER($column${_text(column)})';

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
  String parameter(int index) => _placeholder(index);

  static String _placeholder(int index) =>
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
    // The JSON at the path, not its text: a string is no JSON as bare text.
    final text = wrap(column);
    final last = column.contains('->') ? text.lastIndexOf('->>') : -1;
    final json = last < 0 ? text : text.replaceRange(last, last + 3, '->');
    if (kind == 'length') {
      // A JSON null has no length: PostgreSQL would refuse the whole query.
      return "jsonb_array_length(nullif(($json)::jsonb, 'null')) "
          '$operator ${_value(value, c)}';
    }
    return '${not ? 'NOT ' : ''}(($json)::jsonb @> ${_jsonb(value, c)})';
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

  /// The statement emptying [table], and with [cascade] every table that
  /// refers to it.
  @override
  CompiledQuery compileTruncate(String table, {bool cascade = false}) =>
      CompiledQuery(
        'TRUNCATE TABLE ${wrap(table)} RESTART IDENTITY'
        '${cascade ? ' CASCADE' : ''}',
        const <Object?>[],
      );
}

/// MySQL/MariaDB grammar: backtick quoting, `?` placeholders, no RETURNING.
final class MySqlQueryGrammar extends QueryGrammar {
  /// The MySQL grammar, or MariaDB's with [dialect]: backtick quoting and
  /// `ON DUPLICATE KEY UPDATE`.
  const MySqlQueryGrammar([this.dialect = SqlDialect.mysql]);

  @override
  Map<String, String> get _names => QueryGrammar._backtickedNames;

  @override
  bool get _keepsSelects => true;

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

  @override
  String _spelled(String operator) => operator;

  // `json_unquote` gives 'true', which the driver's 1 would not match.
  @override
  Object? jsonOperand(Object? value) => value is bool ? '$value' : value;

  // Nor is it the JSON true that `meta->'$.on'` gives: written as SQL, `true`
  // is that and 1.
  @override
  Object? _operand(Object column, Object? value) =>
      column is RawExpression && value is bool
      ? RawExpression('$value')
      : super._operand(column, value);

  @override
  String jsonSelector(String column, List<String> path) =>
      "json_unquote(json_extract($column, '${QueryGrammar.jsonPath(path)}'))";

  // A JSON null is a value of its own here, and `json_unquote` makes the text
  // `null` of it.
  @internal
  @override
  void nullCheck(String column, Compilation c, {required bool not}) {
    if (!column.contains('->')) {
      super.nullCheck(column, c, not: not);
      return;
    }
    final (name, path) = _jsonParts(column);
    final value = "json_extract($name, '${QueryGrammar.jsonPath(path)}')";
    c._write(
      not
          ? "($value IS NOT NULL AND json_type($value) <> 'NULL')"
          : "($value IS NULL OR json_type($value) = 'NULL')",
    );
  }

  static String _jsonValue(String placeholder) =>
      "json_extract($placeholder, '${QueryGrammar.jsonPath(const [])}')";

  /// Laravel's `compileJsonUpdateColumn`.
  @override
  String jsonUpdate(
    String column,
    List<(List<String>, Object?)> values,
    Compilation c,
  ) {
    String pair((List<String>, Object?) v) {
      final value = switch (v.$2) {
        final bool flag => '$flag',
        // MariaDB has no `cast(? as json)`; both read this as JSON.
        final List<Object?> list => _jsonValue(c.bind(jsonEncode(list))),
        final Map<Object?, Object?> map => _jsonValue(c.bind(jsonEncode(map))),
        final other => _value(other, c),
      };
      return "'${QueryGrammar.jsonPath(v.$1)}', $value";
    }

    // JSON_SET on NULL is NULL, which would lose the write.
    var sql = "coalesce($column, '{}')";
    void make(List<List<String>> parents) {
      if (parents.isNotEmpty) {
        final made = [
          for (final parent in parents)
            "'${QueryGrammar.jsonPath(parent)}', ${_jsonValue("'{}'")}",
        ];
        sql = 'json_insert($sql, ${made.join(', ')})';
      }
    }

    final parents = QueryGrammar._jsonParents(values);
    make(parents.first);
    final pairs = <String>[];
    for (final (index, value) in values.indexed) {
      if (index > 0 && parents[index].isNotEmpty) {
        sql = 'json_set($sql, ${pairs.join(', ')})';
        pairs.clear();
        make(parents[index]);
      }
      pairs.add(pair(value));
    }
    return 'json_set($sql, ${pairs.join(', ')})';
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
      return 'JSON_LENGTH($target$at) $operator ${_value(value, c)}';
    }
    // `prepareBindingForJsonContains`: a JSON document, not a value.
    final candidate = value is RawExpression
        ? c.raw(value)
        : c.bind(jsonEncode(value));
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
