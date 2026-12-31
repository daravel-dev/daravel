import 'dart:collection';

import 'package:collection/collection.dart';

import '../database_manager.dart';
import '../query/group_limit.dart';
import '../query/query_ast.dart';
import '../query/query_builder.dart';
import '../run_at_once.dart';
import 'model.dart';
import 'model_collection.dart';
import 'model_definition.dart';
import 'model_query.dart';
import 'pivot_changes.dart';
import '../../foundation/clock.dart';

/// Constraint applied to a relation query (`with({'posts': (q) => ...})`).
typedef RelationConstraint = void Function(ModelQuery<Model> query);

/// Constraint for `whereHasMorph`, called once per target [type].
typedef MorphConstraint = void Function(
  ModelQuery<Model> query,
  ModelDefinition<Model> type,
);

/// Base relation (BLUEPRINT_V2 §7.5.4). Related definitions are resolved
/// lazily through a thunk so two models may reference each other.
abstract class Relation<R extends Model> {
  /// A relation to the model of the definition [_related] returns, read
  /// lazily so mutually referencing models can be declared.
  Relation(this._related);

  final ModelDefinition<R> Function() _related;

  /// Name under which the relation is registered (set by the definition).
  String name = '';

  /// The definition the relation is declared on (set by the definition);
  /// it names the default foreign key of [HasMany] and [HasOne].
  ModelDefinition<Model>? parentDefinition;

  /// Laravel's `Str::snake`: `tipeUjian` → `tipe_ujian`.
  static String _snake(String value) =>
      value.replaceAllMapped(_beforeUpper, (m) => '${m[1]}_').toLowerCase();

  static final RegExp _beforeUpper = RegExp(r'(.)(?=[A-Z])');

  /// The related model's definition.
  ModelDefinition<R> get related => _related();

  /// Query returning the related models of one [parent]. A parent without
  /// a key (not saved yet, or the column is NULL) has none, whatever is
  /// added to the query: not the rows whose own key is NULL.
  ModelQuery<R> queryFor(Model parent, DatabaseManager db);

  /// [query] held to the rows whose [column] is [key], the parent's; to no
  /// row when that is null. Then the condition is in the builder too, which
  /// `query.builder` may run on its own, and an `orWhere` does not get out
  /// of it.
  static ModelQuery<T> _ofKey<T extends Model>(
    ModelQuery<T> query,
    String column,
    Object? key,
  ) => key == null
      ? (query.whereIn(column, const <Object?>[])
          ..holdOnly(() => InWhere(column, const [])))
      : query.where(column, key);

  /// Loads the relation for many [parents] in one batched query and stores
  /// the result on each parent under [name].
  Future<void> eagerLoad(
    List<Model> parents,
    DatabaseManager db, [
    RelationConstraint? constraint,
  ]);

  /// A query on the related table correlated with the parent table, for
  /// `whereHas` / `withCount`.
  ModelQuery<R> correlated(ModelDefinition<Model> parent, DatabaseManager db);

  /// The related rows' columns this relation matches them on (its foreign
  /// or owner key): added back when an eager load selects columns without
  /// them (`with_('user:name')` still reads `users.id`).
  List<String> get matchColumns => const [];

  /// The parent rows' columns this relation reads (its local or foreign
  /// key): added to a parent query that selects columns without them, so
  /// the relation can still be loaded from its rows.
  List<String> get parentColumns => const [];

  /// Adds the [columns] that [query] (on [table]) does not select yet;
  /// bare names are qualified with [table]. A query that selects every
  /// column of [table] (none listed, `*`, `table.*`, raw or not) is left
  /// alone.
  static void keepColumns(
    QueryBuilder query,
    String table,
    Iterable<Object> columns,
  ) {
    final selected = query.ast.columns;
    if (selected.isEmpty) {
      return;
    }
    final projection = Projection(selected, table, dialect: query.dialect);
    final missing = [
      for (final column in columns)
        if (column is String
            ? !projection.holds(column)
            : !selected.contains(column))
          column is String && _bare.hasMatch(column)
              ? '$table.$column'
              : column,
    ];
    if (missing.isNotEmpty) {
      query.addSelect(missing);
    }
  }

  /// Qualifies the bare column names [query] selects with [table]: a
  /// query joining a pivot or intermediate table would find `id` ambiguous.
  static void qualifySelect(QueryBuilder query, String table) {
    final selected = query.ast.columns;
    for (var i = 0; i < selected.length; i++) {
      final column = selected[i];
      if (column is String && _bare.hasMatch(column)) {
        selected[i] = '$table.$column';
      }
    }
  }

  static final RegExp _bare = RegExp(r'^\w+$');

  /// Adds each `column as alias` of [aliases] whose alias [query] does
  /// not select yet (`AS` in any case), whatever else it selects: the keys
  /// a joined relation matches its rows on (`pivot_user_id`,
  /// `laravel_through_key`), which a constraint selecting `roles.*` would
  /// otherwise drop. A query selecting every column (none listed) selects
  /// [table]'s first.
  static void _keepAliases(
    QueryBuilder query,
    String table,
    List<String> aliases,
  ) {
    final selected = query.ast.columns;
    if (selected.isEmpty) {
      selected.add('$table.*');
    }
    final dialect = query.dialect;
    final selects = Projection(selected, table, dialect: dialect).outputs;
    final missing = [
      for (final alias in aliases)
        if (!Projection(
          [alias],
          table,
          dialect: dialect,
        ).outputs.every(selects.contains))
          alias,
    ];
    if (missing.isNotEmpty) {
      query.addSelect(missing);
    }
  }

  /// [correlated] against the parent table as [parentTable] names it (an
  /// alias inside a self-relation subquery). The built-in relations alias
  /// their own table when it has the parent's name (`categories` whose
  /// `children` are `categories`); custom relations fall back to
  /// [correlated].
  ModelQuery<R> existenceQuery(
    ModelDefinition<Model> parent,
    DatabaseManager db, {
    required String parentTable,
  }) => correlated(parent, db);

  static int _selfJoinCount = 0;

  /// The related query for an existence subquery, aliased as Laravel's
  /// `laravel_reserved_N` when its table is the parent's.
  ModelQuery<R> _existenceBase(DatabaseManager db, String parentTable) {
    final query = related.query(db: db);
    if (related.table == parentTable) {
      query.aliasTable('laravel_reserved_${_selfJoinCount++}');
    }
    return query;
  }

  /// The models loaded under [name] on [parents], flattened (for nested
  /// eager loading).
  List<Model> loadedModels(List<Model> parents) => [
    for (final parent in parents)
      if (parent.relationLoaded(name))
        ...switch (parent.relations[name]) {
          final Model m => [m],
          final List<Model> list => list,
          _ => const <Model>[],
        },
  ];

  /// Splits [items] into lists of at most [size], to keep `IN` lists within
  /// the database's limits.
  static List<List<T>> chunk<T>(List<T> items, int size) => [
    for (var i = 0; i < items.length; i += size)
      items.sublist(i, i + size > items.length ? items.length : i + size),
  ];

  // ---------------------------------------------------------------------------
  // Morph map (Laravel's Relation::morphMap)
  // ---------------------------------------------------------------------------

  static final Map<String, ModelDefinition<Model> Function()> _morphMap = {};
  static bool _requireMorphMap = false;

  /// Registers morph aliases: a model listed here is stored in `*_type`
  /// columns under its alias (`'post'`) instead of its
  /// [ModelDefinition.morphClass], and [MorphTo] resolves the alias back.
  /// Returns the current map.
  static Map<String, ModelDefinition<Model> Function()> morphMap([
    Map<String, ModelDefinition<Model> Function()>? map,
    bool merge = true,
  ]) {
    if (map != null) {
      if (!merge) {
        _morphMap.clear();
      }
      _morphMap.addAll(map);
    }
    return Map.unmodifiable(_morphMap);
  }

  /// [morphMap] and [requireMorphMap]: every model used in a polymorphic
  /// relation must then have an alias.
  static void enforceMorphMap(
    Map<String, ModelDefinition<Model> Function()> map, {
    bool merge = true,
  }) {
    requireMorphMap();
    morphMap(map, merge);
  }

  /// Whether models without a morph alias are refused
  /// (`ClassMorphViolationException` in Laravel).
  static void requireMorphMap([bool require = true]) =>
      _requireMorphMap = require;

  /// Whether models without a morph alias are refused ([requireMorphMap]).
  static bool get requiresMorphMap => _requireMorphMap;

  /// The value stored in `*_type` columns for [definition] (Laravel's
  /// `getMorphClass`): its morph alias, else its
  /// [ModelDefinition.morphClass].
  static String morphClassOf(ModelDefinition<Model> definition) {
    final alias = _aliasOf(definition);
    if (alias != null) {
      return alias;
    }
    if (_requireMorphMap) {
      throw StateError(
        'No morph map defined for model [${definition.morphClass}].',
      );
    }
    return definition.morphClass;
  }

  /// The definition registered under [alias] (`getMorphedModel`), or null.
  static ModelDefinition<Model>? morphedModel(String alias) =>
      _morphMap[alias]?.call();

  static String? _aliasOf(ModelDefinition<Model> definition) {
    for (final MapEntry(:key, :value) in _morphMap.entries) {
      if (identical(value(), definition)) {
        return key;
      }
    }
    return null;
  }
}

/// The keys of the parents an eager load reads rows for, and the form in
/// which the key of a row is compared with them. A database finds `7` by the
/// text `'7'` and the other way round, so both are one key here too, as in
/// Laravel, whose PHP makes them one array key. Keys of the kind that all
/// parents have are compared as they are.
final class _MatchedKeys {
  _MatchedKeys(List<Model> parents, String column) {
    final found = <Object?>{};
    for (final parent in parents) {
      final key = Model.held(parent, column);
      if (key == null || !found.add(key)) {
        continue;
      }
      switch (key) {
        case num():
          _numbers = true;
        case String():
          _texts = true;
        default:
          _others = true;
      }
    }
    // One key of two kinds is asked for once, or two batches would each
    // bring its rows.
    values = _numbers && _texts || _others
        ? [
            ...{for (final key in found) of(key): key}.values,
          ]
        : [...found];
  }

  bool _numbers = false;
  bool _texts = false;
  bool _others = false;

  /// Each key once.
  late final List<Object?> values;

  /// [key] as the others are compared with it.
  Object? of(Object? key) => switch (key) {
    null => null,
    String() when _texts => key,
    num() when _numbers && !_texts && !_others => key,
    String() when !_others => wholeNumber(key) ?? key,
    double() when key.isFinite && key == key.truncateToDouble() =>
      '${key.toInt()}',
    _ => '$key',
  };
}

/// `hasMany`: related rows carry `foreignKey` = parent `localKey`.
class HasMany<R extends Model> extends Relation<R> {
  /// `hasMany`: the related rows whose [foreignKey] holds the parent's
  /// [localKey] (`id`). Without [foreignKey], it is guessed as Laravel's
  /// `hasMany` does: the parent's class name in snake case and its primary
  /// key (`user_id` on `User`), the class name read from
  /// [ModelDefinition.morphClass].
  HasMany(super.related, {this._foreignKey, this.localKey = 'id'});

  final String? _foreignKey;

  /// The key guessed for [_guessedFor], kept so it is made once.
  String? _guessedKey;
  ModelDefinition<Model>? _guessedFor;

  /// The column of the related table pointing at the parent: as given, or
  /// guessed from the parent definition (`user_id`).
  String get foreignKey {
    if (_foreignKey != null) {
      return _foreignKey;
    }
    final parent = parentDefinition;
    if (parent == null) {
      throw StateError(
        'Relation [$name] has no foreignKey and is not declared on a '
        'ModelDefinition; pass foreignKey.',
      );
    }
    final guessed = _guessedKey;
    if (guessed != null && identical(_guessedFor, parent)) {
      return guessed;
    }
    final basename = parent.morphClass.split(r'\').last;
    _guessedFor = parent;
    return _guessedKey = '${Relation._snake(basename)}_${parent.primaryKey}';
  }

  /// The parent's column it points at (`id`).
  final String localKey;

  @override
  ModelQuery<R> queryFor(Model parent, DatabaseManager db) {
    final key = parent.attributes[localKey];
    return Relation._ofKey(related.query(db: db), foreignKey, key)
      ..giveNew({foreignKey: key});
  }

  /// How many parents one eager load query reads the rows of.
  int get _batchSize => 500;

  /// The query an eager load reads the rows of the parents [keys] with.
  ModelQuery<R> _batchQuery(List<Object?> keys, DatabaseManager db) =>
      related.query(db: db).whereIn(foreignKey, keys);

  @override
  List<String> get matchColumns => [foreignKey];

  @override
  List<String> get parentColumns => [localKey];

  @override
  Future<void> eagerLoad(
    List<Model> parents,
    DatabaseManager db, [
    RelationConstraint? constraint,
  ]) async {
    final keys = _MatchedKeys(parents, localKey);
    final grouped = <Object?, List<R>>{};
    for (final batch in Relation.chunk(keys.values, _batchSize)) {
      final query = _batchQuery(batch, db);
      refuseFuture(constraint?.call(query as ModelQuery<Model>) as Object?);
      final (scoped, sent) = query.readPerParent(
        partition: foreignKey,
        key: '${query.tableName}.${related.primaryKey}',
        keep: (b) => Relation.keepColumns(b, query.tableName, matchColumns),
      );
      final models = scoped.modelsOf(await sent.getRows());
      for (final model
          in models is ModelCollection<R> ? models : await models) {
        grouped
            .putIfAbsent(keys.of(Model.held(model, foreignKey)), () => <R>[])
            .add(model);
      }
    }
    for (final parent in parents) {
      parent.setRelation(
        name,
        ModelCollection<R>(
          grouped[keys.of(Model.held(parent, localKey))] ?? <R>[],
        ),
      );
    }
  }

  @override
  ModelQuery<R> correlated(ModelDefinition<Model> parent, DatabaseManager db) =>
      existenceQuery(parent, db, parentTable: parent.table);

  @override
  ModelQuery<R> existenceQuery(
    ModelDefinition<Model> parent,
    DatabaseManager db, {
    required String parentTable,
  }) {
    final query = _existenceBase(db, parentTable);
    return query.whereColumn(
      '${query.tableName}.$foreignKey',
      '=',
      '$parentTable.$localKey',
    );
  }

  /// Creates a related model with the foreign key set.
  Future<R> create(
    Model parent,
    DatabaseManager db,
    Map<String, Object?> attributes,
  ) async {
    final model = related.newInstance(attributes, db)
      ..setAttr(foreignKey, parent.attributes[localKey]);
    await model.save();
    return model;
  }
}

/// `hasOne`: like [HasMany] but a single row.
final class HasOne<R extends Model> extends HasMany<R> {
  /// `hasOne`: as [HasMany], one model or null.
  HasOne(super.related, {super.foreignKey, super.localKey});

  String? _ofColumn;
  String _ofAggregate = 'max';

  /// `latestOfMany()`: the row with the largest [column] of a has-many.
  HasOne<R> latestOfMany([String column = 'id']) => ofMany(column, 'max');

  /// `oldestOfMany()`: the row with the smallest [column].
  HasOne<R> oldestOfMany([String column = 'id']) => ofMany(column, 'min');

  /// `ofMany('score', 'max')`: of the parent's rows, the one with the
  /// largest (`'min'`: smallest) [column]. Rows with the same value go by
  /// the primary key, in the same direction; a row without a value (`NULL`)
  /// is never picked.
  ///
  /// The relation holds that row only, as in Laravel: `relatedQuery` reads,
  /// counts, updates and deletes it, `whereHas` and the aggregates see it,
  /// and eager loading reads it for every parent in one query. It is picked
  /// among the rows the related model's global scopes let through (so not
  /// among soft deleted ones) before any other condition, which then filters
  /// the picked row: `where('status', 'paid')` finds nothing when the picked
  /// row is not paid. `withTrashed()` and `withoutGlobalScopes()` on the
  /// query do not change the pick.
  HasOne<R> ofMany(String column, String aggregate) {
    if (aggregate != 'max' && aggregate != 'min') {
      throw ArgumentError.value(aggregate, 'aggregate', "'max' or 'min'");
    }
    _ofColumn = column;
    _ofAggregate = aggregate;
    return this;
  }

  /// The key of the picked one of [rows], all of one parent: one row, or
  /// none.
  ///
  /// By an order and a limit rather than `MAX`, which PostgreSQL has for
  /// neither `uuid` nor `boolean`. The scopes of [rows] are applied first:
  /// they may select, order or limit, and here that does not count.
  QueryBuilder _picked(ModelQuery<R> rows, String column) {
    final table = rows.tableName;
    final direction = _ofAggregate == 'max' ? 'desc' : 'asc';
    rows
      ..whereNotNull('$table.$column')
      ..orderBy('$table.$column', direction)
      ..orderBy('$table.${related.primaryKey}', direction);
    final picked = rows.prepared()
      ..select(['$table.${related.primaryKey}'])
      ..limit(1);
    picked.ast
      ..distinct = false
      ..offset = null;
    return picked;
  }

  @override
  ModelQuery<R> queryFor(Model parent, DatabaseManager db) {
    final query = super.queryFor(parent, db);
    final column = _ofColumn;
    if (column != null && parent.attributes[localKey] != null) {
      final key = related.primaryKey;
      // In a derived table: MySQL refuses a write that reads its own table
      // in a subquery (error 1093), unless the rows are read first.
      query.holdOnly(
        () => BasicWhere(
          '${query.tableName}.$key',
          '=',
          db
              .table(related.table, connection: related.connection)
              .fromSub(_picked(super.queryFor(parent, db), column), _pickAlias)
              .select(['$_pickAlias.$key'])
              .ast,
        ),
      );
    }
    return query;
  }

  static const String _pickAlias = '__daravel_one';

  // The pick binds the keys once more: SQLite before 3.32 takes 999 values.
  @override
  int get _batchSize => _ofColumn == null ? super._batchSize : 250;

  /// The picked row of each parent: the subquery runs once per foreign key
  /// of the batch, which it reads from the related table under an alias. The
  /// table keeps its name where the scopes apply, so a scope that writes
  /// `orders.tenant_id` means the row it filters.
  @override
  ModelQuery<R> _batchQuery(List<Object?> keys, DatabaseManager db) {
    final query = super._batchQuery(keys, db);
    if (_ofColumn case final column?) {
      query.holdOnly(() {
        final rows = related.query(db: db);
        final parents = '$_pickAlias.$foreignKey';
        rows.whereColumn('${rows.tableName}.$foreignKey', '=', parents);
        QueryBuilder table() =>
            db.table(related.table, connection: related.connection);
        final picked = table()
          ..from(related.table, alias: _pickAlias)
          ..selectSub(_picked(rows, column), 'picked')
          ..whereIn(parents, keys)
          ..groupBy([parents]);
        // Its rows as a derived table: MariaDB 11.4 crashes on the subquery
        // in the select list of an `IN` that is not one.
        return InWhere(
          '${query.tableName}.${related.primaryKey}',
          const [],
          subQuery: table().fromSub(picked, '${_pickAlias}_each').select([
            'picked',
          ]).ast,
        );
      });
    }
    return query;
  }

  @override
  ModelQuery<R> existenceQuery(
    ModelDefinition<Model> parent,
    DatabaseManager db, {
    required String parentTable,
  }) {
    ModelQuery<R> rows() =>
        super.existenceQuery(parent, db, parentTable: parentTable);
    final query = rows();
    if (_ofColumn case final column?) {
      query.holdOnly(
        () => BasicWhere(
          '${query.tableName}.${related.primaryKey}',
          '=',
          _picked(rows(), column).ast,
        ),
      );
    }
    return query;
  }

  @override
  Future<void> eagerLoad(
    List<Model> parents,
    DatabaseManager db, [
    RelationConstraint? constraint,
  ]) async {
    await super.eagerLoad(parents, db, constraint);
    for (final parent in parents) {
      // An owner that several models share is among [parents] once for each
      // of them, and has its one model from the first time on.
      if (parent.relations[name] case final List<Model> list) {
        parent.setRelation(name, list.isEmpty ? null : list.first);
      }
    }
  }
}

/// `belongsTo`: the parent carries `foreignKey` = related `ownerKey`.
final class BelongsTo<R extends Model> extends Relation<R> {
  /// `belongsTo`: the parent row whose [ownerKey] (`id`) equals this model's
  /// [foreignKey]. Without [foreignKey], it is guessed as Laravel's
  /// `belongsTo` does: the relation name in snake case and the owner key
  /// (`author` → `author_id`, `tipeUjian` → `tipe_ujian_id`).
  BelongsTo(super.related, {this._foreignKey, this.ownerKey = 'id'});

  final String? _foreignKey;

  /// The key guessed for the name [_guessedFor], kept so it is made once.
  String? _guessedKey;
  String? _guessedFor;

  /// This model's column pointing at the owner: as given, or guessed from
  /// the relation name (`user_id`).
  String get foreignKey {
    if (_foreignKey != null) {
      return _foreignKey;
    }
    if (name.isEmpty) {
      throw StateError(
        'A BelongsTo without foreignKey must be declared in relations: '
        '(its name gives the key); pass foreignKey.',
      );
    }
    final guessed = _guessedKey;
    if (guessed != null && _guessedFor == name) {
      return guessed;
    }
    _guessedFor = name;
    return _guessedKey = '${Relation._snake(name)}_$ownerKey';
  }

  /// The owner's column it points at (`id`).
  final String ownerKey;

  R Function(Model parent)? _default;

  /// A model for a parent without an owner, so views need no null check:
  /// an empty one, or what [build] makes. It is never saved by itself.
  BelongsTo<R> withDefault([R Function(Model parent)? build]) {
    _default = build ?? (_) => related.factory();
    return this;
  }

  @override
  ModelQuery<R> queryFor(Model parent, DatabaseManager db) => Relation._ofKey(
    related.query(db: db),
    ownerKey,
    parent.attributes[foreignKey],
  );

  @override
  List<String> get matchColumns => [ownerKey];

  @override
  List<String> get parentColumns => [foreignKey];

  @override
  Future<void> eagerLoad(
    List<Model> parents,
    DatabaseManager db, [
    RelationConstraint? constraint,
  ]) async {
    final keys = _MatchedKeys(parents, foreignKey);
    // Only looked things up in: without the index an ordered map keeps.
    final byKey = HashMap<Object?, R>();
    for (final batch in Relation.chunk(keys.values, 500)) {
      final query = related.query(db: db).whereIn(ownerKey, batch);
      refuseFuture(constraint?.call(query as ModelQuery<Model>) as Object?);
      final (scoped, sent) = query.readPerParent(
        partition: ownerKey,
        key: '${query.tableName}.${related.primaryKey}',
        keep: (b) => Relation.keepColumns(b, query.tableName, matchColumns),
      );
      final models = scoped.modelsOf(await sent.getRows());
      for (final model
          in models is ModelCollection<R> ? models : await models) {
        byKey[keys.of(Model.held(model, ownerKey))] = model;
      }
    }
    for (final parent in parents) {
      parent.setRelation(
        name,
        byKey[keys.of(Model.held(parent, foreignKey))] ??
            _default?.call(parent),
      );
    }
  }

  @override
  ModelQuery<R> correlated(ModelDefinition<Model> parent, DatabaseManager db) =>
      existenceQuery(parent, db, parentTable: parent.table);

  @override
  ModelQuery<R> existenceQuery(
    ModelDefinition<Model> parent,
    DatabaseManager db, {
    required String parentTable,
  }) {
    final query = _existenceBase(db, parentTable);
    return query.whereColumn(
      '${query.tableName}.$ownerKey',
      '=',
      '$parentTable.$foreignKey',
    );
  }

  /// Sets the foreign key on [parent] to point at [owner] (no save), which
  /// is its loaded relation from then on.
  void associate(Model parent, R owner) =>
      _point(parent, owner.attributes[ownerKey], owner);

  /// Clears the foreign key on [parent] (no save); the relation is loaded
  /// and `null` from then on.
  void dissociate(Model parent) => _point(parent, null, null);

  void _point(Model parent, Object? key, R? owner) {
    parent.setAttr(foreignKey, key);
    // One made outside of `relations` has no name to be loaded under.
    if (name.isNotEmpty) {
      parent.setRelation(name, owner);
    }
  }
}

/// `belongsToMany` through a pivot table.
final class BelongsToMany<R extends Model> extends Relation<R> {
  /// `belongsToMany` through [pivotTable], where [foreignPivotKey] points at
  /// the parent and [relatedPivotKey] at the related model.
  BelongsToMany(
    super.related, {
    required this.pivotTable,
    required this.foreignPivotKey,
    required this.relatedPivotKey,
    this.parentKey = 'id',
    this.relatedKey = 'id',
    this.withPivot = const <String>[],
    this.withTimestamps = false,
  });

  /// The pivot table (`role_user`).
  final String pivotTable;

  /// The pivot column pointing at the parent (`user_id`).
  final String foreignPivotKey;

  /// The pivot column pointing at the related model (`role_id`).
  final String relatedPivotKey;

  /// The parent's column the pivot points at (`id`).
  final String parentKey;

  /// The related model's column the pivot points at (`id`).
  final String relatedKey;

  /// Extra pivot columns loaded onto each related model's `pivot`.
  final List<String> withPivot;

  /// Whether the pivot has `created_at` and `updated_at`, filled on attach.
  final bool withTimestamps;

  List<String> get _pivotColumns => [
    foreignPivotKey,
    relatedPivotKey,
    ...withPivot,
    if (withTimestamps) ...['created_at', 'updated_at'],
  ];

  List<String> get _pivotSelect => [
    for (final column in _pivotColumns) '$pivotTable.$column as pivot_$column',
  ];

  @override
  List<String> get parentColumns => [parentKey];

  ModelQuery<R> _base(DatabaseManager db) {
    final query = related.query(db: db);
    query.builder
      ..join(
        pivotTable,
        '$pivotTable.$relatedPivotKey',
        '=',
        '${related.table}.$relatedKey',
      )
      ..select(['${related.table}.*', ..._pivotSelect]);
    return query;
  }

  // Hooks for the polymorphic pivot relations ([MorphToMany]).

  /// Extra constraints on queries through the pivot table.
  ModelQuery<R> _scoped(ModelQuery<R> query, ModelDefinition<Model> parent) =>
      query;

  /// The pivot rows of [parent]; none when it has no key.
  QueryBuilder _parentPivot(Model parent, DatabaseManager db) =>
      switch (parent.attributes[parentKey]) {
        null => _pivot(db).whereIn(foreignPivotKey, const <Object?>[]),
        final key => _pivot(db).where(foreignPivotKey, key),
      };

  /// Extra values written to new pivot rows of [parent].
  Map<String, Object?> _pivotValues(Model parent) => const {};

  @override
  ModelQuery<R> queryFor(Model parent, DatabaseManager db) => _scoped(
    Relation._ofKey(
      _base(db),
      '$pivotTable.$foreignPivotKey',
      parent.attributes[parentKey],
    ),
    parent.modelDefinition,
  );

  @override
  Future<void> eagerLoad(
    List<Model> parents,
    DatabaseManager db, [
    RelationConstraint? constraint,
  ]) async {
    final keys = _MatchedKeys(parents, parentKey);
    final grouped = <Object?, List<R>>{};
    for (final batch in Relation.chunk(keys.values, 500)) {
      final query = _scoped(
        _base(db).whereIn('$pivotTable.$foreignPivotKey', batch),
        parents.first.modelDefinition,
      );
      refuseFuture(constraint?.call(query as ModelQuery<Model>) as Object?);
      final (scoped, sent) = query.readPerParent(
        partition: 'pivot_$foreignPivotKey',
        key: '${related.table}.${related.primaryKey}',
        // As Laravel's shouldSelect: the pivot columns whatever was selected.
        keep: (b) {
          Relation.qualifySelect(b, related.table);
          Relation._keepAliases(b, related.table, _pivotSelect);
        },
      );
      final models = scoped.modelsOf(await sent.getRows());
      for (final model
          in models is ModelCollection<R> ? models : await models) {
        grouped
            .putIfAbsent(keys.of(model.pivot?[foreignPivotKey]), () => <R>[])
            .add(model);
      }
    }
    for (final parent in parents) {
      parent.setRelation(
        name,
        ModelCollection<R>(
          grouped[keys.of(Model.held(parent, parentKey))] ?? <R>[],
        ),
      );
    }
  }

  @override
  ModelQuery<R> correlated(ModelDefinition<Model> parent, DatabaseManager db) =>
      existenceQuery(parent, db, parentTable: parent.table);

  @override
  ModelQuery<R> existenceQuery(
    ModelDefinition<Model> parent,
    DatabaseManager db, {
    required String parentTable,
  }) {
    final query = _existenceBase(db, parentTable);
    query.builder
      ..join(
        pivotTable,
        '$pivotTable.$relatedPivotKey',
        '=',
        '${query.tableName}.$relatedKey',
      )
      ..whereColumn(
        '$pivotTable.$foreignPivotKey',
        '=',
        '$parentTable.$parentKey',
      );
    return _scoped(query, parent);
  }

  QueryBuilder _pivot(DatabaseManager db) =>
      db.table(pivotTable, connection: related.connection);

  List<Object?> _ids(Object ids) => switch (ids) {
    List<Object?>() => [for (final id in ids) _id(id)],
    Map<Object?, Object?>() => [for (final id in ids.keys) _id(id)],
    _ => [_id(ids)],
  };

  /// The pivot columns that [ids], a map of them, has for each id; empty for
  /// ids alone.
  Map<Object?, Map<String, Object?>> _valuesOf(Object ids) => {
    if (ids is Map<Object?, Object?>)
      for (final MapEntry(:key, :value) in ids.entries)
        _id(key): switch (value) {
          null => const {},
          Map<Object?, Object?>() when value.keys.every((k) => k is String) => {
            ...value.cast<String, Object?>(),
          },
          _ => throw ArgumentError.value(
            value,
            'ids',
            'Not the pivot columns of the id $key, by their names',
          ),
        },
  };

  /// What the pivot holds for [id]: the [relatedKey] of a model, or the key
  /// itself. A model read without that column has none to give.
  Object? _id(Object? id) {
    if (id is! Model) {
      return id;
    }
    final key = id.attributes[relatedKey];
    if (key == null && id.exists && !id.hasAttribute(relatedKey)) {
      throw MissingAttributeException(relatedKey, id.table);
    }
    return key;
  }

  /// Keys in the `IN` list of one detach statement, as the eager loads
  /// batch theirs ([Relation.chunk]).
  static const int _detachBatch = 500;

  /// Values bound by one attach statement: within the 999 of SQLite before
  /// 3.32, far within PostgreSQL's and MySQL's 65,535.
  static const int _attachBindings = 999;

  /// [body] in a transaction on the related connection: its own, or a
  /// savepoint of the one already open, so a failure undoes all of it.
  Future<T> _atomically<T>(DatabaseManager db, Future<T> Function() body) =>
      db.transaction(body, connection: related.connection);

  List<Map<String, Object?>> _pivotRows(
    Model parent,
    List<Object?> ids,
    Map<Object?, Map<String, Object?>> values, [
    Map<String, Object?> pivot = const {},
  ]) {
    final now = formatNow();
    return [
      for (final id in ids)
        {
          foreignPivotKey: parent.attributes[parentKey],
          relatedPivotKey: id,
          if (withTimestamps) ...{'created_at': now, 'updated_at': now},
          ..._pivotValues(parent),
          ...?values[id],
          ...pivot,
        },
    ];
  }

  /// [rows] in inserts of at most [_attachBindings] values each, whose rows
  /// name the same columns.
  List<List<Map<String, Object?>>> _attachBatches(
    List<Map<String, Object?>> rows,
  ) {
    final batches = <List<Map<String, Object?>>>[];
    for (final row in rows) {
      final batch = batches.lastOrNull;
      if (batch == null ||
          (batch.length + 1) * row.length > _attachBindings ||
          batch.first.length != row.length ||
          !row.keys.every(batch.first.containsKey)) {
        batches.add([row]);
      } else {
        batch.add(row);
      }
    }
    return batches;
  }

  Future<void> _insert(
    DatabaseManager db,
    List<List<Map<String, Object?>>> batches,
  ) async {
    for (final batch in batches) {
      await _pivot(db).insert(batch);
    }
  }

  Future<int> _delete(
    Model parent,
    DatabaseManager db,
    List<List<Object?>> batches,
  ) async {
    var deleted = 0;
    for (final batch in batches) {
      deleted += await _parentPivot(
        parent,
        db,
      ).whereIn(relatedPivotKey, batch).delete();
    }
    return deleted;
  }

  /// Inserts pivot rows linking [parent] to [ids] (keys, or models, whose
  /// [relatedKey] is written), with the extra [pivot] columns; no ids, no
  /// query. A map of ids gives each columns of its own
  /// (`{1: {'expires': true}, 2: null}`), over which those of [pivot] go.
  /// Many rows are inserted in batches the database takes, together in one
  /// transaction.
  Future<void> attach(
    Model parent,
    DatabaseManager db,
    Object ids,
    Map<String, Object?> pivot,
  ) async {
    final rows = _pivotRows(parent, _ids(ids), _valuesOf(ids), pivot);
    if (rows.isEmpty) {
      return;
    }
    final batches = _attachBatches(rows);
    if (batches.length == 1) {
      await _pivot(db).insert(batches.single);
    } else {
      await _atomically(db, () => _insert(db, batches));
    }
  }

  /// Deletes the pivot rows linking [parent] to [ids], or to every related
  /// model when [ids] is null; returns how many were deleted. Many keys are
  /// deleted in batches, together in one transaction.
  Future<int> detach(Model parent, DatabaseManager db, Object? ids) async {
    final query = _parentPivot(parent, db);
    if (ids == null) {
      return query.delete();
    }
    final keys = _ids(ids);
    if (keys.length <= _detachBatch) {
      return query.whereIn(relatedPivotKey, keys).delete();
    }
    return _atomically(
      db,
      () => _delete(parent, db, Relation.chunk(keys, _detachBatch)),
    );
  }

  /// Writes [changes] (detaches, then attaches, then updates the rows kept
  /// that have [values]) in one transaction, so a failing insert leaves the
  /// pivot as it was. Returns the changes made, and the keys of the rows it
  /// updated.
  ///
  /// When fewer rows go than were read, another process changed them since.
  /// [again] then says what to change of the rows there are now, for as long
  /// as they are others than before.
  Future<(PivotChanges, List<Object?>)> _apply(
    Model parent,
    DatabaseManager db,
    PivotChanges changes,
    Map<Object?, Map<String, Object?>> values, {
    PivotChanges Function(List<Object?> current)? again,
  }) async {
    List<(Object?, Map<String, Object?>)> updatesOf(PivotChanges changes) => [
      for (final id in changes.kept)
        if (values[id] case final columns? when columns.isNotEmpty)
          (id, columns),
    ];
    if (changes.attach.isEmpty &&
        changes.detach.isEmpty &&
        updatesOf(changes).isEmpty) {
      return (changes, const <Object?>[]);
    }
    return _atomically(db, () async {
      var made = changes;
      if (made.detach.isNotEmpty) {
        final detached = <Object?>[];
        for (var tries = 1; ; tries++) {
          final deleted = await _delete(
            parent,
            db,
            Relation.chunk(made.detach, _detachBatch),
          );
          // Of some of them nobody can tell which.
          if (deleted > 0) {
            detached.addAll(made.detach);
          }
          if (deleted >= made.detach.length || again == null) {
            break;
          }
          final next = again(await _currentKeys(parent, db));
          final isSame = const ListEquality<Object?>().equals(
            next.detach,
            made.detach,
          );
          made = next;
          if (isSame || made.detach.isEmpty) {
            break;
          }
          if (tries == _syncTries) {
            throw StateError(
              'The rows of $pivotTable that a sync() was to detach were '
              'others each of the $tries times it looked.',
            );
          }
        }
        made = (attach: made.attach, detach: detached, kept: made.kept);
      }
      if (made.attach.isNotEmpty) {
        await _insert(
          db,
          _attachBatches(_pivotRows(parent, made.attach, values)),
        );
      }
      return (
        made,
        [
          for (final (id, columns) in updatesOf(made))
            if (await updateExistingPivot(parent, db, id!, columns) > 0) id,
        ],
      );
    });
  }

  /// How often [_apply] looks for the rows to detach.
  static const int _syncTries = 5;

  Future<List<Object?>> _currentKeys(Model parent, DatabaseManager db) async =>
      (await _parentPivot(parent, db).pluck(relatedPivotKey)) as List<Object?>;

  /// Makes [ids] the only related models of [parent]: attaches the missing
  /// ones and, when [detaching], detaches the rest, in one transaction (a
  /// savepoint of an open one). A map of ids gives each pivot columns of its
  /// own, as [attach] takes it; those of an id that is attached already are
  /// updated. Returns the keys under `attached` (each once, in the order
  /// given), `detached` (in the order the pivot returned them) and `updated`
  /// (whose row was). `'1'` is the key `1`, as in Laravel, so [ids] may come
  /// from a form, or be the keys of a map in JSON.
  ///
  /// When a row it is to detach is gone by then, another sync of [parent]
  /// came first: the keys are read again and what that one attached is
  /// detached too, so the later of the two holds. `detached` can then name a
  /// key whose row the other one deleted: the database tells how many went,
  /// not which. A [StateError] when the rows are others each time it looks.
  ///
  /// Not seen are a sync that detaches nothing in common with the other, as
  /// in Laravel, and one in a transaction that goes on reading what it read
  /// first (`REPEATABLE READ`, which MySQL has by default): what is left is
  /// neither list then. Lock the parent's row first, before anything else is
  /// read, in a transaction around each sync, where that matters; on
  /// PostgreSQL one that is `READ COMMITTED`, its default.

  Future<Map<String, List<Object?>>> sync(
    Model parent,
    DatabaseManager db,
    Object ids, {
    bool detaching = true,
  }) async {
    final wanted = _ids(ids);
    final values = _valuesOf(ids);
    PivotChanges changesOf(List<Object?> current) =>
        pivotSyncChanges(wanted, current, detaching: detaching);
    final (changes, updated) = await _apply(
      parent,
      db,
      changesOf(await _currentKeys(parent, db)),
      values,
      again: changesOf,
    );
    return {
      'attached': _cast(changes.attach),
      'detached': changes.detach,
      'updated': _cast(updated),
    };
  }

  /// [ids] as the related model has them: numbers where it counts its keys.
  List<Object?> _cast(List<Object?> ids) =>
      related.keyType != .autoInt || relatedKey != related.primaryKey
      ? ids
      : [for (final id in ids) id is String ? wholeNumber(id) ?? id : id];

  /// `sync` that leaves the other rows.
  Future<Map<String, List<Object?>>> syncWithoutDetaching(
    Model parent,
    DatabaseManager db,
    Object ids,
  ) => sync(parent, db, ids, detaching: false);

  /// Attaches the [ids] that are not attached, detaches those that are, in
  /// one transaction (a savepoint of an open one). A map of ids gives those
  /// it attaches pivot columns, as in [attach]. Returns the keys under
  /// `attached` (each once, in the order given) and `detached` (in the
  /// order the pivot returned them). `'1'` is the key `1`, as in [sync].
  Future<Map<String, List<Object?>>> toggle(
    Model parent,
    DatabaseManager db,
    Object ids,
  ) async {
    final wanted = _ids(ids);
    final values = _valuesOf(ids);
    final changes = pivotToggleChanges(wanted, await _currentKeys(parent, db));
    await _apply(parent, db, changes, values);
    return {'attached': _cast(changes.attach), 'detached': changes.detach};
  }

  /// Updates the pivot row of [id], a key or a model.
  Future<int> updateExistingPivot(
    Model parent,
    DatabaseManager db,
    Object id,
    Map<String, Object?> attributes,
  ) async => _parentPivot(parent, db).where(relatedPivotKey, _id(id)).update({
    ...attributes,
    if (withTimestamps) 'updated_at': formatNow(),
  });

  /// The current time as `Y-m-d H:i:s` in UTC, for pivot timestamps.
  static String formatNow() {
    final now = Clock.now().toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${now.year}-${two(now.month)}-${two(now.day)} ${two(now.hour)}:${two(now.minute)}:${two(now.second)}';
  }
}

/// `hasManyThrough`: parent → through (`firstKey` = parent `localKey`) →
/// related (`secondKey` = through `secondLocalKey`).
class HasManyThrough<R extends Model> extends Relation<R> {
  /// A relation through an intermediate model: parent, then [through]
  /// (whose [firstKey] holds the parent's [localKey]), then the related model
  /// (whose [secondKey] holds the through model's [secondLocalKey]).
  HasManyThrough(
    super.related, {
    required this.through,
    required this.firstKey,
    required this.secondKey,
    this.localKey = 'id',
    this.secondLocalKey = 'id',
  });

  /// The intermediate model's definition.
  final ModelDefinition<Model> Function() through;

  /// The intermediate table's column pointing at the parent.
  final String firstKey;

  /// The related table's column pointing at the intermediate model.
  final String secondKey;

  /// The parent's column [firstKey] points at.
  final String localKey;

  /// The intermediate model's column [secondKey] points at.
  final String secondLocalKey;

  bool _withTrashedParents = false;

  /// Reaches the related models through soft deleted intermediate ones too,
  /// which are left out otherwise. Whether a soft deleted related model is
  /// found stays with `withTrashed()` on the query.
  HasManyThrough<R> withTrashedParents() {
    _withTrashedParents = true;
    return this;
  }

  /// The alias of the selected parent key, as Laravel names it.
  static const String throughKeyAlias = 'laravel_through_key';

  @override
  List<String> get parentColumns => [localKey];

  /// The join of the intermediate table. What is soft deleted there is not
  /// joined, as in Laravel: nothing is reached through it, unless
  /// [withTrashedParents] was asked for.
  void Function(JoinBuilder join) _joined(String related) => (join) {
    final between = through();
    join.on('${between.table}.$secondLocalKey', '=', related);
    if (between.softDeletes && !_withTrashedParents) {
      join.where('${between.table}.${between.deletedAt}', '=', null);
    }
  };

  ModelQuery<R> _base(DatabaseManager db) {
    final throughTable = through().table;
    final query = related.query(db: db);
    query.builder
      ..join(throughTable, _joined('${related.table}.$secondKey'))
      ..select([
        '${related.table}.*',
        '$throughTable.$firstKey as $throughKeyAlias',
      ]);
    return query;
  }

  @override
  ModelQuery<R> queryFor(Model parent, DatabaseManager db) => Relation._ofKey(
    _base(db),
    '${through().table}.$firstKey',
    parent.attributes[localKey],
  );

  @override
  Future<void> eagerLoad(
    List<Model> parents,
    DatabaseManager db, [
    RelationConstraint? constraint,
  ]) async {
    final throughTable = through().table;
    final keys = _MatchedKeys(parents, localKey);
    final grouped = <Object?, List<R>>{};
    for (final batch in Relation.chunk(keys.values, 500)) {
      final query = _base(db).whereIn('$throughTable.$firstKey', batch);
      refuseFuture(constraint?.call(query as ModelQuery<Model>) as Object?);
      final (scoped, sent) = query.readPerParent(
        partition: throughKeyAlias,
        key: '${related.table}.${related.primaryKey}',
        keep: (b) {
          Relation.qualifySelect(b, related.table);
          Relation._keepAliases(b, related.table, [
            '$throughTable.$firstKey as $throughKeyAlias',
          ]);
        },
      );
      final models = scoped.modelsOf(await sent.getRows());
      for (final model
          in models is ModelCollection<R> ? models : await models) {
        grouped
            .putIfAbsent(
              keys.of(Model.held(model, throughKeyAlias)),
              () => <R>[],
            )
            .add(model);
      }
    }
    for (final parent in parents) {
      parent.setRelation(
        name,
        ModelCollection<R>(
          grouped[keys.of(Model.held(parent, localKey))] ?? <R>[],
        ),
      );
    }
  }

  @override
  ModelQuery<R> correlated(ModelDefinition<Model> parent, DatabaseManager db) =>
      existenceQuery(parent, db, parentTable: parent.table);

  @override
  ModelQuery<R> existenceQuery(
    ModelDefinition<Model> parent,
    DatabaseManager db, {
    required String parentTable,
  }) {
    final throughTable = through().table;
    final query = _existenceBase(db, parentTable);
    query.builder
      ..join(throughTable, _joined('${query.tableName}.$secondKey'))
      ..whereColumn('$throughTable.$firstKey', '=', '$parentTable.$localKey');
    return query;
  }
}

/// `hasOneThrough`: like [HasManyThrough] but a single model (or null).
final class HasOneThrough<R extends Model> extends HasManyThrough<R> {
  /// As [HasManyThrough], one model or null.
  HasOneThrough(
    super.related, {
    required super.through,
    required super.firstKey,
    required super.secondKey,
    super.localKey,
    super.secondLocalKey,
  });

  @override
  HasOneThrough<R> withTrashedParents() {
    super.withTrashedParents();
    return this;
  }

  @override
  Future<void> eagerLoad(
    List<Model> parents,
    DatabaseManager db, [
    RelationConstraint? constraint,
  ]) async {
    await super.eagerLoad(parents, db, constraint);
    for (final parent in parents) {
      // An owner that several models share is among [parents] once for each
      // of them, and has its one model from the first time on.
      if (parent.relations[name] case final List<Model> list) {
        parent.setRelation(name, list.isEmpty ? null : list.first);
      }
    }
  }
}

// -----------------------------------------------------------------------------
// Polymorphic relations
// -----------------------------------------------------------------------------

/// `morphMany`: related rows carry `{morphName}_type` = the parent's morph
/// class ([Relation.morphClassOf]) and `{morphName}_id` = the parent's
/// [localKey], so posts and videos can share one `comments` table.
class MorphMany<R extends Model> extends HasMany<R> {
  /// Related rows whose `{morphName}_type` and `{morphName}_id` point at the
  /// parent.
  MorphMany(
    super.related, {
    required this.morphName,
    String? morphType,
    String? foreignKey,
    super.localKey,
  }) : morphType = morphType ?? '${morphName}_type',
       super(foreignKey: foreignKey ?? '${morphName}_id');

  /// The prefix of the type and id columns (`commentable`).
  final String morphName;

  /// The column holding the parent's morph class.
  final String morphType;

  @override
  ModelQuery<R> queryFor(Model parent, DatabaseManager db) {
    final type = Relation.morphClassOf(parent.modelDefinition);
    return super.queryFor(parent, db).where(morphType, type)
      ..giveNew({morphType: type});
  }

  @override
  Future<void> eagerLoad(
    List<Model> parents,
    DatabaseManager db, [
    RelationConstraint? constraint,
  ]) {
    if (parents.isEmpty) {
      return Future.value();
    }
    // The parents of one eager load share a definition (see loadRelationsOn).
    final type = Relation.morphClassOf(parents.first.modelDefinition);
    return super.eagerLoad(parents, db, (query) {
      query.where(morphType, type);
      refuseFuture(constraint?.call(query) as Object?);
    });
  }

  @override
  ModelQuery<R> existenceQuery(
    ModelDefinition<Model> parent,
    DatabaseManager db, {
    required String parentTable,
  }) {
    final query = super.existenceQuery(parent, db, parentTable: parentTable);
    return query.where(
      '${query.tableName}.$morphType',
      Relation.morphClassOf(parent),
    );
  }

  /// Creates a related model with the morph type and id set.
  @override
  Future<R> create(
    Model parent,
    DatabaseManager db,
    Map<String, Object?> attributes,
  ) async {
    final model = related.newInstance(attributes, db)
      ..setAttr(foreignKey, parent.attributes[localKey])
      ..setAttr(morphType, Relation.morphClassOf(parent.modelDefinition));
    await model.save();
    return model;
  }
}

/// `morphOne`: like [MorphMany] but a single row.
final class MorphOne<R extends Model> extends MorphMany<R> {
  /// As [MorphMany], one model or null.
  MorphOne(
    super.related, {
    required super.morphName,
    super.morphType,
    super.foreignKey,
    super.localKey,
  });

  @override
  Future<void> eagerLoad(
    List<Model> parents,
    DatabaseManager db, [
    RelationConstraint? constraint,
  ]) async {
    await super.eagerLoad(parents, db, constraint);
    for (final parent in parents) {
      // An owner that several models share is among [parents] once for each
      // of them, and has its one model from the first time on.
      if (parent.relations[name] case final List<Model> list) {
        parent.setRelation(name, list.isEmpty ? null : list.first);
      }
    }
  }
}

/// `morphTo`: the inverse of [MorphOne] / [MorphMany]. Each row names its
/// owner's type in [morphType] and key in [foreignKey], so rows of one
/// table may point at different models (a comment on a post or a video).
///
/// [morphName] defaults to the name the relation is registered under, as
/// Laravel defaults it to the method name. Stored types are resolved
/// through [types] and then [Relation.morphMap]: there is no reflection to
/// turn `App\Models\Post` into a model, so every possible target must be
/// listed in one of the two.
final class MorphTo extends Relation<Model> {
  /// The owner of each row, of any of [types]; names default from the
  /// relation's name.
  MorphTo({
    this._morphName,
    this._morphType,
    this._foreignKey,
    this.ownerKey,
    this.types = const [],
  }) : super(_noSingleRelated);

  final String? _morphName;
  final String? _morphType;
  final String? _foreignKey;

  /// The key of the target models (their primary key when null).
  final String? ownerKey;

  /// The models this relation may point at (besides [Relation.morphMap]).
  final List<ModelDefinition<Model> Function()> types;

  /// The prefix of the type and id columns; the relation's name when unset.
  String get morphName => _morphName ?? name;

  /// The column holding the owner's morph class (`{morphName}_type`).
  String get morphType => _morphType ?? '${morphName}_type';

  /// The column holding the owner's key (`{morphName}_id`).
  String get foreignKey => _foreignKey ?? '${morphName}_id';

  static ModelDefinition<Model> _noSingleRelated() => throw StateError(
    'A MorphTo relation has no single related model; its rows point at '
    'different models.',
  );

  /// Every model this relation may point at: [types], then the morph map.
  List<ModelDefinition<Model>> get knownTypes {
    final known = <ModelDefinition<Model>>[];
    for (final type in [...types, ...Relation._morphMap.values]) {
      final definition = type();
      if (!known.any((d) => identical(d, definition))) {
        known.add(definition);
      }
    }
    return known;
  }

  /// The model stored as [type] in [morphType]: its alias or, as Laravel
  /// still resolves rows written before an alias existed, its class name.
  ModelDefinition<Model> definitionFor(String type) {
    final mapped = Relation.morphedModel(type);
    if (mapped != null) {
      return mapped;
    }
    for (final definition in knownTypes) {
      if (definition.morphClass == type ||
          Relation._aliasOf(definition) == type) {
        return definition;
      }
    }
    throw StateError(
      'Cannot resolve the morph type [$type] of relation [$morphName]: '
      'list its model in MorphTo(types: [...]) or register it with '
      'Relation.morphMap().',
    );
  }

  String _keyOf(ModelDefinition<Model> definition) =>
      ownerKey ?? definition.primaryKey;

  @override
  List<String> get parentColumns => [morphType, foreignKey];

  @override
  ModelQuery<Model> queryFor(Model parent, DatabaseManager db) {
    final type = parent.attributes[morphType];
    if (type == null) {
      throw StateError(
        '[${parent.table}.$morphType] is null: relation [$morphName] points '
        'at nothing.',
      );
    }
    final definition = definitionFor('$type');
    return Relation._ofKey(
      definition.query(db: db),
      _keyOf(definition),
      parent.attributes[foreignKey],
    );
  }

  /// One query per stored type, as Laravel's `MorphTo` eager loads.
  @override
  Future<void> eagerLoad(
    List<Model> parents,
    DatabaseManager db, [
    RelationConstraint? constraint,
  ]) async {
    final byType = <String, List<Model>>{};
    for (final parent in parents) {
      final type = parent.attributes[morphType];
      // An empty type points at nothing, as in Laravel: what a NOT NULL column
      // holds for no owner.
      if (type == null || type == '' || parent.attributes[foreignKey] == null) {
        parent.setRelation(name, null);
        continue;
      }
      byType.putIfAbsent('$type', () => []).add(parent);
    }
    for (final MapEntry(key: type, value: group) in byType.entries) {
      final definition = definitionFor(type);
      final key = _keyOf(definition);
      final ids = {for (final p in group) p.attributes[foreignKey]}.toList();
      // Keys compare as strings, as Laravel's dictionary keys do.
      final byKey = <String, Model>{};
      for (final batch in Relation.chunk(ids, 500)) {
        final query = definition.query(db: db).whereIn(key, batch);
        refuseFuture(constraint?.call(query) as Object?);
        final (scoped, sent) = query.readPerParent(
          partition: key,
          key: '${query.tableName}.${definition.primaryKey}',
          keep: (b) => Relation.keepColumns(b, query.tableName, [key]),
        );
        final models = scoped.modelsOf(await sent.getRows());
        for (final model
            in models is ModelCollection<Model> ? models : await models) {
          byKey['${model.attributes[key]}'] = model;
        }
      }
      for (final parent in group) {
        parent.setRelation(name, byKey['${parent.attributes[foreignKey]}']);
      }
    }
  }

  /// Not available: the owner table depends on each row. `whereHas` on a
  /// `MorphTo` goes through `whereHasMorph` instead.
  @override
  ModelQuery<Model> correlated(
    ModelDefinition<Model> parent,
    DatabaseManager db,
  ) => throw UnsupportedError(
    'Relation [$morphName] is a MorphTo: query it with whereHasMorph().',
  );

  /// A query on [type] correlated with the parent table (named
  /// [parentTable]), for `whereHasMorph`.
  ModelQuery<Model> correlatedTo(
    ModelDefinition<Model> type,
    DatabaseManager db, {
    required String parentTable,
  }) {
    final query = type.query(db: db);
    if (type.table == parentTable) {
      query.aliasTable('laravel_reserved_${Relation._selfJoinCount++}');
    }
    return query.whereColumn(
      '${query.tableName}.${_keyOf(type)}',
      '=',
      '$parentTable.$foreignKey',
    );
  }

  /// Points [child] at [owner] (no save).
  void associate(Model child, Model owner) => child
    ..setAttr(morphType, Relation.morphClassOf(owner.modelDefinition))
    ..setAttr(foreignKey, owner.attributes[_keyOf(owner.modelDefinition)])
    ..setRelation(name, owner);

  /// Clears the morph columns of [child] (no save).
  void dissociate(Model child) => child
    ..setAttr(morphType, null)
    ..setAttr(foreignKey, null)
    ..setRelation(name, null);
}

/// `morphToMany`: a polymorphic many-to-many through a pivot table holding
/// `{morphName}_type`, `{morphName}_id` and [relatedPivotKey] (`taggables`:
/// the tags of posts and of videos). [pivotTable] defaults to
/// `{morphName}s`; pass it when the plural is irregular.
final class MorphToMany<R extends Model> extends BelongsToMany<R> {
  /// Tags of [morphName] parents through a polymorphic pivot.
  MorphToMany(
    super.related, {
    required this.morphName,
    required super.relatedPivotKey,
    String? pivotTable,
    String? foreignPivotKey,
    String? morphType,
    super.parentKey,
    super.relatedKey,
    super.withPivot,
    super.withTimestamps,
  }) : morphType = morphType ?? '${morphName}_type',
       _inverse = false,
       super(
         pivotTable: pivotTable ?? '${morphName}s',
         foreignPivotKey: foreignPivotKey ?? '${morphName}_id',
       );

  MorphToMany._inverse(
    super.related, {
    required this.morphName,
    required super.foreignPivotKey,
    String? pivotTable,
    String? relatedPivotKey,
    String? morphType,
    super.parentKey,
    super.relatedKey,
    super.withPivot,
    super.withTimestamps,
  }) : morphType = morphType ?? '${morphName}_type',
       _inverse = true,
       super(
         pivotTable: pivotTable ?? '${morphName}s',
         relatedPivotKey: relatedPivotKey ?? '${morphName}_id',
       );

  /// The prefix of the pivot's type and id columns (`taggable`).
  final String morphName;

  /// The pivot column holding the morph class.
  final String morphType;

  /// [MorphedByMany]: the morph type is the related model's.
  final bool _inverse;

  String _typeFor(ModelDefinition<Model> parent) =>
      Relation.morphClassOf(_inverse ? related : parent);

  @override
  ModelQuery<R> _scoped(ModelQuery<R> query, ModelDefinition<Model> parent) =>
      query.where('$pivotTable.$morphType', _typeFor(parent));

  @override
  QueryBuilder _parentPivot(Model parent, DatabaseManager db) => super
      ._parentPivot(parent, db)
      .where(morphType, _typeFor(parent.modelDefinition));

  @override
  Map<String, Object?> _pivotValues(Model parent) => {
    morphType: _typeFor(parent.modelDefinition),
  };
}

/// `morphedByMany`: the inverse of [MorphToMany] (the posts of a tag). The
/// pivot's `{morphName}_type` is the related model's morph class.
final class MorphedByMany<R extends Model> extends MorphToMany<R> {
  /// The parents of a polymorphic pivot (the posts of a tag).
  MorphedByMany(
    super.related, {
    required super.morphName,
    required super.foreignPivotKey,
    super.pivotTable,
    super.relatedPivotKey,
    super.morphType,
    super.parentKey,
    super.relatedKey,
    super.withPivot,
    super.withTimestamps,
  }) : super._inverse();
}

/// Raw helper re-exported for relation subqueries.
typedef Raw = RawExpression;
