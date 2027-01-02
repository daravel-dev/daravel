import 'dart:async';

import 'package:meta/meta.dart';

import '../../foundation/clock.dart';

import '../../foundation/container.dart';
import '../column_rows.dart';
import '../database_manager.dart';
import '../query/group_limit.dart';
import '../query/paginator.dart';
import '../query/query_ast.dart';
import '../query/query_builder.dart';
import '../query/query_grammar.dart';
import '../query/sql_tokens.dart';
import '../query_executor.dart';
import '../run_at_once.dart';
import '../schema/schema_builder.dart';
import 'casts.dart';
import 'column_names.dart';
import 'encrypted_columns.dart';
import 'generated_columns.dart';
import 'model.dart';
import 'model_collection.dart';
import 'model_definition.dart';
import 'query_row.dart';
import 'relations.dart';

/// Model-aware query (Laravel's Eloquent `Builder`): wraps a [QueryBuilder]
/// and hydrates models, applies global scopes and soft deletes, eager loads
/// relations and offers `whereHas` / `withCount`.
final class ModelQuery<T extends Model> implements Subquery {
  /// A query on the model of [definition]; `Model.query()` and the
  /// generated statics create it. Relations listed in the definition's `with`
  /// are eager loaded by default.
  ModelQuery(ModelDefinition<T> definition, {DatabaseManager? db})
    : this._on(definition, db ?? Container.current.make<DatabaseManager>());

  ModelQuery._on(this.definition, this._db) {
    for (final name in definition.withRelations) {
      _with[name] = null;
    }
  }

  /// A copy of [other] that can change without touching it: its builder,
  /// eager loads, aggregates and flags.
  ModelQuery._copyOf(ModelQuery<T> other)
    : definition = other.definition,
      _db = other._db,
      _builder = other._builder?.clone() {
    _with.addAll(other._with);
    _aggregates.addAll(other._aggregates);
    _tableAlias = other._tableAlias;
    _withTrashed = other._withTrashed;
    _onlyTrashed = other._onlyTrashed;
    _withoutTrashed = other._withoutTrashed;
    _withoutGlobalScopes = other._withoutGlobalScopes;
    _autoload = other._autoload;
    _only = other._only;
    _within = other._within;
    _given = other._given;
    _withoutNamedScopes.addAll(other._withoutNamedScopes);
  }

  /// The model's definition: table, key, casts, relations and scopes.
  final ModelDefinition<T> definition;
  final DatabaseManager _db;

  /// The underlying builder (column-level operations delegate to it).
  QueryBuilder get builder => _builder ??= _db.table(
    definition.table,
    connection: definition.connection,
  );

  // Made when it is asked for: a create and a load of relations never do.
  QueryBuilder? _builder;

  final Map<String, RelationConstraint?> _with = {};
  final List<_Aggregate> _aggregates = [];
  String? _tableAlias;
  // The trash flags are facts that stay once asked, as the conditions
  // Laravel's SoftDeletingScope adds stay in its query: [_withTrashed]
  // (also set by onlyTrashed and withoutTrashed) drops the default
  // `deleted_at IS NULL`; [_onlyTrashed] adds `deleted_at IS NOT NULL` and
  // [_withoutTrashed] adds `deleted_at IS NULL`, whatever comes after.
  bool _withTrashed = false;
  bool _onlyTrashed = false;
  bool _withoutTrashed = false;
  bool _withoutGlobalScopes = false;
  bool _autoload = false;
  WhereClause Function()? _only;

  // The loads without a constraint that this query is part of.
  _PlainLoad? _within;

  /// Whether only an eager load without a constraint knows this query, which
  /// asks it once: [readPerParent] needs no copy then.
  bool _isOfLoad = false;

  // What each model this query makes is given ([giveNew]).
  Map<String, Object?> _given = const {};
  final Set<String> _withoutNamedScopes = <String>{};

  /// The database manager this query runs on.
  DatabaseManager get database => _db;

  // ---------------------------------------------------------------------------
  // Delegated builder API (returns this for chaining)
  // ---------------------------------------------------------------------------

  /// `where('col', value)`, `where('col', '>', value)`, a map of columns to
  /// values, or a closure for a nested group, as [QueryBuilder.where].
  ModelQuery<T> where(
    Object column, [
    Object? operatorOrValue = QueryBuilder.absent,
    Object? value = QueryBuilder.absent,
  ]) {
    builder.where(column, operatorOrValue, value);
    return this;
  }

  /// [where] joined with `OR`.
  ModelQuery<T> orWhere(
    Object column, [
    Object? operatorOrValue = QueryBuilder.absent,
    Object? value = QueryBuilder.absent,
  ]) {
    builder.orWhere(column, operatorOrValue, value);
    return this;
  }

  /// A nested group in parentheses, joined with [boolean] (`AND` or `OR`),
  /// as [QueryBuilder.whereNested]: the group `where(closure)` builds, with
  /// a typed [callback] parameter, so `(q) => ...` needs no type under
  /// `strict-inference`.
  ModelQuery<T> whereNested(
    void Function(QueryBuilder query) callback, [
    String boolean = 'AND',
  ]) {
    builder.whereNested(callback, boolean);
    return this;
  }

  /// A negated group: `NOT (...)`, as [QueryBuilder.whereNot].
  ModelQuery<T> whereNot(
    void Function(QueryBuilder query) nested, [
    String boolean = 'AND',
  ]) => _on((b) => b.whereNot(nested, boolean));

  /// [whereNot] joined with `OR`.
  ModelQuery<T> orWhereNot(void Function(QueryBuilder query) nested) =>
      _on((b) => b.orWhereNot(nested));

  /// Rows whose primary key is [key].
  ModelQuery<T> whereKey(Object? key) => where(_qualifiedKey, key);

  /// Rows whose primary key is not [key].
  ModelQuery<T> whereKeyNot(Object? key) =>
      where(_qualify(definition.primaryKey), '<>', key);

  /// [QueryBuilder.whereVectorSimilarTo].
  ModelQuery<T> whereVectorSimilarTo(
    String column,
    List<num> vector, {
    double minSimilarity = 0.6,
    bool order = true,
  }) {
    builder.whereVectorSimilarTo(
      column,
      vector,
      minSimilarity: minSimilarity,
      order: order,
    );
    return this;
  }

  /// [QueryBuilder.selectVector].
  ModelQuery<T> selectVector(String column) {
    builder.selectVector(column);
    return this;
  }

  /// [QueryBuilder.orderByVectorDistance].
  ModelQuery<T> orderByVectorDistance(String column, List<num> vector) {
    builder.orderByVectorDistance(column, vector);
    return this;
  }

  /// [QueryBuilder.selectVectorDistance].
  ModelQuery<T> selectVectorDistance(
    String column,
    List<num> vector, {
    String? alias,
  }) {
    builder.selectVectorDistance(column, vector, alias: alias);
    return this;
  }

  /// [QueryBuilder.whereVectorDistanceLessThan].
  ModelQuery<T> whereVectorDistanceLessThan(
    String column,
    List<num> vector,
    double maxDistance,
  ) {
    builder.whereVectorDistanceLessThan(column, vector, maxDistance);
    return this;
  }

  /// [QueryBuilder.orWhereVectorDistanceLessThan].
  ModelQuery<T> orWhereVectorDistanceLessThan(
    String column,
    List<num> vector,
    double maxDistance,
  ) {
    builder.orWhereVectorDistanceLessThan(column, vector, maxDistance);
    return this;
  }

  /// `column IN (...)` for a list, or for a subquery's rows.
  ModelQuery<T> whereIn(String column, Object values) {
    builder.whereIn(column, values);
    return this;
  }

  /// `column NOT IN (...)`.
  ModelQuery<T> whereNotIn(String column, Object values) {
    builder.whereNotIn(column, values);
    return this;
  }

  /// [whereIn] joined with `OR`.
  ModelQuery<T> orWhereIn(String column, Object values) =>
      _on((b) => b.orWhereIn(column, values));

  /// [whereNotIn] joined with `OR`.
  ModelQuery<T> orWhereNotIn(String column, Object values) =>
      _on((b) => b.orWhereNotIn(column, values));

  /// `column IS NULL`.
  ModelQuery<T> whereNull(String column) {
    builder.whereNull(column);
    return this;
  }

  /// `column IS NOT NULL`.
  ModelQuery<T> whereNotNull(String column) {
    builder.whereNotNull(column);
    return this;
  }

  /// [whereNull] joined with `OR`: `where(a).orWhereNull(b)` reads
  /// `(a OR b IS NULL)` before the global scopes and soft deletes.
  ModelQuery<T> orWhereNull(String column) => _on((b) => b.orWhereNull(column));

  /// [whereNotNull] joined with `OR`.
  ModelQuery<T> orWhereNotNull(String column) =>
      _on((b) => b.orWhereNotNull(column));

  /// `column BETWEEN from AND to`.
  ModelQuery<T> whereBetween(String column, Object? from, Object? to) {
    builder.whereBetween(column, from, to);
    return this;
  }

  /// `column NOT BETWEEN from AND to`.
  ModelQuery<T> whereNotBetween(String column, Object? from, Object? to) =>
      _on((b) => b.whereNotBetween(column, from, to));

  /// [whereBetween] joined with `OR`.
  ModelQuery<T> orWhereBetween(String column, Object? from, Object? to) =>
      _on((b) => b.orWhereBetween(column, from, to));

  /// [whereNotBetween] joined with `OR`.
  ModelQuery<T> orWhereNotBetween(String column, Object? from, Object? to) =>
      _on((b) => b.orWhereNotBetween(column, from, to));

  /// Compares two columns: `whereColumn('updated_at', '>', 'created_at')`.
  ModelQuery<T> whereColumn(String first, String operator, String second) {
    builder.whereColumn(first, operator, second);
    return this;
  }

  /// [whereColumn] joined with `OR`.
  ModelQuery<T> orWhereColumn(String first, String operator, String second) =>
      _on((b) => b.orWhereColumn(first, operator, second));

  /// `EXISTS (subquery)`, as [QueryBuilder.whereExists].
  ModelQuery<T> whereExists(Subquery sub) => _on((b) => b.whereExists(sub));

  /// `NOT EXISTS (subquery)`.
  ModelQuery<T> whereNotExists(Subquery sub) =>
      _on((b) => b.whereNotExists(sub));

  /// [whereExists] joined with `OR`.
  ModelQuery<T> orWhereExists(Subquery sub) => _on((b) => b.orWhereExists(sub));

  /// [whereNotExists] joined with `OR`.
  ModelQuery<T> orWhereNotExists(Subquery sub) =>
      _on((b) => b.orWhereNotExists(sub));

  /// A raw condition with `?` [bindings]. Never interpolate input into
  /// [sql]. Write an `OR` inside [sql] in parentheses
  /// (`'(a > ? OR b = ?)'`): the text is used as written, so the global
  /// scopes and soft deletes, which group the query's conditions by the
  /// `OR` of `orWhere`, do not see it.
  ModelQuery<T> whereRaw(String sql, [List<Object?> bindings = const []]) {
    builder.whereRaw(sql, bindings);
    return this;
  }

  /// [whereRaw] joined with `OR`; the same rule on an `OR` inside [sql]
  /// holds.
  ModelQuery<T> orWhereRaw(String sql, [List<Object?> bindings = const []]) =>
      _on((b) => b.orWhereRaw(sql, bindings));

  /// `column LIKE pattern`, case-insensitive unless asked otherwise.
  ModelQuery<T> whereLike(
    String column,
    String pattern, {
    bool caseSensitive = false,
  }) {
    builder.whereLike(column, pattern, caseSensitive: caseSensitive);
    return this;
  }

  /// [whereLike] joined with `OR`.
  ModelQuery<T> orWhereLike(
    String column,
    String pattern, {
    bool caseSensitive = false,
  }) =>
      _on((b) => b.orWhereLike(column, pattern, caseSensitive: caseSensitive));

  /// `column NOT LIKE pattern`, case-insensitive unless asked otherwise
  /// ([QueryBuilder.whereLike]); a `NULL` column matches neither form.
  ModelQuery<T> whereNotLike(
    String column,
    String pattern, {
    bool caseSensitive = false,
  }) =>
      _on((b) => b.whereNotLike(column, pattern, caseSensitive: caseSensitive));

  /// [whereNotLike] joined with `OR`.
  ModelQuery<T> orWhereNotLike(
    String column,
    String pattern, {
    bool caseSensitive = false,
  }) => _on(
    (b) => b.orWhereNotLike(column, pattern, caseSensitive: caseSensitive),
  );

  /// Compares the date part of a datetime column.
  ModelQuery<T> whereDate(
    String column,
    String operatorOrValue, [
    Object? value = QueryBuilder.absent,
  ]) {
    builder.whereDate(column, operatorOrValue, value);
    return this;
  }

  /// [whereDate] joined with `OR`.
  ModelQuery<T> orWhereDate(
    String column,
    String operatorOrValue, [
    Object? value = QueryBuilder.absent,
  ]) => _on((b) => b.orWhereDate(column, operatorOrValue, value));

  /// Compares the year of a date column.
  ModelQuery<T> whereYear(
    String column,
    Object operatorOrValue, [
    Object? value = QueryBuilder.absent,
  ]) => _on((b) => b.whereYear(column, operatorOrValue, value));

  /// [whereYear] joined with `OR`.
  ModelQuery<T> orWhereYear(
    String column,
    Object operatorOrValue, [
    Object? value = QueryBuilder.absent,
  ]) => _on((b) => b.orWhereYear(column, operatorOrValue, value));

  /// Compares the month of a date column.
  ModelQuery<T> whereMonth(
    String column,
    Object operatorOrValue, [
    Object? value = QueryBuilder.absent,
  ]) => _on((b) => b.whereMonth(column, operatorOrValue, value));

  /// [whereMonth] joined with `OR`.
  ModelQuery<T> orWhereMonth(
    String column,
    Object operatorOrValue, [
    Object? value = QueryBuilder.absent,
  ]) => _on((b) => b.orWhereMonth(column, operatorOrValue, value));

  /// Compares the day of the month of a date column.
  ModelQuery<T> whereDay(
    String column,
    Object operatorOrValue, [
    Object? value = QueryBuilder.absent,
  ]) => _on((b) => b.whereDay(column, operatorOrValue, value));

  /// [whereDay] joined with `OR`.
  ModelQuery<T> orWhereDay(
    String column,
    Object operatorOrValue, [
    Object? value = QueryBuilder.absent,
  ]) => _on((b) => b.orWhereDay(column, operatorOrValue, value));

  /// Rows whose JSON [column] contains [value], as
  /// [QueryBuilder.whereJsonContains]; [not] negates it.
  ModelQuery<T> whereJsonContains(
    String column,
    Object? value, {
    bool not = false,
  }) => _on((b) => b.whereJsonContains(column, value, not: not));

  /// [whereJsonContains] joined with `OR`.
  ModelQuery<T> orWhereJsonContains(String column, Object? value) =>
      _on((b) => b.orWhereJsonContains(column, value));

  /// Compares the length of the JSON array in [column].
  ModelQuery<T> whereJsonLength(
    String column,
    Object operatorOrValue, [
    Object? value = QueryBuilder.absent,
  ]) => _on((b) => b.whereJsonLength(column, operatorOrValue, value));

  /// [whereJsonLength] joined with `OR`.
  ModelQuery<T> orWhereJsonLength(
    String column,
    Object operatorOrValue, [
    Object? value = QueryBuilder.absent,
  ]) => _on((b) => b.orWhereJsonLength(column, operatorOrValue, value));

  // Laravel 11's date shortcuts, against Clock.now(); [columns] is a column
  // or a list of columns.
  /// Rows whose [columns] are before now (`Clock.now()`).
  ModelQuery<T> wherePast(Object columns) =>
      _on((b) => b.wherePast(_qualifyAll(columns)));

  /// Rows whose [columns] are now or earlier.
  ModelQuery<T> whereNowOrPast(Object columns) =>
      _on((b) => b.whereNowOrPast(_qualifyAll(columns)));

  /// [wherePast] joined with `OR`.
  ModelQuery<T> orWherePast(Object columns) =>
      _on((b) => b.orWherePast(_qualifyAll(columns)));

  /// [whereNowOrPast] joined with `OR`.
  ModelQuery<T> orWhereNowOrPast(Object columns) =>
      _on((b) => b.orWhereNowOrPast(_qualifyAll(columns)));

  /// Rows whose [columns] are after now.
  ModelQuery<T> whereFuture(Object columns) =>
      _on((b) => b.whereFuture(_qualifyAll(columns)));

  /// Rows whose [columns] are now or later.
  ModelQuery<T> whereNowOrFuture(Object columns) =>
      _on((b) => b.whereNowOrFuture(_qualifyAll(columns)));

  /// [whereFuture] joined with `OR`.
  ModelQuery<T> orWhereFuture(Object columns) =>
      _on((b) => b.orWhereFuture(_qualifyAll(columns)));

  /// [whereNowOrFuture] joined with `OR`.
  ModelQuery<T> orWhereNowOrFuture(Object columns) =>
      _on((b) => b.orWhereNowOrFuture(_qualifyAll(columns)));

  /// Rows whose [columns] fall on today's date.
  ModelQuery<T> whereToday(Object columns) =>
      _on((b) => b.whereToday(_qualifyAll(columns)));

  /// Rows whose [columns] are before today.
  ModelQuery<T> whereBeforeToday(Object columns) =>
      _on((b) => b.whereBeforeToday(_qualifyAll(columns)));

  /// Rows whose [columns] are today or earlier.
  ModelQuery<T> whereTodayOrBefore(Object columns) =>
      _on((b) => b.whereTodayOrBefore(_qualifyAll(columns)));

  /// Rows whose [columns] are after today.
  ModelQuery<T> whereAfterToday(Object columns) =>
      _on((b) => b.whereAfterToday(_qualifyAll(columns)));

  /// Rows whose [columns] are today or later.
  ModelQuery<T> whereTodayOrAfter(Object columns) =>
      _on((b) => b.whereTodayOrAfter(_qualifyAll(columns)));

  /// [whereToday] joined with `OR`.
  ModelQuery<T> orWhereToday(Object columns) =>
      _on((b) => b.orWhereToday(_qualifyAll(columns)));

  /// [whereBeforeToday] joined with `OR`.
  ModelQuery<T> orWhereBeforeToday(Object columns) =>
      _on((b) => b.orWhereBeforeToday(_qualifyAll(columns)));

  /// [whereTodayOrBefore] joined with `OR`.
  ModelQuery<T> orWhereTodayOrBefore(Object columns) =>
      _on((b) => b.orWhereTodayOrBefore(_qualifyAll(columns)));

  /// [whereAfterToday] joined with `OR`.
  ModelQuery<T> orWhereAfterToday(Object columns) =>
      _on((b) => b.orWhereAfterToday(_qualifyAll(columns)));

  /// [whereTodayOrAfter] joined with `OR`.
  ModelQuery<T> orWhereTodayOrAfter(Object columns) =>
      _on((b) => b.orWhereTodayOrAfter(_qualifyAll(columns)));

  ModelQuery<T> _on(void Function(QueryBuilder builder) apply) {
    apply(builder);
    return this;
  }

  List<String> _qualifyAll(Object columns) => switch (columns) {
    final String column => [_qualify(column)],
    final Iterable<Object?> list => [for (final c in list) _qualify('$c')],
    _ => throw ArgumentError.value(columns, 'columns', 'String or List'),
  };

  /// Rows where any of [columns] matches: `whereAny(['name', 'email'],
  /// 'like', '%ana%')`.
  ModelQuery<T> whereAny(List<String> columns, String operator, Object? value) {
    builder.whereAny(columns, operator, value);
    return this;
  }

  /// [whereAny] joined with `OR`.
  ModelQuery<T> orWhereAny(
    List<String> columns,
    String operator,
    Object? value,
  ) => _on((b) => b.orWhereAny(columns, operator, value));

  /// Rows where every one of [columns] matches.
  ModelQuery<T> whereAll(
    List<String> columns,
    String operator,
    Object? value,
  ) => _on((b) => b.whereAll(columns, operator, value));

  /// [whereAll] joined with `OR`.
  ModelQuery<T> orWhereAll(
    List<String> columns,
    String operator,
    Object? value,
  ) => _on((b) => b.orWhereAll(columns, operator, value));

  /// Rows where none of [columns] matches.
  ModelQuery<T> whereNone(
    List<String> columns,
    String operator,
    Object? value,
  ) => _on((b) => b.whereNone(columns, operator, value));

  /// [whereNone] joined with `OR`.
  ModelQuery<T> orWhereNone(
    List<String> columns,
    String operator,
    Object? value,
  ) => _on((b) => b.orWhereNone(columns, operator, value));

  /// Replaces the selected columns.
  ModelQuery<T> select(List<Object> columns) {
    builder.select(columns);
    return this;
  }

  /// Adds columns to the selection.
  ModelQuery<T> addSelect(List<Object> columns) {
    builder.addSelect(columns);
    return this;
  }

  /// Adds a raw select expression with `?` [bindings].
  ModelQuery<T> selectRaw(String sql, [List<Object?> bindings = const []]) {
    builder.selectRaw(sql, bindings);
    return this;
  }

  /// Selects only distinct rows.
  ModelQuery<T> distinct() {
    builder.distinct();
    return this;
  }

  /// An inner join, as [QueryBuilder.join]. Models are hydrated from every
  /// selected column, so select the model's columns when joined columns clash.
  ModelQuery<T> join(
    String table,
    Object first, [
    String? operator,
    String? second,
  ]) {
    builder.join(table, first, operator, second);
    return this;
  }

  /// A left join, as [QueryBuilder.leftJoin].
  ModelQuery<T> leftJoin(
    String table,
    Object first, [
    String? operator,
    String? second,
  ]) {
    builder.leftJoin(table, first, operator, second);
    return this;
  }

  /// `GROUP BY` [columns].
  ModelQuery<T> groupBy(List<Object> columns) {
    builder.groupBy(columns);
    return this;
  }

  /// A `HAVING` condition.
  ModelQuery<T> having(Object column, String operator, Object? value) {
    builder.having(column, operator, value);
    return this;
  }

  /// [having] joined with `OR`.
  ModelQuery<T> orHaving(Object column, String operator, Object? value) =>
      _on((b) => b.orHaving(column, operator, value));

  /// A raw `HAVING` condition with `?` [bindings].
  ModelQuery<T> havingRaw(String sql, [List<Object?> bindings = const []]) =>
      _on((b) => b.havingRaw(sql, bindings));

  /// [havingRaw] joined with `OR`.
  ModelQuery<T> orHavingRaw(String sql, [List<Object?> bindings = const []]) =>
      _on((b) => b.orHavingRaw(sql, bindings));

  /// Orders by [column], `asc` or `desc`.
  ModelQuery<T> orderBy(Object column, [String direction = 'asc']) {
    builder.orderBy(column, direction);
    return this;
  }

  /// Orders by [column], descending.
  ModelQuery<T> orderByDesc(Object column) => orderBy(column, 'desc');

  /// Orders by raw SQL: [sql] is used as written, so values go in
  /// [bindings].
  ModelQuery<T> orderByRaw(String sql, [List<Object?> bindings = const []]) {
    builder.orderByRaw(sql, bindings);
    return this;
  }

  /// Newest first, by [column] or the model's `created_at` column.
  ModelQuery<T> latest([Object? column]) =>
      orderBy(column ?? definition.createdAt, 'desc');

  /// Oldest first, by [column] or the model's `created_at` column.
  ModelQuery<T> oldest([Object? column]) =>
      orderBy(column ?? definition.createdAt, 'asc');

  /// Random order.
  ModelQuery<T> inRandomOrder() {
    builder.inRandomOrder();
    return this;
  }

  /// At most [value] models.
  ModelQuery<T> limit(int value) {
    builder.limit(value);
    return this;
  }

  /// Laravel's alias of [limit].
  ModelQuery<T> take(int value) => limit(value);

  /// Skips the first [value] rows.
  ModelQuery<T> offset(int value) {
    builder.offset(value);
    return this;
  }

  /// Laravel's alias of [offset].
  ModelQuery<T> skip(int value) => offset(value);

  /// The models of page [page] (from 1), [perPage] defaulting to the
  /// model's `perPage`.
  ModelQuery<T> forPage(int page, [int? perPage]) {
    builder.forPage(page, perPage ?? definition.perPage);
    return this;
  }

  /// Locks the selected rows until the transaction ends (`FOR UPDATE`).
  ModelQuery<T> lockForUpdate() {
    builder.lockForUpdate();
    return this;
  }

  /// A shared lock on the selected rows.
  ModelQuery<T> sharedLock() {
    builder.sharedLock();
    return this;
  }

  /// Applies [callback] only when [condition] is true (else [otherwise]):
  /// `query.when(search != null, (q) => q.whereLike('name', '%$search%'))`.
  ModelQuery<T> when(
    bool condition,
    void Function(ModelQuery<T> query) callback, [
    void Function(ModelQuery<T> query)? otherwise,
  ]) {
    if (condition) {
      refuseFuture(callback(this) as Object?);
    } else if (otherwise != null) {
      refuseFuture(otherwise(this) as Object?);
    }
    return this;
  }

  /// Calls [callback] with the query and returns it.
  ModelQuery<T> tap(void Function(ModelQuery<T> query) callback) {
    refuseFuture(callback(this) as Object?);
    return this;
  }

  // ---------------------------------------------------------------------------
  // Scopes, soft deletes
  // ---------------------------------------------------------------------------

  /// Applies the local scope [name] (`scopes:` in the definition). As in
  /// Laravel, the conditions before it and the scope's own are each put in
  /// parentheses when they hold an `OR`, so `a OR b` followed by a scope's
  /// `c OR d` reads `(a OR b) AND (c OR d)`. A scope whose first condition
  /// is an `orWhere` is joined with `OR`, as in Laravel:
  /// `(a OR b) OR (c AND d)`.
  ModelQuery<T> scope(String name, [List<Object?> args = const []]) {
    final fn = definition.scopes[name];
    if (fn == null) {
      throw StateError(
        'Model [${definition.table}] has no scope named [$name].',
      );
    }
    _callScope(() => fn(this, args), joinWithAnd: false);
    return this;
  }

  /// Runs [apply], which adds conditions to this query, as Laravel's
  /// `Builder::callScope` runs a scope: the conditions that were there
  /// before and the ones it added are each put in parentheses if they hold
  /// an `OR`, so `a OR b` followed by a scope's `c` reads `(a OR b) AND c`.
  /// Global scopes, the soft delete constraint, local scopes and the
  /// constraints of `whereHas`, `whereHasMorph` and the aggregates go
  /// through it.
  ///
  /// Unlike Laravel, [apply] runs on an empty condition list, so a scope
  /// that calls another scope after its own conditions (a global scope
  /// ending in a local scope, a `whereHas` constraint calling `scope`) is
  /// grouped as a whole, and a scope cannot see or remove the conditions
  /// written before it. With [joinWithAnd] (everything but local scopes)
  /// the added group is joined with `AND` even when its first condition is
  /// an `orWhere`, where Laravel would join it with `OR`.
  ///
  /// When [apply] throws, the query gets back the where conditions, the
  /// global scope and trash settings, the eager loads and the aggregates
  /// it had before, and the error is rethrown. Other changes [apply] made
  /// to the builder (orders, joins, a limit, a table alias) stay.
  void _callScope(void Function() apply, {bool joinWithAnd = true}) {
    final wheres = builder.ast.wheres;
    final prior = [...wheres];
    final settings = _ScopeSettings(this);
    wheres.clear();
    try {
      refuseFuture(apply() as Object?);
    } catch (_) {
      wheres
        ..clear()
        ..addAll(prior);
      settings.restore(this);
      rethrow;
    }
    if (wheres.isEmpty) {
      wheres.addAll(prior);
      return;
    }
    final priorGrouped = _groupedForScope(prior);
    if (!_holdsOr(wheres)) {
      // The usual scope (`where('tenant_id', 1)`): its conditions stay as
      // they are, after the prior ones.
      wheres.insertAll(0, priorGrouped);
      return;
    }
    final boolean = joinWithAnd
        ? 'AND'
        : SqlTokens.boolean(wheres.first.boolean);
    final added = NestedWhere([...wheres], boolean: boolean);
    wheres
      ..clear()
      ..addAll(priorGrouped)
      ..add(added);
  }

  /// [slice] as one nested condition when it holds an `OR`, joined with the
  /// boolean of its first condition (a negated group's `NOT` stays on that
  /// condition); otherwise [slice] as it is. Laravel's
  /// `groupWhereSliceForScope`.
  static List<WhereClause> _groupedForScope(List<WhereClause> slice) {
    if (!_holdsOr(slice)) {
      return slice;
    }
    return [
      NestedWhere(slice, boolean: SqlTokens.boolean(slice.first.boolean)),
    ];
  }

  /// Whether a condition of [wheres] is joined with `OR`, in any letter
  /// case. Every boolean the builder stores is `AND` or `OR` in some case
  /// ([SqlTokens.boolean] refuses the rest), so it is compared by its code
  /// units, without making an upper-case copy.
  static bool _holdsOr(List<WhereClause> wheres) {
    for (final where in wheres) {
      final boolean = where.boolean;
      if (boolean.length == 2 &&
          boolean.codeUnitAt(0) | 0x20 == 0x6f &&
          boolean.codeUnitAt(1) | 0x20 == 0x72) {
        return true;
      }
    }
    return false;
  }

  /// Without every global scope, soft deletes included; with [names], only
  /// those of `namedGlobalScopes`.
  ModelQuery<T> withoutGlobalScopes([List<String>? names]) {
    if (names == null) {
      _withoutGlobalScopes = true;
    } else {
      _withoutNamedScopes.addAll(names);
    }
    return this;
  }

  /// Leaves out the global scope named [name] for this query.
  ModelQuery<T> withoutGlobalScope(String name) => withoutGlobalScopes([name]);

  /// [Model.automaticallyEagerLoad] for the results of this query.
  ModelQuery<T> withRelationshipAutoloading() {
    _autoload = true;
    return this;
  }

  /// Includes soft deleted models: drops the default `deleted_at IS NULL`.
  /// What [onlyTrashed] or [withoutTrashed] asked still holds, as in
  /// Laravel, where their conditions stay in the query.
  ModelQuery<T> withTrashed() {
    _withTrashed = true;
    return this;
  }

  /// Only soft deleted models: `deleted_at IS NOT NULL` holds for the whole
  /// query from now on, also after [withTrashed], [withoutGlobalScopes]
  /// and in [forceDelete]. On a model without soft deletes it changes
  /// nothing that is read, and a bulk write after it is a [StateError].
  ModelQuery<T> onlyTrashed() {
    _onlyTrashed = true;
    _withTrashed = true;
    return this;
  }

  /// Leaves out soft deleted models: `deleted_at IS NULL` holds for the
  /// whole query from now on, also after [withTrashed] and
  /// [withoutGlobalScopes]. After [onlyTrashed] no row matches, as in
  /// Laravel.
  ModelQuery<T> withoutTrashed() {
    _withoutTrashed = true;
    _withTrashed = true;
    return this;
  }

  // ---------------------------------------------------------------------------
  // Relations
  // ---------------------------------------------------------------------------

  /// Eager loads relations: `with(['posts', 'posts.comments'])` or
  /// `with({'posts': (q) => q.where('published', true)})`.
  ModelQuery<T> with_(Object relations) {
    _with.addAll(parseWith(relations));
    return this;
  }

  /// Adds `<relation>_count` columns (`'posts as drafts_count'` names the
  /// column).
  ModelQuery<T> withCount(Object relations) =>
      _withAggregate(relations, 'count', '*');

  /// Adds `<relation>_sum_<column>` columns.
  ModelQuery<T> withSum(Object relations, Object column) => _withAggregate(
    relations,
    'sum',
    QueryBuilder.columnName(column, 'column'),
  );

  /// Adds `<relation>_avg_<column>` columns.
  ModelQuery<T> withAvg(Object relations, Object column) => _withAggregate(
    relations,
    'avg',
    QueryBuilder.columnName(column, 'column'),
  );

  /// Adds `<relation>_min_<column>` columns.
  ModelQuery<T> withMin(Object relations, Object column) => _withAggregate(
    relations,
    'min',
    QueryBuilder.columnName(column, 'column'),
  );

  /// Adds `<relation>_max_<column>` columns.
  ModelQuery<T> withMax(Object relations, Object column) => _withAggregate(
    relations,
    'max',
    QueryBuilder.columnName(column, 'column'),
  );

  /// Adds boolean `<relation>_exists` columns.
  ModelQuery<T> withExists(Object relations) =>
      _withAggregate(relations, 'exists', '*');

  ModelQuery<T> _withAggregate(
    Object relations,
    String function,
    String column,
  ) {
    for (final MapEntry(key: name, :value) in parseWith(relations).entries) {
      // `posts as drafts` (any case of "as"), as Laravel splits it.
      final parts = name.split(RegExp(r'\s+as\s+', caseSensitive: false));
      final relation = parts.first.trim();
      final alias = parts.length > 1
          ? parts[1].trim()
          : _aggregateAlias(relation, function, column);
      _aggregates.add((relation, function, column, alias, value));
    }
    return this;
  }

  /// Laravel's default name: `snake("$relation $function $column")` with
  /// punctuation removed, and no column part for `count` and `exists`.
  static String _aggregateAlias(
    String relation,
    String function,
    String column,
  ) {
    final words = column == '*'
        ? '$relation $function'
        : '$relation $function $column';
    return words
        .replaceAll(RegExp(r'[^A-Za-z0-9\s_]'), '')
        .replaceAllMapped(RegExp('([a-z0-9])([A-Z])'), (m) => '${m[1]}_${m[2]}')
        .trim()
        .replaceAll(RegExp(r'\s+'), '_')
        .toLowerCase();
  }

  /// Filters on the existence of related rows. [relation] may be nested
  /// (`posts.comments`): each level becomes an `EXISTS` inside the previous
  /// one, and [constraint] applies to the last.
  ModelQuery<T> whereHas(
    Object relation, [
    RelationConstraint? constraint,
    String boolean = 'AND',
  ]) => _has(_relationName(relation), constraint, boolean: boolean);

  /// [whereHas] joined with `OR`.
  ModelQuery<T> orWhereHas(Object relation, [RelationConstraint? constraint]) =>
      whereHas(relation, constraint, 'OR');

  /// Models with at least one related row through [relation].
  ModelQuery<T> has(Object relation) => whereHas(relation);

  /// [has] joined with `OR`.
  ModelQuery<T> orHas(Object relation) => whereHas(relation, null, 'OR');

  /// Models with no related row matching [constraint] through [relation].
  ModelQuery<T> whereDoesntHave(
    Object relation, [
    RelationConstraint? constraint,
  ]) => _has(_relationName(relation), constraint, not: true);

  /// [whereDoesntHave] joined with `OR`.
  ModelQuery<T> orWhereDoesntHave(
    Object relation, [
    RelationConstraint? constraint,
  ]) => _has(_relationName(relation), constraint, not: true, boolean: 'OR');

  /// Models with no related row through [relation].
  ModelQuery<T> doesntHave(Object relation) => whereDoesntHave(relation);

  /// [doesntHave] joined with `OR`.
  ModelQuery<T> orDoesntHave(Object relation) => orWhereDoesntHave(relation);

  /// [relation] as a name: a string, which a typed relation
  /// (`User.rels.posts`) is at run time; anything else is an [ArgumentError].
  static String _relationName(Object relation) => switch (relation) {
    final String name => name,
    _ => throw ArgumentError.value(
      relation,
      'relation',
      'Not a relation name (a String or a typed relation such as '
          'User.rels.posts)',
    ),
  };

  /// Filters on a `MorphTo` relation whose owner is one of [types] and
  /// matches [constraint] (called with each type).
  ModelQuery<T> whereHasMorph(
    Object relation,
    List<ModelDefinition<Model>> types, [
    MorphConstraint? constraint,
  ]) => _hasMorph(_morphTo(relation), types, constraint);

  /// [whereHasMorph] joined with `OR`.
  ModelQuery<T> orWhereHasMorph(
    Object relation,
    List<ModelDefinition<Model>> types, [
    MorphConstraint? constraint,
  ]) => _hasMorph(_morphTo(relation), types, constraint, boolean: 'OR');

  /// Rows whose `MorphTo` owner is one of [types] but does not match
  /// [constraint] (or no longer exists).
  ModelQuery<T> whereDoesntHaveMorph(
    Object relation,
    List<ModelDefinition<Model>> types, [
    MorphConstraint? constraint,
  ]) => _hasMorph(_morphTo(relation), types, constraint, not: true);

  /// [whereDoesntHaveMorph] joined with `OR`.
  ModelQuery<T> orWhereDoesntHaveMorph(
    Object relation,
    List<ModelDefinition<Model>> types, [
    MorphConstraint? constraint,
  ]) => _hasMorph(
    _morphTo(relation),
    types,
    constraint,
    not: true,
    boolean: 'OR',
  );

  ModelQuery<T> _has(
    String name,
    RelationConstraint? constraint, {
    bool not = false,
    String boolean = 'AND',
  }) {
    final dot = name.indexOf('.');
    final head = dot == -1 ? name : name.substring(0, dot);
    // `a.b.c`: the rest is a (positive) whereHas inside the subquery of `a`,
    // as Laravel's hasNested builds it.
    final inner = dot == -1
        ? constraint
        : (ModelQuery<Model> query) {
            query.whereHas(name.substring(dot + 1), constraint);
          };
    final relation = definition.requireRelation(head);
    if (relation is MorphTo) {
      // Laravel queries every stored type ('*'); without reflection the
      // candidates are the types the relation knows.
      final types = relation.knownTypes;
      if (types.isEmpty) {
        throw StateError(
          'MorphTo [$head] on [${definition.table}] lists no types: pass '
          'MorphTo(types: [...]), register Relation.morphMap() or use '
          'whereHasMorph().',
        );
      }
      return _hasMorph(
        relation,
        types,
        inner == null ? null : (query, _) => inner(query),
        not: not,
        boolean: boolean,
        orNull: not,
      );
    }
    final sub = relation.existenceQuery(
      definition as ModelDefinition<Model>,
      _db,
      parentTable: tableName,
    );
    if (inner != null) {
      // After the correlation, grouped: `fk = parent.id AND (a OR b)`.
      sub._callScope(() => inner(sub));
    }
    builder.whereExists(sub.prepared(), not: not, boolean: boolean);
    return this;
  }

  /// `(type = 'A' AND EXISTS (owner A)) OR (type = 'B' AND EXISTS (...))`,
  /// as Laravel's `hasMorph` builds it; [orNull] also matches rows without
  /// an owner (`doesntHave` on every type).
  ModelQuery<T> _hasMorph(
    MorphTo relation,
    List<ModelDefinition<Model>> types,
    MorphConstraint? constraint, {
    bool not = false,
    String boolean = 'AND',
    bool orNull = false,
  }) {
    if (types.isEmpty) {
      // Laravel compares 0 with the count: never true for "has".
      if (!not) {
        builder.whereRaw('0 = 1', const [], boolean);
      }
      return this;
    }
    final typeColumn = _qualify(relation.morphType);
    builder.where(
      (QueryBuilder group) {
        for (final type in types) {
          final sub = relation.correlatedTo(type, _db, parentTable: tableName);
          if (constraint != null) {
            sub._callScope(() => constraint(sub, type));
          }
          group.orWhere((QueryBuilder query) {
            query
              ..where(typeColumn, Relation.morphClassOf(type))
              ..whereExists(sub.prepared(), not: not);
          });
        }
        if (orNull) {
          group.orWhereNull(typeColumn);
        }
      },
      null,
      null,
      boolean,
    );
    return this;
  }

  MorphTo _morphTo(Object named) {
    final name = _relationName(named);
    final relation = definition.requireRelation(name);
    if (relation is! MorphTo) {
      throw StateError(
        'Relation [$name] on [${definition.table}] is not a MorphTo relation.',
      );
    }
    return relation;
  }

  /// `whereHas` + `with` with the same constraint.
  ModelQuery<T> withWhereHas(
    Object relation, [
    RelationConstraint? constraint,
  ]) {
    final name = _relationName(relation);
    whereHas(name.split(':').first, constraint);
    _with.addAll(parseWith({name: constraint}));
    return this;
  }

  ModelQuery<Model> _correlated(String name, RelationConstraint? constraint) {
    final relation = definition.requireRelation(name);
    final sub = relation.existenceQuery(
      definition as ModelDefinition<Model>,
      _db,
      parentTable: tableName,
    );
    if (constraint != null) {
      sub._callScope(() => constraint(sub));
    }
    return sub;
  }

  /// The name this query's table goes by: [definition]'s table, or the
  /// alias of a self-relation subquery.
  String get tableName => _tableAlias ?? definition.table;

  /// Gives the table an [alias] (`FROM categories AS laravel_reserved_0`),
  /// used by relation subqueries on the parent's own table. Soft deletes and
  /// key lookups are qualified with it.
  ModelQuery<T> aliasTable(String alias) {
    builder.from(definition.table, alias: alias);
    _tableAlias = alias;
    return this;
  }

  /// Parses `with()` arguments into `name → constraint` pairs.
  ///
  /// `relation:column,column` selects those columns of the relation
  /// (Laravel's `with('user:id,name')`, also as a map key next to a
  /// constraint); the keys the relation matches on are added when left out.
  static Map<String, RelationConstraint?> parseWith(Object relations) {
    final parsed = <String, RelationConstraint?>{};
    void add(String entry, RelationConstraint? constraint) {
      final colon = entry.indexOf(':');
      if (colon < 0) {
        parsed[entry.trim()] = constraint;
        return;
      }
      final columns = [
        for (final column in entry.substring(colon + 1).split(','))
          if (column.trim().isNotEmpty) column.trim(),
      ];
      parsed[entry.substring(0, colon).trim()] = columns.isEmpty
          ? constraint
          : (ModelQuery<Model> query) {
              query.builder.select(columns);
              refuseFuture(constraint?.call(query) as Object?);
            };
    }

    switch (relations) {
      case String():
        add(relations, null);
      case List<Object?>():
        for (final relation in relations) {
          add('$relation', null);
        }
      case Map<Object?, Object?>():
        for (final entry in relations.entries) {
          final constraint = entry.value as RelationConstraint?;
          // Not only when it runs: that is after the parents were read.
          refuseAsync(constraint);
          add('${entry.key}', constraint);
        }
      default:
        throw ArgumentError.value(
          relations,
          'relations',
          'Expected a String, List or Map',
        );
    }
    return parsed;
  }

  // ---------------------------------------------------------------------------
  // Execution
  // ---------------------------------------------------------------------------

  /// Holds this query to the rows [condition] describes, whatever is added
  /// to it: an `orWhere` does not get out of it, `withTrashed()` and
  /// `withoutGlobalScopes()` do not drop it. The row a one-of-many relation
  /// picked (`HasOne.ofMany`). [condition] is asked each time the query runs.
  @internal
  void holdOnly(WhereClause Function() condition) => _only = condition;

  /// Has every model that this query makes hold [values], over what its
  /// caller gives: the foreign key of the parent a relation's query is of.
  @internal
  void giveNew(Map<String, Object?> values) => _given = {..._given, ...values};

  /// The builder this query runs: a copy with the global scopes, the soft
  /// delete constraint and the `withCount` columns applied. The query itself
  /// is left as it is, so it can be extended and run again.
  QueryBuilder prepared() => _applyScopes()._compiled();

  /// This query for another one to hold, as Laravel's `toBase()` gives it:
  /// with its scopes, and without the columns that only an eager load reads.
  @internal
  @override
  QueryBuilder subqueryBuilder() {
    final scoped = _applyScopes();
    scoped._with.clear();
    return scoped._compiled();
  }

  /// A copy of this query with its global scopes, named global scopes and
  /// soft delete constraint applied, each through [_callScope] as Laravel's
  /// `applyScopes` applies them: whatever the query's own conditions are,
  /// every scope holds for all of them.
  ///
  /// The conditions of `onlyTrashed()` and `withoutTrashed()` are applied
  /// the same way: each holds for the whole query whatever the call order
  /// (in Laravel they are added where they are called), and, as in Laravel,
  /// neither is dropped by `withTrashed()` or `withoutGlobalScopes()`, which
  /// drop only the default `deleted_at IS NULL`.
  ModelQuery<T> _applyScopes() => ModelQuery<T>._copyOf(this)._scopedItself();

  /// [_applyScopes] without the copy, for a query that is not used again.
  ModelQuery<T> _scopedItself() {
    final only = _only;
    if (!_withoutGlobalScopes) {
      for (final scope in definition.globalScopes) {
        _callScope(() => scope(this));
      }
      for (final MapEntry(:key, :value)
          in definition.namedGlobalScopes.entries) {
        if (!_withoutNamedScopes.contains(key)) {
          _callScope(() => value(this));
        }
      }
    }
    if (definition.softDeletes) {
      final column = _qualify(definition.deletedAt);
      if (_onlyTrashed) {
        _callScope(() => builder.whereNotNull(column));
      }
      if (_withoutTrashed || (!_withTrashed && !_withoutGlobalScopes)) {
        _callScope(() => builder.whereNull(column));
      }
    }
    if (only != null) {
      _callScope(() => builder.where(only()));
    }
    return this;
  }

  /// The builder of this query with the columns eager loads need and the
  /// aggregate subqueries added. It changes the builder, so it is called
  /// once, on the fresh copy [_applyScopes] returns.
  QueryBuilder _compiled() {
    final query = builder;
    if (_with.isNotEmpty) {
      // `select(['title']).with_('user')` still reads `user_id`.
      Relation.keepColumns(query, tableName, [
        for (final name in {for (final w in _with.keys) w.split('.').first})
          ...?definition.relation(name)?.parentColumns,
      ]);
    }
    if (_aggregates.isNotEmpty) {
      if (query.ast.columns.isEmpty) {
        query.select(['$tableName.*']);
      }
      final grammar = QueryGrammar.forDialect(
        _db.dialectOf(definition.connection),
      );
      for (final (name, function, column, alias, constraint) in _aggregates) {
        final sub = _correlated(name, constraint);
        if (function != 'exists') {
          final target = column == '*'
              ? '*'
              : grammar.wrap(
                  column.contains('.') ? column : '${sub.tableName}.$column',
                );
          sub.builder.select([
            RawExpression('${function.toUpperCase()}($target)'),
          ]);
        }
        // As an AST, not compiled SQL: PostgreSQL numbers its placeholders
        // ($1, $2...) across the whole statement.
        query.selectSub(sub.prepared(), alias, exists: function == 'exists');
      }
    }
    return query;
  }

  /// The SQL this query runs, with `?` placeholders, for debugging.
  String toSql() => prepared().toSql();

  /// The value of the primary key when the row of one key is all this query
  /// asks for (`find`, a route's model), and no scope has a say in it.
  Object? get _onlyKey {
    if (_withTrashed ||
        _onlyTrashed ||
        _withoutTrashed ||
        _withoutGlobalScopes ||
        _only != null ||
        _tableAlias != null ||
        _aggregates.isNotEmpty ||
        definition.globalScopes.isNotEmpty ||
        definition.namedGlobalScopes.isNotEmpty) {
      return null;
    }
    final where = builder.ast.onlyWhere;
    if (where == null ||
        where.operator != '=' ||
        where.boolean != 'AND' ||
        where.escaped ||
        builder.ast.table != definition.table) {
      return null;
    }
    final value = where.value;
    return (value is int || value is String) && where.column == _qualifiedKey
        ? value
        : null;
  }

  /// The SQL that reads the row of one key of a model, for each dialect and
  /// each of the two kinds of key: the query compiles to the same each time.
  static final Expando<List<String?>> _keySql = Expando('SQL of a key');

  /// The row whose key is [key], for a query that asks for nothing else.
  Future<List<Map<String, Object?>>> _rowOf(Object key) {
    final executor = _db.readyExecutor(definition.connection);
    return executor != null
        ? _rowFrom(executor, key)
        : _db
              .executor(definition.connection)
              .then((executor) => _rowFrom(executor, key));
  }

  Future<List<Map<String, Object?>>> _rowFrom(
    QueryExecutor executor,
    Object key,
  ) {
    final kept = _keySql[definition] ??= List.filled(
      SqlDialect.values.length * 2,
      null,
    );
    // The values are the key and the limit.
    final at = executor.dialect.index * 2 + (key is int ? 0 : 1);
    if (kept[at] case final sql?) {
      return ColumnSelect.run(executor, sql, <Object?>[key, 1]);
    }
    final query = ModelQuery<T>(definition, db: _db).whereKey(key);
    final compiled = QueryGrammar.forDialect(executor.dialect)
        .compileSelect(query._applyScopes()._compiled().limit(1).ast);
    if (compiled.bindings case [final first, 1] when identical(first, key)) {
      kept[at] = compiled.sql;
    }
    return ColumnSelect.run(executor, compiled.sql, compiled.bindings);
  }

  FutureOr<ModelCollection<T>> _hydrateAll(List<Map<String, Object?>> rows) {
    // `withExists` columns read as bool, as Laravel casts them.
    final exists = [
      for (final (_, function, _, alias, _) in _aggregates)
        if (function == 'exists') alias,
    ];
    if (exists.isNotEmpty) {
      rows = [
        for (final row in rows)
          {
            ...row,
            for (final alias in exists)
              alias: switch (row[alias]) {
                final bool value => value,
                final num value => value != 0,
                final Object value => '$value' == '1' || '$value' == 't',
                null => false,
              },
          },
      ];
    }
    return _modelsOf(rows, _with, _autoload);
  }

  /// The models of [rows]: at once when nobody hears that they were read and
  /// no relation of theirs is loaded, else once both are done.
  FutureOr<ModelCollection<T>> _modelsOf(
    List<Map<String, Object?>> rows,
    Map<String, RelationConstraint?> wants,
    bool groups,
  ) {
    final autoload = groups || Model.automaticallyEagerLoad;
    makingModelsOfQueryRows = true;
    final ModelCollection<T> models;
    try {
      models = ModelCollection<T>(definition.hydrateAll(rows, db: _db));
    } finally {
      makingModelsOfQueryRows = false;
    }
    final isHeard = Model.anyHearsRetrieved(models);
    if (isHeard || wants.isNotEmpty && models.isNotEmpty) {
      return _completed(models, wants, autoload: autoload, isHeard: isHeard);
    }
    if (autoload) {
      Model.groupForAutoloading(models);
    }
    return models;
  }

  /// [models] once their `retrieved` was heard and [wants] are loaded.
  Future<ModelCollection<T>> _completed(
    ModelCollection<T> models,
    Map<String, RelationConstraint?> wants, {
    required bool autoload,
    required bool isHeard,
  }) async {
    if (isHeard) {
      final allowed = Future<bool>.value(true);
      for (final model in models) {
        final fired = Model.fireRetrieved(model, allowed);
        if (fired != null) {
          await fired;
        }
      }
    }
    if (wants.isNotEmpty && models.isNotEmpty) {
      await loadRelationsOn(models, wants, autoload: autoload);
    }
    if (autoload) {
      Model.groupForAutoloading(models);
    }
    return models;
  }

  /// Eager loads [wants] (possibly nested `a.b.c`) onto [models]. A default
  /// relation ([ModelDefinition.withRelations]) is not loaded again on the
  /// rows it is being loaded on, when it comes back to all of them.

  Future<void> loadRelationsOn(
    List<Model> models,
    Map<String, RelationConstraint?> wants, {
    bool autoload = false,
  }) {
    // One relation with none under it, as most loads are, is the whole load:
    // nothing is left to do behind it.
    if (!autoload && wants.length == 1) {
      try {
        final name = wants.keys.first;
        if (!name.contains('.')) {
          final relation = definition.requireRelation(name);
          final asked = wants[name];
          final within = asked == null
              ? _PlainLoad(definition, name, const [], _within, models)
              : null;
          return within != null && within.isAgain
              ? Future<void>.value()
              : _eagerLoad(relation, models, asked, within, const {});
        }
      } catch (error, stack) {
        return Future.error(error, stack);
      }
    }
    return _loadInSteps(models, wants, autoload: autoload);
  }

  /// Loads [relation] on [models] under what was [asked] of it, with the
  /// columns its own relations [nested] read.
  Future<void> _eagerLoad(
    Relation<Model> relation,
    List<Model> models,
    RelationConstraint? asked,
    _PlainLoad? within,
    Set<String> nested,
  ) {
    // Grouped, as in whereHas: `fk IN (...) AND (a OR b)`. An OR that got
    // out would bring the same rows again for each batch of parents.
    final own = asked == null
        ? null
        : (ModelQuery<Model> query) =>
              query._callScope(() => asked(query) as Object?);
    return relation.eagerLoad(
      models,
      _db,
      nested.isEmpty && within == null
          ? own
          : (ModelQuery<Model> query) {
              query
                .._within = within
                .._isOfLoad = asked == null;
              refuseFuture(own?.call(query) as Object?);
              if (nested.isEmpty) {
                return;
              }
              // The children's own relations read these columns.
              Relation.keepColumns(query.builder, query.tableName, [
                for (final name in nested)
                  ...?query.definition.relation(name)?.parentColumns,
              ]);
            },
    );
  }

  /// [loadRelationsOn] of several relations, one after the other, or of one
  /// that has more to load behind it.
  Future<void> _loadInSteps(
    List<Model> models,
    Map<String, RelationConstraint?> wants, {
    required bool autoload,
  }) async {
    final byRoot = <String, Map<String, RelationConstraint?>>{};
    final rootConstraints = <String, RelationConstraint?>{};
    for (final entry in wants.entries) {
      final dot = entry.key.indexOf('.');
      if (dot == -1) {
        rootConstraints[entry.key] = entry.value;
        byRoot.putIfAbsent(entry.key, () => {});
      } else {
        final root = entry.key.substring(0, dot);
        byRoot.putIfAbsent(root, () => {})[entry.key.substring(dot + 1)] =
            entry.value;
        rootConstraints.putIfAbsent(root, () => null);
      }
    }
    for (final entry in byRoot.entries) {
      final relation = definition.requireRelation(entry.key);
      final asked = rootConstraints[entry.key];
      final nested = {for (final key in entry.value.keys) key.split('.').first};
      // Null under a constraint, which can ask for less than the last time.
      _PlainLoad? within;
      if (asked == null) {
        final nested = entry.value.keys;
        within = _PlainLoad(definition, entry.key, nested, _within, models);
        if (within.isAgain) {
          continue;
        }
      }
      await _eagerLoad(relation, models, asked, within, nested);
      if (autoload) {
        Model.groupForAutoloading(relation.loadedModels(models));
      }
      if (entry.value.isNotEmpty) {
        // Grouped by definition: a MorphTo loads posts and videos together,
        // and each needs its own relations.
        final byDefinition = <ModelDefinition<Model>, List<Model>>{};
        for (final child in relation.loadedModels(models)) {
          byDefinition.putIfAbsent(child.modelDefinition, () => []).add(child);
        }
        for (final MapEntry(key: childDefinition, value: children)
            in byDefinition.entries) {
          final query = childDefinition.query(db: _db).._within = within;
          await query.loadRelationsOn(
            children,
            entry.value,
            autoload: autoload,
          );
        }
      }
    }
  }

  /// Runs the query and returns the models, with eager loaded relations and
  /// `withCount` values.
  Future<ModelCollection<T>> get() async {
    final scoped = _applyScopes();
    return scoped._hydrateAll(await scoped._compiled().getRows());
  }

  /// The query for an eager-load batch of many parents, ready to be sent, and
  /// the one that makes the models of its rows ([modelsOf]): the relation
  /// waits for the rows itself, with no future between. [keep] adds the
  /// columns the relation matches its rows on to the query once its global
  /// scopes are applied, which may have replaced the selection. A limit or
  /// offset the query has then holds for each value of the column named
  /// [partition] in the rows (holding the parent's key) instead of the
  /// whole batch, as in Laravel 11; ties in the query's order go by the
  /// related key, in the direction of its last order. A union or a row lock
  /// with a limit is refused before the query runs. The scopes go on a copy,
  /// for a constraint may keep the query it was given.
  @internal
  (ModelQuery<T>, QueryBuilder) readPerParent({
    required String partition,
    required void Function(QueryBuilder query) keep,
  }) {
    final scoped = _isOfLoad ? _scopedItself() : _applyScopes();
    keep(scoped.builder);
    final query = scoped._compiled();
    final ast = query.ast;
    if (ast.limit != null ||
        ast.offset != null ||
        // Set before the union.
        ast.firstLimit != null ||
        ast.firstOffset != null) {
      if (ast.unions.isNotEmpty || ast.lock != LockMode.none) {
        throw UnsupportedError(
          'An eager-load constraint of [${definition.table}] with a limit or '
          'offset, which applies to each parent, cannot also use '
          '${ast.unions.isNotEmpty ? 'a union' : 'a row lock'}.',
        );
      }
      _selectTableOnce(ast);
      ast.groupLimit = GroupLimit(
        partition: partition,
        table: tableName,
        key: _qualifiedKey,
        limit: ast.limit,
        offset: ast.offset,
      );
      ast
        ..limit = null
        ..offset = null;
    }
    return (scoped, query);
  }

  /// The models of [rows], read with this query: at once where nothing more
  /// is to be waited for.
  @internal
  FutureOr<ModelCollection<T>> modelsOf(List<Map<String, Object?>> rows) =>
      _hydrateAll(rows);

  /// Selects every column of the table at most once in [ast], ahead of a
  /// limit per parent: the rows become a derived table, which refuses two
  /// columns of one name (MySQL, MariaDB), and PostgreSQL finds an order by
  /// such a name ambiguous. `*` and `table.*`, raw or not, after the first
  /// are dropped; the relation selects `table.*` itself and a constraint
  /// may select it again (`selectRaw('*')` adds). With a join, `*` would
  /// select the joined tables' columns too: it becomes `table.*`.
  void _selectTableOnce(QueryAst ast) {
    final columns = ast.columns;
    final joined = ast.joins.isNotEmpty;
    if (columns.isEmpty) {
      if (joined) {
        columns.add('$tableName.*');
      }
      return;
    }
    final all = '$tableName.*';
    var seen = false;
    for (var i = 0; i < columns.length; i++) {
      final column = columns[i];
      final text = column is String
          ? column
          : column is RawExpression && column.bindings.isEmpty
          ? column.sql.trim()
          : null;
      if (text != '*' && text != all) {
        continue;
      }
      if (seen) {
        columns.removeAt(i--);
      } else {
        seen = true;
        if (joined) {
          columns[i] = all;
        }
      }
    }
  }

  /// The first model, or null.
  Future<T?> first() async {
    if (_onlyKey case final key?) {
      // Of this moment: the query may change while it waits.
      final wants = _with.isEmpty
          ? const <String, RelationConstraint?>{}
          : {..._with};
      final groups = _autoload;
      final rows = await _rowOf(key);
      if (rows.isEmpty) {
        return null;
      }
      final models = _modelsOf(rows, wants, groups);
      return (models is ModelCollection<T> ? models : await models).first;
    }
    final scoped = _applyScopes();
    final rows = await scoped._compiled().limit(1).getRows();
    if (rows.isEmpty) {
      return null;
    }
    final models = scoped._hydrateAll(rows);
    return (models is ModelCollection<T> ? models : await models).first;
  }

  /// The first model; throws [ModelNotFoundException] (a 404) without one.
  Future<T> firstOrFail() async =>
      (await first()) ?? (throw ModelNotFoundException(definition.morphClass));

  /// The only matching model; throws [ModelNotFoundException] without one
  /// and `MultipleRecordsFoundException` with more.
  Future<T> sole() async {
    final scoped = _applyScopes();
    final rows = await scoped._compiled().limit(2).getRows();
    if (rows.isEmpty) {
      throw ModelNotFoundException(definition.morphClass);
    }
    if (rows.length > 1) {
      throw MultipleRecordsFoundException(rows.length);
    }
    return (await scoped._hydrateAll(rows)).first;
  }

  /// The model with primary key [id], or null.
  Future<T?> find(Object id) => whereKey(id).first();

  /// The model with primary key [id]; throws [ModelNotFoundException]
  /// (a 404) without one.
  Future<T> findOrFail(Object id) async =>
      (await find(id)) ??
      (throw ModelNotFoundException(definition.morphClass, [id]));

  /// The models whose primary keys are in [ids].
  Future<ModelCollection<T>> findMany(List<Object?> ids) =>
      whereIn(_qualify(definition.primaryKey), ids).get();

  /// The values of [column]: a list, or a map keyed by [key] when given.
  Future<Object> pluck(Object column, [Object? key]) =>
      prepared().pluck(column, key);

  /// The number of matching models.
  Future<int> count([Object column = '*']) => prepared().count(column);

  /// The sum of [column].
  Future<num?> sum(Object column) => prepared().sum(column);

  /// The average of [column].
  Future<num?> avg(Object column) => prepared().avg(column);

  /// The largest value of [column].
  Future<Object?> max(Object column) => prepared().max(column);

  /// The smallest value of [column].
  Future<Object?> min(Object column) => prepared().min(column);

  /// Whether any model matches.
  Future<bool> exists() => prepared().exists();

  /// Whether no model matches.
  Future<bool> doesntExist() => prepared().doesntExist();

  /// A page of models with the total count, in Laravel's paginator JSON;
  /// [perPage] defaults to the model's `perPage` (also for 0, as in
  /// Laravel), [page] to the request's `?page=`. A page number and a page
  /// size out of range are read as [QueryBuilder.paginate] reads them.
  Future<LengthAwarePaginator<T>> paginate({
    int? page,
    int? perPage,
    String? path,
    String pageName = 'page',
    Map<String, String> query = const {},
  }) async {
    final base = path ?? Pagination.resolvePath();
    final scoped = _applyScopes();
    final rows = await scoped._compiled().paginateRows(
      page: page,
      perPage: _perPage(perPage),
      path: base,
      pageName: pageName,
      query: query,
    );
    final models = await scoped._hydrateAll(rows.items);
    return LengthAwarePaginator<T>(
      items: models,
      total: rows.total,
      perPage: rows.perPage,
      currentPage: rows.currentPage,
      path: base,
      pageName: pageName,
      query: query,
    );
  }

  /// The page size asked for, or the model's without one (`null` or 0, as
  /// Laravel's `$perPage ?: $this->model->getPerPage()`).
  int _perPage(int? perPage) =>
      perPage == null || perPage == 0 ? definition.perPage : perPage;

  /// A page of models without counting the total: links to the next and
  /// previous page only.
  Future<SimplePaginator<T>> simplePaginate({
    int? page,
    int? perPage,
    String? path,
    String pageName = 'page',
    Map<String, String> query = const {},
  }) async {
    final base = path ?? Pagination.resolvePath();
    final scoped = _applyScopes();
    final rows = await scoped._compiled().simplePaginate(
      page: page,
      perPage: _perPage(perPage),
      path: base,
      pageName: pageName,
      query: query,
    );
    return SimplePaginator<T>(
      items: await scoped._hydrateAll(rows.items),
      perPage: rows.perPage,
      currentPage: rows.currentPage,
      hasMorePages: rows.hasMorePages,
      path: base,
      pageName: pageName,
      query: query,
    );
  }

  /// A page of models after [cursor] (default: the request's `?cursor=`),
  /// ordered by the query's order columns: fast on large tables, as the
  /// database reads no rows to skip them. Laravel's `cursorPaginate` JSON.
  /// The cursor is read as [QueryBuilder.cursorPaginate] reads it, and what
  /// is said there holds here: each ordered column must be a column of the
  /// rows, and a walk visits every row only when the ordered columns
  /// together are unique and hold no `NULL`.
  Future<CursorPaginator<T>> cursorPaginate({
    int? perPage,
    Cursor? cursor,
    String? path,
    String cursorName = 'cursor',
    Map<String, String> query = const {},
  }) async {
    final base = path ?? Pagination.resolvePath();
    final scoped = _applyScopes();
    final rows = await scoped._compiled().cursorPaginate(
      perPage: _perPage(perPage),
      cursor: cursor,
      path: base,
      cursorName: cursorName,
      query: query,
    );
    return CursorPaginator<T>(
      items: await scoped._hydrateAll(rows.items),
      perPage: rows.perPage,
      nextCursor: rows.nextCursor,
      previousCursor: rows.previousCursor,
      path: base,
      cursorName: cursorName,
      query: query,
    );
  }

  /// Calls [callback] with [size] models at a time and the page number,
  /// until the rows run out; a callback returning `false` stops it.
  Future<void> chunk(
    int size,
    FutureOr<Object?> Function(ModelCollection<T> models, int page) callback,
  ) {
    final scoped = _applyScopes();
    return scoped._compiled().chunk(
      size,
      (rows, page) async => callback(await scoped._hydrateAll(rows), page),
    );
  }

  /// As [chunk], paging by primary key instead of offset, so updating the
  /// rows inside [callback] cannot skip any.
  Future<void> chunkById(
    int size,
    FutureOr<Object?> Function(ModelCollection<T> models) callback,
  ) {
    final scoped = _applyScopes();
    return scoped._compiled().chunkById(
      size,
      (rows) async => callback(await scoped._hydrateAll(rows)),
      column: _qualify(definition.primaryKey),
    );
  }

  /// The models one at a time, read [size] rows per query.
  Stream<T> lazy([int size = 500]) => _lazy(_applyScopes(), size);

  static Stream<T> _lazy<T extends Model>(
    ModelQuery<T> scoped,
    int size,
  ) async* {
    // The relations of a page are loaded together: one by one they would be a
    // query for each row.
    final together =
        scoped._with.isEmpty &&
            !scoped._autoload &&
            !Model.automaticallyEagerLoad
        ? 1
        : size;
    var rows = <Map<String, Object?>>[];
    await for (final row in scoped._compiled().lazy(size)) {
      rows.add(row);
      if (rows.length >= together) {
        final page = rows;
        rows = [];
        for (final model in await scoped._hydrateAll(page)) {
          yield model;
        }
      }
    }
    for (final model in await scoped._hydrateAll(rows)) {
      yield model;
    }
  }

  // ---------------------------------------------------------------------------
  // Writes
  // ---------------------------------------------------------------------------

  /// Creates and saves a model. Of the query of a `hasMany`, `hasOne`,
  /// `morphMany` or `morphOne` relation
  /// (`user.relatedQuery<Post>('posts').create({...})`) it belongs to the
  /// parent, as in Laravel, whatever [attributes] say; so does one that
  /// [make], [firstOrNew], [firstOrCreate], [createOrFirst] and
  /// [updateOrCreate] make.
  Future<T> create([Map<String, Object?> attributes = const {}]) async {
    final model = make(attributes);
    await model.save();
    return model;
  }

  /// Creates without saving.
  T make([Map<String, Object?> attributes = const {}]) {
    final model = definition.newInstance(attributes, _db);
    _given.forEach(model.setAttr);
    return model;
  }

  /// The row matching [attributes], or one created with [values] too;
  /// when another request creates it first, that row (through
  /// [createOrFirst], as Laravel 12).
  Future<T> firstOrCreate(
    Map<String, Object?> attributes, [
    Map<String, Object?> values = const {},
  ]) async {
    final query = _copy();
    final key = _lookedFor(attributes);
    final rest = {...values};
    return await query._copy().where(key).first() ??
        await query.createOrFirst(key, rest);
  }

  /// Creates the row; when a unique index already holds it (another
  /// request won the race), returns the row matching [attributes]
  /// (Laravel's `createOrFirst`). Inside a transaction the insert runs in a
  /// savepoint, so a refused one leaves the transaction usable (PostgreSQL
  /// aborts it otherwise).
  Future<T> createOrFirst(
    Map<String, Object?> attributes, [
    Map<String, Object?> values = const {},
  ]) async {
    final row = {...attributes, ...values};
    final key = _lookedFor(attributes);
    final query = _copy();
    try {
      return _db.inTransactionOn(definition.connection)
          ? await _db.transaction(
              () => create(row),
              connection: definition.connection,
            )
          : await create(row);
    } on UniqueConstraintViolationException {
      final existing = await query.where(key).first();
      if (existing == null) {
        rethrow;
      }
      return existing;
    }
  }

  /// The first model matching [attributes], or a new unsaved one with
  /// [attributes] and [values].
  Future<T> firstOrNew(
    Map<String, Object?> attributes, [
    Map<String, Object?> values = const {},
  ]) async {
    final row = {...attributes, ...values};
    return await _copy().where(_lookedFor(attributes)).first() ?? make(row);
  }

  /// [attributes] with what the relation gives in place of the caller's, as
  /// in the model that [make] makes of them.
  Map<String, Object?> _lookedFor(Map<String, Object?> attributes) => {
    for (final MapEntry(:key, :value) in attributes.entries)
      key: _given.containsKey(key) ? _given[key] : value,
  };

  /// The row matching [attributes] updated with [values], or created with
  /// both; safe against a concurrent create (Laravel 12's
  /// `updateOrCreate`). Of the query of a relation, a key of the parent that
  /// [attributes] name is the parent's in [values] too; one named in [values]
  /// alone moves the row, as in Laravel.
  Future<T> updateOrCreate(
    Map<String, Object?> attributes,
    Map<String, Object?> values,
  ) async {
    final changes = {
      for (final MapEntry(:key, :value) in values.entries)
        key: attributes.containsKey(key) && _given.containsKey(key)
            ? _given[key]
            : value,
    };
    final model = await firstOrCreate(attributes, values);
    if (!model.wasRecentlyCreated) {
      await model.update(changes);
    }
    return model;
  }

  /// Runs the definition's [ModelDefinition.bulkWriteGuards] for a bulk
  /// write of [kind] with [values]; one that throws stops the write.
  /// Returns the query to write: this one as it is now, a copy, so what the
  /// caller adds to it while the guards run is not part of the write.
  ///
  /// A write to soft deleted rows alone ([restore], or one after
  /// [onlyTrashed]) of a model without soft deletes is a [StateError]:
  /// nothing would hold it to them, and it would reach every row.
  Future<ModelQuery<T>> _guard(
    BulkWriteKind kind,
    Map<String, Object?> values,
  ) async {
    if (!definition.softDeletes &&
        (_onlyTrashed || kind == BulkWriteKind.restore)) {
      throw StateError(
        'Model [${definition.table}] does not use soft deletes: '
        '${_onlyTrashed ? 'onlyTrashed()' : 'restore()'} would write rows '
        'that were never deleted.',
      );
    }
    final query = ModelQuery<T>._copyOf(this);
    final guards = definition.bulkWriteGuards;
    if (guards.isNotEmpty) {
      final write = BulkWrite<Model>(kind, values, query);
      for (final guard in guards) {
        await guard(write);
      }
    }
    return query;
  }

  /// Bulk update (adds `updated_at`). The definition's
  /// [ModelDefinition.bulkWriteGuards] see the values first.
  ///
  /// A generated column ([ModelDefinition.generated]) in [values] is an
  /// [ArgumentError], before the guards run and anything is sent; so is a JSON
  /// path into an encrypted one ([Cast.encrypted]).
  Future<int> update(Map<String, Object?> values) async {
    refuseGeneratedColumns(definition, values.keys, 'update()', 'values');
    refuseEncryptedPaths(
      definition,
      values.keys,
      'update()',
      'values',
      alias: builder.tableAlias,
    );
    final written = {
      ...values,
      if (definition.timestamps && !_writesUpdatedAt(values.keys))
        definition.updatedAt: _stamp(definition.updatedAt),
    };
    final query = await _guard(BulkWriteKind.update, written);
    return query.prepared().update(written);
  }

  /// Whether one of [columns] is the `updated_at` of the model, named with
  /// its table or without.
  bool _writesUpdatedAt(Iterable<String> columns) =>
      columns.any((name) => columnNameParts(name).last == definition.updatedAt);

  /// Bulk delete (soft delete when configured), after the definition's
  /// [ModelDefinition.bulkWriteGuards].
  Future<int> delete() async {
    if (definition.softDeletes) {
      final written = {
        definition.deletedAt: _stamp(definition.deletedAt),
        if (definition.timestamps)
          definition.updatedAt: _stamp(definition.updatedAt),
      };
      final query = await _guard(BulkWriteKind.delete, written);
      return query.prepared().update(written);
    }
    final query = await _guard(BulkWriteKind.delete, const {});
    return query.prepared().delete();
  }

  /// Deletes the matching rows for good, soft deleted ones included; after
  /// [onlyTrashed] only those, after [withoutTrashed] only the others, as
  /// in Laravel. The global scopes still apply (Laravel's builder
  /// `forceDelete` leaves them out). The query itself is left as it is.
  Future<int> forceDelete() async {
    final query = await _guard(BulkWriteKind.forceDelete, const {});
    return query.withTrashed().prepared().delete();
  }

  /// Restores the matching soft deleted models: only rows that are soft
  /// deleted are written, whatever [withTrashed] or [withoutGlobalScopes]
  /// say (Laravel's `restore` writes every matching row). The query itself
  /// is left as it is. A [StateError] on a model without soft deletes.
  Future<int> restore() async {
    final written = {
      definition.deletedAt: null,
      if (definition.timestamps)
        definition.updatedAt: _stamp(definition.updatedAt),
    };
    final query = await _guard(BulkWriteKind.restore, written);
    return query.onlyTrashed().prepared().update(written);
  }

  /// Adds [amount] to [column] of the matching rows, and sets the columns of
  /// [extra] and, with timestamps, `updated_at`, as Laravel's model query
  /// does; a table without that column is written without it. The
  /// definition's [ModelDefinition.bulkWriteGuards] see the values first.
  /// A generated column ([ModelDefinition.generated]) is an [ArgumentError],
  /// before the guards run and anything is sent; so is an encrypted one
  /// ([Cast.encrypted]) as [column], or a JSON path into one in [extra], which
  /// is written as given, past the casts, as [update]'s values.
  Future<int> increment(
    Object column, [
    num amount = 1,
    Map<String, Object?> extra = const {},
  ]) => _raise(BulkWriteKind.increment, column, amount, extra);

  /// Subtracts [amount] from [column] of the matching rows, as [increment].
  Future<int> decrement(
    Object column, [
    num amount = 1,
    Map<String, Object?> extra = const {},
  ]) => _raise(BulkWriteKind.decrement, column, amount, extra);

  Future<int> _raise(
    BulkWriteKind kind,
    Object column,
    num amount,
    Map<String, Object?> extra,
  ) async {
    final method = '${kind.name}()';
    final name = QueryBuilder.columnName(column, 'column');
    refuseGeneratedColumns(definition, [name], method, 'column');
    refuseGeneratedColumns(definition, extra.keys, method, 'extra');
    final alias = builder.tableAlias;
    refuseEncryptedSum(definition, name, method, alias: alias);
    refuseEncryptedPaths(definition, extra.keys, method, 'extra', alias: alias);
    final ModelDefinition(:connection, :table, :updatedAt) = definition;
    final stamps =
        definition.timestamps && !_writesUpdatedAt([name, ...extra.keys]);
    final written = {...extra, if (stamps) updatedAt: _stamp(updatedAt)};
    final query = await _guard(kind, {name: amount, ...written});
    Future<int> write() {
      final builder = query.prepared();
      return kind == BulkWriteKind.increment
          ? builder.increment(name, amount, written)
          : builder.decrement(name, amount, written);
    }

    if (!stamps) {
      return write();
    }
    Future<bool> hasColumn() async =>
        SchemaBuilder(await _db.executor(connection))
            .hasColumn(table, updatedAt);
    // Once refused, the schema is asked first: no statement fails again, and
    // a column that a migration adds meanwhile is written.
    if (_stamped[definition] == false && !await hasColumn()) {
      written.remove(updatedAt);
      return write();
    }
    try {
      // PostgreSQL ends a transaction at a refused statement: the first for
      // a table that may not have the column is a savepoint.
      final affected =
          _db.dialectOf(connection) == SqlDialect.postgres &&
              _db.inTransactionOn(connection) &&
              _stamped[definition] != true
          ? await _db.transactionOfQuery(
              'UPDATE $table',
              write,
              connection: connection,
            )
          : await write();
      _stamped[definition] = true;
      return affected;
    } on QueryException catch (error) {
      if (!'${error.previous}'.contains(updatedAt) || await hasColumn()) {
        rethrow;
      }
      _stamped[definition] = false;
      written.remove(updatedAt);
      return write();
    }
  }

  /// Whether the table of a definition took an `updated_at` from [_raise] the
  /// last time one was sent.
  static final Expando<bool> _stamped = Expando();

  /// A query with this one's conditions and settings alone, to add the
  /// attributes of a row looked for to: conditions holding an `OR` are put
  /// in parentheses, so the row has to meet them and the attributes.
  ModelQuery<T> _copy() {
    final copy = ModelQuery<T>(definition, db: _db)
      .._withTrashed = _withTrashed
      .._onlyTrashed = _onlyTrashed
      .._withoutTrashed = _withoutTrashed
      .._withoutGlobalScopes = _withoutGlobalScopes
      .._autoload = _autoload
      .._only = _only
      .._given = _given
      .._withoutNamedScopes.addAll(_withoutNamedScopes);
    final alias = _tableAlias;
    if (alias != null) {
      copy.aliasTable(alias);
    }
    // A list of its own: the group would hold the caller's, which grows.
    copy.builder.ast.wheres.addAll(_groupedForScope([...builder.ast.wheres]));
    return copy;
  }

  String _qualify(String column) =>
      column.contains('.') ? column : '$tableName.$column';

  String get _qualifiedKey => _tableAlias == null
      ? definition.qualifiedKey
      : _qualify(definition.primaryKey);

  /// The current time for the timestamp [column]: on the wall clock of
  /// its zone when the model casts it with [Cast.dateTimeIn], as saving a
  /// model writes it, otherwise in UTC.
  /// With the model's `dateFormat`, in that format.
  Object? _stamp(String column) =>
      switch ((definition.casts[column], definition.dateFormat)) {
        (final ZonedDateTimeCast cast, null) => cast.set(Clock.now()),
        (final ZonedDateTimeCast cast, final format?) => setWithDateFormat(
          cast,
          Clock.now(),
          format,
        ),
        (_, final format?) => formatPhpDate(Clock.now(), format),
        _ => _timestamp(),
      };

  static String _timestamp() {
    final now = Clock.now().toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${now.year}-${two(now.month)}-${two(now.day)} ${two(now.hour)}:${two(now.minute)}:${two(now.second)}';
  }
}

/// A `with{Count,Sum,Avg,Min,Max,Exists}` column: relation, function,
/// column, alias and constraint.
typedef _Aggregate = (String, String, String, String, RelationConstraint?);

/// The load of a relation without a constraint, and the one it is part of.
/// What it brings follows from the definitions and the row alone, so the same
/// load on the same rows inside itself would go on without end: two models
/// whose `withRelations` name each other. Any other rows, some of the same
/// among them, can end by themselves: a tree of which one query read more
/// than one level is not cut. Not those that are deeper inside loads like
/// theirs than these have rows: each has come back to itself on its way.
final class _PlainLoad {
  _PlainLoad(this.definition, this.name, this.nested, this.around, this.models);

  final ModelDefinition<Model> definition;
  final String name;

  /// The relations asked for under it.
  final Iterable<String> nested;
  final _PlainLoad? around;
  final List<Model> models;

  /// The rows it loads on, made when it is met again: by their keys, and one
  /// without a key by all it holds.
  late final Set<Object?> _rows = {
    for (final model in models) model.key ?? '${model.attributes}',
  };

  /// Whether it is part of the same load on the same rows.
  bool get isAgain {
    var depth = 1;
    Set<Object?>? rows;
    for (var outer = around; outer != null; outer = outer.around) {
      if (!identical(outer.definition, definition) ||
          outer.name != name ||
          outer.nested.length != nested.length ||
          !nested.every(outer.nested.contains)) {
        continue;
      }
      if (outer._rows.length == _rows.length &&
          outer._rows.containsAll(_rows)) {
        return true;
      }
      depth++;
      (rows ??= {..._rows}).addAll(outer._rows);
    }
    // Rings of 5, 7 and 11 rows are the same rows after 385 levels only.
    return rows != null && depth > rows.length;
  }
}

/// The settings of a [ModelQuery] that decide which rows it reaches, besides
/// its where conditions: the trash flags, the global scopes left out, and
/// the eager loads and aggregates with their constraints. `_callScope`
/// takes them before a scope runs and puts them back when it throws.
///
/// Not kept: the table alias, which goes with the builder's `FROM` as the
/// builder's orders, joins and limit do, and relationship autoloading,
/// whose loads apply the related model's scopes.
final class _ScopeSettings {
  _ScopeSettings(ModelQuery<Model> query)
    : _withTrashed = query._withTrashed,
      _onlyTrashed = query._onlyTrashed,
      _withoutTrashed = query._withoutTrashed,
      _withoutGlobalScopes = query._withoutGlobalScopes,
      _withoutNamedScopes = query._withoutNamedScopes.isEmpty
          ? const <String>{}
          : {...query._withoutNamedScopes},
      _with = query._with.isEmpty
          ? const <String, RelationConstraint?>{}
          : {...query._with},
      _aggregates = query._aggregates.isEmpty
          ? const <_Aggregate>[]
          : [...query._aggregates];

  final bool _withTrashed;
  final bool _onlyTrashed;
  final bool _withoutTrashed;
  final bool _withoutGlobalScopes;
  final Set<String> _withoutNamedScopes;
  final Map<String, RelationConstraint?> _with;
  final List<_Aggregate> _aggregates;

  void restore(ModelQuery<Model> query) {
    query
      .._withTrashed = _withTrashed
      .._onlyTrashed = _onlyTrashed
      .._withoutTrashed = _withoutTrashed
      .._withoutGlobalScopes = _withoutGlobalScopes;
    query._withoutNamedScopes
      ..clear()
      ..addAll(_withoutNamedScopes);
    query._with
      ..clear()
      ..addAll(_with);
    query._aggregates
      ..clear()
      ..addAll(_aggregates);
  }
}
