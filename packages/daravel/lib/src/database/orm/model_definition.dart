import 'dart:async';

import 'package:meta/meta.dart';

import '../../foundation/ids.dart';
import '../database_manager.dart';
import 'casts.dart';
import 'column_names.dart';
import 'keys.dart';
import 'model.dart';
import 'model_query.dart';
import 'observer.dart';
import 'relations.dart';

/// Local scope: `scopes: {'published': (q, args) => q.where('published', true)}`.
typedef ScopeFn<T extends Model> = void Function(
  ModelQuery<T> query,
  List<Object?> args,
);

/// Global scope applied to every query unless `withoutGlobalScopes()`.
typedef GlobalScopeFn<T extends Model> = void Function(ModelQuery<T> query);

/// What a bulk write of a [ModelQuery] does (see [BulkWrite]).
enum BulkWriteKind {
  /// `update(values)`.
  update,

  /// `increment(column, amount)`.
  increment,

  /// `decrement(column, amount)`.
  decrement,

  /// `delete()`, soft or hard: for a model that soft deletes it writes the
  /// timestamps (`deleted_at`, `updated_at`), otherwise its values are
  /// empty.
  delete,

  /// `forceDelete()`.
  forceDelete,

  /// `restore()`.
  restore,
}

/// A bulk write of a [ModelQuery] about to run, as a [BulkWriteGuard] sees
/// it.
final class BulkWrite<T extends Model> {
  /// A write of [kind] with [values], by [query].
  BulkWrite(this.kind, Map<String, Object?> values, this.query)
    : values = Map.unmodifiable(values);

  /// What the write does.
  final BulkWriteKind kind;

  /// The columns written and their values, read-only: for an update the
  /// values given and the `updated_at` the model adds; for an increment or
  /// a decrement the column and the amount, the other columns given and the
  /// `updated_at`; for a soft delete or a restore the timestamps they set;
  /// empty for a hard delete.
  final Map<String, Object?> values;

  /// The query as it was called: its global scopes are applied to the
  /// rows it touches, unless it took them off. Its trash filter is not the
  /// one that writes for [BulkWriteKind.forceDelete] (soft deleted rows
  /// too) and [BulkWriteKind.restore] (soft deleted rows only).
  final ModelQuery<T> query;

  /// Whether the write sets [column], as the database reads the keys of
  /// [values]: trimmed, with or without a table (`posts.tenant_id`), a
  /// JSON path into it naming the column it is in (`settings->tenant`
  /// writes `settings`; `meta->a.tenant_id` writes `meta`), and without
  /// case. Case is ignored on PostgreSQL too, where a quoted `Tenant_ID`
  /// is another column: a guard that refuses a column also refuses its
  /// other spellings. Only the column part of [column] is compared.
  bool writes(String column) {
    String normal(String name) => columnNameParts(name).last.toLowerCase();
    final target = normal(column);
    return values.keys.any((key) => normal(key) == target);
  }
}

/// Checks a bulk write before it reaches the database: throw to refuse it
/// (see [ModelDefinition.bulkWriteGuards]).
typedef BulkWriteGuard<T extends Model> = FutureOr<void> Function(
  BulkWrite<T> write,
);

/// Computed attribute: `accessors: {'full_name': (u) => '${u.first} ${u.last}'}`.
typedef AccessorFn<T extends Model> = Object? Function(T model);

/// Attribute mutator: `mutators: {'email': (u, v) => '$v'.toLowerCase()}`.
typedef MutatorFn<T extends Model> = Object? Function(T model, Object? value);

/// Lazily builds a relation (lazy so definitions may reference each other).
typedef RelationFactory = Relation<Model> Function();

/// Static metadata of a model (ADR-006). Declared once per model class with
/// an explicit type (so mutually referencing models do not create an
/// inference cycle):
///
/// ```dart
/// static final ModelDefinition<User> definition = ModelDefinition<User>(
///   table: 'users',
///   factory: User.new,
///   fillable: ['name', 'email', 'password'],
///   hidden: ['password'],
///   casts: {'email_verified_at': Cast.dateTime},
///   relations: {'posts': () => HasMany<Post>(() => Post.definition, foreignKey: 'user_id')},
/// );
/// ```
///
/// Callbacks typed on [T] are wrapped into `Model`-typed functions at
/// construction time, because Dart function parameters are contravariant and
/// a `Map<String, Fn(User)>` cannot be read through `ModelDefinition<Model>`.
final class ModelDefinition<T extends Model> {
  /// Describes a model: its [table], [factory] and everything Eloquent reads
  /// from a model's properties (`$fillable`, `$casts`, `$hidden`...).
  ModelDefinition({
    required this.table,
    required this.factory,
    this.primaryKey = 'id',
    this.keyType = .autoInt,
    this.uniqueIds = const <String, KeyType>{},
    this.idType,
    this.connection,
    this.fillable = const <String>[],
    this.guarded = const <String>['*'],
    this.generated = const <String>[],
    this.casts = const <String, Cast>{},
    this.attributes = const <String, Object?>{},
    this.hidden = const <String>[],
    this.visible = const <String>[],
    this.appends = const <String>[],
    this.timestamps = true,
    this.createdAt = 'created_at',
    this.updatedAt = 'updated_at',
    this.softDeletes = false,
    this.deletedAt = 'deleted_at',
    this.dateFormat,
    Map<String, RelationFactory> relations = const <String, RelationFactory>{},
    Map<String, ScopeFn<T>> scopes = const {},
    List<GlobalScopeFn<T>> globalScopes = const [],
    Map<String, GlobalScopeFn<T>> namedGlobalScopes = const {},
    List<BulkWriteGuard<T>> bulkWriteGuards = const [],
    Map<String, AccessorFn<T>> accessors = const {},
    Map<String, MutatorFn<T>> mutators = const {},
    this.observers = const [],
    this.perPage = 15,
    this.touches = const <String>[],
    this.withRelations = const <String>[],
    this.snakeAttributes,
    String? morphClass,
  }) : morphClass = morphClass ?? 'App\\Models\\$T',
       _relationFactories = relations,
       scopes = {
         for (final entry in scopes.entries)
           entry.key: (ModelQuery<Model> query, List<Object?> args) =>
               entry.value(query as ModelQuery<T>, args),
       },
       globalScopes = [
         for (final scope in globalScopes)
           (ModelQuery<Model> query) => scope(query as ModelQuery<T>),
       ],
       bulkWriteGuards = [
         for (final guard in bulkWriteGuards)
           (BulkWrite<Model> write) => guard(
             BulkWrite<T>(
               write.kind,
               write.values,
               write.query as ModelQuery<T>,
             ),
           ),
       ],
       namedGlobalScopes = {
         for (final MapEntry(:key, :value) in namedGlobalScopes.entries)
           key: (ModelQuery<Model> query) => value(query as ModelQuery<T>),
       },
       accessors = {
         for (final entry in accessors.entries)
           entry.key: (Model model) => entry.value(model as T),
       },
       mutators = {
         for (final entry in mutators.entries)
           entry.key: (Model model, Object? value) =>
               entry.value(model as T, value),
       } {
    for (final MapEntry(key: column, value: type) in uniqueIds.entries) {
      if (column == primaryKey || type != .uuid && type != .ulid) {
        throw ArgumentError.value(
          uniqueIds,
          'uniqueIds',
          column == primaryKey
              ? '[$column] is the key of [$table]: give its keyType'
              : '[$column] of [$table] can be KeyType.uuid or KeyType.ulid',
        );
      }
    }
  }

  /// The table (`$table`).
  final String table;

  /// Default attribute values (`protected $attributes`): every new instance
  /// starts with them, unchanged (not dirty), so `create()` inserts them and
  /// the model reads them without a reload. Give the stored value, before
  /// casts, as in Laravel: `{'status': 'draft', 'attempts': 0}`. Declare
  /// here the database defaults of non-null columns the application reads
  /// after creating a model; otherwise their accessors see `null` until
  /// [Model.refresh], as in Laravel. A model loaded from the database takes
  /// its row instead.
  final Map<String, Object?> attributes;

  /// Laravel class name of the model (`App\Models\User` by default), used
  /// for polymorphic columns such as `personal_access_tokens.tokenable_type`
  /// and in [ModelNotFoundException] messages. Override it when the Laravel
  /// model lives elsewhere.
  final String morphClass;

  /// Creates an empty instance, usually the model's constructor tear-off.
  final T Function() factory;

  /// The primary key column (`$primaryKey`, `id`).
  final String primaryKey;

  /// [primaryKey] with the table before it, as a query for one key names it.
  @internal
  late final String qualifiedKey = primaryKey.contains('.')
      ? primaryKey
      : '$table.$primaryKey';

  /// How primary keys are made: auto-increment, UUID or ULID.
  final KeyType keyType;

  /// Columns besides the key that get a UUID or a ULID when a model is
  /// created without one: `{'public_id': KeyType.uuid}` (`uniqueIds()` of
  /// Laravel's `HasUuids` and `HasUlids`). They are there before the
  /// `creating` event, and [Model.replicate] leaves them out of the copy.
  final Map<String, KeyType> uniqueIds;

  /// The typed id of this model (opt-in, `IdType.integer(UserId.new)`):
  /// route model binding parses the parameter with it and answers 404 when
  /// it throws. `null` keeps the untyped behaviour.
  final IdType<Object>? idType;

  /// [raw] as this model's id: [idType]'s parser when there is one,
  /// otherwise [raw] itself. Throws a [FormatException] for an invalid id.
  Object parseId(String raw) => idType?.parse(raw) ?? raw;

  /// The primary key of [model] through [idType] (the raw key without one).
  Object? idOf(Model model) {
    final key = model.key;
    final type = idType;
    return key == null || type == null ? key : type.fromRow(key);
  }

  /// The connection name (`$connection`); the default one when null.
  final String? connection;

  /// Mass assignable attributes (`$fillable`).
  final List<String> fillable;

  /// Attributes refused by mass assignment (`$guarded`).
  final List<String> guarded;

  /// The generated columns, which the database computes
  /// (`virtualAs`/`storedAs`) and refuses a value for. A model still reads
  /// them. Names compare in any letter case, as the database compares
  /// column names. These paths know them:
  ///
  /// - `save()` (and what saves through it: `create()`, `update()`,
  ///   `touch()`, `firstOrCreate()`, `saveQuietly()`, ...) leaves them out
  ///   of the insert and the update, and drops a value set on the model
  ///   for one (with `setAttr()`, `forceFill()` or by an observer): the
  ///   model keeps the value it read from the row, or none after an
  ///   insert; `refresh()` reads them.
  /// - Mass assignment (`fill()` and what fills through it) ignores them,
  ///   whatever [fillable] and [guarded] say.
  /// - `isDirty()`, `getDirty()`, `getChanges()` and `wasChanged()` never
  ///   name them; `replicate()` leaves them out.
  /// - The model's `increment()` and `decrement()`, as the column or in
  ///   `extra`, and the bulk `update()`, `increment()` and `decrement()` of
  ///   a model query throw an [ArgumentError] before anything is written,
  ///   however the column is written: trimmed, with a JSON path
  ///   (`meta->x`), with the model's table or schema
  ///   (`people.full_name`), in any letter case.
  ///
  /// `setAttr()` and `forceFill()` still set them on the model, and the
  /// query builder (`DB.table()`, `query().builder`) does not know them.
  /// `model:sync` writes the list of a table as `generatedColumns`:
  /// `generated: User.generatedColumns`.
  final List<String> generated;

  /// Attribute casts (`$casts`), by attribute name.
  final Map<String, Cast> casts;

  /// Attributes left out of `toJson` (`$hidden`).
  final List<String> hidden;

  /// When not empty, the only attributes `toJson` writes (`$visible`).
  final List<String> visible;

  /// Accessors added to `toJson` (`$appends`).
  final List<String> appends;

  /// Whether `created_at` and `updated_at` are maintained (`$timestamps`).
  final bool timestamps;

  /// The PHP `date()` format the model writes its dates in (Laravel's
  /// `$dateFormat`), or null for `Y-m-d H:i:s`: `'Y-m-d H:i:s.v'` keeps
  /// milliseconds, `'Y-m-d H:i:s.u'` microseconds, for a column made with
  /// `precision: 3` or `6`. It applies to the attributes cast with
  /// [Cast.dateTime], [Cast.dateTimeFormat] and [Cast.dateTimeIn] (on the
  /// wall clock of their zone), and to the timestamps the model and its
  /// queries write ([createdAt], [updatedAt], [deletedAt]), always in UTC
  /// but for a zoned cast. Reads take any fraction already.
  final String? dateFormat;

  /// The created at column (`CREATED_AT`).
  final String createdAt;

  /// The updated at column (`UPDATED_AT`).
  final String updatedAt;

  /// Whether deleting sets [deletedAt] instead (`SoftDeletes`).
  final bool softDeletes;

  /// The soft delete column (`DELETED_AT`).
  final String deletedAt;

  /// Local scopes (wrapped to `Model`-typed functions).
  final Map<String, ScopeFn<Model>> scopes;

  /// Global scopes (wrapped to `Model`-typed functions).
  final List<GlobalScopeFn<Model>> globalScopes;

  /// Global scopes a query can take off one at a time, with
  /// `withoutGlobalScope('active')`.
  final Map<String, GlobalScopeFn<Model>> namedGlobalScopes;

  /// Checks run before each bulk write of a [ModelQuery] (`update`,
  /// `increment`, `decrement`, `delete`, `forceDelete`, `restore`), in
  /// order; one that throws stops the write, and nothing is written.
  ///
  /// A global scope limits the rows a bulk write touches, not what it
  /// writes, and a bulk write fires no model events, so an observer does
  /// not see it either (as in Laravel). A guard closes that gap, for a
  /// column such as a tenant's that no query may change:
  ///
  /// ```dart
  /// bulkWriteGuards: [
  ///   (write) {
  ///     if (write.writes('tenant_id')) {
  ///       throw StateError('tenant_id cannot be changed in bulk');
  ///     }
  ///   },
  /// ],
  /// ```
  ///
  /// `withoutGlobalScopes()` does not turn the guards off. Writes of a
  /// model instance (`save`, `update`, `increment`) are for observers, and
  /// `DB.table(...)` is not a model query: neither runs the guards.
  final List<BulkWriteGuard<Model>> bulkWriteGuards;

  /// Accessors (wrapped to `Model`-typed functions).
  final Map<String, AccessorFn<Model>> accessors;

  /// Mutators (wrapped to `Model`-typed functions).
  final Map<String, MutatorFn<Model>> mutators;

  /// Observers called on the model's lifecycle events.
  final List<ModelObserver<T>> observers;

  /// Models per page of `paginate` (`$perPage`, 15).
  final int perPage;

  /// Relations whose parent `updated_at` is touched when this model saves.
  final List<String> touches;

  /// Relations eager loaded on every query (`$with`). Name one way of a
  /// pair that leads back (`children`, not `parent` as well): several such
  /// relations are each followed inside the others, and the number of
  /// queries grows many times over with the rows.
  final List<String> withRelations;

  /// `public static $snakeAttributes` on one model: overrides
  /// [Model.snakeAttributes] when set.
  final bool? snakeAttributes;

  final Map<String, RelationFactory> _relationFactories;
  final Map<String, Relation<Model>> _relationCache = {};

  /// Names of the declared relations.
  Iterable<String> get relationNames => _relationFactories.keys;

  /// The relation named [name], or `null`.
  Relation<Model>? relation(String name) {
    final cached = _relationCache[name];
    if (cached != null) {
      return cached;
    }
    final factory = _relationFactories[name];
    if (factory == null) {
      return null;
    }
    return _relationCache[name] = factory()
      ..name = name
      ..parentDefinition = this;
  }

  /// The relation named [name], or a [StateError].
  Relation<Model> requireRelation(String name) =>
      relation(name) ??
      (throw StateError('Model [$table] has no relation named [$name].'));

  /// Whether [key] may be mass assigned, as Laravel's
  /// `GuardsAttributes::isFillable` decides.
  ///
  /// With [fillable], only a key listed exactly. Otherwise nothing when
  /// [guarded] holds `*`; a key with a `.` or starting with `_` never; and
  /// with columns in [guarded], only a plain identifier
  /// (`^[A-Za-z_][A-Za-z0-9_]*$`) that is not one of them in any letter
  /// case. The query grammar trims and quotes keys, and the database
  /// matches column names without regard to case (SQLite, MySQL), so
  /// `'role '`, `'ROLE'`, `'users.role'` or `'meta->role'` would otherwise
  /// write the guarded column `role` or `meta`. Laravel refuses those as
  /// keys that are not columns of the table; without the table's columns
  /// at hand, Daravel refuses every key that is not a plain identifier.
  ///
  /// A [generated] column is never fillable.
  bool isFillable(String key) {
    if (isGenerated(key)) {
      return false;
    }
    if (fillable.contains(key)) {
      return true;
    }
    if (fillable.isNotEmpty || guarded.contains('*')) {
      return false;
    }
    if (key.contains('.') || key.startsWith('_')) {
      return false;
    }
    if (guarded.isEmpty) {
      return true;
    }
    if (!_plainIdentifier.hasMatch(key)) {
      return false;
    }
    final lower = key.toLowerCase();
    return !guarded.any((column) => column.toLowerCase() == lower);
  }

  /// Whether [key] names one of the [generated] columns as the grammar
  /// reads it: trimmed, without a JSON path (`meta->x`), and with or
  /// without the model's table and schema (`people.full_name`,
  /// `app.people.full_name`), in any letter case. Another table's prefix
  /// (`others.full_name`) names another column, as in `Model.increment`'s
  /// check of the primary key.
  bool isGenerated(String key) {
    return _named(generated, key) != null;
  }

  /// The column cast with [Cast.encrypted] or [Cast.encryptedJson] that
  /// [key] names, by the rules of [isGenerated], or null. In a query where the
  /// table goes by an [alias], that names the table too.
  @internal
  String? encryptedColumn(String key, {String? alias}) =>
      casts[key] is EncryptedCast ? key : _named(_encrypted, key, alias);

  /// Whether [encryptedColumn] can name a column for a key that has no such
  /// cast itself. Most models have none, and each write of an attribute asks.
  @internal
  bool get hasEncrypted => _encrypted.isNotEmpty;

  late final List<String> _encrypted = [
    for (final MapEntry(:key, :value) in casts.entries)
      if (value is EncryptedCast) key,
  ];

  /// The one of [columns] that [key] names, as [isGenerated] describes, in a
  /// query that calls the table [alias].
  String? _named(List<String> columns, String key, [String? alias]) {
    if (columns.isEmpty) {
      return null;
    }
    String? listed(String name) {
      final lower = name.toLowerCase();
      for (final column in columns) {
        if (column.toLowerCase() == lower) {
          return column;
        }
      }
      return null;
    }

    if (_plainIdentifier.hasMatch(key)) {
      return listed(key);
    }
    final parts = columnNameParts(key);
    final column = listed(parts.last);
    if (column == null) {
      return null;
    }
    final names = [
      for (final part in table.split('.')) part.trim().toLowerCase(),
    ];
    final prefix = [
      for (final part in parts.sublist(0, parts.length - 1)) part.toLowerCase(),
    ];
    if (alias != null && prefix.join('.') == alias.trim().toLowerCase()) {
      return column;
    }
    // The table's names and the prefix's agree from the right: `people`,
    // `app.people` and `people` with the table `app.people`.
    for (var i = 1; i <= prefix.length && i <= names.length; i++) {
      if (prefix[prefix.length - i] != names[names.length - i]) {
        return null;
      }
    }
    return column;
  }

  static final RegExp _plainIdentifier = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

  /// Whether nothing is fillable (default: `guarded = ['*']`).
  bool get totallyGuarded => fillable.isEmpty && guarded.contains('*');

  /// Builds a model from a database row.
  T hydrate(Map<String, Object?> row, {DatabaseManager? db}) {
    final model = factory();
    model.hydrateFrom(row, db: db);
    return model;
  }

  /// The models of the [rows] of one result.
  @internal
  List<T> hydrateAll(List<Map<String, Object?>> rows, {DatabaseManager? db}) =>
      Model.hydrateAll(this, rows, db);

  /// Builds a new, unsaved model with [attributes] mass assigned.
  T newInstance([
    Map<String, Object?> attributes = const {},
    DatabaseManager? db,
  ]) {
    final model = factory()..attachDatabase(db);
    if (attributes.isNotEmpty) {
      model.fill(attributes);
    }
    return model;
  }

  /// A fresh query for this model.
  ModelQuery<T> query({DatabaseManager? db}) => ModelQuery<T>(this, db: db);

  /// Eager loads [relations] (list or map with constraints) on [models].
  Future<void> eagerLoad(
    List<Model> models,
    Object relations, {
    DatabaseManager? db,
  }) => ModelQuery<T>(
    this,
    db: db,
  ).loadRelationsOn(models, ModelQuery.parseWith(relations));
}
