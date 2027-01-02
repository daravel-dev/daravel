import 'dart:convert';

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../../foundation/clock.dart';
import '../../foundation/exceptions.dart';
import '../../foundation/shared_result.dart';
import '../../http/response.dart' show Response;
import '../../http/http_exceptions.dart';
import '../../http/response.dart' show jsonArrayBytes;
import '../database_manager.dart';
import '../column_rows.dart';
import '../query_executor.dart';
import '../run_at_once.dart';
import '../sqlite_driver.dart';
import 'group_limit.dart';
import 'paginator.dart';
import 'query_ast.dart';
import 'query_grammar.dart';
import 'sql_tokens.dart';
import 'write_texts.dart';

/// The type of [QueryBuilder.absent].
final class _Absent {
  const _Absent();

  @override
  String toString() => 'QueryBuilder.absent (an argument left out)';
}

/// Thrown by `firstOrFail()` / `sole()`.
final class RecordNotFoundException extends HttpException {
  /// A 404 with [message]; `firstOrFail` and `findOrFail` throw it.
  const RecordNotFoundException([
    String message = 'No query results for the given criteria.',
  ]) : super(404, message);
}

/// Thrown by `sole()` when more than one row matches.
final class MultipleRecordsFoundException extends DaravelQueryException {
  /// Thrown by `sole()` when [count] rows match instead of one.
  const MultipleRecordsFoundException(int count)
    : super('$count records were found, expected exactly one.');
}

/// Base for query-layer exceptions.
class DaravelQueryException implements Exception {
  /// A query error with [message].
  const DaravelQueryException(this.message);

  /// What went wrong.
  final String message;
  @override
  String toString() => 'DaravelQueryException: $message';
}

/// A query that another query can hold as a subquery: a [QueryBuilder], or
/// a `ModelQuery`, which is held with its global scopes and without its soft
/// deleted rows, as Laravel takes an Eloquent builder.
///
/// A query runs on one connection with all that is in it. A subquery on a
/// connection to another database is an [ArgumentError], unless the server is
/// the same and every table is named with its database (`reporting.reports`,
/// MySQL and MariaDB).
abstract interface class Subquery {
  /// The query as it is now, for another query to keep.
  @internal
  QueryBuilder subqueryBuilder();
}

/// Fluent SQL builder (BLUEPRINT_V2 §7.5.3). Mutable like Laravel's; use
/// [clone] to branch. Compiles through the grammar of the connection it runs
/// on, so the same builder works on SQLite, PostgreSQL and MySQL.
///
/// Every column parameter takes a string or a [SqlIdentifier] (which is a
/// string checked when it is made), with the same SQL for both. Those typed
/// `Object` also take a model's typed column (`User.cols.email`), which is
/// a string at run time.
final class QueryBuilder implements Subquery {
  /// A query on [table] through the database manager; `DB.table(...)` creates
  /// it, on the given connection or the default one.
  QueryBuilder(this._db, String table, {this._connection, QueryAst? ast})
    : _ast = ast ?? QueryAst(table);

  final DatabaseManager _db;
  final String? _connection;
  final QueryAst _ast;

  /// The underlying AST (read-only use; mutate through the builder).
  QueryAst get ast => _ast;

  /// The dialect of the connection the query runs on, read from its
  /// configuration; null for a driver Daravel does not name.
  @internal
  SqlDialect? get dialect => dialectIn(_db, _connection);

  /// [dialect] of the queries on [connection] of [db].
  @internal
  static SqlDialect? dialectIn(DatabaseManager db, [String? connection]) {
    try {
      return db.dialectOf(connection);
    } on UnsupportedError {
      return null;
    }
  }

  /// Independent copy of this builder. A subquery is copied when it is given
  /// to a builder, so copies share it.
  QueryBuilder clone() =>
      QueryBuilder(_db, _ast.table, connection: _connection, ast: _ast.clone());

  @internal
  @override
  QueryBuilder subqueryBuilder() => clone();

  /// [sub] as it is now, for this query to hold; refused when it was made for
  /// another database, for it would read the tables of this one.
  QueryAst _held(Subquery sub) {
    final query = sub.subqueryBuilder();
    if (!identical(query._db, _db) || query._connection != _connection) {
      _refuseAnotherDatabase(query);
    }
    return query._ast;
  }

  void _refuseAnotherDatabase(QueryBuilder query) {
    final own = _connection ?? _db.config.defaultConnection;
    final other = query._connection ?? query._db.config.defaultConnection;
    if (identical(query._db, _db) && other == own) {
      return;
    }
    final theirs =
        query._db.config.connections[other] ??
        (throw ConfigException(
          'Database connection [$other] is not configured.',
        ));
    final ours = _db.config.connections[own];
    // Without ours the query itself says so when it runs.
    if (ours == null || ours.readsTablesOf(theirs)) {
      return;
    }
    final named = ours.readsTablesOf(theirs, qualified: true);
    final tables = query._ast.tables.map(QueryAst.withoutAlias).toSet();
    final bare = tables.where((table) => !table.contains('.')).toList();
    if (named && bare.isEmpty) {
      return;
    }
    String list(Iterable<String> tables) =>
        tables.map((table) => '[$table]').join(', ');
    final (space, reach) = dialect == .postgres
        ? ('schema', 'in one database')
        : ('database', 'on one server');
    // Of a query that names some of them, the others may be anywhere, such as
    // the pivot table of a relation.
    final byName = !named
        ? ''
        : bare.length < tables.length
        ? ' Or name ${list(bare)} with the $space too: both connections are '
              '$reach.'
        : dialect == .postgres
        ? ' Or name each table with its schema: both are in one database.'
        : ' Or name each table with its database '
              '(${theirs.database}.${bare.first}): both are on one server.';
    throw ArgumentError(
      'A subquery on ${list(tables)} of '
      'connection [$other] cannot be part of a query on connection [$own]: '
      'all of a query runs on one connection, and there [$own] would answer '
      'with tables of its own. Read the values first '
      "(final ids = await subquery.pluck('id')) and give those.$byName",
    );
  }

  /// Creates a builder for a sub-query on [table] (same connection).
  QueryBuilder newQuery(String table) =>
      QueryBuilder(_db, table, connection: _connection);

  // ---------------------------------------------------------------------------
  // Select
  // ---------------------------------------------------------------------------

  /// Replaces the selected columns: names, `'col as alias'`, or
  /// [RawExpression]s. Without a call the query selects `*`.
  QueryBuilder select(List<Object> columns) {
    // Copied first: it may be the list of this query.
    final selected = [for (final column in columns) _kept(column)];
    _ast
      ..isRelationsOwn = false
      ..columns.clear()
      ..columns.addAll(selected);
    return this;
  }

  /// [part] as it is now: a raw expression holds the list it was made with,
  /// which its maker may fill anew.
  static T _kept<T>(T part) => switch (part) {
    RawExpression(:final sql, :final bindings) when bindings.isNotEmpty =>
      RawExpression(sql, [...bindings]) as T,
    _ => part,
  };

  /// Adds [columns] to the selection.
  QueryBuilder addSelect(List<Object> columns) {
    _ast.columns.addAll([for (final column in columns) _kept(column)]);
    return this;
  }

  /// Adds a raw select expression with [bindings]:
  /// `selectRaw('price * ? as total', [1.1])`.
  QueryBuilder selectRaw(String sql, [List<Object?> bindings = const []]) =>
      addSelect([
        RawExpression(sql, [...bindings]),
      ]);

  /// Adds `(subquery) AS alias` to the select list (`selectSub`), or
  /// `EXISTS(subquery) AS alias` when [exists].
  QueryBuilder selectSub(Subquery query, String alias, {bool exists = false}) =>
      addSelect([SubSelect(_held(query), alias, exists: exists)]);

  /// Selects only distinct rows (`SELECT DISTINCT`).
  QueryBuilder distinct([bool value = true]) {
    _ast.distinct = value;
    return this;
  }

  /// Queries [table] instead, as [alias] when given.
  QueryBuilder from(String table, {String? alias}) {
    _ast
      ..table = table
      ..tableAlias = alias
      ..fromSubQuery = null;
    return this;
  }

  /// Queries the result of [sub] as a derived table named [alias]:
  /// `DB.table('x').fromSub(DB.table('orders').select([...]), 'o')`.
  QueryBuilder fromSub(Subquery sub, String alias) {
    _ast
      ..fromSubQuery = _held(sub)
      ..tableAlias = alias;
    return this;
  }

  // ---------------------------------------------------------------------------
  // Where
  // ---------------------------------------------------------------------------

  /// `where('col', value)`, `where('col', '>', value)` or
  /// `where((QueryBuilder q) => q.where(...).orWhere(...))` for a nested
  /// group, as [whereNested] (whose `(q) => ...` needs no type under
  /// `strict-inference`).
  ///
  /// A typed column's condition (`where(User.cols.age.gte(18))`) is added
  /// as built, joined with `OR` by [orWhere].
  ///
  /// A `bool` is refused: `where(User.cols.email == value)` compares the
  /// typed column with the value in Dart (always `false`) instead of
  /// building a condition.
  ///
  /// As in Laravel, the number of arguments counts: with two,
  /// `where('col', null)` is `col IS NULL` and the second argument is
  /// always the value (`where('col', '<>')` is `col = '<>'`); with three,
  /// a null value is `IS NULL` for `=` and `IS NOT NULL` for `<>` and `!=`
  /// (`where('deleted_at', '!=', null)`), and another operator with null is
  /// an `ArgumentError`.
  QueryBuilder where(
    Object column, [
    Object? operatorOrValue = absent,
    Object? value = absent,
    String boolean = 'AND',
  ]) {
    if (column is bool) {
      throw ArgumentError.value(
        column,
        'column',
        'A bool is not a column. To compare a typed column, write '
            'where(User.cols.email.eq(value)) or where(User.cols.email, '
            'value), not where(User.cols.email == value)',
      );
    }
    if (column is WhereClause) {
      // Any argument given counts, an explicit null included: the defaults
      // are the [absent] marker, not null.
      final extra = !identical(operatorOrValue, absent)
          ? operatorOrValue
          : !identical(value, absent)
          ? value
          : absent;
      if (!identical(extra, absent)) {
        throw ArgumentError.value(
          extra,
          'operatorOrValue',
          'A typed condition (User.cols.age.gte(18)) takes no operator or '
              'value of its own',
        );
      }
      return _add(
        column.boolean == boolean ? column : _joinedWith(column, boolean),
      );
    }
    if (column is void Function(QueryBuilder)) {
      return whereNested(column, boolean);
    }
    if (column is Map<String, Object?>) {
      // `addArrayOfWheres`: each entry is `key = value`. Joined with OR they
      // are one group, as in Laravel: a condition after them holds for all.
      if (column.length > 1 && SqlTokens.boolean(boolean) == 'OR') {
        return _whereGroup(column, boolean);
      }
      for (final entry in column.entries) {
        where(entry.key, '=', entry.value, boolean);
      }
      return this;
    }
    final (operator, actual) = _operatorAndValue(operatorOrValue, value);
    return _add(
      whereClause(
        column,
        operator,
        actual is Subquery ? _held(actual) : actual,
        boolean: boolean,
      ),
    );
  }

  // Of its own: a closure in [where] costs each call of it, not only this one.
  QueryBuilder _whereGroup(Map<String, Object?> values, String boolean) =>
      whereNested((query) {
        for (final MapEntry(:key, :value) in values.entries) {
          query.where(key, '=', value, boolean);
        }
      }, boolean);

  /// The condition `where(column, operator, value)` adds: `IS [NOT] NULL`
  /// for a null [value] with `=`, `<=>`, `!=`, `<>`, `IS` or `IS NOT` (MySQL
  /// takes no placeholder after `IS`), otherwise a [BasicWhere]
  /// ([escaped] for an escaped `LIKE` pattern). The typed column
  /// conditions are built here too, so they bind values exactly as the
  /// string form does.
  @internal
  static WhereClause whereClause(
    Object column,
    String operator,
    Object? value, {
    String boolean = 'AND',
    bool escaped = false,
  }) {
    final op = SqlTokens.operator(operator);
    if (value == null) {
      switch (op) {
        case '=' || 'IS' || '<=>':
          return NullWhere('$column', boolean: boolean);
        case '<>' || 'IS NOT':
          return NullWhere('$column', not: true, boolean: boolean);
      }
    }
    return BasicWhere(
      _kept(column),
      op,
      _kept(value),
      boolean: boolean,
      escaped: escaped,
    );
  }

  /// [clause] joined with [boolean] instead of its own: a typed condition
  /// is built `AND` and [orWhere] needs it `OR`.
  static WhereClause _joinedWith(
    WhereClause clause,
    String boolean,
  ) => switch (clause) {
    BasicWhere(:final column, :final operator, :final value, :final escaped) =>
      BasicWhere(column, operator, value, boolean: boolean, escaped: escaped),
    NullWhere(:final column, :final not) => NullWhere(
      column,
      not: not,
      boolean: boolean,
    ),
    InWhere(:final column, :final values, :final not, :final subQuery) =>
      InWhere(column, values, not: not, subQuery: subQuery, boolean: boolean),
    BetweenWhere(:final column, :final from, :final to, :final not) =>
      BetweenWhere(column, from, to, not: not, boolean: boolean),
    _ => throw ArgumentError.value(
      clause,
      'column',
      'Not a condition a typed column builds',
    ),
  };

  /// [where] joined with `OR`.
  QueryBuilder orWhere(
    Object column, [
    Object? operatorOrValue = absent,
    Object? value = absent,
  ]) => where(column, operatorOrValue, value, 'OR');

  /// An argument that was not given: the default of the operator and value
  /// of [where] and its relatives, so `where('a', '<>')` (the value is
  /// `'<>'`) differs from `where('a', '<>', null)` (`IS NOT NULL`), as
  /// PHP's `func_num_args()` does in Laravel. A method that passes these
  /// arguments on, such as a model's generated `where` static, uses it as
  /// its own default so the difference reaches [where].
  static const Object absent = _Absent();

  /// A nested group in parentheses, joined with [boolean] (`AND` or `OR`,
  /// in any letter case): `whereNested((q) => q.whereNull('a').orWhere('b',
  /// 1))` is `WHERE ("a" IS NULL OR "b" = ?)`. Laravel's `whereNested`,
  /// which `where(closure)` calls, so both build the same SQL; a group
  /// without a condition adds nothing.
  ///
  /// The [callback]'s parameter is typed, so `(q) => ...` needs no type
  /// under `strict-inference`, where `where((q) => ...)` must be written
  /// `where((QueryBuilder q) => ...)`: [where] takes the closure as an
  /// `Object`.
  QueryBuilder whereNested(
    void Function(QueryBuilder query) callback, [
    String boolean = 'AND',
  ]) => _nested(callback, boolean, not: false);

  /// Negates a nested group: `WHERE NOT (...)`. A group without a
  /// condition adds nothing, as in Laravel, whose `whereNot(closure)` is
  /// `where(closure, null, null, 'and not')`, which calls `whereNested`.
  QueryBuilder whereNot(
    void Function(QueryBuilder query) nested, [
    String boolean = 'AND',
  ]) => _nested(nested, boolean, not: true);

  /// [whereNot] joined with `OR`: `OR NOT (...)`.
  QueryBuilder orWhereNot(void Function(QueryBuilder query) nested) =>
      whereNot(nested, 'OR');

  /// The group [callback] builds, negated when [not]; nothing when it adds
  /// no condition (Laravel's `addNestedWhereQuery`).
  QueryBuilder _nested(
    void Function(QueryBuilder query) callback,
    String boolean, {
    required bool not,
  }) {
    SqlTokens.boolean(boolean);
    final nested = QueryBuilder(_db, _ast.table, connection: _connection);
    refuseFuture(callback(nested) as Object?);
    if (nested._ast.wheres.isEmpty) {
      return this;
    }
    return _add(
      NestedWhere([...nested._ast.wheres], not: not, boolean: boolean),
    );
  }

  /// Compares two columns: `whereColumn('updated_at', '>', 'created_at')`.
  QueryBuilder whereColumn(
    String first,
    String operator,
    String second, [
    String boolean = 'AND',
  ]) => _add(
    ColumnWhere(first, SqlTokens.operator(operator), second, boolean: boolean),
  );

  /// [whereColumn] joined with `OR`.
  QueryBuilder orWhereColumn(String first, String operator, String second) =>
      whereColumn(first, operator, second, 'OR');

  /// `column IN (...)` for a list of [values], or for the rows of a subquery,
  /// a [QueryBuilder] or a model's query; [not] makes it `NOT IN`. An empty
  /// list matches nothing, as in Laravel.
  QueryBuilder whereIn(
    String column,
    Object values, {
    bool not = false,
    String boolean = 'AND',
  }) {
    if (values is Subquery) {
      return _add(
        InWhere(
          column,
          const [],
          subQuery: _held(values),
          not: not,
          boolean: boolean,
        ),
      );
    }
    return _add(
      InWhere(
        column,
        List<Object?>.of(values as Iterable<Object?>),
        not: not,
        boolean: boolean,
      ),
    );
  }

  /// `column NOT IN (...)`.
  QueryBuilder whereNotIn(String column, Object values) =>
      whereIn(column, values, not: true);

  /// [whereIn] joined with `OR`.
  QueryBuilder orWhereIn(String column, Object values) =>
      whereIn(column, values, boolean: 'OR');

  /// [whereNotIn] joined with `OR`.
  QueryBuilder orWhereNotIn(String column, Object values) =>
      whereIn(column, values, not: true, boolean: 'OR');

  /// `column IS NULL`, or `IS NOT NULL` when [not].
  QueryBuilder whereNull(
    String column, {
    bool not = false,
    String boolean = 'AND',
  }) => _add(NullWhere(column, not: not, boolean: boolean));

  /// `column IS NOT NULL`.
  QueryBuilder whereNotNull(String column) => whereNull(column, not: true);

  /// [whereNull] joined with `OR`.
  QueryBuilder orWhereNull(String column) => whereNull(column, boolean: 'OR');

  /// [whereNotNull] joined with `OR`: `whereNull(column, not: true,
  /// boolean: 'OR')`.
  QueryBuilder orWhereNotNull(String column) =>
      whereNull(column, not: true, boolean: 'OR');

  /// `column BETWEEN from AND to`; [not] makes it `NOT BETWEEN`.
  QueryBuilder whereBetween(
    String column,
    Object? from,
    Object? to, {
    bool not = false,
    String boolean = 'AND',
  }) => _add(BetweenWhere(column, from, to, not: not, boolean: boolean));

  /// `column NOT BETWEEN from AND to`.
  QueryBuilder whereNotBetween(String column, Object? from, Object? to) =>
      whereBetween(column, from, to, not: true);

  /// [whereBetween] joined with `OR`.
  QueryBuilder orWhereBetween(String column, Object? from, Object? to) =>
      whereBetween(column, from, to, boolean: 'OR');

  /// [whereNotBetween] joined with `OR`.
  QueryBuilder orWhereNotBetween(String column, Object? from, Object? to) =>
      whereBetween(column, from, to, not: true, boolean: 'OR');

  /// `EXISTS (subquery)`; [not] makes it `NOT EXISTS`.
  QueryBuilder whereExists(
    Subquery sub, {
    bool not = false,
    String boolean = 'AND',
  }) => _add(ExistsWhere(_held(sub), not: not, boolean: boolean));

  /// `NOT EXISTS (subquery)`.
  QueryBuilder whereNotExists(Subquery sub) => whereExists(sub, not: true);

  /// [whereExists] joined with `OR`.
  QueryBuilder orWhereExists(Subquery sub) => whereExists(sub, boolean: 'OR');

  /// [whereNotExists] joined with `OR`.
  QueryBuilder orWhereNotExists(Subquery sub) =>
      whereExists(sub, not: true, boolean: 'OR');

  /// A raw condition with `?` [bindings]: `whereRaw('price > ?', [100])`.
  /// Never interpolate input into [sql].
  ///
  /// Write an `OR` inside [sql] in parentheses (`'(a > ? OR b = ?)'`): the
  /// text is used as written. The model scopes, and [chunkById] and
  /// [cursorPaginate] before their page bound, put conditions joined by
  /// `orWhere` (or another `or*` method) in parentheses, and do not see an
  /// `OR` inside raw text.
  QueryBuilder whereRaw(
    String sql, [
    List<Object?> bindings = const [],
    String boolean = 'AND',
  ]) => _add(RawWhere(sql, [...bindings], boolean));

  /// [whereRaw] joined with `OR`.
  QueryBuilder orWhereRaw(String sql, [List<Object?> bindings = const []]) =>
      whereRaw(sql, bindings, 'OR');

  /// `column LIKE pattern`, case-insensitive unless [caseSensitive]
  /// (Laravel's `whereLike`); [not] gives `NOT LIKE`. A `NULL` column
  /// matches neither.
  ///
  /// Case-insensitive, it compares `LOWER(column)` with the pattern
  /// lowered in SQL (`LOWER(?)`) on PostgreSQL, so both sides fold the
  /// same letters, and with the pattern lowered in Dart on MySQL and
  /// MariaDB. On SQLite it writes what Laravel 12 and 13 write there:
  /// plain `LIKE`, with the pattern as given. SQLite's `LIKE` ignores the
  /// case of the ASCII letters `A` to `Z` only, so there `É` and `é` are
  /// different letters, and a value always matches a pattern equal to
  /// itself.
  ///
  /// Case-sensitive, it writes what Laravel 12 writes: `LIKE` on
  /// PostgreSQL, `LIKE BINARY` on MySQL and MariaDB (bytes, so `_` is one
  /// byte), and `GLOB` on SQLite, with the pattern turned into a `GLOB`
  /// one (`%` as `*`, `_` as `?`, `*` and `?` matching themselves).
  QueryBuilder whereLike(
    String column,
    String pattern, {
    bool caseSensitive = false,
    String boolean = 'AND',
    bool not = false,
  }) {
    final grammar = _db.grammarFor(_connection);
    if (caseSensitive) {
      return _add(
        BasicWhere(
          column,
          grammar.caseSensitiveLike(not: not),
          grammar.caseSensitiveLikePattern(pattern),
          boolean: boolean,
        ),
      );
    }
    return _add(
      BasicWhere(
        RawExpression(grammar.caseInsensitiveLikeColumn(grammar.wrap(column))),
        not ? 'NOT LIKE' : 'LIKE',
        RawExpression(grammar.caseInsensitiveLikeOperand('?'), [
          grammar.caseInsensitiveLikePattern(pattern),
        ]),
        boolean: boolean,
      ),
    );
  }

  /// [whereLike] joined with `OR`.
  QueryBuilder orWhereLike(
    String column,
    String pattern, {
    bool caseSensitive = false,
  }) => whereLike(column, pattern, caseSensitive: caseSensitive, boolean: 'OR');

  /// `column NOT LIKE pattern`: the rows [whereLike] leaves out, but for
  /// those whose column is `NULL`, which match neither.
  QueryBuilder whereNotLike(
    String column,
    String pattern, {
    bool caseSensitive = false,
    String boolean = 'AND',
  }) => whereLike(
    column,
    pattern,
    caseSensitive: caseSensitive,
    boolean: boolean,
    not: true,
  );

  /// [whereNotLike] joined with `OR`.
  QueryBuilder orWhereNotLike(
    String column,
    String pattern, {
    bool caseSensitive = false,
  }) => whereNotLike(
    column,
    pattern,
    caseSensitive: caseSensitive,
    boolean: 'OR',
  );

  /// Compares the date part of a datetime column: `whereDate('created_at',
  /// '2026-01-31')` or `whereDate('created_at', '>=', '2026-01-01')`.
  QueryBuilder whereDate(
    String column,
    String operatorOrValue, [
    Object? value = absent,
  ]) => _datePart(column, 'date', operatorOrValue, value, 'AND');

  /// [whereDate] joined with `OR`.
  QueryBuilder orWhereDate(
    String column,
    String operatorOrValue, [
    Object? value = absent,
  ]) => _datePart(column, 'date', operatorOrValue, value, 'OR');

  /// Compares the year of a date column.
  QueryBuilder whereYear(
    String column,
    Object operatorOrValue, [
    Object? value = absent,
  ]) => _datePart(column, 'year', operatorOrValue, value, 'AND');

  /// [whereYear] joined with `OR`.
  QueryBuilder orWhereYear(
    String column,
    Object operatorOrValue, [
    Object? value = absent,
  ]) => _datePart(column, 'year', operatorOrValue, value, 'OR');

  /// Compares the month (1 to 12) of a date column.
  QueryBuilder whereMonth(
    String column,
    Object operatorOrValue, [
    Object? value = absent,
  ]) => _datePart(column, 'month', operatorOrValue, value, 'AND');

  /// [whereMonth] joined with `OR`.
  QueryBuilder orWhereMonth(
    String column,
    Object operatorOrValue, [
    Object? value = absent,
  ]) => _datePart(column, 'month', operatorOrValue, value, 'OR');

  /// Compares the day of the month of a date column.
  QueryBuilder whereDay(
    String column,
    Object operatorOrValue, [
    Object? value = absent,
  ]) => _datePart(column, 'day', operatorOrValue, value, 'AND');

  /// [whereDay] joined with `OR`.
  QueryBuilder orWhereDay(
    String column,
    Object operatorOrValue, [
    Object? value = absent,
  ]) => _datePart(column, 'day', operatorOrValue, value, 'OR');

  QueryBuilder _datePart(
    String column,
    String part,
    Object operatorOrValue,
    Object? value,
    String boolean,
  ) {
    final (operator, actual) = _operatorAndValue(operatorOrValue, value);
    return _add(
      DatePartWhere(column, part, operator, actual, boolean: boolean),
    );
  }

  // Laravel 11's date shortcuts (BuildsWhereDateClauses), against
  // Clock.now(). [columns] is a column or a list of columns.

  /// Rows whose [columns] (a name or a list) are before now (`Clock.now()`).
  QueryBuilder wherePast(Object columns) => _againstNow(columns, '<', 'AND');

  /// Rows whose [columns] are now or earlier.
  QueryBuilder whereNowOrPast(Object columns) =>
      _againstNow(columns, '<=', 'AND');

  /// [wherePast] joined with `OR`.
  QueryBuilder orWherePast(Object columns) => _againstNow(columns, '<', 'OR');

  /// [whereNowOrPast] joined with `OR`.
  QueryBuilder orWhereNowOrPast(Object columns) =>
      _againstNow(columns, '<=', 'OR');

  /// Rows whose [columns] are after now (`Clock.now()`).
  QueryBuilder whereFuture(Object columns) => _againstNow(columns, '>', 'AND');

  /// Rows whose [columns] are now or later.
  QueryBuilder whereNowOrFuture(Object columns) =>
      _againstNow(columns, '>=', 'AND');

  /// [whereFuture] joined with `OR`.
  QueryBuilder orWhereFuture(Object columns) => _againstNow(columns, '>', 'OR');

  /// [whereNowOrFuture] joined with `OR`.
  QueryBuilder orWhereNowOrFuture(Object columns) =>
      _againstNow(columns, '>=', 'OR');

  /// Rows whose [columns] fall on today's date (UTC, `Clock.now()`).
  QueryBuilder whereToday(Object columns) => _againstToday(columns, '=', 'AND');

  /// Rows whose [columns] are before today.
  QueryBuilder whereBeforeToday(Object columns) =>
      _againstToday(columns, '<', 'AND');

  /// Rows whose [columns] are today or earlier.
  QueryBuilder whereTodayOrBefore(Object columns) =>
      _againstToday(columns, '<=', 'AND');

  /// Rows whose [columns] are after today.
  QueryBuilder whereAfterToday(Object columns) =>
      _againstToday(columns, '>', 'AND');

  /// Rows whose [columns] are today or later.
  QueryBuilder whereTodayOrAfter(Object columns) =>
      _againstToday(columns, '>=', 'AND');

  /// [whereToday] joined with `OR`.
  QueryBuilder orWhereToday(Object columns) =>
      _againstToday(columns, '=', 'OR');

  /// [whereBeforeToday] joined with `OR`.
  QueryBuilder orWhereBeforeToday(Object columns) =>
      _againstToday(columns, '<', 'OR');

  /// [whereTodayOrBefore] joined with `OR`.
  QueryBuilder orWhereTodayOrBefore(Object columns) =>
      _againstToday(columns, '<=', 'OR');

  /// [whereAfterToday] joined with `OR`.
  QueryBuilder orWhereAfterToday(Object columns) =>
      _againstToday(columns, '>', 'OR');

  /// [whereTodayOrAfter] joined with `OR`.
  QueryBuilder orWhereTodayOrAfter(Object columns) =>
      _againstToday(columns, '>=', 'OR');

  static Iterable<String> _columnsOf(Object columns) => switch (columns) {
    final String column => [column],
    final Iterable<Object?> list => [for (final c in list) '$c'],
    _ => throw ArgumentError.value(columns, 'columns', 'String or List'),
  };

  static String _two(int n) => n.toString().padLeft(2, '0');

  /// `Y-m-d`, in UTC like the timestamps Daravel writes.
  static String _date(DateTime t) =>
      '${t.year}-${_two(t.month)}-${_two(t.day)}';

  QueryBuilder _againstNow(Object columns, String operator, String boolean) {
    final now = Clock.now().toUtc();
    final value =
        '${_date(now)} ${_two(now.hour)}:${_two(now.minute)}:${_two(now.second)}';
    for (final column in _columnsOf(columns)) {
      _add(BasicWhere(column, operator, value, boolean: boolean));
    }
    return this;
  }

  QueryBuilder _againstToday(Object columns, String operator, String boolean) {
    final today = _date(Clock.now().toUtc());
    for (final column in _columnsOf(columns)) {
      _add(DatePartWhere(column, 'date', operator, today, boolean: boolean));
    }
    return this;
  }

  /// Rows whose JSON [column] contains [value] (an element of an array, or a
  /// subset of an object); [not] negates it.
  QueryBuilder whereJsonContains(
    String column,
    Object? value, {
    bool not = false,
  }) => _add(JsonWhere(column, 'contains', '=', value, not: not));

  /// [whereJsonContains] joined with `OR`.
  QueryBuilder orWhereJsonContains(String column, Object? value) =>
      _add(JsonWhere(column, 'contains', '=', value, boolean: 'OR'));

  /// Compares the length of the JSON array in [column]:
  /// `whereJsonLength('tags', '>', 2)`.
  QueryBuilder whereJsonLength(
    String column,
    Object operatorOrValue, [
    Object? value = absent,
  ]) {
    final (operator, actual) = _operatorAndValue(operatorOrValue, value);
    return _add(JsonWhere(column, 'length', operator, actual));
  }

  /// [whereJsonLength] joined with `OR`.
  QueryBuilder orWhereJsonLength(
    String column,
    Object operatorOrValue, [
    Object? value = absent,
  ]) {
    final (operator, actual) = _operatorAndValue(operatorOrValue, value);
    return _add(JsonWhere(column, 'length', operator, actual, boolean: 'OR'));
  }

  /// `whereAny(['a','b'], 'like', '%x%')` — any column matches. Without
  /// [columns] none does, so no row, as [whereIn] of an empty list; Laravel
  /// leaves the condition out.
  QueryBuilder whereAny(List<String> columns, String operator, Object? value) =>
      _anyOf(columns, operator, value, 'AND');

  /// [whereAny] joined with `OR`.
  QueryBuilder orWhereAny(
    List<String> columns,
    String operator,
    Object? value,
  ) => _anyOf(columns, operator, value, 'OR');

  /// `whereNone(['a','b'], 'like', '%x%')` — no column matches.
  QueryBuilder whereNone(
    List<String> columns,
    String operator,
    Object? value,
  ) => _noneOf(columns, operator, value, 'AND');

  /// [whereNone] joined with `OR`.
  QueryBuilder orWhereNone(
    List<String> columns,
    String operator,
    Object? value,
  ) => _noneOf(columns, operator, value, 'OR');

  /// `whereAll(['a','b'], 'like', '%x%')` — every column matches.
  QueryBuilder whereAll(List<String> columns, String operator, Object? value) =>
      _allOf(columns, operator, value, 'AND');

  /// [whereAll] joined with `OR`.
  QueryBuilder orWhereAll(
    List<String> columns,
    String operator,
    Object? value,
  ) => _allOf(columns, operator, value, 'OR');

  QueryBuilder _anyOf(
    List<String> columns,
    String operator,
    Object? value,
    String boolean,
  ) {
    if (columns.isEmpty) {
      // An `OR` that adds no row would still take the conditions after it
      // away from those before.
      return SqlTokens.boolean(boolean) == 'OR' && _ast.wheres.isNotEmpty
          ? this
          : whereRaw('0 = 1', const [], boolean);
    }
    return whereNested((q) {
      for (final column in columns) {
        q.orWhere(column, operator, value);
      }
    }, boolean);
  }

  QueryBuilder _noneOf(
    List<String> columns,
    String operator,
    Object? value,
    String boolean,
  ) => whereNot((q) {
    for (final column in columns) {
      q.orWhere(column, operator, value);
    }
  }, boolean);

  QueryBuilder _allOf(
    List<String> columns,
    String operator,
    Object? value,
    String boolean,
  ) => whereNested((q) {
    for (final column in columns) {
      q.where(column, operator, value);
    }
  }, boolean);

  // ---------------------------------------------------------------------------
  // Joins
  // ---------------------------------------------------------------------------

  /// An inner join: `join('posts', 'users.id', '=', 'posts.user_id')`, or
  /// with a closure for several conditions: `join('posts', (JoinBuilder j)
  /// => j.on(...).where(...))`. [table] may carry an alias: `'posts as p'`.
  QueryBuilder join(
    String table,
    Object first, [
    String? operator,
    String? second,
    JoinType type = .inner,
  ]) {
    final clause = JoinClause(
      type: type,
      table: _tableName(table),
      alias: _aliasOf(table),
    );
    if (first is void Function(JoinBuilder)) {
      refuseFuture(first(JoinBuilder(clause)) as Object?);
    } else {
      clause.conditions.add(
        JoinCondition(
          first: first,
          operator: SqlTokens.operator(operator ?? '='),
          second: second,
        ),
      );
    }
    _ast.joins.add(clause);
    return this;
  }

  /// A left join; arguments as [join].
  QueryBuilder leftJoin(
    String table,
    Object first, [
    String? operator,
    String? second,
  ]) => join(table, first, operator, second, JoinType.left);

  /// A right join; arguments as [join].
  QueryBuilder rightJoin(
    String table,
    Object first, [
    String? operator,
    String? second,
  ]) => join(table, first, operator, second, JoinType.right);

  /// A cross join with [table].
  QueryBuilder crossJoin(String table) {
    _ast.joins.add(
      JoinClause(
        type: .cross,
        table: _tableName(table),
        alias: _aliasOf(table),
      ),
    );
    return this;
  }

  /// Joins the result of [sub] as [alias] on `first operator second`.
  QueryBuilder joinSub(
    Subquery sub,
    String alias,
    String first,
    String operator,
    String second, {
    JoinType type = .inner,
  }) {
    final clause =
        JoinClause(type: type, table: alias, alias: alias, subQuery: _held(sub))
          ..conditions.add(
            JoinCondition(
              first: first,
              operator: SqlTokens.operator(operator),
              second: second,
            ),
          );
    _ast.joins.add(clause);
    return this;
  }

  // ---------------------------------------------------------------------------
  // Grouping, ordering, limits, locks, unions
  // ---------------------------------------------------------------------------

  /// `GROUP BY` [columns].
  QueryBuilder groupBy(List<Object> columns) {
    _ast.groups.addAll([for (final column in columns) _kept(column)]);
    return this;
  }

  /// A raw `GROUP BY` expression.
  QueryBuilder groupByRaw(String sql) => groupBy([RawExpression(sql)]);

  /// A `HAVING` condition: `having('total', '>', 100)`.
  QueryBuilder having(
    Object column,
    String operator,
    Object? value, [
    String boolean = 'AND',
  ]) {
    _ast.havings.add(
      HavingClause(
        _kept(column),
        SqlTokens.operator(operator),
        _kept(value),
        boolean: SqlTokens.boolean(boolean),
      ),
    );
    return this;
  }

  /// [having] joined with `OR`.
  QueryBuilder orHaving(Object column, String operator, Object? value) =>
      having(column, operator, value, 'OR');

  /// A raw `HAVING` condition with `?` [bindings], joined with [boolean]
  /// (`AND` or `OR`, in any letter case).
  QueryBuilder havingRaw(
    String sql, [
    List<Object?> bindings = const [],
    String boolean = 'AND',
  ]) {
    _ast.havings.add(
      HavingClause(
        null,
        null,
        null,
        boolean: SqlTokens.boolean(boolean),
        raw: RawExpression(sql, [...bindings]),
      ),
    );
    return this;
  }

  /// [havingRaw] joined with `OR`.
  QueryBuilder orHavingRaw(String sql, [List<Object?> bindings = const []]) =>
      havingRaw(sql, bindings, 'OR');

  /// Orders by [column], `asc` or `desc`; any other direction throws.
  QueryBuilder orderBy(Object column, [String direction = 'asc']) {
    final dir = direction.toUpperCase();
    if (dir != 'ASC' && dir != 'DESC') {
      throw ArgumentError.value(
        direction,
        'direction',
        'Order direction must be asc or desc',
      );
    }
    _ast.orders.add(OrderClause(_kept(column), dir));
    return this;
  }

  /// Orders by [column], descending.
  QueryBuilder orderByDesc(Object column) => orderBy(column, 'desc');

  /// Newest first, by [column] (`created_at`).
  QueryBuilder latest([Object column = 'created_at']) =>
      orderBy(column, 'desc');

  /// Oldest first, by [column] (`created_at`).
  QueryBuilder oldest([Object column = 'created_at']) => orderBy(column, 'asc');

  /// A raw `ORDER BY` expression with `?` [bindings].
  QueryBuilder orderByRaw(String sql, [List<Object?> bindings = const []]) {
    _ast.orders.add(
      OrderClause('', '', raw: RawExpression(sql, [...bindings])),
    );
    return this;
  }

  /// Cosine distance from a bound vector, as Laravel's grammars write it.
  String _vectorDistance(String column) {
    final grammar = _db.grammarFor(_connection);
    return switch (grammar.dialect) {
      .postgres => '(${grammar.wrap(column)} <=> ?)',
      .mariadb =>
        'vec_distance_cosine(${grammar.wrap(column)}, vec_fromtext(?))',
      _ => throw StateError(
        'Vector distance queries are only supported by PostgreSQL and MariaDB.',
      ),
    };
  }

  /// Selects a vector column in a form that [Cast.vector] reads, as text on
  /// MariaDB (`vec_totext`, six significant digits). A plain `SELECT *` gives
  /// the column's little-endian float32 bytes there, which the cast reads too
  /// and which keep every digit.
  QueryBuilder selectVector(String column) {
    final grammar = _db.grammarFor(_connection);
    if (grammar.dialect != .mariadb) {
      return addSelect([column]);
    }
    final name = grammar.wrap(column);
    return selectRaw('vec_totext($name) AS $name');
  }

  /// Adds the distance from [vector] to the select list, as [alias] or
  /// `{column}_distance`.
  QueryBuilder selectVectorDistance(
    String column,
    List<num> vector, {
    String? alias,
  }) {
    final distance = _vectorDistance(column);
    final name = _db
        .grammarFor(_connection)
        .wrap(alias ?? '${column}_distance');
    return selectRaw('$distance AS $name', [jsonEncode(vector)]);
  }

  /// Keeps rows within [maxDistance] of [vector].
  QueryBuilder whereVectorDistanceLessThan(
    String column,
    List<num> vector,
    double maxDistance, {
    String boolean = 'AND',
  }) => whereRaw('${_vectorDistance(column)} <= ?', [
    jsonEncode(vector),
    maxDistance,
  ], boolean);

  /// [whereVectorDistanceLessThan] joined with `OR`.
  QueryBuilder orWhereVectorDistanceLessThan(
    String column,
    List<num> vector,
    double maxDistance,
  ) => whereVectorDistanceLessThan(column, vector, maxDistance, boolean: 'OR');

  /// Keeps rows at least [minSimilarity] alike, nearest first unless [order]
  /// is false. Cosine distance is 1 minus the similarity.
  QueryBuilder whereVectorSimilarTo(
    String column,
    List<num> vector, {
    double minSimilarity = 0.6,
    bool order = true,
  }) {
    whereVectorDistanceLessThan(column, vector, 1 - minSimilarity);
    return order ? orderByVectorDistance(column, vector) : this;
  }

  /// Nearest to [vector] first.
  QueryBuilder orderByVectorDistance(String column, List<num> vector) =>
      orderByRaw(_vectorDistance(column), [jsonEncode(vector)]);

  /// Random order: `RANDOM()`, or `RAND()` on MySQL.
  QueryBuilder inRandomOrder() => orderByRaw(
    _db.grammarFor(_connection).dialect.isMySqlFamily ? 'RAND()' : 'RANDOM()',
  );

  /// Drops every ordering, then orders by [column] when given.
  QueryBuilder reorder([Object? column, String direction = 'asc']) {
    _ast
      ..orders.clear()
      ..firstOrders = const <OrderClause>[];
    return column == null ? this : orderBy(column, direction);
  }

  /// At most [value] rows; a negative value removes the limit.
  QueryBuilder limit(int value) {
    _ast.limit = value < 0 ? null : value;
    return this;
  }

  /// Laravel's alias of [limit].
  QueryBuilder take(int value) => limit(value);

  /// Skips the first [value] rows.
  QueryBuilder offset(int value) {
    _ast.offset = value <= 0 ? null : value;
    return this;
  }

  /// Laravel's alias of [offset].
  QueryBuilder skip(int value) => offset(value);

  /// The rows of page [page] (from 1) of [perPage] rows. The offset is
  /// bounded by [Pagination.maxOffset]; [perPage] is taken as it is, as in
  /// Laravel (0 is `LIMIT 0`, a negative one no limit).
  QueryBuilder forPage(int page, [int perPage = 15]) =>
      offset(Pagination.offset(page, perPage)).limit(perPage);

  /// `FOR UPDATE`: locks the selected rows until the transaction ends.
  /// SQLite ignores it, as its writes lock the database.
  QueryBuilder lockForUpdate() {
    _ast.lock = LockMode.forUpdate;
    return this;
  }

  /// A shared lock (`FOR SHARE`, `LOCK IN SHARE MODE` on MySQL).
  QueryBuilder sharedLock() {
    _ast.lock = LockMode.shared;
    return this;
  }

  /// Appends `UNION` [other]; [all] keeps duplicates.
  ///
  /// As in Laravel, an order, a limit and an offset from before the first
  /// union are those of this query alone, and those after it of all rows.
  QueryBuilder union(Subquery other, {bool all = false}) {
    final query = _held(other);
    if (_ast.unions.isEmpty) {
      _ast
        ..firstOrders = <OrderClause>[..._ast.orders]
        ..firstLimit = _ast.limit
        ..firstOffset = _ast.offset
        ..orders.clear()
        ..limit = null
        ..offset = null;
    }
    _ast.unions.add(UnionClause(query, all: all));
    return this;
  }

  /// Appends `UNION ALL` [other].
  QueryBuilder unionAll(Subquery other) => union(other, all: true);

  /// Applies [callback] only when [condition] is true (else [otherwise]).
  QueryBuilder when(
    bool condition,
    void Function(QueryBuilder query) callback, [
    void Function(QueryBuilder query)? otherwise,
  ]) {
    if (condition) {
      refuseFuture(callback(this) as Object?);
    } else if (otherwise != null) {
      refuseFuture(otherwise(this) as Object?);
    }
    return this;
  }

  /// Applies [callback] only when [condition] is false (else [otherwise]).
  QueryBuilder unless(
    bool condition,
    void Function(QueryBuilder query) callback,
  ) => when(!condition, callback);

  /// Calls [callback] with the query and returns it, to reuse a set of
  /// conditions.
  QueryBuilder tap(void Function(QueryBuilder query) callback) {
    refuseFuture(callback(this) as Object?);
    return this;
  }

  // ---------------------------------------------------------------------------
  // Compilation
  // ---------------------------------------------------------------------------

  /// Compiled SQL for the connection's dialect (debugging / tests).
  String toSql() => _db.grammarFor(_connection).compileSelect(_ast).sql;

  /// Bindings in order (debugging / tests).
  List<Object?> getBindings() =>
      _db.grammarFor(_connection).compileSelect(_ast).bindings;

  /// SQL with bindings inlined (debugging only — never execute this).
  String toRawSql() {
    final compiled = _db.grammarFor(_connection).compileSelect(_ast);
    var index = 0;
    return compiled.sql.replaceAllMapped(RegExp(r'\?|\$\d+'), (_) {
      final value = compiled.bindings[index++];
      return switch (value) {
        null => 'NULL',
        num() => '$value',
        bool() => value ? '1' : '0',
        _ => "'${'$value'.replaceAll("'", "''")}'",
      };
    });
  }

  // ---------------------------------------------------------------------------
  // Reads
  // ---------------------------------------------------------------------------

  /// Runs the query and returns its rows as maps of column to value.
  ///
  /// This and every other read and write runs the query as it is when it is
  /// called: what is added to the builder afterwards is for its next query.
  Future<List<Map<String, Object?>>> get() => clone()._get();

  /// [get] for the models, whose builder nobody else holds: without a copy
  /// of it, and rows they read by position where the driver has them so
  /// ([ColumnRows]).
  @internal
  Future<List<Map<String, Object?>>> getRows() => _get(positional: true);

  /// [get] of a builder no caller holds.
  Future<List<Map<String, Object?>>> _get({bool positional = false}) {
    // Without a future of its own for one statement on a connection that is
    // open, as nearly every read is.
    final QueryExecutor? ready;
    try {
      ready = _db.readyExecutor(_connection);
      if (ready != null && _ast.groupLimit == null) {
        final compiled = QueryGrammar.forDialect(ready.dialect)
            .compileSelect(_ast);
        return positional
            ? ColumnSelect.run(ready, compiled.sql, compiled.bindings)
            : ready.select(compiled.sql, compiled.bindings);
      }
    } catch (error, stack) {
      return Future.error(error, stack);
    }
    return _getInSteps(ready, positional: positional);
  }

  /// [_get] of a query with a limit per parent, or whose connection has to be
  /// opened: [ready] is null.
  Future<List<Map<String, Object?>>> _getInSteps(
    QueryExecutor? ready, {
    required bool positional,
  }) async {
    final executor = ready ?? await _db.executor(_connection);
    // An eager load's limit per parent (ModelQuery.readPerParent).
    final grouped = _ast.groupLimit != null;
    if (grouped) {
      await _requireWindowFunctions(executor);
    }
    final compiled = QueryGrammar.forDialect(executor.dialect)
        .compileSelect(_ast);
    if (grouped) {
      return [
        for (final row in await executor.select(
          compiled.sql,
          compiled.bindings,
        ))
          {
            for (final MapEntry(:key, :value) in row.entries)
              if (!key.startsWith(GroupLimit.reservedPrefix)) key: value,
          },
      ];
    }
    return positional
        ? ColumnSelect.run(executor, compiled.sql, compiled.bindings)
        : executor.select(compiled.sql, compiled.bindings);
  }

  static final RegExp _mariaDbPrefix = RegExp(r'^5\.5\.5-');

  /// The server version of each driver, once read: it is not read again
  /// for the driver's later connections (a failover behind the same driver
  /// keeps the first answer).
  static final Expando<String> _serverVersions = Expando('server version');

  /// The version read running for each driver, shared by the queries that
  /// need it meanwhile (a [SharedResult], so a failure reaches each of them
  /// whatever its zone) and forgotten when it ends.
  static final Expando<SharedResult<String>> _versionReads = Expando(
    'server version read',
  );

  /// The version of the server [executor] reads from.
  Future<String> _serverVersion(QueryExecutor executor) async {
    final driver = await _db.connection(_connection);
    if (_serverVersions[driver] case final version?) {
      return version;
    }
    Future<String> read() async => _serverVersions[driver] =
        '${(await executor.select(executor.dialect == .sqlite ? 'SELECT sqlite_version() AS v' : 'SELECT VERSION() AS v')).first['v']}';
    if (Zone.current[DatabaseManager.transactionKey] != null) {
      // A read started outside the transaction may wait for the connection
      // it holds: read on that connection instead. Work left over from a
      // transaction that has ended still sees the key, and its executor only
      // throws: that error is not one to share.
      return read();
    }
    final pending = _versionReads[driver] ??= SharedResult.detached(
      read,
      name: 'server version',
    );
    try {
      return await pending.value;
    } finally {
      if (identical(_versionReads[driver], pending)) {
        _versionReads[driver] = null;
      }
    }
  }

  /// Throws an [UnsupportedError] when the server of [executor] has no
  /// window functions, which an eager load's limit per parent needs;
  /// PostgreSQL always has them.
  Future<void> _requireWindowFunctions(QueryExecutor executor) async {
    final dialect = executor.dialect;
    if (dialect == .postgres) {
      return;
    }
    final version = await _serverVersion(executor);
    final needed = _windowFunctionsNeed(dialect, version);
    if (needed != null) {
      throw UnsupportedError(
        'A limit or offset in an eager-load constraint applies to each '
        'parent through window functions, which this server ($version) '
        'does not have: it needs $needed or later. Upgrade the server, or '
        "eager load without the limit and keep the first models of each "
        "parent's relation in Dart.",
      );
    }
  }

  /// The server a limit per parent needs (`MySQL 8.0.2`), when [version] (as
  /// `VERSION()` or `sqlite_version()` gives it) of a [dialect] server has
  /// no window functions; null when it has them or cannot be read.
  static String? _windowFunctionsNeed(SqlDialect dialect, String version) {
    final mariaDb =
        dialect == .mariadb || version.toLowerCase().contains('mariadb');
    // MariaDB once announced itself as `5.5.5-10.x` to old clients.
    final text = mariaDb ? version.replaceFirst(_mariaDbPrefix, '') : version;
    final match = RegExp(r'^(\d+)\.(\d+)(?:\.(\d+))?').firstMatch(text);
    if (match == null) {
      return null;
    }
    final (minimum, name) = switch (dialect) {
      .sqlite => ((3, 25, 0), 'SQLite 3.25'),
      _ when mariaDb => ((10, 2, 0), 'MariaDB 10.2'),
      _ => ((8, 0, 2), 'MySQL 8.0.2'),
    };
    final (major, minor, patch) = (
      int.parse(match[1]!),
      int.parse(match[2]!),
      int.parse(match[3] ?? '0'),
    );
    final older = major != minimum.$1
        ? major < minimum.$1
        : minor != minimum.$2
        ? minor < minimum.$2
        : patch < minimum.$3;
    return older ? name : null;
  }

  /// The first row, or null.
  Future<Map<String, Object?>?> first() async {
    final rows = await clone().limit(1)._get();
    return rows.isEmpty ? null : rows.first;
  }

  /// The first row; throws [RecordNotFoundException] (a 404) without one.
  Future<Map<String, Object?>> firstOrFail() async {
    final row = await first();
    if (row == null) {
      throw const RecordNotFoundException();
    }
    return row;
  }

  /// Exactly one row, else [RecordNotFoundException] / [MultipleRecordsFoundException].
  Future<Map<String, Object?>> sole() async {
    final rows = await clone().limit(2)._get();
    if (rows.isEmpty) {
      throw const RecordNotFoundException();
    }
    if (rows.length > 1) {
      throw MultipleRecordsFoundException(rows.length);
    }
    return rows.first;
  }

  /// The row whose [column] (`id`) is [id], or null. It has to meet the
  /// query's own conditions too, all of them when they hold an `OR`, and to
  /// be a row of the whole union when it has one.
  Future<Map<String, Object?>?> find(Object? id, {String column = 'id'}) =>
      (_keyset()
            .._nestWheresHoldingOr()
            ..where(_ast.unions.isEmpty ? column : _rowName(column), id))
          .first();

  /// The value of [column] in the first row, or null.
  ///
  /// Under `strict-inference`, `T` needs a type to come from: a declared
  /// variable (`final String? title = await q.value('title');`) or a type
  /// argument (`q.value<String>('title')`). `final title = await
  /// q.value('title');` gives it none.
  Future<T?> value<T>(Object column) async {
    final name = columnName(column, 'column');
    // As it is now, for the second query too.
    final query = clone().limit(1);
    if (_readsSelected([name])) {
      final row = (await query._get()).firstOrNull;
      final key = _nameInRow(name);
      if (row == null || row.containsKey(key)) {
        return row?[key] as T?;
      }
    }
    final row = (await query.select([name])._get()).firstOrNull;
    return row?.values.first as T?;
  }

  /// Values of [column]; keyed by [key] when given.
  Future<Object> pluck(Object column, [Object? key]) async {
    return _pluck(
      columnName(column, 'column'),
      key == null ? null : columnName(key, 'key'),
    );
  }

  Future<Object> _pluck(String column, String? key) async {
    final value = _namedPath(column, 'pluck_value');
    final columnName = _nameInRow(value);
    var by = key == null ? null : _namedPath(key, 'pluck_key');
    if (by != null &&
        _nameInRow(by) == columnName &&
        _withTable(by) != _withTable(value)) {
      // The rows would have one name for both (`posts.id`, `users.id`).
      final other = columnName == 'pluck_key' ? 'pluck_by' : 'pluck_key';
      by = '${by.split(_as).first.trim()} as $other';
    }
    // As it is now, for the second query too.
    final query = clone();
    var isSelected = _readsSelected([value, ?by]);
    if (!isSelected && by != null && _selectsAlias(value, beside: by)) {
      // The rows have another column under the name of the key, and [value] is
      // nowhere but in this select: the key is asked for beside it once more.
      by = '$by as ${columnName == 'pluck_key' ? 'pluck_by' : 'pluck_key'}';
      query.addSelect([by]);
      isSelected = true;
    }
    final keyName = by == null ? null : _nameInRow(by);
    List<Map<String, Object?>>? rows;
    if (isSelected) {
      rows = await query._get();
      if (rows.isNotEmpty &&
          !(rows.first.containsKey(columnName) &&
              (keyName == null || rows.first.containsKey(keyName)))) {
        rows = null;
      }
    }
    rows ??= await query.select([value, ?by])._get();
    if (keyName == null) {
      return [for (final row in rows) row[columnName]];
    }
    return {for (final row in rows) row[keyName]: row[columnName]};
  }

  /// Whether [select] gives something the alias [name], and has the column
  /// [beside], written with its table, which has another name.
  bool _selectsAlias(String name, {required String beside}) {
    final dot = beside.lastIndexOf('.');
    final column = beside.substring(dot + 1);
    if (dot < 0 ||
        column.toLowerCase() == name.toLowerCase() ||
        _ast.unions.isNotEmpty ||
        !_readsSelected([name])) {
      return false;
    }
    final selected = Projection(_ast.columns, _ast.tableName, dialect: dialect);
    return selected.isAlias(name) &&
        (selected.sources[beside] == column ||
            selected.wildcards.contains(beside.substring(0, dot)));
  }

  /// Whether [select] names one of [columns], and gives the others with it:
  /// then [pluck] and [value] read its rows, as Laravel does, for it may be
  /// the alias of an expression (`count(*) as n`). Otherwise [columns] are
  /// selected in its place. So is one with its table when the rows have its
  /// name for another column as well, which Laravel would give.
  bool _readsSelected(List<String> columns) {
    if (_ast.columns.isEmpty) {
      return false;
    }
    final selected = Projection(_ast.columns, _ast.tableName, dialect: dialect);
    var isNamed = false;
    for (final column in columns) {
      final bool isListed;
      if (column.contains('->') || _as.hasMatch(column)) {
        // Of two entries with one name the rows have the later.
        final at = _ast.columns.lastIndexOf(column);
        isListed = at >= 0;
        if (!isListed ||
            (at + 1 < _ast.columns.length &&
                Projection(
                  _ast.columns.sublist(at + 1),
                  _ast.tableName,
                  dialect: dialect,
                ).mayName(_nameInRow(column)))) {
          return false;
        }
      } else if (column.contains('.')) {
        isListed = selected.sources.containsKey(column);
        if (!selected.holdsAlone(column, hasJoins: _ast.joins.isNotEmpty)) {
          return false;
        }
      } else {
        isListed = selected.outputs.contains(column);
        if (!isListed && selected.wildcards.isEmpty) {
          return false;
        }
      }
      isNamed = isNamed || isListed || !_ast.isRelationsOwn;
    }
    return isNamed;
  }

  /// Whether the rows have [column], written with its table, under its name for
  /// certain: what a scope selects under the same name may be another column.
  @internal
  bool showsColumn(String column) => Projection(
    _ast.columns.isEmpty ? const ['*'] : _ast.columns,
    _ast.tableName,
    dialect: dialect,
  ).holdsAlone(column, hasJoins: _ast.joins.isNotEmpty);

  /// [column] as [name] when it is a JSON path (`meta->lang`), or the number of
  /// a row in SQLite, without an alias: each database names the column of a path
  /// in its own way, and SQLite that number by the key of the table.
  String _namedPath(String column, String name) =>
      (column.contains('->') ||
              Projection.rowNumber.hasMatch(column) &&
                  dialect == SqlDialect.sqlite) &&
          !_as.hasMatch(column)
      ? '$column as $name'
      : column;

  /// [column] with the table of this query before it unless it names one, and
  /// without its alias.
  String _withTable(String column) {
    final path = column.split(_as).first.trim();
    return path.contains('.') ? path : '${_ast.tableName}.$path';
  }

  /// What a row calls [column]: its alias, or its name without the table.
  static String _nameInRow(String column) {
    final parts = column.split(_as);
    return parts.length > 1 ? parts.last.trim() : column.split('.').last;
  }

  /// The word before an alias, as [QueryGrammar] reads it.
  static final RegExp _as = RegExp(r'\s+as\s+', caseSensitive: false);

  /// Whether any row matches.
  Future<bool> exists() async {
    final query = _ast.clone();
    final executor =
        _db.readyExecutor(_connection) ?? await _db.executor(_connection);
    final compiled = QueryGrammar.forDialect(executor.dialect)
        .compileExists(query);
    final rows = await executor.select(compiled.sql, compiled.bindings);
    final value = rows.first.values.first;
    return value == true || value == 1 || value == 't';
  }

  /// Whether no row matches.
  Future<bool> doesntExist() async => !(await exists());

  /// The number of matching rows, or of non-null values of [column].
  ///
  /// This and the other aggregates read the rows of a union, or of a query
  /// with `having`, as a subquery: [column] is then one the query selects,
  /// and its limit and offset hold. Without a [column], the rows of a
  /// [distinct] query are its distinct ones (Laravel counts them all).
  /// With [groupBy] alone it is, as in Laravel, the count of the first
  /// group; [paginate] tells the number of groups.
  Future<int> count([Object column = '*']) async =>
      (_numeric(await _aggregate('count', column)) ?? 0).toInt();

  /// `where(column, value)`, and `where(except, '<>', excepted)` where [except]
  /// is given, `.count()` on [table] of [db]: what `exists` and `unique` ask
  /// with every request, without a query made for it. The rows are for
  /// [countIn]. The values are texts or numbers.
  @internal
  static Future<List<Map<String, Object?>>> countRowsWith(
    DatabaseManager db,
    String table,
    String column,
    Object value, [
    String? except,
    Object? excepted,
  ]) {
    Future<List<Map<String, Object?>>> ask(QueryExecutor executor) {
      final dialect = executor.dialect;
      final sql = WriteTexts.of(dialect).count(table, column, except, () {
        final query = QueryBuilder(db, table)..where(column, value);
        if (except != null) {
          query.where(except, '<>', excepted);
        }
        query._ast.aggregate = const AggregateClause('count', '*');
        return QueryGrammar.forDialect(dialect).compileSelect(query._ast).sql;
      })!;
      return executor.select(sql, [value, if (except != null) excepted]);
    }

    final ready = db.readyExecutor();
    return ready == null ? db.executor().then(ask) : ask(ready);
  }

  /// The count in the [rows] of [countRowsWith].
  @internal
  static int countIn(List<Map<String, Object?>> rows) =>
      rows.isEmpty ? 0 : (_numeric(rows.first['aggregate']) ?? 0).toInt();

  /// The sum of [column], `0` without rows (Laravel's `sum`: `$result ?: 0`).
  ///
  /// The type stays nullable for compatibility; it is never `null`.
  Future<num?> sum(Object column) async =>
      _numeric(await _aggregate('sum', column)) ?? 0;

  /// The average of [column], or null without rows.
  Future<num?> avg(Object column) async =>
      _numeric(await _aggregate('avg', column));

  /// The smallest value of [column], or null without rows: the driver's
  /// value as it is (a `decimal` column on PostgreSQL or MySQL is a string),
  /// as Laravel's `min`.
  Future<Object?> min(Object column) => _aggregate('min', column);

  /// The largest value of [column], or null without rows; see [min].
  Future<Object?> max(Object column) => _aggregate('max', column);

  /// An aggregate's value as a number, by Laravel's `numericAggregate`
  /// rule: a number as it is; a string (PostgreSQL's `numeric`, MySQL's
  /// `DECIMAL`, which `SUM` and `AVG` return) an `int` without a `.` and a
  /// `double` with one. An integer string beyond 64 bits becomes a
  /// `double`, as PHP's `(int)` cannot hold it either.
  static num? _numeric(Object? value) => switch (value) {
    null => null,
    final num n => n,
    final String s when !s.contains('.') => int.tryParse(s) ?? double.parse(s),
    final String s => double.parse(s),
    _ => throw StateError(
      'An aggregate returned ${value.runtimeType}, not a number: $value',
    ),
  };

  Future<Object?> _aggregate(String function, Object column) {
    final aggregate = AggregateClause(function, column);
    if (_ast.unions.isNotEmpty || _ast.havings.isNotEmpty) {
      final rows = _ast.clone();
      if (rows.limit == null && rows.offset == null) {
        // Which rows there are does not depend on their order.
        rows.orders.clear();
      }
      return _runAggregate(_over(rows, aggregate));
    }
    final query = _allRows();
    return _runAggregate(
      // `COUNT(DISTINCT *)` is not SQL.
      query.distinct && column == '*'
          ? _over(query, aggregate)
          : (query..aggregate = aggregate),
    );
  }

  /// The number of rows [paginate] walks, those of every page: what the
  /// query returns without its limit and offset, as Laravel's
  /// `getCountForPagination`. Laravel counts a [distinct] query without
  /// its `DISTINCT`, and so tells pages it does not have.
  Future<int> _countForPagination() async {
    final query = _allRows();
    const count = AggregateClause('count', '*');
    final total = await _runAggregate(
      query.distinct ||
              query.groups.isNotEmpty ||
              query.havings.isNotEmpty ||
              query.unions.isNotEmpty ||
              // One row of all of them, also of none.
              query.columns.any(
                (column) => QueryGrammar.givesOneRow(column, dialect: dialect),
              )
          ? _over(query, count)
          : (query..aggregate = count),
      // PostgreSQL refuses to lock what an aggregate reads, and the page
      // locks its own rows. MySQL and MariaDB lock what they count, as in
      // Laravel: without the lock the count would read the transaction's
      // snapshot, and the page the rows as they are now.
      unlockOnPostgres: query,
    );
    return (_numeric(total) ?? 0).toInt();
  }

  /// A copy of the query without its order, limit and offset.
  QueryAst _allRows() => _ast.clone()
    ..orders.clear()
    ..limit = null
    ..offset = null;

  static final RegExp _asAlias = RegExp(r'\s+as\s+', caseSensitive: false);

  static final RegExp _bareName = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

  /// [aggregate] over the rows that [rows] returns, as a subquery.
  static QueryAst _over(QueryAst rows, AggregateClause aggregate) {
    var column = aggregate.column;
    if (rows.columns.isEmpty && rows.unions.isEmpty) {
      // `*` would select the joined tables' columns too, and MySQL refuses
      // a subquery with two columns of one name. As in Laravel, an
      // aggregate of a column selects that one, and the count of a page
      // (here `count()` too) the columns of the query's own table.
      if (column is String && column.contains('->')) {
        // The value of a JSON path has no name of its own to be read by.
        rows.columns.add('$column as aggregate_value');
        column = 'aggregate_value';
      } else if ((column is String && column != '*') ||
          (column is RawExpression && _bareName.hasMatch(column.sql))) {
        // Raw SQL other than a name has none to be read by: it reads the
        // columns below. Laravel selects it as well, and fails.
        rows.columns.add(column);
      } else if (rows.joins.isNotEmpty && !rows.distinct) {
        // The alias may be in the table's name: `posts as p`.
        final name = rows.tableAlias ?? rows.table.split(_asAlias).last.trim();
        rows.columns.add('$name.*');
      }
    }
    return QueryAst('aggregate_table')
      ..fromSubQuery = rows
      ..distinct = rows.distinct && column != '*'
      ..aggregate = AggregateClause(aggregate.function, column);
  }

  /// The value of the aggregate [query]; [unlockOnPostgres], it or its
  /// subquery, loses its lock there.
  Future<Object?> _runAggregate(
    QueryAst query, {
    QueryAst? unlockOnPostgres,
  }) async {
    final executor =
        _db.readyExecutor(_connection) ?? await _db.executor(_connection);
    if (executor.dialect == .postgres) {
      unlockOnPostgres?.lock = LockMode.none;
    }
    final compiled = QueryGrammar.forDialect(executor.dialect)
        .compileSelect(query);
    final rows = await executor.select(compiled.sql, compiled.bindings);
    return rows.isEmpty ? null : rows.first['aggregate'];
  }

  /// A page of [perPage] rows with the total count, in Laravel's paginator
  /// JSON. [page] defaults to the request's `?page=` ([pageName]), [path] to
  /// the request path; [query] is kept in the page links.
  ///
  /// A [page] of 0 reads the request's, one below 1 is page 1, and one
  /// beyond the last is an empty page with the same metadata (its offset
  /// bounded by [Pagination.maxOffset]); [perPage] is read as at least 1
  /// and at most [Pagination.maxPerPage].
  ///
  /// The first page is read before it is counted, and one that is not full
  /// is not counted: its rows are the total. The count comes first on a
  /// later page, and for a query that is grouped, distinct or a union, that
  /// has a `having`, raw SQL in the selection or the order, or a row lock.
  ///
  /// The total of a query that is grouped, distinct, a union, has a `having`
  /// or selects an aggregate is the number of rows it returns, counted as a
  /// subquery:
  /// MySQL and MariaDB refuse one that selects two columns of one name.
  Future<LengthAwarePaginator<Map<String, Object?>>> paginate({
    int? page,
    int perPage = 15,
    String? path,
    String pageName = 'page',
    Map<String, String> query = const {},
  }) => clone()._page(page, perPage, path, pageName, query, positional: false);

  /// [paginate] for the models, over [getRows].
  @internal
  Future<LengthAwarePaginator<Map<String, Object?>>> paginateRows({
    required int? page,
    required int perPage,
    required String path,
    required String pageName,
    required Map<String, String> query,
  }) => _page(page, perPage, path, pageName, query, positional: true);

  /// A JSON response for a page of explicitly selected database columns.
  /// Like [select] followed by [paginate], on a copy of this query.
  /// Supply a non-empty list of plain column names chosen by the application.
  /// Unions have independent select lists and are refused.
  /// These are raw database values. No model visibility rules, casts,
  /// accessors or relations apply, and on the builder of a model query
  /// (`ModelQuery.builder`) neither do its global scopes or soft deletes: a
  /// hidden column that [columns] names is sent, and so is a trashed row.
  /// Never pass a list of columns that comes from the request.
  ///
  /// Throws an [ArgumentError] when [columns] is empty or holds anything
  /// but plain column names (a table qualifier is allowed), and a
  /// [StateError] on a query with a union, both before a statement runs.
  Future<Response> paginateJson({
    required List<String> columns,
    int? page,
    int perPage = 15,
    String? path,
    String pageName = 'page',
    Map<String, String> query = const {},
  }) async {
    final selected = List<String>.of(columns);
    if (selected.isEmpty || !selected.every(SqlIdentifier.isValid)) {
      throw ArgumentError.value(
        columns,
        'columns',
        'Expected plain column names',
      );
    }
    if (_ast.unions.isNotEmpty) {
      throw StateError('paginateJson cannot replace the columns of a union.');
    }
    final result = await clone()
        .select(selected)
        ._page(page, perPage, path, pageName, query, positional: true);
    return Response.json(result.toJson());
  }

  /// Whether the first page may be read before it is counted.
  ///
  /// Not where raw SQL in the selection or the order may hold an aggregate,
  /// a `DISTINCT` or a function that returns a set: the count need not be
  /// the number of rows. Nor where the rows are counted as a subquery,
  /// though that is their number: a selection which only the subquery
  /// refuses would fail once there is a full page of rows, and not before.
  /// A locked query is left out as its count locks too: every matching row
  /// on MySQL, which a page alone does not.
  bool get _readsFirstPageFirst =>
      !_ast.distinct &&
      _ast.groups.isEmpty &&
      _ast.havings.isEmpty &&
      _ast.unions.isEmpty &&
      _ast.lock == LockMode.none &&
      !_ast.columns.any((column) => column is RawExpression) &&
      !_ast.orders.any((o) => o.raw != null || o.column is RawExpression);

  Future<LengthAwarePaginator<Map<String, Object?>>> _page(
    int? page,
    int perPage,
    String? path,
    String pageName,
    Map<String, String> query, {
    required bool positional,
  }) async {
    final current = Pagination.pageNumber(page, pageName);
    final size = Pagination.pageSize(perPage);
    final base = path ?? Pagination.resolvePath();
    final int total;
    final List<Map<String, Object?>> items;
    if (current == 1 && _readsFirstPageFirst) {
      // The rows first: a first page that is not full is all of them, and
      // the count is one round trip more to read what is known.
      final first = clone().forPage(1, size);
      items = await first._get(positional: positional);
      // At least the rows just read, should some be deleted in between.
      total = items.length < size
          ? items.length
          : math.max(items.length, await first._countForPagination());
    } else {
      total = await _countForPagination();
      items = total == 0
          ? <Map<String, Object?>>[]
          : await clone().forPage(current, size)._get(positional: positional);
    }
    return LengthAwarePaginator(
      items: items,
      total: total,
      perPage: size,
      currentPage: current,
      path: base,
      pageName: pageName,
      query: query,
    );
  }

  /// A page of [perPage] rows without counting the total: one query, links
  /// to the next and previous page only. Arguments as [paginate].
  Future<SimplePaginator<Map<String, Object?>>> simplePaginate({
    int? page,
    int perPage = 15,
    String? path,
    String pageName = 'page',
    Map<String, String> query = const {},
  }) async {
    final current = Pagination.pageNumber(page, pageName);
    final size = Pagination.pageSize(perPage);
    final base = path ?? Pagination.resolvePath();
    final rows = await clone()
        .offset(Pagination.offset(current, size))
        .limit(size + 1)
        ._get();
    final hasMore = rows.length > size;
    return SimplePaginator(
      items: hasMore ? rows.sublist(0, size) : rows,
      perPage: size,
      currentPage: current,
      hasMorePages: hasMore,
      path: base,
      pageName: pageName,
      query: query,
    );
  }

  /// Keyset pagination over the builder's `orderBy` columns. They are
  /// required: without them, or with a raw order, it is a [StateError]. And
  /// each must be a column of the rows under its own name: where it is not
  /// (not selected, selected under an alias, written in another case, a
  /// path into a JSON column), a page that holds rows is a [StateError]
  /// naming it, whether or not it would issue a cursor. So it is over a join
  /// where the selection names another table's column of that name, and where
  /// the numbers of a page do not lie behind its cursor.
  ///
  /// A walk by `next_cursor` visits every row only when the ordered columns
  /// together are unique and hold no `NULL` (`orderBy('id')`). A cursor
  /// made from a row that holds a value is compared with `<` or `>`, which
  /// is not true for `NULL`: the rows that hold `NULL` in an ordered column
  /// are left out where the database sorts `NULL` after the values
  /// (descending on SQLite, MySQL and MariaDB, ascending on PostgreSQL;
  /// going back by `prev_cursor`, the other way round). A cursor made from
  /// a row that holds `NULL` gives the rows the database sorts after that
  /// row.
  ///
  /// With or without `NULL`, a walk ends when each cursor it issues is read
  /// back as the values of the row it was made from. A cursor holds a
  /// row's value as it is, a date and a [BigInt] as text ([Cursor.held]),
  /// and [Cursor.encode] writes numbers, text, booleans and null, which
  /// [Cursor.decode] reads back as they were written. For a date, the
  /// built-in drivers return the database's own text of it (in a
  /// [DatabaseDateTime] on PostgreSQL); a driver of another package
  /// returns the same, or a [DateTime], which is held to the microsecond.
  /// A page whose first or last row holds another value in an ordered
  /// column (bytes, a list, a map, an object of the driver, a number that
  /// is not finite) is read, and its cursors can be passed on in code;
  /// writing such a cursor ([CursorPaginator.toJson]) is a [StateError].
  ///
  /// [perPage] is read as at least 1 and at most [Pagination.maxPerPage].
  ///
  /// A cursor that is not one of this query is read as no cursor, the
  /// first page: one without a value for an ordered column or, when it was
  /// read from text, with a list or a map as one. A cursor whose value is
  /// of another type than its column is answered in one of two ways. Where the database refuses the
  /// value's text ([DatabaseManager.isRefusedValue]: PostgreSQL for a word
  /// and an integer or a date column, MySQL for a text that is no date and
  /// a date column), the cursor is read as no cursor: that costs a second
  /// statement and one warning in the log for each such request (the
  /// warnings are not limited in number). Where the database compares
  /// across types (SQLite; MySQL and MariaDB for most types), the page is
  /// the one of its own comparison. Any other failure of the statement is
  /// thrown. The codes of a refused value do not tell who raised them: an
  /// expression of the query that raises one of them on a page read from a
  /// cursor is answered the same way (`PostgresDriver.refusedValueCodes`,
  /// `MySqlDriver.isRefusedValue`).
  ///
  /// On PostgreSQL, inside a transaction, each page read from a cursor is
  /// read in a savepoint, as a refused statement would end the transaction.
  Future<CursorPaginator<Map<String, Object?>>> cursorPaginate({
    int perPage = 15,
    Cursor? cursor,
    String? path,
    String cursorName = 'cursor',
    Map<String, String> query = const {},
  }) => _keyset()._cursorPage(perPage, cursor, path, cursorName, query);

  Future<CursorPaginator<Map<String, Object?>>> _cursorPage(
    int perPage,
    Cursor? cursor,
    String? path,
    String cursorName,
    Map<String, String> query,
  ) async {
    final base = path ?? Pagination.resolvePath();
    final size = Pagination.pageSize(perPage);
    final expression = _ast.orders
        .where((o) => o.raw != null || o.column is! String)
        .firstOrNull;
    if (_ast.orders.isEmpty || expression != null) {
      throw CursorOrderError(
        'cursorPaginate() requires orderBy() on unique columns.',
        expression,
      );
    }
    final columns = [for (final o in _ast.orders) o.column as String];
    var from = (cursor ?? Pagination.resolveCursor(cursorName))?.forColumns(
      columns,
    );
    List<Map<String, Object?>> rows;
    try {
      rows = await _cursorRows(from, size);
    } on QueryException catch (error) {
      // A value whose text the database refused as its column's type (a
      // word for an integer column on PostgreSQL): not a cursor of this
      // query. Any other failure, and any failure of a page read without a
      // cursor, is thrown as it is.
      if (from == null ||
          !await _db.isRefusedValue(error, connection: _connection)) {
        rethrow;
      }
      await _db.reportRefusedCursorValue(
        error,
        columns: columns,
        connection: _connection,
      );
      from = null;
      rows = await _cursorRows(null, size);
    }
    // Every page with rows, also one that issues no cursor: a query whose
    // rows lack an ordered column is told so before its table outgrows a
    // page. Only the keys of the row are looked at, not what they hold.
    final keys = rows.isEmpty
        ? const <String>[]
        : [for (final order in _ast.orders) _cursorKey(rows.first, order)];
    if (rows.isNotEmpty && _ast.joins.isNotEmpty) {
      for (final order in _ast.orders) {
        _refuseNamesake(order, 'cursorPaginate()');
      }
    }
    final forward = from?.pointsToNext ?? true;
    final offset = _ast.offset ?? 0;
    if (!forward && offset > 0) {
      // As many rows as the offset passes over are the furthest of those
      // before the cursor. A page that is not full holds them all; before a
      // full one there may be more: the same rows are asked for behind the
      // offset, and as many as there are belong to the page.
      final kept = rows.length > size
          ? (await _cursorRows(from, size, offset: offset)).length
          : rows.length - offset;
      rows = rows.sublist(0, kept.clamp(0, rows.length));
    }
    final hasMore = rows.length > size;
    if (hasMore) {
      rows = rows.sublist(0, size);
    }
    if (!forward) {
      rows = rows.reversed.toList();
    }
    Cursor? make(Map<String, Object?> row, bool next) => Cursor({
      for (final (i, column) in columns.indexed)
        column: Cursor.held(row[keys[i]]),
    }, pointsToNext: next);
    if (from != null && rows.isNotEmpty && _ast.joins.isNotEmpty) {
      // The row furthest from the cursor lies behind it, or the next page
      // would be this one again, and so on without end.
      final last = make(forward ? rows.last : rows.first, forward)!.values;
      final bound = from.values;
      // The first column that differs decides, where it can be compared.
      final order = _ast.orders
          .where((order) => last[order.column] != bound[order.column])
          .firstOrNull;
      final back = switch ((last[order?.column], bound[order?.column])) {
        (final num a, final num b) =>
          (order!.direction == 'ASC') == forward ? a < b : a > b,
        _ => order == null,
      };
      if (back) {
        throw CursorOrderError(
          'cursorPaginate() does not get on: the rows after the cursor do not '
          'lie behind it in [${columns.join(', ')}]. Over a join, select the '
          'ordered columns and no other of their names.',
          _ast.orders.first,
        );
      }
    }
    final next = rows.isEmpty
        ? null
        : (forward
              ? (hasMore ? make(rows.last, true) : null)
              : make(rows.last, true));
    final prev = rows.isEmpty
        ? null
        : (forward
              ? (from == null ? null : make(rows.first, false))
              : (hasMore ? make(rows.first, false) : null));
    return CursorPaginator(
      items: rows,
      perPage: size,
      nextCursor: next,
      previousCursor: prev,
      path: base,
      cursorName: cursorName,
      query: query,
    );
  }

  /// The key of [row] that holds the ordered column of [order]: that name,
  /// or its part after the last dot (`posts.id` is read from `id`).
  ///
  /// A row without such a key gives no cursor, and is a [StateError]: the
  /// column was not selected, was selected under another name, is written
  /// in another case than the database returns it, or is a path into a
  /// JSON column. What the entry holds is not looked at: `null` and any
  /// other value are the row's value of the column.
  static String _cursorKey(Map<String, Object?> row, OrderClause order) {
    final column = order.column as String;
    if (row.containsKey(column)) {
      return column;
    }
    final name = _rowName(column);
    if (row.containsKey(name)) {
      return name;
    }
    throw CursorOrderError(
      'cursorPaginate() needs each ordered column in the rows under its own '
      'name, and [$column] is not one of their columns '
      '(${row.keys.join(', ')}). Select it, without an alias, and order by '
      'the name as the database returns it.',
      order,
    );
  }

  /// Refuses an [order] by a column whose name is that of another table's in
  /// the rows (`posts.id` where `authors.id` is selected): the last entry of
  /// the selection that has the name gives the value. One that is not known
  /// to be another column passes: a wildcard, an expression or another
  /// column under that alias, one that a join holds equal.
  void _refuseNamesake(OrderClause order, String method) {
    final column = (order.column as String).toLowerCase();
    if (!column.contains('.')) {
      return;
    }
    final name = _rowName(column);
    final entries = [
      for (final entry in _ast.columns)
        if (entry is RawExpression)
          for (final part in Projection.parts(
            Projection.withoutComments(entry.sql, dialect: dialect),
            backslashEscapes: dialect?.isMySqlFamily ?? false,
          ))
            RawExpression(part)
        else
          entry,
    ];
    for (final entry in entries.reversed) {
      final read = Projection([entry], _ast.tableName, dialect: dialect);
      if (read.outputs.isEmpty) {
        // A function gives its own name, or its text: never this one.
        final sql = entry is RawExpression ? entry.sql : '$entry';
        final function = _function.firstMatch(sql)?.group(1)?.toLowerCase();
        if (function == null || function == name || function == 'cast') {
          return;
        }
        continue;
      }
      final written = (entry is RawExpression ? entry.sql : '$entry')
          .replaceAll(RegExp('[`"]'), '')
          .toLowerCase();
      if (read.outputs.single.toLowerCase() != name) {
        continue;
      }
      final source = read.sources.keys.firstOrNull?.toLowerCase();
      if (source != null &&
          _rowName(source) == name &&
          // A bare name is that of whichever table has it.
          written.contains(source) &&
          source != column &&
          !column.endsWith('.$source') &&
          !_joinedAsEqual(source, column)) {
        throw CursorOrderError(
          '$method needs the column it goes on by in the rows, and the '
          '[$name] of the rows is [$source], not [${order.column}]. Select '
          '[${order.column}], and the other one under an alias.',
          order,
        );
      }
      return;
    }
  }

  // `DISTINCT (id)` and `ALL (id)` are the column, as `CAST(id AS ...)` is.
  static final RegExp _function = RegExp(
    r'^\s*(?!(?:distinct|all)\b)(?:\w+\.)?(\w+)\s*\(',
    caseSensitive: false,
  );

  /// Whether an inner join holds the columns [a] and [b] equal.
  bool _joinedAsEqual(String a, String b) => _ast.joins.any(
    (join) =>
        join.type == JoinType.inner &&
        join.conditions.every((on) => on.boolean == 'AND') &&
        join.conditions.any((on) {
          final sides = {
            '${on.first}'.toLowerCase(),
            '${on.second}'.toLowerCase(),
          };
          return !on.isValue &&
              on.operator == '=' &&
              sides.contains(a) &&
              sides.contains(b);
        }),
  );

  /// The [size] + 1 rows after [cursor] (before it, in reversed order, for
  /// a cursor that points to the previous items), or the first ones
  /// without a cursor. Those after a cursor begin behind [offset] of them.
  Future<List<Map<String, Object?>>> _cursorRows(
    Cursor? cursor,
    int size, {
    int? offset,
  }) async {
    final q = clone();
    if (cursor == null) {
      return q.limit(size + 1)._get();
    }
    final orders = [
      for (final o in _ast.orders)
        cursor.pointsToNext
            ? o
            : OrderClause(o.column, o.direction == 'ASC' ? 'DESC' : 'ASC'),
    ];
    q._ast
      // The first page has passed over it; the cursor goes on from there.
      ..offset = offset
      ..orders.clear()
      ..orders.addAll(orders);
    final dialect = (await _db.executor(_connection)).dialect;
    q._nestWheresHoldingOr();
    _cursorConditions(
      q,
      orders,
      cursor,
      0,
      // SQLite and MySQL sort NULL below every value, PostgreSQL above.
      nullsLowest: dialect != SqlDialect.postgres,
    );
    q.limit(size + 1);
    // On PostgreSQL a refused statement aborts the transaction it is in:
    // inside one, the page is read in a savepoint.
    return dialect == SqlDialect.postgres && _db.inTransactionOn(_connection)
        ? _db.transaction(q._get, connection: _connection)
        : q._get();
  }

  /// Laravel's cursor conditions (`paginateUsingCursor`) from the ordered
  /// column [i] on, added to [builder] as one group: the row comes after
  /// the cursor's in that column, or holds the same value there and
  /// satisfies the conditions of the columns that follow,
  /// `(a > ? OR (a = ? AND (b > ?)))`.
  ///
  /// A `null` in the cursor is compared as the database sorts it: with
  /// [nullsLowest] (`NULL` sorts below every value) every value comes
  /// after `NULL` in an ascending column and none in a descending one, and
  /// the other way round without it; "the same value" is `IS NULL`.
  void _cursorConditions(
    QueryBuilder builder,
    List<OrderClause> orders,
    Cursor cursor,
    int i, {
    required bool nullsLowest,
  }) {
    builder.where((QueryBuilder group) {
      final column = orders[i].column as String;
      final value = cursor.values[column];
      final ascending = orders[i].direction == 'ASC';
      final last = i == orders.length - 1;
      if (value != null) {
        group.where(column, ascending ? '>' : '<', value);
      } else if (ascending == nullsLowest) {
        group.whereNotNull(column);
      } else if (last) {
        group.whereRaw('0 = 1');
      }
      if (!last) {
        group.orWhere((QueryBuilder same) {
          same.where(column, '=', value);
          _cursorConditions(
            same,
            orders,
            cursor,
            i + 1,
            nullsLowest: nullsLowest,
          );
        });
      }
    });
  }

  /// Page [page] of a walk over the rows of this query, [size] at a time and
  /// within its own limit and offset; null when the limit ends before it.
  /// Every page before it was full, or the walk had ended there.
  QueryBuilder? _walkPage(int page, int size) {
    final before = Pagination.offset(page, size);
    final left = switch (_ast.limit) {
      final limit? => math.min(size, limit - before),
      null => size,
    };
    return left < 1
        ? null
        : (clone()
            ..offset((_ast.offset ?? 0) + before)
            ..limit(left));
  }

  /// A walk [size] rows at a time never ends below 1: its pages are empty and
  /// yet not short, or have no limit and are the first one again.
  static void _refuseWalkSize(int size) {
    if (size < 1) {
      throw ArgumentError.value(size, 'size', 'Must be at least 1');
    }
  }

  /// Processes rows in chunks of [size]; stop early by returning `false`. The
  /// limit and the offset of the query are those of all chunks together. A
  /// [size] below 1 is an [ArgumentError].
  Future<void> chunk(
    int size,
    FutureOr<Object?> Function(List<Map<String, Object?>> rows, int page)
    callback,
  ) async {
    _refuseWalkSize(size);
    final query = clone();
    var page = 1;
    while (true) {
      final rows = await query._walkPage(page, size)?._get();
      if (rows == null || rows.isEmpty) {
        return;
      }
      if (await callback(rows, page) == false || rows.length < size) {
        return;
      }
      page++;
    }
  }

  /// A copy to add a bound to ([chunkById], [cursorPaginate], [find]). A
  /// condition holds for the first branch of a union only, so the rows of
  /// one are read as a derived table, by the names they have there.
  QueryBuilder _keyset() {
    if (_ast.unions.isEmpty) {
      return clone();
    }
    final rows = _ast.clone()
      ..orders.clear()
      ..limit = null
      ..offset = null;
    final over = QueryAst('union_rows')
      ..fromSubQuery = rows
      ..limit = _ast.limit
      ..offset = _ast.offset;
    // Without an order of all rows, that of the first query, as in Laravel.
    for (final order in _ast.orders.isEmpty ? _ast.firstOrders : _ast.orders) {
      final column = order.column;
      over.orders.add(
        order.raw == null && column is String
            ? OrderClause(_rowName(column), order.direction)
            : order,
      );
    }
    return QueryBuilder(_db, over.table, connection: _connection, ast: over);
  }

  /// The name a row has [column] under: `id` of `posts.id`.
  static String _rowName(String column) => column.split('.').last;

  /// Chunks by ascending [column] (stable while rows are inserted/deleted).
  ///
  /// Each page begins after the last value of [column], so the rows must have
  /// it: under its own name, or as [alias] when the query selects it as
  /// that. A page whose last row has no such value, or null, is handed to
  /// [callback] and then ends the work with a [StateError], as in Laravel.
  ///
  /// The limit and the offset of the query are those of all chunks together,
  /// as in Laravel. A [size] below 1 is an [ArgumentError]. Over a join, rows
  /// that hold another table's column under the name of [column] are a
  /// [StateError]: select [column] under an [alias] there.
  Future<void> chunkById(
    int size,
    FutureOr<Object?> Function(List<Map<String, Object?>> rows) callback, {
    String column = 'id',
    String? alias,
  }) async {
    _refuseWalkSize(size);
    final query = _keyset();
    final key = alias ?? _rowName(column);
    // Qualified, a join may need it; a union's rows have the name alone.
    final by = _ast.unions.isEmpty ? column : key;
    final joined = query._ast.joins.isNotEmpty;
    Object? last;
    Object? kept;
    for (var page = 1; ; page++) {
      final q = query._walkPage(page, size)?.reorder(by);
      if (q == null) {
        return;
      }
      if (last != null) {
        // The bound passes over what the offset did, and all that was read.
        q
          .._ast.offset = null
          .._nestWheresHoldingOr()
          ..where(by, '>', last);
      }
      final rows = await q._get();
      if (rows.isEmpty) {
        return;
      }
      final before = last;
      // Read before the callback, which may change the rows.
      last = rows.last[key];
      if (joined || alias != null) {
        if (page == 1 && alias == null) {
          query._refuseNamesake(OrderClause(by, 'ASC'), 'chunkById()');
        }
        // These rows lie behind the bound, or they are the same ones again.
        // Text is sorted by the database alone: a circle of it comes back to
        // the bound kept, which is taken anew at the pages 1, 2, 4, 8, ...
        if (before != null &&
            (last == before ||
                last == kept ||
                last is num && before is num && last < before)) {
          throw StateError(
            'The chunkById operation was aborted because the rows after '
            '[$by] $before hold [$key] $last: it is another column. Select '
            '[$by] under an alias, and name that.',
          );
        }
        if (page & (page - 1) == 0) {
          kept = last;
        }
      }
      if (await callback(rows) == false) {
        return;
      }
      if (last == null) {
        throw StateError(
          'The chunkById operation was aborted because the [$key] column is '
          'not present in the query result.',
        );
      }
      if (rows.length < size) {
        return;
      }
    }
  }

  /// Streams rows lazily in chunks of [size], within the limit and the offset
  /// of the query. A [size] below 1 is an [ArgumentError].
  Stream<Map<String, Object?>> lazy([int size = 500]) {
    _refuseWalkSize(size);
    return clone()._lazy(size);
  }

  Stream<Map<String, Object?>> _lazy(int size) async* {
    var page = 1;
    while (true) {
      final rows = await _walkPage(page, size)?._get();
      if (rows == null) {
        return;
      }
      for (final row in rows) {
        yield row;
      }
      if (rows.length < size) {
        return;
      }
      page++;
    }
  }

  /// The rows as the bytes of a JSON array, written [chunk] rows at a time
  /// ([lazy]) for `Response.stream(..., contentType: 'application/json')`:
  /// a large result set reaches the client without being held whole in the
  /// isolate, and no model is built on the way. [phpCompatible] writes
  /// PHP's `json_encode()` bytes. Order the query (`orderBy('id')`): the
  /// chunks are separate page queries, as with [lazy].
  Stream<List<int>> streamJson({int chunk = 500, bool phpCompatible = false}) =>
      jsonArrayBytes(lazy(chunk), phpCompatible: phpCompatible);

  // ---------------------------------------------------------------------------
  // Writes
  // ---------------------------------------------------------------------------

  /// Refuses [method], which writes the rows it is given, on a query that
  /// holds a condition: nothing would come of it. What a model's scopes add
  /// is not on this builder.
  void _refuseConditions(String method) {
    final held = switch (_ast) {
      QueryAst(fromSubQuery: _?) => 'fromSub',
      QueryAst(joins: [_, ...]) => 'join',
      QueryAst(wheres: [_, ...]) => 'where',
      QueryAst(havings: [_, ...]) => 'having',
      QueryAst(unions: [_, ...]) => 'union',
      QueryAst(limit: _?) => 'limit',
      QueryAst(offset: _?) => 'offset',
      _ => null,
    };
    if (held != null) {
      throw UnsupportedError(
        '$method() on [${_ast.table}] writes the rows it is given, whatever '
        "the query's $held says. Put the value into the row, or use update().",
      );
    }
  }

  /// Inserts one row (a map) or many (a list of maps) and returns the
  /// number of rows inserted.
  ///
  /// This, [insertOrIgnore], [insertGetId] and [upsert] write the rows they
  /// are given. On a query with a condition ([where], [join], [having],
  /// [limit], [offset], [union] or [fromSub]) they throw an
  /// [UnsupportedError] before anything is written, where Laravel leaves the
  /// condition out. The global scopes of a model are no such condition: they
  /// hold for what is read, updated and deleted.
  Future<int> insert(Object rows) async {
    _refuseConditions('insert');
    return _insert(rows);
  }

  Future<int> _insert(Object rows) async {
    final table = _ast.table;
    final list = _rows(rows);
    final executor =
        _db.readyExecutor(_connection) ?? await _db.executor(_connection);
    final compiled = QueryGrammar.forDialect(executor.dialect)
        .compileInsert(table, list);
    return executor.execute(compiled.sql, compiled.bindings);
  }

  /// Inserts [rows], skipping those that break a unique constraint
  /// (`INSERT OR IGNORE`, `ON CONFLICT DO NOTHING`, `INSERT IGNORE`).
  Future<int> insertOrIgnore(Object rows) async {
    _refuseConditions('insertOrIgnore');
    final table = _ast.table;
    final list = _rows(rows);
    final executor =
        _db.readyExecutor(_connection) ?? await _db.executor(_connection);
    final compiled = QueryGrammar.forDialect(executor.dialect)
        .compileInsert(table, list, ignore: true);
    return executor.execute(compiled.sql, compiled.bindings);
  }

  /// Inserts [row] and returns its [idColumn]: the value the row got on
  /// PostgreSQL and SQLite, the last auto-increment on MySQL and MariaDB.
  /// Null when a trigger kept the row out.
  ///
  /// A table without that column refuses the insert, except on SQLite when it
  /// has an `INTEGER PRIMARY KEY` of another name: that is returned, for two
  /// queries more. Name it with [idColumn].
  Future<Object?> insertGetId(
    Map<String, Object?> row, {
    String idColumn = 'id',
  }) {
    // Without a future of its own on a connection that is open, as in
    // [insertInto].
    final QueryExecutor? ready;
    try {
      _refuseConditions('insertGetId');
      ready = _db.readyExecutor(_connection);
      if (ready != null && ready.dialect != SqlDialect.sqlite) {
        final compiled = QueryGrammar.forDialect(ready.dialect)
            .compileInsertGetId(_ast.table, row, _ast.ownColumn(idColumn));
        return ready.insertGetId(compiled.sql, compiled.bindings);
      }
    } catch (error, stack) {
      return Future<Object?>.error(error, stack);
    }
    return _insertGetId(ready, row, idColumn);
  }

  /// [insertGetId] into [table] of [db], for a model: without a query made for
  /// it, on a connection that is open.
  @internal
  static Future<Object?> insertInto(
    DatabaseManager db,
    String table,
    Map<String, Object?> row, {
    required String idColumn,
    String? connection,
  }) {
    final QueryExecutor? ready;
    try {
      ready = db.readyExecutor(connection);
      if (ready != null &&
          ready.dialect != SqlDialect.sqlite &&
          !idColumn.contains('.')) {
        final compiled = QueryGrammar.forDialect(ready.dialect)
            .compileInsertGetId(table, row, idColumn);
        return ready.insertGetId(compiled.sql, compiled.bindings);
      }
    } catch (error, stack) {
      return Future<Object?>.error(error, stack);
    }
    return QueryBuilder(
      db,
      table,
      connection: connection,
    )._insertGetId(ready, row, idColumn);
  }

  /// [insertGetId] on SQLite, or on a connection that has to be opened:
  /// [ready] is null.
  Future<Object?> _insertGetId(
    QueryExecutor? ready,
    Map<String, Object?> row,
    String idColumn,
  ) async {
    // As they are now: the caller may change both while this waits.
    final table = _ast.table;
    final id = _ast.ownColumn(idColumn);
    // SQLite may be asked a second time.
    final again = ready?.dialect == SqlDialect.sqlite && !row.containsKey(id);
    final written = ready == null || again ? _copyOf(row) : row;
    final executor = ready ?? await _db.executor(_connection);
    final grammar = QueryGrammar.forDialect(executor.dialect);
    final compiled = grammar.compileInsertGetId(table, written, id);
    if (executor.dialect != SqlDialect.sqlite) {
      return executor.insertGetId(compiled.sql, compiled.bindings);
    }
    if (written.containsKey(id)) {
      final rows = await executor.select(compiled.sql, compiled.bindings);
      return rows.firstOrNull?.values.first;
    }
    Future<Object?> insert(CompiledQuery query) async {
      final rows = await executor.select(query.sql, query.bindings);
      return rows.firstOrNull?.values.first;
    }

    Future<Object?> ask() async {
      try {
        return await insert(compiled);
      } on QueryException catch (error) {
        // One of another table is not this table's to give: it may well be
        // there, and the key is no answer to it.
        if (id.contains('.') || !SqliteDriver.isMissingColumn(error.previous)) {
          rethrow;
        }
        final key = await _rowNumberColumn(executor, table);
        if (key == null || key == id) {
          rethrow;
        }
        return insert(grammar.compileInsertGetId(table, written, key));
      }
    }

    // One query for the transaction: the first try is no failure of it.
    return _db.inTransactionOn(_connection)
        ? _db.holdOpen(ask, connection: _connection, isPart: true)
        : ask();
  }

  /// [row] for a statement that is sent after a wait: with what its values
  /// hold now, not only the values themselves. A driver reads a map, a list
  /// or bytes when it sends them.
  static Map<String, Object?> _copyOf(Map<String, Object?> row) => {
    for (final MapEntry(:key, :value) in row.entries) key: _copyOfValue(value),
  };

  static Object? _copyOfValue(Object? value) {
    switch (value) {
      case Uint8List():
        return Uint8List.fromList(value);
      case Map<String, Object?>():
        return _copyOf(value);
      case Map<Object?, Object?>():
        return {
          for (final MapEntry(:key, :value) in value.entries)
            key: _copyOfValue(value),
        };
      case List<Object?>():
        // [List.toList] keeps the type of the elements, which PostgreSQL's
        // arrays go by.
        return value.any((item) => item is Map || item is List)
            ? [for (final item in value) _copyOfValue(item)]
            : value.toList();
      default:
        return value;
    }
  }

  /// The `INTEGER PRIMARY KEY` of [table] on SQLite, when that is the number of
  /// the row. It is not in a table `WITHOUT ROWID`, nor with `DESC`: these keep
  /// an index for the key, which the number of the row needs none of.
  static Future<String?> _rowNumberColumn(
    QueryExecutor executor,
    String table,
  ) async {
    final name = QueryAst.withoutAlias(table).split('.');
    final of = name.length > 1 ? '(?, ?)' : '(?)';
    final arguments = [name.last, if (name.length > 1) name.first];
    final keys = await executor.select(
      'SELECT name, type FROM pragma_table_info$of WHERE pk > 0 '
      'AND NOT EXISTS '
      "(SELECT 1 FROM pragma_index_list$of WHERE origin = 'pk')",
      [...arguments, ...arguments],
    );
    return switch (keys) {
      [{'name': final String key, 'type': final String type}]
          when type.toUpperCase() == 'INTEGER' =>
        key,
      _ => null,
    };
  }

  /// Insert or update on conflict of [uniqueBy]; [update] defaults to every
  /// non-unique column. Without rows it does nothing and returns 0. A query
  /// with a condition is refused, as [insert].
  ///
  /// MySQL and MariaDB have no word for [uniqueBy] and go by every unique
  /// index of the table, as in Laravel: a row that meets another record at
  /// one of them (a second unique column) changes that record.
  Future<int> upsert(
    Object rows,
    List<String> uniqueBy, [
    List<String>? update,
  ]) async {
    _refuseConditions('upsert');
    final table = _ast.table;
    final keys = [...uniqueBy];
    final list = _rows(rows);
    if (list.isEmpty) {
      return 0;
    }
    final columns =
        update?.toList() ??
        list.first.keys.where((k) => !keys.contains(k)).toList();
    final executor =
        _db.readyExecutor(_connection) ?? await _db.executor(_connection);
    final compiled = QueryGrammar.forDialect(executor.dialect)
        .compileUpsert(table, list, keys, columns);
    return executor.execute(compiled.sql, compiled.bindings);
  }

  /// Updates the matching rows with [values] and returns how many changed.
  ///
  /// This, [increment], [decrement] and [delete] write the rows of the
  /// query's own table that [get] would return: its joins, [limit] and
  /// [offset] count, and so does the order with a limit. What the statement
  /// cannot honour is an [UnsupportedError] before anything is written:
  /// [groupBy], [having], [union], [fromSub], [distinct] with a limit, a
  /// row lock with a join, [rightJoin] on PostgreSQL and, on MySQL and
  /// MariaDB, [offset], a limit with a join and an order by a selected
  /// alias.
  ///
  /// Over a join a value for a column of another table is one too.
  ///
  /// On PostgreSQL such a write is two statements in a transaction (inside
  /// an open one, a savepoint): the first locks the rows, the second writes
  /// them.
  Future<int> update(Map<String, Object?> values) =>
      _update(_ast.clone(), {...values});

  /// [update] for the models: of a builder and with [values] that nobody else
  /// holds, so neither is copied.
  @internal
  Future<int> updateHeld(Map<String, Object?> values) => _update(_ast, values);

  Future<int> _update(QueryAst query, Map<String, Object?> values) => _write(
    query,
    (grammar, locked) => grammar.compileUpdateOf(locked, query, values),
  );

  /// Runs the write of [query] that [compile] gives, after the statement
  /// that locks its rows where there is one. [query] is a copy: the caller's
  /// may change while this waits.
  Future<int> _write(
    QueryAst query,
    CompiledQuery Function(QueryGrammar grammar, List<Object?>? locked)
    compile, {
    bool delete = false,
  }) {
    // Without a future of its own for one statement on a connection that is
    // open, as each save of a model is.
    final QueryExecutor? ready;
    try {
      ready = _db.readyExecutor(_connection);
      if (ready != null && !QueryGrammar.isNarrowed(query)) {
        final write = compile(QueryGrammar.forDialect(ready.dialect), null);
        return ready.execute(write.sql, write.bindings);
      }
    } catch (error, stack) {
      return Future<int>.error(error, stack);
    }
    return _writeInSteps(ready, query, compile, delete: delete);
  }

  /// [_write] of a query that may need more than one statement, or whose
  /// connection has to be opened: [ready] is null.
  Future<int> _writeInSteps(
    QueryExecutor? ready,
    QueryAst query,
    CompiledQuery Function(QueryGrammar grammar, List<Object?>? locked)
    compile, {
    required bool delete,
  }) async {
    final executor = ready ?? await _db.executor(_connection);
    final grammar = QueryGrammar.forDialect(executor.dialect);
    // Compiled first: what it refuses is refused before a row is locked.
    final write = compile(grammar, null);
    if (grammar.compileAddressColumns(query) case final columns?) {
      Future<int> addressed(QueryExecutor executor) async {
        final hidden = {
          for (final row in await executor.select(
            columns.sql,
            columns.bindings,
          ))
            row['name'],
        };
        if (!hidden.contains(query.rowAddress)) {
          return executor.execute(write.sql, write.bindings);
        }
        query.rowAddress = const ['rowid', 'oid'].firstWhere(
          (name) => !hidden.contains(name),
          orElse: () => throw UnsupportedError(
            'An update or delete with a limit, an offset or a join cannot tell '
            'the rows of [${query.table}] apart, which has columns named '
            '_rowid_, rowid and oid, and nothing was written. Write by its '
            'key.',
          ),
        );
        final other = compile(grammar, null);
        return executor.execute(other.sql, other.bindings);
      }

      // In an open transaction as a savepoint, as below: a query sent after
      // this one, which nobody awaits, does not come before the write.
      return _db.inTransactionOn(_connection)
          ? _db.transactionOfQuery(
              write.sql,
              () async => addressed(
                _db.readyExecutor(_connection) ??
                    await _db.executor(_connection),
              ),
              connection: _connection,
            )
          : addressed(executor);
    }
    final lock = grammar.compileWriteLock(query, delete: delete);
    if (lock == null) {
      return executor.execute(write.sql, write.bindings);
    }
    // In an open transaction too, as a savepoint: the other queries of its
    // level wait for one, so none moves the rows between the statements.
    return _db.transactionOfQuery(write.sql, () async {
      final executor =
          _db.readyExecutor(_connection) ?? await _db.executor(_connection);
      final rows = await executor.select(lock.sql, lock.bindings);
      // Sent without a row too: a mistake in it is told as ever.
      final write = compile(grammar, [...rows.single.values]);
      return executor.execute(write.sql, write.bindings);
    }, connection: _connection);
  }

  /// [column] as one of the query's own table: over a join a bare name may
  /// be ambiguous.
  String _own(String column) => _ast.joins.isEmpty || column.contains('.')
      ? column
      : '${_ast.tableName}.$column';

  /// Updates the row matching [attributes] with [values], or inserts both
  /// when none matches. The row has to meet the query's own conditions too,
  /// all of them when they hold an `OR`.
  Future<bool> updateOrInsert(
    Map<String, Object?> attributes, [
    Map<String, Object?> values = const {},
  ]) async {
    // As they are now: the caller may change them while this waits.
    final sought = _copyOf(attributes);
    final changes = _copyOf(values);
    final row = {...sought, ...changes};
    final q = clone()
      .._nestWheresHoldingOr()
      ..where(sought);
    Future<bool> write() async {
      // An update of no row may have come after a delete by another
      // connection: the row is asked for again, and inserted when it is gone.
      if (await q.exists()) {
        if (changes.isEmpty || await q.update(changes) > 0) {
          return true;
        }
        if (dialect?.isMySqlFamily ?? false) {
          // One that holds the values already counts as none here, and is not
          // written again, for its triggers. A locking read sees the row as it
          // is, a plain one that of the transaction's snapshot.
          if (await (q.clone()..lockForUpdate()).exists()) {
            return true;
          }
        } else if (await q.exists() &&
            // It has been inserted since, or a trigger leaves the update out.
            (await q.update(changes) > 0 || await q.exists())) {
          return true;
        }
      }
      await q._insert(row);
      return true;
    }

    // One query for the transaction: a body that does not wait for it has the
    // whole of it, or none.
    return _db.inTransactionOn(_connection)
        ? _db.holdOpen(write, connection: _connection, isPart: true)
        : write();
  }

  /// Adds [amount] to [column] of the matching rows in one statement, and
  /// sets [extra] columns too.
  Future<int> increment(
    Object column, [
    num amount = 1,
    Map<String, Object?> extra = const {},
  ]) {
    final name = columnName(column, 'column');
    final wrapped = _db.grammarFor(_connection).wrap(_own(name));
    return update({
      name: RawExpression('$wrapped + ?', [amount]),
      ...extra,
    });
  }

  /// Subtracts [amount] from [column] of the matching rows, and sets
  /// [extra] columns too.
  Future<int> decrement(
    Object column, [
    num amount = 1,
    Map<String, Object?> extra = const {},
  ]) {
    final name = columnName(column, 'column');
    final wrapped = _db.grammarFor(_connection).wrap(_own(name));
    return update({
      name: RawExpression('$wrapped - ?', [amount]),
      ...extra,
    });
  }

  /// Deletes the matching rows, or of these the row with `id` [id], and
  /// returns how many were deleted. Which rows match, and what is refused:
  /// as [update].
  Future<int> delete([Object? id]) async {
    final q = clone();
    if (id != null) {
      q
        .._nestWheresHoldingOr()
        ..where(_own('id'), id);
    }
    final query = q._ast;
    return _write(
      query,
      (grammar, locked) => grammar.compileDeleteOf(locked, query),
      delete: true,
    );
  }

  /// Empties the table (`DELETE FROM` on SQLite, `TRUNCATE` elsewhere).
  ///
  /// A table that a foreign key of another one refers to is refused with a
  /// [QueryException] on PostgreSQL, MySQL and MariaDB. With [cascade]
  /// PostgreSQL empties every such table too, all of their rows, as Laravel
  /// does there without being asked; the other databases have no such
  /// statement and [cascade] changes nothing. SQLite deletes the rows, and
  /// the `ON DELETE` of each foreign key decides. PostgreSQL empties the
  /// tables that inherit from it, its partitions among them, in any case.
  Future<void> truncate({bool cascade = false}) async {
    final table = _ast.table;
    final executor =
        _db.readyExecutor(_connection) ?? await _db.executor(_connection);
    final compiled = switch (QueryGrammar.forDialect(executor.dialect)) {
      final PostgresQueryGrammar grammar => grammar.compileTruncate(
        table,
        cascade: cascade,
      ),
      final grammar => grammar.compileTruncate(table),
    };
    await executor.execute(compiled.sql, compiled.bindings);
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  /// Every where clause comes through here: its `boolean` must be `AND` or
  /// `OR` ([SqlTokens.boolean]), whichever method made it.
  QueryBuilder _add(WhereClause clause) {
    SqlTokens.boolean(clause.boolean);
    _ast.wheres.add(clause);
    return this;
  }

  /// Puts the conditions in parentheses when they hold an `OR`, so a page
  /// bound added after them ([chunkById], [cursorPaginate]) holds for every
  /// branch: `(a OR b) AND id > ?`, not `a OR b AND id > ?`.
  void _nestWheresHoldingOr() {
    final wheres = _ast.wheres;
    if (wheres.any((where) => SqlTokens.boolean(where.boolean) == 'OR')) {
      final all = [...wheres];
      wheres
        ..clear()
        ..add(NestedWhere(all));
    }
  }

  /// [column] as the column name a parameter typed `Object` takes: a
  /// string, which a model's typed column (`User.cols.email`) is at run
  /// time. Anything else is an [ArgumentError] naming [parameter].
  @internal
  static String columnName(Object column, String parameter) => switch (column) {
    final String name => name,
    _ => throw ArgumentError.value(
      column,
      parameter,
      'Not a name (a String, or a typed column or relation such as '
      'User.cols.email)',
    ),
  };

  /// Laravel's `prepareValueAndOperator` and `invalidOperator`
  /// (laravel/framework 13.x `Query/Builder.php`), with [absent] standing
  /// for `func_num_args()`:
  /// - no [value] argument: the second argument, if any, is the value
  ///   (`where('col', '>')` is `col = '>'`, `where('col', null)` is null);
  /// - a [value] argument and an operator: that operator; a null value is
  ///   only legal with `=`, `<>`/`!=` (and `IS`, `IS NOT`), otherwise an
  ///   [ArgumentError] (Laravel's "Illegal operator and value combination");
  /// - a null [value] argument and no operator: `=` with the second
  ///   argument as the value (`invalidOperator`), which also serves a model's
  ///   generated `where` static that passes `null` on.
  /// An unknown operator with a value is an [ArgumentError], not Laravel's
  /// silent `=`.
  static (String, Object?) _operatorAndValue(
    Object? operatorOrValue,
    Object? value,
  ) {
    final second = identical(operatorOrValue, absent) ? null : operatorOrValue;
    if (identical(value, absent)) {
      return ('=', second);
    }
    final isOperator = second is String && SqlTokens.isOperator(second);
    if (!isOperator && value == null) {
      return ('=', second);
    }
    final operator = SqlTokens.operator('$second');
    if (value == null &&
        !const {'=', '<=>', '<>', 'IS', 'IS NOT'}.contains(operator)) {
      throw ArgumentError.value(
        operator,
        'operator',
        'Illegal operator and value combination: "$operator" with null '
            '(only =, <=>, <> and != take null, as IS [NOT] NULL)',
      );
    }
    return (operator, value);
  }

  /// The rows given to an insert, copied: it waits for a connection before
  /// it reads them.
  static List<Map<String, Object?>> _rows(Object rows) => switch (rows) {
    Map<String, Object?>() => [
      {...rows},
    ],
    List<Object?>() => [
      for (final row in rows) {...row! as Map<String, Object?>},
    ],
    _ => throw ArgumentError.value(
      rows,
      'rows',
      'Expected a Map or a List<Map>',
    ),
  };

  static String _tableName(String table) {
    final match = RegExp(
      r'^(\S+)\s+(?:as\s+)?(\S+)$',
      caseSensitive: false,
    ).firstMatch(table.trim());
    return match == null ? table.trim() : match.group(1)!;
  }

  static String? _aliasOf(String table) {
    final match = RegExp(
      r'^(\S+)\s+(?:as\s+)?(\S+)$',
      caseSensitive: false,
    ).firstMatch(table.trim());
    return match?.group(2);
  }

  /// What the query calls its table instead of by its name, given to [from]
  /// apart or in the name (`posts as p`); null when it does not.
  @internal
  String? get tableAlias => _ast.tableAlias ?? _aliasOf(_ast.table);
}

/// Fluent `ON` builder for closure joins.
final class JoinBuilder {
  /// Wraps a join clause; [QueryBuilder.join] passes it to the closure.
  JoinBuilder(this._clause);
  final JoinClause _clause;

  /// An `ON first operator second` condition comparing two columns.
  JoinBuilder on(
    Object first,
    String operator,
    String second, [
    String boolean = 'AND',
  ]) {
    _clause.conditions.add(
      JoinCondition(
        first: first,
        operator: SqlTokens.operator(operator),
        second: second,
        boolean: SqlTokens.boolean(boolean),
      ),
    );
    return this;
  }

  /// An `ON` condition joined with `OR`.
  JoinBuilder orOn(Object first, String operator, String second) =>
      on(first, operator, second, 'OR');

  /// A join condition comparing [column] with a bound [value].
  JoinBuilder where(
    Object column,
    String operator,
    Object? value, [
    String boolean = 'AND',
  ]) {
    _clause.conditions.add(
      JoinCondition(
        first: column,
        operator: SqlTokens.operator(operator),
        second: value,
        boolean: SqlTokens.boolean(boolean),
        isValue: true,
      ),
    );
    return this;
  }
}
