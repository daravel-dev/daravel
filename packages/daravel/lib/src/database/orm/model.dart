import 'dart:async';
import 'dart:collection' show UnmodifiableMapBase;
import 'dart:convert' show jsonDecode;
import 'dart:math' as math;
import 'dart:typed_data';

import '../../foundation/clock.dart';

import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import '../../foundation/container.dart';
import '../../http/http_exceptions.dart';
import '../../http/json_cells.dart';
import '../../http/json_utf8_writer.dart';
import '../../http/request.dart';
import '../../http/response.dart';
import '../column_rows.dart';
import '../database_manager.dart';
import '../postgres/pg_value_text.dart';
import '../query/query_ast.dart';
import '../query/query_builder.dart' show QueryBuilder;
import '../query_executor.dart';
import '../result_buffer.dart';
import 'casts.dart';
import 'decimal_text.dart';
import 'discarded_attributes.dart';
import 'encrypted_columns.dart';
import 'generated_columns.dart';
import 'keys.dart';
import 'model_collection.dart';
import 'column_names.dart';
import 'model_definition.dart';
import 'model_query.dart';
import 'observer.dart';
import 'query_row.dart';
import 'relation_map.dart';
import 'relations.dart';

part 'model_json.dart';

/// Thrown when mass assigning a guarded attribute while
/// [Model.preventSilentlyDiscardingAttributes] is enabled.
final class MassAssignmentException implements Exception {
  /// Thrown when [attribute] is not fillable on [table] while the model
  /// refuses unknown attributes (`preventSilentlyDiscardingAttributes`).
  const MassAssignmentException(this.attribute, this.table);

  /// The attribute that is not fillable.
  final String attribute;

  /// The model's table.
  final String table;
  @override
  String toString() =>
      'MassAssignmentException: [$attribute] is not fillable on [$table]. '
      'Add it to fillable or use forceFill().';
}

/// Thrown when something needs an attribute that was not read from the
/// database: a write, a delete or a refresh of a model that was read without
/// its key, which cannot tell its row (Laravel's
/// `MissingAttributeException`).
final class MissingAttributeException implements Exception {
  /// Thrown when [attribute] was not read for a model of [table].
  const MissingAttributeException(this.attribute, this.table);

  /// The attribute that was not read.
  final String attribute;

  /// The model's table.
  final String table;

  @override
  String toString() =>
      'MissingAttributeException: [$attribute] was not retrieved for this '
      'model of [$table], so it cannot tell which row it is. Add '
      "'$attribute' to the select it is read with.";
}

/// Thrown by `findOrFail()` and friends.
final class ModelNotFoundException extends HttpException {
  /// Laravel's message: `No query results for model [App\Models\User] 1`
  /// (ids comma separated), or `... [App\Models\User].` without ids.
  ModelNotFoundException(this.model, [this.ids = const <Object?>[]])
    : super(
        404,
        'No query results for model [$model]'
        '${ids.isEmpty ? '.' : ' ${ids.join(', ')}'}',
      );

  /// The model's [ModelDefinition.morphClass].
  final String model;

  /// The ids that were looked up (empty for `firstOrFail()`/`sole()`).
  final List<Object?> ids;
}

/// Stands for a [DatabaseManager] in the models loaded through it.
///
/// A model crosses isolates (the `process` cache store of a server with
/// several isolates copies it to the coordinator), and a manager cannot: it
/// reaches sockets, timers and native handles. So a model holds this object
/// and the manager hangs off an [Expando], which stays behind: a copy in
/// another isolate knows no manager, and uses its container's.
final class _ManagerRef {
  static final Expando<_ManagerRef> _refs = Expando<_ManagerRef>();
  static final Expando<DatabaseManager> _managers = Expando<DatabaseManager>();

  /// The one that stands for [manager].
  static _ManagerRef of(DatabaseManager manager) {
    final known = _refs[manager];
    if (known != null) {
      return known;
    }
    final ref = _refs[manager] = _ManagerRef();
    _managers[ref] = manager;
    return ref;
  }

  DatabaseManager? get manager => _managers[this];
}

/// Models from one query, which load their relations together. It hangs off
/// an [Expando], so a model outside a group costs nothing, and the group goes
/// when its models do.
final class _ModelBatch {
  _ModelBatch(this.models);

  final List<Model> models;

  /// Loads in progress, so `Future.wait` over the group runs one query.
  final Map<String, _GroupLoad> _inFlight = <String, _GroupLoad>{};

  /// Models a sibling's load served before they asked. The first `load` of
  /// one of them reads nothing; the next is a refresh, as `load` always is.
  final Map<String, Set<Model>> _preloaded = <String, Set<Model>>{};

  /// Whether a sibling's load brought [name] to [model], which still has it:
  /// a refresh drops what was loaded.
  bool takePreloaded(Model model, String name) =>
      (_preloaded[name]?.remove(model) ?? false) && model.relationLoaded(name);

  Future<void> load(Model model, String name) {
    if (takePreloaded(model, name)) {
      return Future<void>.value();
    }
    final running = _inFlight[name];
    if (running != null && running.waiting.contains(model)) {
      running.callers.add(model);
      return running.future;
    }
    if (running != null || model.relationLoaded(name)) {
      return model.modelDefinition.eagerLoad([model], name, db: model._db);
    }
    final group = _GroupLoad({
      for (final other in models)
        if (!other.relationLoaded(name)) other,
    }, model);
    _inFlight[name] = group;
    return group.future = _run(model, name, group).whenComplete(() {
      // A block: returning the removed future would make it wait for itself.
      _inFlight.remove(name);
    });
  }

  Future<void> _run(Model model, String name, _GroupLoad group) async {
    final waiting = group.waiting.toList();
    final definition = model.modelDefinition;
    await definition.eagerLoad(waiting, name, db: model._db);
    _preloaded
        .putIfAbsent(name, Set<Model>.identity)
        .addAll(group.waiting.difference(group.callers));
    Model.groupForAutoloading(
      definition.requireRelation(name).loadedModels(waiting),
    );
  }
}

/// One query for a group: who it covers, and who asked for it.
final class _GroupLoad {
  _GroupLoad(Set<Model> waiting, Model first)
    : waiting = Set<Model>.identity()..addAll(waiting),
      callers = Set<Model>.identity()..add(first);

  final Set<Model> waiting;
  final Set<Model> callers;
  late final Future<void> future;
}

/// Whether [value] is an object an application can edit in place: JSON or an
/// array the driver decoded, or bytes. Text and numbers are told first: they
/// are most values, and the cheaper test.
bool _isMutable(Object? value) =>
    value is! String && value is! num && (value is List || value is Map);

/// [value], or its copy when it can be edited in place, at any depth. A
/// map becomes one of string keys as `jsonDecode` gives, or of any keys:
/// nothing copies a map with its type. A list keeps its type (bytes stay a
/// [Uint8List]), or becomes a `List<Object?>` when it cannot hold the copy
/// of an element, as a `List<Map<String, int>>` cannot.
Object? _copied(Object? value) {
  switch (value) {
    case final List<Object?> list:
      var copy = list.sublist(0);
      if (list is! TypedData) {
        for (var i = 0; i < copy.length; i++) {
          if (_isMutable(copy[i])) {
            final element = _copied(copy[i]);
            // Nothing tells what a list can hold but storing it.
            try {
              copy[i] = element;
            } on TypeError {
              copy = List<Object?>.of(copy);
              copy[i] = element;
            }
          }
        }
      }
      return copy;
    case final Map<Object?, Object?> map:
      final copy = map is Map<String, Object?>
          ? Map<String, dynamic>.of(map)
          : Map<Object?, Object?>.of(map);
      // Keys stay as they are, so the entries can be walked meanwhile.
      for (final MapEntry(:key, :value) in copy.entries) {
        if (_isMutable(value)) {
          copy[key] = _copied(value);
        }
      }
      return copy;
    default:
      return value;
  }
}

/// [value] of an attribute for a caller: a copy when it is the very object
/// the model's original holds ([original]). An edit in place would change
/// both, and setting the value back would be no change: it would never
/// reach the row (#851).
Object? _lent(Object? value, Object? original) =>
    _isMutable(value) && identical(value, original) ? _copied(value) : value;

/// Whether [copy], from [_copied], equals [value] and has its types, at
/// any depth: whether code that reads [value] by its type can be given it.
bool _isTwin(Object? value, Object? copy) {
  if (!_isMutable(value)) {
    return value == copy;
  }
  if (value.runtimeType != copy.runtimeType) {
    return false;
  }
  if (value is List && copy is List) {
    if (value.length != copy.length) {
      return false;
    }
    for (var i = 0; i < value.length; i++) {
      if (!_isTwin(value[i], copy[i])) {
        return false;
      }
    }
    return true;
  }
  return value is Map &&
      copy is Map &&
      value.length == copy.length &&
      value.entries.every(
        (entry) =>
            copy.containsKey(entry.key) &&
            _isTwin(entry.value, copy[entry.key]),
      );
}

/// Attributes for a caller, read-only: each value as [_lent] gives it.
final class _LentAttributes extends UnmodifiableMapBase<String, Object?> {
  _LentAttributes(this._values, this._original);

  final Map<String, Object?> _values;
  final Map<String, Object?> _original;

  @override
  Object? operator [](Object? key) {
    final value = _values[key];
    return _isMutable(value) ? _lent(value, _original[key]) : value;
  }

  @override
  Iterable<String> get keys => _values.keys;

  @override
  void forEach(void Function(String key, Object? value) action) =>
      _values.forEach(
        (key, value) => action(
          key,
          _isMutable(value) ? _lent(value, _original[key]) : value,
        ),
      );

  @override
  Iterable<MapEntry<String, Object?>> get entries => _values.entries.map(
    (entry) => _isMutable(entry.value)
        ? MapEntry(entry.key, _lent(entry.value, _original[entry.key]))
        : entry,
  );

  @override
  int get length => _values.length;

  @override
  bool containsKey(Object? key) => _values.containsKey(key);
}

/// The methods of a [Model] an application overrides and the framework calls
/// for every model of a list. They stand in a class of their own so [Model]
/// can compare its `super.toJson` with the `toJson` a call reaches, and do
/// the work of many models at once where nobody overrides it
/// ([_ModelClass]).
abstract base class _ModelHooks implements JsonSerializable, Responsable {
  /// Replaces every attribute from a database row. Called by the query.
  /// Of a [row] you give it yourself, a list or map in it (JSON, bytes) is
  /// copied, so a later change of yours is not one of the model.
  void hydrateFrom(Map<String, Object?> row, {DatabaseManager? db}) =>
      (this as Model)._hydrateFrom(row, db);

  /// Typed attribute read with casts and accessors applied. [toJson] does
  /// not call an override of it for a [Cast.dateTime] or [Cast.date] column
  /// whose value the driver gave as SQL date text (`Y-m-d`, optionally with
  /// ` H:i:s` or `TH:i:s` and up to six fraction digits, each field in
  /// range, as MySQL and MariaDB always give it and SQLite when stored so),
  /// as Laravel's `attributesToArray` does not call `getAttribute`: an
  /// accessor is the hook for that.
  ///
  /// The timestamps ([ModelDefinition.createdAt], `updatedAt`, and
  /// `deletedAt` with soft deletes) without a cast are read as a [DateTime]
  /// when [R] is one, also from the text SQLite and MySQL give; any other
  /// [R] gets what the model holds.
  R getAttr<R>(String key) => (this as Model)._read<R>(key);

  /// Fires [event] (used by queries for `retrieved`).
  Future<bool> fireEvent(ModelEvent event) => (this as Model)._fireEvent(event);

  /// JSON representation: visible attributes, appends and loaded relations
  /// (relation names snake_cased as given), in the order Laravel 8 to 13
  /// write them (`HasAttributes::attributesToArray`): an append that names
  /// an existing attribute replaces it in place, and a
  /// [Cast.dateTimeFormat] attribute is written in its format, in UTC.
  ///
  /// A model that its own loaded relations lead back to (`post.author`,
  /// `author.posts`) is written there with its attributes and appends, and
  /// without its relations, as Laravel does.
  @override
  Map<String, Object?> toJson() => (this as Model)._toJson();
}

/// Base for Hybrid Active Record models (ADR-006): an attribute bag with
/// typed accessors written by the developer (or `dartisan make:model`),
/// dirty tracking, casts, timestamps, soft deletes, relations and events.
///
/// ```dart
/// final class User extends Model {
///   static final modelDefinition = ModelDefinition<User>(table: 'users', factory: User.new, ...);
///   @override
///   ModelDefinition<User> get modelDefinition => User.modelDefinition;
///   static ModelQuery<User> query() => modelDefinition.query();
///   int get id => getAttr('id');
///   String get name => getAttr('name');
///   set name(String value) => setAttr('name', value);
/// }
/// ```
abstract base class Model extends _ModelHooks {
  /// An empty model; `ModelDefinition.factory` creates models through it.
  Model();

  /// Laravel's `Model::preventSilentlyDiscardingAttributes()`: when true,
  /// mass assigning an attribute that is not fillable throws a
  /// [MassAssignmentException] instead of dropping it. When false, it is
  /// dropped; in debug mode and with `APP_ENV=testing` a warning in the log
  /// names it, once per model and attribute.
  static bool preventSilentlyDiscardingAttributes = false;

  /// Laravel's `Model::automaticallyEagerLoadRelationships()`: `load('author')`
  /// on one model of a query's results loads it for all of them, in one
  /// query, so a loop over `await post.load('author')` is no N+1. The models
  /// a load brings in form a group of their own, so this reaches down too.
  ///
  /// In a group, `load` of a relation already there does not read it again.
  /// [ModelQuery.withRelationshipAutoloading] turns it on for one query.
  static bool automaticallyEagerLoad = false;

  static final Expando<_ModelBatch> _batches = Expando<_ModelBatch>('batch');

  /// Makes [models] load their relations together.
  static void groupForAutoloading(Iterable<Model> models) {
    // By definition: a MorphTo brings posts and videos, and a batch loads
    // through one definition. By identity: parents can share a child.
    final seen = Set<Model>.identity();
    final byDefinition = <ModelDefinition<Model>, List<Model>>{};
    for (final model in models) {
      if (seen.add(model)) {
        byDefinition.putIfAbsent(model.modelDefinition, () => []).add(model);
      }
    }
    for (final group in byDefinition.values) {
      if (group.length < 2) {
        continue;
      }
      final batch = _ModelBatch(group);
      for (final model in group) {
        _batches[model] = batch;
      }
    }
  }

  /// [relations] as relation names a batch can share, or null: nesting and
  /// `:columns` are what this model asked for, not what its siblings want.
  static List<String>? _plainNames(Object relations) {
    final names = switch (relations) {
      final String one => [one],
      final List<Object?> many => many,
      _ => null,
    };
    if (names == null) {
      return null;
    }
    final plain = <String>[];
    for (final name in names) {
      if (name is! String || name.contains('.') || name.contains(':')) {
        return null;
      }
      plain.add(name.trim());
    }
    return plain;
  }

  /// When true, accessing a relation that was not eager loaded throws
  /// instead of querying lazily (catches N+1 problems in tests).
  static bool preventLazyLoading = false;

  /// Laravel's `Model::$snakeAttributes`: `toJson` writes the relation
  /// `tipeUjian` as `tipe_ujian`. Set it to `false` at boot to keep the names
  /// as declared, or per model with [ModelDefinition.snakeAttributes].
  static bool snakeAttributes = true;

  /// Static metadata; override as `ModelDefinition<User> get modelDefinition`.
  ModelDefinition<Model> get modelDefinition;

  // A new instance starts with the definition's defaults (`$attributes`),
  // read on first use; [hydrateFrom] replaces both from the row.
  //
  // Copy on write, like a PHP array: [attributes] and [original] are
  // read-only views, and `_original` may be the very map `_attributes` is
  // ([hydrateFrom], [syncOriginal]). `_original` is only ever replaced,
  // never changed in place, and every change of `_attributes` goes through
  // [_writableAttributes], which copies a shared map first. So a map handed
  // out never changes, without a copy per read (#750).
  late Map<String, Object?> _attributes = Map<String, Object?>.of(
    modelDefinition.attributes,
  );
  late Map<String, Object?> _original = modelDefinition.attributes.isEmpty
      ? const {}
      : Map<String, Object?>.of(modelDefinition.attributes);
  bool get _attributesShared => _flags & _hasSharedAttributes != 0;
  set _attributesShared(bool isSo) => _flag(_hasSharedAttributes, isSo);
  // The same for [relations]: [_writableRelations] copies a shared map.
  // Most models have none: these share an empty one, which nobody changes.
  RelationMap _relations = _noRelations;
  bool get _relationsShared => _flags & _hasSharedRelations != 0;
  set _relationsShared(bool isSo) => _flag(_hasSharedRelations, isSo);
  static final RelationMap _noRelations = RelationMap();

  // Whether the model holds a row that was read, rather than one the
  // application made and set [exists] on.
  bool get _wasRead => _flags & _isRow != 0;
  set _wasRead(bool isSo) => _flag(_isRow, isSo);

  // The three above in one field, as a page holds many models. A bit each.
  int _flags = _hasSharedRelations;
  static const int _hasSharedAttributes = 1,
      _hasSharedRelations = 2,
      _isRow = 4;

  @pragma('vm:prefer-inline')
  void _flag(int bit, bool isSo) =>
      _flags = isSo ? _flags | bit : _flags & ~bit;

  Map<String, Object?> get _row => _written ?? _original;

  // Null until the first write: a page of rows is read far more often than
  // one of them is saved, and each field here is one in every model.
  _Writes? _writes;
  _Writes get _forWrites => _writes ??= _Writes();

  Map<String, Object?>? get _written => _writes?.written;
  set _written(Map<String, Object?>? row) =>
      row == null ? _writes?.written = null : _forWrites.written = row;

  Set<String> get _unsure => _writes?.unsure ?? const {};
  set _unsure(Set<String> columns) =>
      columns.isEmpty ? _writes?.unsure = columns : _forWrites.unsure = columns;

  Set<Object?>? get _unsureKeys => _writes?.unsureKeys;
  set _unsureKeys(Set<Object?>? keys) =>
      keys == null ? _writes?.unsureKeys = null : _forWrites.unsureKeys = keys;

  Set<Object?> get _keysWritten => _writes?.keysWritten ?? const {};
  set _keysWritten(Set<Object?> keys) => _forWrites.keysWritten = keys;

  int get _writing => _writes?.writing ?? 0;
  set _writing(int count) => _forWrites.writing = count;

  Set<String> get _columnsWritten => _writes?.columnsWritten ?? const {};
  set _columnsWritten(Set<String> columns) =>
      _forWrites.columnsWritten = columns;

  _PendingInsert? get _inserting => _writes?.inserting;
  set _inserting(_PendingInsert? insert) => _forWrites.inserting = insert;

  bool get _forceDeleting => _writes?.isForceDeleting ?? false;
  set _forceDeleting(bool isSo) => _forWrites.isForceDeleting = isSo;

  bool get _restoring => _writes?.isRestoring ?? false;
  set _restoring(bool isSo) =>
      isSo ? _forWrites.isRestoring = true : _writes?.isRestoring = false;

  // Made when an instance is given names of its own: most never are.
  _OwnNames? _names;

  Set<String>? get _hiddenExtra => _names?.hidden;
  set _hiddenExtra(Set<String>? names) =>
      (_names ??= _OwnNames()).hidden = names;

  Set<String>? get _visibleExtra => _names?.visible;
  set _visibleExtra(Set<String>? names) =>
      (_names ??= _OwnNames()).visible = names;

  Set<String>? get _appendsExtra => _names?.appends;
  set _appendsExtra(Set<String>? names) =>
      (_names ??= _OwnNames()).appends = names;

  _ManagerRef? _managerRef;

  // Where a response being written has the model already ([_JsonPlans]).
  int _jsonPlace = 0;

  /// The manager the model was loaded through, if this isolate has it.
  DatabaseManager? get _db => _managerRef?.manager;
  set _db(DatabaseManager? db) =>
      _managerRef = db == null ? null : _ManagerRef.of(db);

  // An [Expando], as [_ManagerRef]'s: a copy that another isolate reads was
  // not made for the [withoutEvents] it was sent from.
  // How many of them run: two at once end in any order.
  static final Expando<int> _eventsOff = Expando<int>();
  bool get _eventsEnabled => _eventsOff[this] == null;

  /// Whether the model is persisted.
  bool exists = false;

  /// Whether the model was inserted during the current request/operation.
  bool wasRecentlyCreated = false;

  /// Pivot columns when loaded through a `BelongsToMany` relation.
  Map<String, Object?>? pivot;

  // ---------------------------------------------------------------------------
  // Attributes
  // ---------------------------------------------------------------------------

  /// Raw stored attributes (after `set` casts), read-only. The map does not
  /// change after it is returned: a later write goes to a copy. A list or
  /// map in it (JSON and arrays on PostgreSQL, bytes) is a copy too: set it
  /// back to change the attribute.
  Map<String, Object?> get attributes {
    _attributesShared = true;
    return _LentAttributes(_attributes, _original);
  }

  /// The value of [column] in the [attributes] of [model], for a relation that
  /// matches many by their keys: without the view, whose copies of what can be
  /// changed it has no use for. Nobody may change the value.
  @internal
  static Object? held(Model model, String column) => model._attributes[column];

  /// Attributes as last synced with the database, read-only. The map does
  /// not change after it is returned.
  Map<String, Object?> get original => _LentAttributes(_original, _original);

  /// Loaded relations by name, read-only. The map does not change after it
  /// is returned: a later [setRelation] goes to a copy.
  Map<String, Object?> get relations {
    _relationsShared = true;
    return UnmodifiableMapView<String, Object?>(_relations);
  }

  /// `_attributes`, copied first when a view or `_original` shares it.
  Map<String, Object?> get _writableAttributes {
    if (_attributesShared) {
      _attributes = Map<String, Object?>.of(_attributes);
      _attributesShared = false;
    }
    return _attributes;
  }

  /// `_relations`, copied first when a view shares it.
  RelationMap get _writableRelations {
    if (_relationsShared) {
      _relations = RelationMap.of(_relations);
      _relationsShared = false;
    }
    return _relations;
  }

  /// Primary key value.
  Object? get key => _attributes[modelDefinition.primaryKey];

  /// The model's table.
  String get table => modelDefinition.table;

  /// The database manager this model was loaded through (or the container's).
  DatabaseManager get database =>
      _db ?? Container.current.make<DatabaseManager>();

  /// Attaches a database manager (used by queries and tests).
  void attachDatabase(DatabaseManager? db) => _db = db;

  void _hydrateFrom(Map<String, Object?> row, DatabaseManager? db) {
    if (row is RowMap) {
      if (row.columns case final columns? when !columns.hasPivot) {
        // Cells nobody writes to: no copy, only a view of its own.
        return _takeRow(row.view(), _refOf(db));
      }
    }
    // One copy of the row, which `_original` shares until the first write.
    final attributes = Map<String, Object?>.of(row);
    if (!makingModelsOfQueryRows) {
      attributes.updateAll(
        (_, value) => _isMutable(value) ? _copied(value) : value,
      );
    }
    Map<String, Object?>? pivotColumns;
    for (final key in row.keys) {
      if (key.startsWith('pivot_')) {
        (pivotColumns ??= <String, Object?>{})[key.substring(6)] = attributes
            .remove(key);
      }
    }
    _attributes = attributes;
    _original = attributes;
    _attributesShared = true;
    _written = null;
    _unsure = const {};
    _unsureKeys = null;
    exists = true;
    _wasRead = true;
    _db = db;
    if (pivotColumns != null) {
      pivot = pivotColumns;
    }
  }

  /// The models of [definition] for the [rows] of one result.
  @internal
  static List<T> hydrateAll<T extends Model>(
    ModelDefinition<T> definition,
    List<Map<String, Object?>> rows,
    DatabaseManager? db,
  ) {
    if (rows is ResultBuffer && !rows.columns.hasPivot) {
      final manager = _refOf(db);
      // As long as it gets at once.
      return List<T>.generate(
        rows.length,
        (i) => _hydrated(definition.factory(), RowMap.at(rows, i), manager, db),
      );
    }
    if (rows is! ColumnRows || rows.columns.hasPivot) {
      return [for (final row in rows) definition.hydrate(row, db: db)];
    }
    final columns = rows.columns;
    final manager = _refOf(db);
    return [
      for (final cells in rows.rows)
        _hydrated(definition.factory(), RowMap(columns, cells), manager, db),
    ];
  }

  static T _hydrated<T extends Model>(
    T model,
    RowMap row,
    _ManagerRef? manager,
    DatabaseManager? db,
  ) {
    if (_ModelClass.of(model).hydrates) {
      model._takeRow(row, manager);
    } else {
      model.hydrateFrom(row, db: db);
    }
    return model;
  }

  static _ManagerRef? _refOf(DatabaseManager? db) =>
      db == null ? null : _ManagerRef.of(db);

  /// Makes [row], which nobody writes to, the attributes and the original.
  void _takeRow(RowMap row, _ManagerRef? manager) {
    _attributes = row;
    _original = row;
    _attributesShared = true;
    _written = null;
    _unsure = const {};
    _unsureKeys = null;
    exists = true;
    _wasRead = true;
    _managerRef = manager;
  }

  R _read<R>(String key) {
    final definition = modelDefinition;
    if (definition.accessors.isNotEmpty) {
      final accessor = definition.accessors[key];
      if (accessor != null) {
        return accessor(this) as R;
      }
    }
    var raw = _attributes[key];
    final cast = definition.casts[key];
    // A vector cast builds a list of its own.
    if (_isMutable(raw) && cast is! VectorCast) {
      final lent = _lent(raw, _original[key]);
      // No copy has the type of a `Map<String, int>`, which a default of
      // the definition or a row given to [hydrateFrom] can hold (no driver
      // gives one). Code that reads it by that type, a custom cast too,
      // gets the object itself, as [_original] holds it: an edit in place
      // that is set back is no change then.
      final fits = cast == null || cast is JsonCast
          ? lent is R
          // The copy of bytes always fits; a view of them has a type of its
          // own.
          : raw is TypedData || lent.runtimeType == raw.runtimeType;
      raw = fits ? lent : raw;
    }
    final value = cast == null ? raw : cast.get(raw);
    // The text SQLite and MySQL give for a timestamp the model writes, for
    // a caller that asks for a date, as Laravel's getDates gives one. The
    // model holds a DateTime until the row is read again.
    if (value is String && value is! R && cast == null && _isTimestamp(key)) {
      return (castDateTime(value) ?? value) as R;
    }
    // A bool just set is 0 or 1 once the row is read again (SQLite, MySQL).
    if (value is bool && value is! R && 0 is R) {
      return (value ? 1 : 0) as R;
    }
    // Laravel's getDates and `datetime` casts give a Carbon; only an uncast
    // column keeps the driver's text.
    return (value is DatabaseDateTime && (cast != null || _isTimestamp(key))
            ? value.plain
            : value)
        as R;
  }

  bool _isTimestamp(String key) => _isTimestampOf(modelDefinition, key);

  static bool _isTimestampOf(ModelDefinition<Model> definition, String key) {
    return (definition.timestamps &&
            (key == definition.createdAt || key == definition.updatedAt)) ||
        (definition.softDeletes && key == definition.deletedAt);
  }

  /// Attribute write with mutators and casts applied.
  ///
  /// A JSON path into an encrypted column (`prefs->pin`) is set in the
  /// value the model holds, which is encrypted again whole, as in Laravel.
  /// Over a text or a number that is an [ArgumentError], and on a model read
  /// without the column a [MissingAttributeException]: the rest of the
  /// value would be lost.
  void setAttr(String key, Object? value) {
    final mutator = modelDefinition.mutators[key];
    final mutated = mutator == null ? value : mutator(this, value);
    final cast = modelDefinition.casts[key];
    final dateFormat = modelDefinition.dateFormat;
    // The value first: a cast that reads [attributes] gets a map this
    // write then leaves alone.
    final stored = switch (cast) {
      null => mutated,
      final VectorCast vector => vector.setFor(
        mutated,
        database.dialectOf(modelDefinition.connection),
      ),
      _ when dateFormat != null => setWithDateFormat(cast, mutated, dateFormat),
      _ => cast.set(mutated),
    };
    final encrypted = cast is EncryptedCast || !modelDefinition.hasEncrypted
        ? null
        : modelDefinition.encryptedColumn(key);
    if (encrypted == null || encrypted == key) {
      _writableAttributes[key] = stored;
    } else if (key.indexOf('->') case final arrow when arrow >= 0) {
      _setInEncrypted(encrypted, key, key.substring(arrow + 2), stored);
    } else {
      setAttr(encrypted, stored);
    }
  }

  /// Sets [value] at [path] of what the encrypted [column] holds; [key] is
  /// the name the caller gave.
  void _setInEncrypted(String column, String key, String path, Object? value) {
    if (_wasRead && !_attributes.containsKey(column)) {
      throw MissingAttributeException(column, table);
    }
    final cast = modelDefinition.casts[column]! as EncryptedCast;
    final stored = cast.setPath(_attributes[column], path, value);
    if (stored == null) {
      // Without the value: it is a secret.
      throw ArgumentError(
        '[$key] of [$table]: the encrypted column [$column] holds no map or '
        'list to set a path in.',
      );
    }
    _writableAttributes[column] = stored;
  }

  /// The attribute [key], cast: `user['email']`.
  Object? operator [](String key) => getAttr<Object?>(key);

  /// Sets the attribute [key]: `user['email'] = 'a@b.c'`.
  void operator []=(String key, Object? value) => setAttr(key, value);

  /// Whether [key] has a value in the attribute bag.
  bool hasAttribute(String key) => _attributes.containsKey(key);

  /// Mass assigns [attributes] honouring `fillable`/`guarded`. The
  /// generated columns of `ModelDefinition.generated` are ignored, never
  /// refused, so the attributes of another model can be given whole.
  Model fill(Map<String, Object?> attributes) {
    List<String>? discarded;
    // Not by an iterator: each model that is created comes through here.
    attributes.forEach((key, value) {
      if (modelDefinition.isFillable(key)) {
        setAttr(key, value);
      } else if (modelDefinition.isGenerated(key)) {
        return;
      } else if (preventSilentlyDiscardingAttributes ||
          modelDefinition.totallyGuarded) {
        throw MassAssignmentException(key, table);
      } else {
        (discarded ??= <String>[]).add(key);
      }
    });
    if (discarded case final discarded?) {
      DiscardedAttributes.current?.report(
        runtimeType,
        discarded,
        fillable: modelDefinition.fillable.isNotEmpty,
      );
    }
    return this;
  }

  /// Mass assigns [attributes] ignoring `fillable`/`guarded`.
  Model forceFill(Map<String, Object?> attributes) {
    attributes.forEach(setAttr);
    return this;
  }

  /// Whether [key] (or any attribute) differs from the database, compared
  /// as Laravel's `originalIsEquivalent` compares (see [getDirty]). A
  /// generated column ([ModelDefinition.generated]) is never dirty: a save
  /// does not write it.
  bool isDirty([String? key]) {
    if (key != null) {
      // Laravel's array_key_exists($key, getDirty()).
      return _attributes.containsKey(key) &&
          !modelDefinition.isGenerated(key) &&
          !_isEquivalent(modelDefinition, key, _original);
    }
    if (identical(_attributes, _original)) {
      return false;
    }
    final definition = modelDefinition;
    return _attributes.keys.any((key) => _differs(definition, key, _original));
  }

  /// Whether [key] (or any attribute when null) is unchanged since the model
  /// was loaded or saved.
  bool isClean([String? key]) => !isDirty(key);

  /// Attributes that changed since the last sync, compared as Laravel's
  /// `originalIsEquivalent` compares a value with the one read:
  ///
  /// - a date cast as it writes the value, so `2026-01-02T03:04:05Z` read
  ///   and the same instant set are equal, within the second (within what
  ///   [ModelDefinition.dateFormat] writes when the model has one);
  /// - the timestamps, and `deleted_at` with soft deletes, without a cast
  ///   as instants, to the microsecond (or as `dateFormat` writes them);
  /// - a [Cast.json] value decoded, as PHP arrays: keys in the same order,
  ///   numbers of the same kind (`1.0` is not `1`);
  /// - a [Cast.decimal] value within 4 `PHP_FLOAT_EPSILON` of the other,
  ///   and below 1 within that part of it, so a small value still changes;
  /// - an integer, boolean, string, [Cast.decimalString] or vector cast's
  ///   value as the cast reads it (`1` and `true` for a boolean, `1.5` and
  ///   `"1.50"` at two places);
  /// - a [Cast.encrypted] or [Cast.encryptedJson] value decrypted; with
  ///   `APP_PREVIOUS_KEYS` one that was set is a change, so that a save
  ///   encrypts it with the key of now;
  /// - other values, those of [Cast.enumeration] and [Cast.custom] too, as
  ///   they are stored, or numbers by their text (`5` and `"5"` are equal,
  ///   `"05"` is not).
  ///
  /// A value none of these can read is a change.
  ///
  /// The generated columns ([ModelDefinition.generated]), which a save does
  /// not write, are left out.
  Map<String, Object?> getDirty() {
    // The very map read or last synced: nothing was written since.
    if (identical(_attributes, _original)) {
      return <String, Object?>{};
    }
    final definition = modelDefinition;
    return {
      for (final entry in _attributes.entries)
        if (_differs(definition, entry.key, _original))
          entry.key: _copied(entry.value),
    };
  }

  /// What a save has to write: the attributes that differ from the row, or
  /// that it may not hold ([_unsure]), with a copy of each list and map.
  Map<String, Object?> _changesToRow() => _changesAndRow().$1;

  /// [_changesToRow], and the attributes when the row will be they with the
  /// changes written, each value the very same; else null. The map is lent
  /// then: what is set while the save runs goes to another.
  (Map<String, Object?>, Map<String, Object?>?) _changesAndRow() {
    final row = _row;
    if (_unsure.isEmpty && identical(_attributes, row)) {
      return (const {}, null);
    }
    final definition = modelDefinition;
    final unsure = _unsure;
    final changes = <String, Object?>{};
    var known = 0;
    var isWhole = true;
    // Not by its entries, each of which would be an object.
    _attributes.forEach((key, value) {
      final before = row[key];
      final isKnown = before != null || row.containsKey(key);
      if (isKnown) {
        known++;
      }
      final isSame = isKnown && identical(value, before);
      if (unsure.contains(key) || (!isSame && _differs(definition, key, row))) {
        final copy = changes[key] = _copied(value);
        if (!identical(copy, value)) {
          isWhole = false;
        }
      } else if (!isSame) {
        isWhole = false;
      }
    });
    if (!isWhole || known != row.length) {
      return (changes, null);
    }
    _attributesShared = true;
    return (changes, _attributes);
  }

  /// [copies] of attributes for a statement: with the list or map the
  /// model holds where its copy lost a type, for a driver that goes by the
  /// types, as `package:postgres` does for an array of maps.
  Map<String, Object?> _forDriver(Map<String, Object?> copies) => _forWrite(
    copies.values.any(_isMutable)
        ? {
            for (final MapEntry(:key, :value) in copies.entries)
              key: _isMutable(value) && !_isTwin(_attributes[key], value)
                  ? _attributes[key]
                  : value,
          }
        : copies,
  );

  /// Whether [key], an attribute the model holds, differs from [state]
  /// ([_original] or [_row]); [definition] is the [modelDefinition], read
  /// once for all of them.
  bool _differs(
    ModelDefinition<Model> definition,
    String key,
    Map<String, Object?> state,
  ) => !_isEquivalent(definition, key, state) && !definition.isGenerated(key);

  /// Laravel's `originalIsEquivalent($key)` (12.x), for an attribute the
  /// model holds and its value in [state]. Where Laravel would take a
  /// change for none and lose it, this does not: dates and numbers nothing
  /// can read, and decimals near zero.
  bool _isEquivalent(
    ModelDefinition<Model> definition,
    String key,
    Map<String, Object?> state,
  ) {
    final attribute = _attributes[key];
    final original = state[key];
    if (original == null && !state.containsKey(key)) {
      return false;
    }
    // The deep equality asks for four kinds of collection first, and nearly
    // every column holds none.
    if (identical(attribute, original) ||
        switch (attribute) {
          String() || num() || bool() || DateTime() => attribute == original,
          _ => const DeepCollectionEquality().equals(attribute, original),
        }) {
      return true;
    }
    if (attribute == null || original == null) {
      return false;
    }
    final cast = definition.casts[key];
    try {
      // Numbers are compared as numbers below, not as epochs.
      if ((_isDateCast(cast) || (cast == null && _isTimestamp(key))) &&
          attribute is! num &&
          original is! num) {
        final storage = cast ?? Cast.dateTime;
        final (a, b) = (storage.get(attribute), storage.get(original));
        if (a is DateTime && b is DateTime) {
          final format = definition.dateFormat;
          if (cast == null && format == null) {
            return a.isAtSameMomentAs(b);
          }
          // Its text is that of a second: not made to tell two apart.
          if (cast is DateTimeCast && format == null) {
            final (x, y) = (a.microsecondsSinceEpoch, b.microsecondsSinceEpoch);
            if (x >= 0 && y >= 0) {
              return x ~/ Duration.microsecondsPerSecond ==
                  y ~/ Duration.microsecondsPerSecond;
            }
          }
          // fromDateTime(): both as the cast writes them.
          return format == null
              ? storage.set(a) == storage.set(b)
              : setWithDateFormat(storage, a, format) ==
                    setWithDateFormat(storage, b, format);
        }
      }
      switch (cast) {
        case JsonCast():
          return _phpIdentical(_decodedJson(attribute), _decodedJson(original));
        case EncryptedCast():
          return !cast.writesAnew &&
              _phpIdentical(cast.get(attribute), cast.get(original));
        case DoubleCast():
          final (a, b) = (cast.get(attribute), cast.get(original));
          return a is num && b is num && _sameDecimal(a, b);
        case IntCast() ||
            BoolCast() ||
            StringCast() ||
            DecimalStringCast() ||
            VectorCast():
          // A primitive cast: castAttribute() of both, compared with ===.
          return _phpIdentical(cast!.get(attribute), cast.get(original));
        default:
          break;
      }
    } on Object {
      // One of them is not what the cast reads.
      return false;
    }
    // is_numeric() of both, and their text compared: two strings are that
    // text, and differ.
    if (attribute is String && original is String) {
      return false;
    }
    final a = _numericTextOf(attribute);
    return a != null && a == _numericTextOf(original);
  }

  /// PHP's `PHP_FLOAT_EPSILON`: 2.220446049250313E-16.
  static const double _phpFloatEpsilon = 2.220446049250313e-16;

  /// Laravel's `abs($a - $b) < PHP_FLOAT_EPSILON * 4`, with the tolerance
  /// scaled down below 1: as it stands it takes 0 and 1e-16, or two small
  /// values of a `DECIMAL(36,18)`, for equal.
  static bool _sameDecimal(num a, num b) {
    final size = math.min(1, math.max(a.abs(), b.abs()));
    return a == b || (a - b).abs() < _phpFloatEpsilon * 4 * size;
  }

  static bool _isDateCast(Cast? cast) =>
      cast is DateTimeCast ||
      cast is DateCast ||
      cast is DateTimeFormatCast ||
      cast is ZonedDateTimeCast ||
      cast is ZonedDateCast;

  /// A JSON attribute's value, decoded when it is JSON text.
  static Object? _decodedJson(Object? value) =>
      value is String ? jsonDecode(value) : value;

  /// PHP's `===` on decoded values: maps (PHP arrays) with the same keys in
  /// the same order, lists alike, and numbers of the same kind.
  static bool _phpIdentical(Object? a, Object? b) {
    if (a is Map && b is Map) {
      if (a.length != b.length) {
        return false;
      }
      final aKeys = a.keys.toList();
      final bKeys = b.keys.toList();
      for (var i = 0; i < aKeys.length; i++) {
        if (aKeys[i] != bKeys[i] || !_phpIdentical(a[aKeys[i]], b[bKeys[i]])) {
          return false;
        }
      }
      return true;
    }
    if (a is List && b is List) {
      if (a.length != b.length) {
        return false;
      }
      for (var i = 0; i < a.length; i++) {
        if (!_phpIdentical(a[i], b[i])) {
          return false;
        }
      }
      return true;
    }
    if (a is num && b is num) {
      return (a is int) == (b is int) && a == b;
    }
    return a == b;
  }

  /// [value]'s text when PHP's `is_numeric()` takes it; null otherwise. A
  /// string is its own text; a float is written by [_floatText] (`5.0` as
  /// `5`, `1e15` as `1.0E+15`).
  static String? _numericTextOf(Object? value) => switch (value) {
    int() => '$value',
    double() => _floatText(value),
    String() when DecimalText.isNumeric(_phpTrim(value)) => value,
    _ => null,
  };

  /// A float as the shortest digits that read back as it, without a `.0`:
  /// in fixed notation from 1e-4 up to 1e15, otherwise as `d.dE+x`, as
  /// PHP's `(string)` writes it. That one, which Laravel compares, keeps
  /// only 14 digits (`precision`): 0.1 + 0.2 is `0.3` there, and a change
  /// between the two is lost. Here two different floats never share a text.
  static String _floatText(double value) {
    if (value.isNaN) {
      return 'NAN';
    }
    if (value.isInfinite) {
      return value.isNegative ? '-INF' : 'INF';
    }
    if (value == 0) {
      return value.isNegative ? '-0' : '0';
    }
    // `d.ddde+x`: the shortest round-trip digits and the exponent.
    final exponential = value.abs().toStringAsExponential();
    final e = exponential.indexOf('e');
    final digits = exponential.substring(0, e).replaceAll('.', '');
    final exponent = int.parse(exponential.substring(e + 1));
    final sign = value.isNegative ? '-' : '';
    if (exponent < -4 || exponent >= 15) {
      final fraction = digits.length > 1 ? digits.substring(1) : '0';
      return '$sign${digits[0]}.${fraction}E'
          '${exponent < 0 ? '-' : '+'}${exponent.abs()}';
    }
    if (exponent < 0) {
      return '${sign}0.${'0' * (-exponent - 1)}$digits';
    }
    if (digits.length <= exponent + 1) {
      return '$sign${digits.padRight(exponent + 1, '0')}';
    }
    return '$sign${digits.substring(0, exponent + 1)}.'
        '${digits.substring(exponent + 1)}';
  }

  Map<String, Object?> get _changes => _writes?.changes ?? const {};
  set _changes(Map<String, Object?> changes) => _forWrites.changes = changes;

  /// Whether the last update by `save()`, `increment()` or `decrement()`
  /// changed [key] (any attribute without it); see [getChanges].
  bool wasChanged([String? key]) =>
      key == null ? _changes.isNotEmpty : _changes.containsKey(key);

  /// The attributes the last update by `save()`, `increment()` or
  /// `decrement()` wrote (Laravel's `getChanges()`): what an `updated`
  /// observer sees changed. A `save()` with nothing dirty keeps them, and
  /// an insert leaves them as they were (none on a new model, so a
  /// `created` observer reads [attributes], or [wasRecentlyCreated]).
  /// When `created`, `updated` and `saved` observers of `save()` run,
  /// [original] still holds the values before the save, as in Laravel; it
  /// is synced after `saved`. After an increment it still holds the
  /// incremented column's value from before, as in Laravel, and the
  /// `updated_at` the call wrote.
  Map<String, Object?> getChanges() => _LentAttributes(_changes, _changes);

  /// Marks the current attributes as the persisted state.
  void syncOriginal() {
    if (_attributes.values.any(_isMutable)) {
      _takeAsOriginal({
        for (final MapEntry(:key, :value) in _attributes.entries)
          key: _copied(value),
      });
    } else {
      _original = _attributes;
      _attributesShared = true;
    }
    _written = null;
    _unsure = const {};
    _unsureKeys = null;
  }

  /// Makes [row], whose lists and maps are the model's own, the original.
  /// The attributes take those too, so an edit in place of the object an
  /// application set is no change once it is saved, as none is of one that
  /// was read. (One with a list or map in it of another type than [_copied]
  /// gives stays, for the code that reads it by that type; an edit of it is
  /// a change.)
  void _takeAsOriginal(Map<String, Object?> row) {
    _original = row;
    if (identical(row, _attributes)) {
      return;
    }
    // Not by its entries, each of which would be an object.
    row.forEach((key, value) {
      if (_isMutable(value) && _isTwin(_attributes[key], value)) {
        _writableAttributes[key] = value;
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Persistence
  // ---------------------------------------------------------------------------

  ModelQuery<Model> _query() => modelDefinition.query(db: _db);

  /// A query on the model's table for one statement of a save: it asks for no
  /// scope, so it needs no [ModelQuery].
  QueryBuilder _table() {
    final definition = modelDefinition;
    return database.table(definition.table, connection: definition.connection);
  }

  Future<int> _updateRow(Object? key, Map<String, Object?> values) =>
      _table().where(modelDefinition.qualifiedKey, key).updateHeld(values);

  /// The key a model that exists finds its row by (Laravel's
  /// `getKeyForSaveQuery()` and `getKeyForSelectQuery()`): the one it was
  /// read or last saved with. In the observers of a save that changed the
  /// key it is the new one, where Laravel's still names the row that is gone.
  ///
  /// Null for a model that was read without its key, also once one is set
  /// on it: the methods below throw a [MissingAttributeException] then,
  /// where Laravel's write to the row of the key that was set. A model the
  /// application made itself, with [exists] set, goes by its current [key].
  ///
  /// [save], [delete], [forceDelete], [refresh], [fresh] and [increment]
  /// go by it, so a key changed on the model and not yet saved is written
  /// to that row, never used to pick another one. Code that cleans up
  /// after a delete (pivot rows, files, logs) should name the row by it.
  ///
  /// After a save that changed the key and whose observer threw it is the
  /// key from before, as in Laravel, though the row has the new one unless
  /// a transaction rolled the write back. The next of the methods above
  /// looks which key has a row, before its observers run, and this is that
  /// key from then on.
  Object? get keyForSaveQuery =>
      _row[modelDefinition.primaryKey] ?? (_wasRead ? null : key);

  /// Refuses a model that was read without its key: nothing tells its row.
  void _requireKey() {
    if (_lacksKey) {
      throw MissingAttributeException(modelDefinition.primaryKey, table);
    }
  }

  bool get _lacksKey =>
      _wasRead &&
      _unsureKeys == null &&
      _row[modelDefinition.primaryKey] == null;

  /// Finds the row of a model whose save changed the key and then threw
  /// ([_unsureKeys]), so [keyForSaveQuery] names it; false when it is gone.
  /// Called only for such a model: any other write starts without waiting.
  ///
  /// Asked with a query of its own, not told from the rows a write changed:
  /// MySQL does not count a row that held the values already, and a write
  /// by the wrong key would reach another row that has taken it.
  Future<bool> _findRow() async {
    final keys = _unsureKeys!;
    final primaryKey = modelDefinition.primaryKey;
    final found = await _query().builder
        .select([primaryKey])
        .whereIn(primaryKey, [...keys])
        .limit(2)
        .get();
    if (found.isEmpty) {
      return false;
    }
    if (found.length > 1) {
      throw StateError(
        'The last save() of this $table model changed its $primaryKey and '
        'then threw, and there is a row for each of ${keys.join(' and ')}: '
        'read the model again by its key.',
      );
    }
    final key = found.single[primaryKey];
    if (_written case final row?) {
      _written = {...row, primaryKey: key};
    } else {
      _original = {..._original, primaryKey: key};
    }
    _settle([primaryKey]);
    _unsureKeys = null;
    return true;
  }

  /// [_findRow] for a write that must reach the row.
  Future<void> _requireRow() async {
    final keys = [..._unsureKeys!];
    if (!await _findRow()) {
      throw ModelNotFoundException(modelDefinition.morphClass, keys);
    }
  }

  /// Ends a write counted in [_writing]. When it [threw], the row can have
  /// any key it had since the outermost one began, and lack what was written
  /// since then.
  void _endWrite({bool threw = false}) {
    if (threw && _keysWritten.isNotEmpty) {
      _unsureKeys = {...?_unsureKeys, ..._keysWritten};
    }
    if (threw && _columnsWritten.isNotEmpty) {
      _unsure = {..._unsure, ..._columnsWritten};
    }
    if (--_writing == 0) {
      _keysWritten = const {};
      _columnsWritten = const {};
    }
  }

  /// Keeps [columns], just written, when an observer of another write did.
  void _noteInner(Iterable<String> columns, {int outer = 0}) {
    if (_writing > outer) {
      _columnsWritten = {..._columnsWritten, ...columns};
    }
  }

  /// Inserts or updates the model. Returns `false` when an observer cancels.
  ///
  /// A new model saved again before its first [save] is done is inserted
  /// once: the second waits for the insert and writes what the row does not
  /// hold yet. (Not when it is called in a transaction that the first is no
  /// part of: that inserts its own.)
  ///
  /// The generated columns of `ModelDefinition.generated` are left out of
  /// the insert and the update: the database computes them. A model whose
  /// only changes are to them writes nothing. A value the model holds for
  /// one that was not read from the database is dropped by the save (one
  /// that was read stays, as read, and may be out of date): [refresh]
  /// reads what the database computed.
  ///
  /// A model that [exists] updates the row it was read or last saved as,
  /// as Laravel does: a key changed on the model is written to that row,
  /// not used to pick another one. When that row is gone, a save that
  /// changes the key throws a [ModelNotFoundException] and the model keeps
  /// the key it had, where Laravel takes the new one, which can be another
  /// row's; a save that does not writes nothing and returns `true`, as in
  /// Laravel.
  ///
  /// As in Laravel, `created`, `updated` and `saved` observers see the
  /// values before the save in [original], and [isDirty] true for what it
  /// wrote. Then, unlike in Laravel, only what was written becomes the
  /// original: a value one of them set stays dirty, for the next save. A
  /// save inside an observer writes what the row does not hold yet.
  ///
  /// The save after one that changed the key and whose observer threw
  /// first asks the database which key the row has: the new one, or the
  /// one from before when a transaction rolled the write back. It throws a
  /// [ModelNotFoundException] when neither has a row, and a [StateError]
  /// when both do. So do [increment] and a soft delete.
  Future<bool> save() => _unheard ? _save() : _counted(_save);

  /// [write] counted in [_writing] from its first observer on: one can save
  /// the model itself before anything else is written, and what it wrote is
  /// rolled back with the rest.
  Future<bool> _counted(Future<bool> Function() write) async {
    _writing++;
    final bool done;
    try {
      done = await write();
    } on Object {
      _endWrite(threw: true);
      rethrow;
    }
    _endWrite();
    return done;
  }

  Future<bool> _save() async {
    // Of this save alone, not of those that its observers make.
    final restoring = _restoring;
    _restoring = false;
    if (exists && _unsureKeys != null) {
      await _requireRow();
    }
    if (exists && _lacksKey) {
      if (_hasUnsaved) {
        _requireKey();
      }
      // What is set from here on is for the next save. A listener's changes
      // are this one's, and refused below.
      if (_unheard) {
        _dropUnwrittenGenerated();
        return _finishSave(wrote: false);
      }
    }
    if (_unheard) {
      await null;
    } else if (!await _fire(ModelEvent.saving)) {
      return false;
    }
    if (!exists) {
      if (restoring) {
        return false;
      }
      // Before the event, as Laravel's performInsert() does.
      _setGeneratedKey();
      if (modelDefinition.uniqueIds.isNotEmpty) {
        _setUniqueIds();
      }
      if (_unheard) {
        await null;
      } else if (!await _fire(ModelEvent.creating)) {
        return false;
      }
      if (_inserting != null) {
        await _awaitInsert();
      }
      if (!exists) {
        // Waited for here and not in a method of its own, which would be a
        // future more for every model that is created.
        final answer = _sendInsert();
        final insert = _inserting!;
        final Object? id;
        try {
          id = await answer;
        } on Object catch (error, stack) {
          if (error is! QueryException) {
            insert.failure = (error, stack);
          }
          rethrow;
        } finally {
          if (identical(_inserting, insert)) {
            _inserting = null;
          }
          insert.waited?.complete();
        }
        return _inserted(insert, id);
      }
      // Another save() made the row: the rest is an update of it.
    }
    if (_hasUnsaved) {
      _requireKey();
      if (_unheard) {
        await null;
      } else if (!await _fire(ModelEvent.updating)) {
        return false;
      }
      // Not when an observer put the values back or saved them itself.
      if (_hasUnsaved) {
        if (modelDefinition.timestamps &&
            !_isUnsaved(modelDefinition.updatedAt) &&
            !identical(Zone.current[_untouched], this)) {
          setAttr(modelDefinition.updatedAt, _now());
        }
        final before = _row;
        final (changes, row) = _changesAndRow();
        final written = _forDriver(changes);
        var key = keyForSaveQuery;
        var affected = await _updateRow(key, written);
        // Another save of this model has given the row its new key meanwhile.
        while (affected == 0 && '$key' != '$keyForSaveQuery') {
          key = keyForSaveQuery;
          affected = await _updateRow(key, written);
        }
        if (changes[modelDefinition.primaryKey] case final newKey?) {
          // The new key is this model's once its row has it: the row that
          // has it already is another one's.
          if (affected == 0 && '$newKey' != '$key') {
            throw ModelNotFoundException(modelDefinition.morphClass, [key]);
          }
          _keysWritten = {..._keysWritten, key, newKey};
        }
        _changes = changes;
        return _afterWrite(
          changes,
          ModelEvent.updated,
          // Not when another save has changed the row since it was compared.
          isWhole: identical(row, _attributes) && identical(before, _row),
        );
      }
    }
    // Nothing dirty: nothing written, and the changes stay those of the
    // last write, as Laravel's save() keeps them.
    _dropUnwrittenGenerated();
    return _finishSave(wrote: false);
  }

  /// Where a zone has the model that [saveUntouched] is saving in it: other
  /// saves of the same model meanwhile are not that one.
  static final Object _untouched = Object();

  /// [save] that leaves `updated_at` of a stored model as it is, as Laravel's
  /// does while `$timestamps` of the model is false.
  @internal
  Future<bool> saveUntouched() =>
      runZoned(save, zoneValues: {_untouched: this});

  /// The key of a model without one, where the application makes it.
  void _setGeneratedKey() {
    if (key == null) {
      switch (modelDefinition.keyType) {
        case .uuid:
          _writableAttributes[modelDefinition.primaryKey] = KeyGenerator.uuid();
        case .ulid:
          _writableAttributes[modelDefinition.primaryKey] = KeyGenerator.ulid();
        case .manualInt:
        case .autoInt:
        case .string:
          break;
      }
    }
  }

  /// Laravel's `setUniqueIds()`: a value that is `empty()` is none.
  void _setUniqueIds() {
    for (final MapEntry(key: column, value: type)
        in modelDefinition.uniqueIds.entries) {
      if ((_attributes[column] ?? '') == '') {
        setAttr(
          column,
          type == .uuid ? KeyGenerator.uuid() : KeyGenerator.ulid(),
        );
      }
    }
  }

  /// Waits for the insert that another [save] of this instance has sent. Not
  /// in a transaction, or a savepoint, that one is no part of: it can wait
  /// for the very connection this one holds.
  Future<void> _awaitInsert() async {
    while (true) {
      final running = _inserting;
      if (running == null) {
        return;
      }
      final own = database.transactionOn(modelDefinition.connection);
      if (own != null && !identical(own, running.transaction)) {
        return;
      }
      await (running.waited ??= Completer<void>()).future;
      // When it was refused, this one tries for itself. Any other error, such
      // as that of a listener, may stand beside a row that was made.
      if (running.failure case (final error, final stack)?) {
        Error.throwWithStackTrace(error, stack);
      }
    }
  }

  /// Sends the insert of [save], within its own call, and notes it as
  /// [_inserting]: the key the database makes, or the rows inserted when it
  /// makes none. Only that save has the answer, which may be an error.
  Future<Object?> _sendInsert() {
    if (modelDefinition.timestamps) {
      // Each column the model did not set, as Laravel's
      // updateTimestamps() stamps it: one set, even to null, is kept.
      final now = _now();
      if (!isDirty(modelDefinition.createdAt)) {
        setAttr(modelDefinition.createdAt, now);
      }
      if (!isDirty(modelDefinition.updatedAt)) {
        setAttr(modelDefinition.updatedAt, now);
      }
    }
    // Again, for an observer that took it away.
    _setGeneratedKey();
    if (key == null && modelDefinition.keyType == .manualInt) {
      throw StateError(
        '${modelDefinition.table}.${modelDefinition.primaryKey} is '
        'not generated: set it before saving.',
      );
    }
    // Text, numbers and dates only, as in nearly every row.
    var isPlain = true;
    _attributes.forEach((_, value) {
      if (_isMutable(value)) {
        isPlain = false;
      }
    });
    final Map<String, Object?> values;
    if (isPlain && modelDefinition.generated.isEmpty) {
      // Lent: what is set while the insert runs goes to another map.
      values = _attributes;
      _attributesShared = true;
    } else {
      values = _withoutGenerated(_attributes);
      if (!isPlain) {
        values.updateAll((_, value) => _copied(value));
      }
    }
    final row = isPlain ? _forWrite(values) : _forDriver(values);
    final isCounted = modelDefinition.keyType == .autoInt;
    final answer = isCounted
        ? QueryBuilder.insertInto(
            database,
            modelDefinition.table,
            row,
            idColumn: modelDefinition.primaryKey,
            connection: modelDefinition.connection,
          )
        : _table().insert(row);
    _inserting = _PendingInsert(
      database.transactionOn(modelDefinition.connection),
      values,
    );
    return answer;
  }

  /// The rest of a [save] whose [insert] gave [id].
  FutureOr<bool> _inserted(_PendingInsert insert, Object? id) {
    var values = insert.values;
    // Lent by [_sendInsert], and nothing was set since.
    final isWhole =
        identical(values, _attributes) &&
        _row.keys.every(_attributes.containsKey);
    if (id != null && modelDefinition.keyType == .autoInt) {
      _writableAttributes[modelDefinition.primaryKey] = id;
      // Left out where nobody asks for it: a larger map.
      if (!isWhole || _writing > 0 || _unsure.isNotEmpty) {
        values = {...values, modelDefinition.primaryKey: id};
      }
    }
    exists = true;
    _wasRead = false;
    wasRecentlyCreated = true;
    // Those of a row this model had before it was deleted.
    _unsureKeys = null;
    // The changes stay as they were, as Laravel's insert leaves them (none
    // for a new model): getChanges() reports updates; wasRecentlyCreated
    // tells an insert.
    return _afterWrite(values, ModelEvent.created, isWhole: isWhole);
  }

  /// The rest of a save that wrote [written]: [event], then [_finishSave]; at
  /// once when nobody hears of it. With [isWhole] the attributes are the row
  /// now, each value the very same, and stay it as those of a row read do,
  /// until the next write to them.
  FutureOr<bool> _afterWrite(
    Map<String, Object?> written,
    ModelEvent event, {
    required bool isWhole,
  }) {
    // Not null in a save inside an observer of another.
    final before = _written;
    if (isWhole) {
      _written = _attributes;
      _attributesShared = true;
    } else {
      _written = _row.isEmpty ? written : {..._row, ...written};
    }
    _settle(written.keys);
    _noteInner(written.keys);
    _dropUnwrittenGenerated();
    _writing++;
    try {
      if (_unheard && modelDefinition.touches.isEmpty) {
        final saved = _syncSaved();
        _endWrite();
        return saved;
      }
    } on Object {
      _writeThrew(written, before);
      rethrow;
    }
    return _tellWritten(written, before, event);
  }

  Future<bool> _tellWritten(
    Map<String, Object?> written,
    Map<String, Object?>? before,
    ModelEvent event,
  ) async {
    try {
      // When nobody hears of it there are owners, as was asked just now.
      var isAlone = false;
      if (!_unheard) {
        await _fire(event);
        isAlone = _unheard && modelDefinition.touches.isEmpty;
      }
      final saved = isAlone ? _syncSaved() : await _finishSave(wrote: true);
      _endWrite();
      return saved;
    } on Object {
      _writeThrew(written, before);
      rethrow;
    }
  }

  void _writeThrew(Map<String, Object?> written, Map<String, Object?>? before) {
    _written = before;
    _unsure = {..._unsure, ...written.keys};
    _endWrite(threw: true);
  }

  /// Laravel's `finishSave()`: `saved`, then the owners touched when the
  /// save [wrote] something, then the original synced: with what was
  /// written, where Laravel takes every attribute.
  Future<bool> _finishSave({required bool wrote}) async {
    final saved = await _fire(ModelEvent.saved);
    if (wrote) {
      await _touchOwners();
    }
    _syncSaved();
    return saved;
  }

  /// The original synced with what a save wrote.
  bool _syncSaved() {
    // Again, for a value an observer set.
    _dropUnwrittenGenerated();
    if (_written case final row?) {
      _takeAsOriginal(row);
      _written = null;
    }
    return true;
  }

  /// Whether a save has something to write ([_changesToRow]).
  bool get _hasUnsaved {
    final unsure = _unsure;
    if (unsure.isNotEmpty && unsure.any(_attributes.containsKey)) {
      return true;
    }
    final row = _row;
    if (identical(_attributes, row)) {
      return false;
    }
    final definition = modelDefinition;
    return _attributes.keys.any((key) => _differs(definition, key, row));
  }

  /// Whether the model holds a value for [key] that the row does not.
  bool _isUnsaved(String key) =>
      !identical(_attributes, _row) &&
      _attributes.containsKey(key) &&
      _differs(modelDefinition, key, _row);

  /// Takes [columns], just written, out of [_unsure].
  void _settle(Iterable<String> columns) {
    if (_unsure.isNotEmpty) {
      _unsure = _unsure.difference(columns.toSet());
    }
  }

  /// Marks [values], which a statement wrote, saved at once, also for a
  /// save whose observers are running.
  void _markSaved(Map<String, Object?> values) {
    _original = {..._original, ...values};
    if (_written case final row?) {
      _written = {...row, ...values};
    }
  }

  /// [attributes] without the generated columns, which the database
  /// refuses a value for.
  Map<String, Object?> _withoutGenerated(Map<String, Object?> attributes) {
    final definition = modelDefinition;
    if (definition.generated.isEmpty) {
      return Map<String, Object?>.of(attributes);
    }
    return {
      for (final entry in attributes.entries)
        if (!definition.isGenerated(entry.key)) entry.key: entry.value,
    };
  }

  /// Puts back, before a save marks the attributes saved, the generated
  /// columns the save did not write: the value read from the database, or
  /// none when the model did not read one. So a value set on the model is
  /// not taken for the database's.
  void _dropUnwrittenGenerated() {
    final definition = modelDefinition;
    if (definition.generated.isEmpty) {
      return;
    }
    final unwritten = [
      for (final entry in _attributes.entries)
        if (definition.isGenerated(entry.key) &&
            (!_original.containsKey(entry.key) ||
                !const DeepCollectionEquality().equals(
                  entry.value,
                  _original[entry.key],
                )))
          entry.key,
    ];
    if (unwritten.isEmpty) {
      return;
    }
    final attributes = _writableAttributes;
    for (final key in unwritten) {
      if (_original.containsKey(key)) {
        attributes[key] = _original[key];
      } else {
        attributes.remove(key);
      }
    }
  }

  /// Saves without firing events.
  Future<bool> saveQuietly() => withoutEvents(save);

  /// Mass assigns and saves without firing events.
  Future<bool> updateQuietly(Map<String, Object?> attributes) =>
      withoutEvents(() => update(attributes));

  /// Deletes without firing events.
  Future<bool> deleteQuietly() => withoutEvents(delete);

  /// Mass assigns and saves a model that [exists]. Any other, new or
  /// deleted, is left as it is and nothing is written: the result is
  /// `false`, as in Laravel. [save] inserts one.
  Future<bool> update(Map<String, Object?> attributes) {
    if (!exists) {
      return Future.value(false);
    }
    fill(attributes);
    return save();
  }

  /// Deletes (soft deletes when configured) the row the model was read or
  /// last saved as, as Laravel does, whatever key it holds now.
  ///
  /// A soft delete writes `deleted_at` (and `updated_at` with timestamps)
  /// and marks only those saved, as Laravel's `runSoftDelete`: other
  /// unsaved changes stay dirty and are not written.
  Future<bool> delete() => _counted(_deleteRow);

  Future<bool> _deleteRow() async {
    if (!exists) {
      return false;
    }
    _requireKey();
    if (_unsureKeys != null) {
      modelDefinition.softDeletes ? await _requireRow() : await _findRow();
    }
    return _delete(soft: modelDefinition.softDeletes);
  }

  /// The delete of [delete] and of [forceDelete], between its events.
  Future<bool> _delete({required bool soft}) async {
    if (_unheard) {
      await null;
    } else if (!await _fire(ModelEvent.deleting)) {
      return false;
    }
    if (soft) {
      setAttr(modelDefinition.deletedAt, _now());
      if (modelDefinition.timestamps) {
        setAttr(modelDefinition.updatedAt, _now());
      }
      final written = {
        modelDefinition.deletedAt: _attributes[modelDefinition.deletedAt],
        if (modelDefinition.timestamps)
          modelDefinition.updatedAt: _attributes[modelDefinition.updatedAt],
      };
      await _query()
          .withTrashed()
          .whereKey(keyForSaveQuery)
          .builder
          .update(_forWrite(written));
      _markSaved(written);
      // Not for the delete itself, which is counted: a save() after one that
      // failed is no delete.
      _noteInner(written.keys, outer: 1);
    } else {
      await _query().whereKey(keyForSaveQuery).builder.delete();
      exists = false;
    }
    if (!_unheard) {
      await _fire(ModelEvent.deleted);
    }
    return true;
  }

  /// Permanently deletes a soft-deletable model: the row it was read or
  /// last saved as. Of a model without soft deletes it is [delete], as in
  /// Laravel.
  ///
  /// Its observers hear `forceDeleting`, then `deleting` and `deleted` as of
  /// any delete, with [isForceDeleting] true, then `forceDeleted`. A
  /// [delete] the model overrides is not called, where Laravel calls it.
  Future<bool> forceDelete() =>
      modelDefinition.softDeletes ? _counted(_forceDeleteRow) : delete();

  Future<bool> _forceDeleteRow() async {
    if (!exists) {
      return false;
    }
    _requireKey();
    if (_unsureKeys != null) {
      await _findRow();
    }
    if (!_unheard && !await _fire(ModelEvent.forceDeleting)) {
      return false;
    }
    _forceDeleting = true;
    try {
      if (!await _delete(soft: false)) {
        return false;
      }
    } finally {
      _forceDeleting = false;
    }
    if (!_unheard) {
      await _fire(ModelEvent.forceDeleted);
    }
    return true;
  }

  /// Whether a [forceDelete] is at its delete: true for the observers of its
  /// `deleting` and `deleted`, as Laravel's `isForceDeleting()`.
  bool get isForceDeleting => _forceDeleting;

  /// Restores a soft-deleted model. One without a row, new or deleted for
  /// good, is left as it is: the result is `false`, nothing is written and
  /// its observers hear nothing. [save] inserts one. It is `false` too, and
  /// `restored` does not fire, when an observer deletes this instance for good
  /// meanwhile. A row that somebody else deletes goes unseen, as in [save].
  Future<bool> restore() => _counted(_restoreRow);

  Future<bool> _restoreRow() async {
    if (!modelDefinition.softDeletes) {
      throw StateError('Model [$table] does not use soft deletes.');
    }
    if (!exists) {
      return false;
    }
    _requireKey();
    if (_unsureKeys != null) {
      await _requireRow();
    }
    if (_unheard) {
      await null;
    } else if (!await _fire(ModelEvent.restoring)) {
      return false;
    }
    // Not inserted when an observer deletes it for good, here or in save().
    if (!exists) {
      return false;
    }
    setAttr(modelDefinition.deletedAt, null);
    final bool saved;
    _restoring = true;
    try {
      saved = await save();
    } finally {
      _restoring = false;
    }
    if (!exists) {
      return false;
    }
    if (!_unheard) {
      await _fire(ModelEvent.restored);
    }
    return saved;
  }

  /// Whether the model is soft deleted.
  bool get trashed =>
      modelDefinition.softDeletes &&
      _attributes[modelDefinition.deletedAt] != null;

  /// Reloads attributes (and drops loaded relations) from the database:
  /// the row the model was read or last saved as. The generated columns
  /// ([ModelDefinition.generated]) come back as the database computed
  /// them. A model that does not [exists] is given back as it is, as in
  /// Laravel; one whose row is gone all the same is a
  /// [ModelNotFoundException].
  Future<Model> refresh() async {
    if (!exists) {
      return this;
    }
    _requireKey();
    await _behindWrites();
    if (_unsureKeys != null) {
      await _requireRow();
    }
    final key = keyForSaveQuery;
    final fresh = await _query().withTrashed().whereKey(key).first();
    if (fresh == null) {
      throw ModelNotFoundException(modelDefinition.morphClass, [key]);
    }
    _attributes = Map<String, Object?>.of(fresh._attributes);
    syncOriginal();
    _relations = _noRelations;
    _relationsShared = true;
    return this;
  }

  /// Lets a write of this model that has begun, and that nobody waits for, be
  /// sent first: it looks at what there is to write two turns after its call,
  /// and a read that took the values from it meanwhile would have it write
  /// nothing and say that it did.
  Future<void> _behindWrites() async {
    await null;
    await null;
  }

  /// A fresh copy from the database (or `null` when gone) of the row the
  /// model was read or last saved as.
  Future<Model?> fresh() async {
    _requireKey();
    await _behindWrites();
    return _unsureKeys == null || await _findRow()
        ? await _query().withTrashed().whereKey(keyForSaveQuery).first()
        : null;
  }

  /// Updates the `updated_at` timestamp.
  Future<bool> touch() async {
    if (!modelDefinition.timestamps) {
      return false;
    }
    setAttr(modelDefinition.updatedAt, _now());
    return save();
  }

  /// Atomically increments [column] in the database and locally.
  ///
  /// On a model that [exists], as Laravel's `increment()`: the model takes
  /// the new value of [column] and [extra] first, then `updating` fires
  /// (`false` cancels the write: this returns 0 and the model keeps the
  /// values unsaved), and the row is updated by the key the model was read
  /// or last saved with (a [MissingAttributeException] without one),
  /// without global scopes. The database raises [column] itself
  /// (`hits = hits + 1`): a value an `updating` observer sets for [column]
  /// is not written, a `NULL` column stays `NULL`, and a value [extra]
  /// gives for [column] is written instead, as in the query builder.
  /// [extra] is written as the model held it before `updating` (after its
  /// casts and mutators). `updated` fires next, with [column] still dirty;
  /// then [column] is marked saved with the value the write left in the
  /// row: the model's own from before `updated`, as Laravel's
  /// `syncOriginalAttribute`, unless [column] had an unsaved value before
  /// the call or an `updating` observer set one. That value was not written
  /// (the database added [amount] to the row's), so, unlike in Laravel, it
  /// stays dirty for the next [save]. When an `updating` observer saved or
  /// refreshed the model, the database raises the value the model then
  /// holds, and the model takes the sum. The rest of [extra] stays dirty, as
  /// in Laravel. `saving` and `saved` do not fire; [withoutEvents] runs it
  /// without events.
  ///
  /// Beyond Laravel: `updated_at` is set on the model as [save] sets it
  /// (unless [extra] gives one or an `updating` observer made it dirty)
  /// and marked saved with the value written before `updated` fires, the
  /// one [extra] gives included; [getChanges] names the
  /// columns this call wrote that the model held as changed, not its
  /// other unsaved changes; when the write or an `updating` observer
  /// throws, the model's attributes and saved state are put back (values
  /// changed in place, such as a list's contents, are not), and when an
  /// `updated` observer throws, its saved state is, leaving the new values
  /// unsaved; and raising the column named as the primary key, or writing
  /// it through [extra], throws an [ArgumentError]. [column] must read as a number; the sum keeps the
  /// type the model holds (an int stays an int when the sum is whole), and
  /// when the model holds no value for it, it takes [amount] as is. A model increments one
  /// call at a time: two concurrent calls on one instance can put back
  /// each other's values.
  ///
  /// On a model that does not exist, [column] and [extra] are written by
  /// its current key and the model takes them, without events.
  ///
  /// A generated column ([ModelDefinition.generated]) as [column] or in
  /// [extra] is an [ArgumentError], before the model or the database is
  /// changed; so is an encrypted one ([Cast.encrypted]) as [column].
  Future<int> increment(
    String column, [
    num amount = 1,
    Map<String, Object?> extra = const {},
  ]) async {
    refuseGeneratedColumns(modelDefinition, [column], 'increment()', 'column');
    refuseGeneratedColumns(modelDefinition, extra.keys, 'increment()', 'extra');
    refuseEncryptedSum(modelDefinition, column, 'increment() or decrement()');
    if (!exists) {
      if (this.key == null) {
        // No row to write: Laravel's query would raise every row of the
        // table, and a write by the null key raises none while the model
        // took the value as saved.
        throw StateError(
          'increment() or decrement() of a ${modelDefinition.table} model '
          'that does not exist and has no key: save it first.',
        );
      }
      return _incrementByCurrentKey(column, amount, extra);
    }
    final definition = modelDefinition;
    final primaryKey = definition.primaryKey;
    // [extra] as given: a cast or mutator that adds to the caller's map
    // changes neither what is checked here nor what is written.
    final given = Map<String, Object?>.of(extra);
    final dialect = database.dialectOf(definition.connection);
    // Column names are compared as the database reads them: trimmed, as
    // the grammar writes them, and without case except on PostgreSQL,
    // whose quoted identifiers keep it. A JSON path into the key
    // (`id->field`) and the key with the model's table (`counters.id`,
    // with or without its schema, `app.counters.id`) name it too; another
    // prefix (a PostgreSQL composite field) does not. Other SQL that
    // reaches the key, such as SQLite's `rowid`, is not seen: a column may
    // have that name.
    bool same(String a, String b) => dialect == SqlDialect.postgres
        ? a == b
        : a.toLowerCase() == b.toLowerCase();
    bool namesKey(String name) {
      final parts = columnNameParts(name);
      final table = [
        for (final part in definition.table.split('.')) part.trim(),
      ];
      final prefix = parts.sublist(0, parts.length - 1);
      // The table's names and the prefix's agree from the right: `notes`,
      // `app.notes` and `notes` with the table `app.notes`.
      for (var i = 1; i <= prefix.length && i <= table.length; i++) {
        if (!same(prefix[prefix.length - i], table[table.length - i])) {
          return false;
        }
      }
      return same(parts.last, primaryKey);
    }

    if (namesKey(column)) {
      throw ArgumentError.value(
        column,
        'column',
        'increment() of the primary key: the model could not tell which '
            'row it is',
      );
    }
    // Laravel marks only the column saved, so a key written through
    // [extra] would leave the model naming a row that no longer has it.
    if (given.keys.any(namesKey)) {
      throw ArgumentError.value(
        given,
        'extra',
        'increment() that writes the primary key: the model could not '
            'tell which row it is',
      );
    }
    // The row as it was read or last saved, as Laravel's
    // getKeyForSaveQuery: neither [extra], an observer nor an unsaved
    // change of the key moves the write to another row.
    _requireKey();
    if (_unsureKeys != null) {
      await _requireRow();
    }
    final key = keyForSaveQuery;
    // Both maps are replaced, never changed in place, so these references
    // are the state to go back to; the attributes are copied.
    final originalBefore = _original;
    final writtenBefore = _written;
    final changesBefore = _changes;
    final before = Map<String, Object?>.of(_attributes);
    final recentlyCreated = wasRecentlyCreated;
    void restoreSaved() {
      _original = originalBefore;
      _written = writtenBefore;
      _changes = changesBefore;
      exists = true;
      wasRecentlyCreated = recentlyCreated;
    }

    // A path into an encrypted column is held, and written, as the column.
    final names = {
      for (final name in given.keys) definition.encryptedColumn(name) ?? name,
    };
    final written = {column, ...names};
    // The model's sum is the row's only when both started from one value
    // and no observer set another.
    final wasUnsaved = _unsure.contains(column) || _isUnsaved(column);
    final rowBefore = _row;
    // What the write leaves in [column], once it ran.
    final ({Object? value})? rowColumn;
    // Whether this call set the updated_at it writes, and its value: not
    // when timestamps are off, even for a column of that name.
    var stamped = false;
    Object? stamp;
    final int affected;
    _writing++;
    try {
      // Read before the map is made writable: a cast or accessor that
      // reads [attributes] must not see it change afterwards.
      final next = _incremented(column, amount);
      if (next == null) {
        // Nothing held to convert: the model takes the amount as is.
        _writableAttributes[column] = amount;
      } else {
        setAttr(column, next);
      }
      given.forEach(setAttr);
      // What [extra] writes: the model's values before observers run, read
      // once, so neither an observer nor a change to the caller's map
      // moves them.
      final extraValues = {for (final name in names) name: _attributes[name]};
      final sum = _attributes[column];
      if (_unheard) {
        await null;
      } else if (!await _fire(ModelEvent.updating)) {
        _endWrite();
        return 0;
      }
      // An updating observer saved or refreshed the model: the row holds
      // the model's value, and the statement raises that one.
      // Told by the saved state, not by equal values: an observer can also
      // set the column back to the value read, which is a change to keep.
      final raisesModels =
          !identical(_row, rowBefore) &&
          !given.containsKey(column) &&
          _attributes.containsKey(column) &&
          !_unsure.contains(column) &&
          !_isUnsaved(column);
      if (definition.timestamps) {
        // The updated_at written: the one [extra] gives, as given, or the
        // model's, set now unless an observer made it dirty. Either is
        // saved with the column, so the next call sets a fresh one.
        if (extraValues.containsKey(definition.updatedAt)) {
          stamp = extraValues[definition.updatedAt];
        } else {
          if (!_isUnsaved(definition.updatedAt)) {
            setAttr(definition.updatedAt, _now());
          }
          written.add(definition.updatedAt);
          stamp = _attributes[definition.updatedAt];
        }
        stamped = true;
      }
      affected = await _query()
          .whereKey(key)
          .builder
          .increment(
            column,
            amount,
            _forWrite({
              ...extraValues,
              if (stamped) definition.updatedAt: stamp,
            }),
          );
      rowColumn = extraValues.containsKey(column)
          ? (value: extraValues[column])
          : wasUnsaved || raisesModels || !identical(_attributes[column], sum)
          ? _rowIncremented(column, amount)
          : (value: sum);
      if (raisesModels && rowColumn != null) {
        _writableAttributes[column] = rowColumn.value;
      }
    } on Object {
      _attributes = before;
      _attributesShared = false;
      restoreSaved();
      _endWrite(threw: true);
      rethrow;
    }
    try {
      final dirty = _changesToRow();
      _changes = {
        for (final name in written)
          if (dirty.containsKey(name)) name: dirty[name],
      };
      // The updated_at written is saved before `updated` runs, so a later
      // write an observer makes saves its own over it.
      if (stamped) {
        _markSaved({definition.updatedAt: stamp});
      }
      _written = _withColumn(_row, column, rowColumn);
      if (!wasUnsaved || given.containsKey(column)) {
        _settle([column]);
      }
      // This one is counted already.
      _noteInner([column, if (stamped) definition.updatedAt], outer: 1);
      if (!_unheard) {
        await _fire(ModelEvent.updated);
      }
    } on Object {
      restoreSaved();
      // The row holds the sum, unless a transaction rolled back.
      _unsure = {..._unsure, column};
      _endWrite(threw: true);
      rethrow;
    }
    // [column] as written, by this call or by a quiet increment an
    // `updated` observer ran: a value that was unsaved before the call, or
    // that an observer set, stays dirty, where Laravel's
    // syncOriginalAttribute takes it for saved. A save the observer ran has
    // synced it all.
    if (_written case final row?) {
      _original = _withColumn(
        _original,
        column,
        row.containsKey(column) ? (value: row[column]) : null,
      );
      if (writtenBefore == null) {
        _written = null;
      }
    }
    _endWrite();
    return affected;
  }

  /// [state] with [value] for [column], or without [column] when null.
  static Map<String, Object?> _withColumn(
    Map<String, Object?> state,
    String column,
    ({Object? value})? value,
  ) => value == null
      ? ({...state}..remove(column))
      : {...state, column: value.value};

  /// What the row holds in [column] once the database added [amount] to
  /// what the model read there: a `NULL` stays `NULL`. Null when the model
  /// did not read the column, or read what it cannot add to.
  ({Object? value})? _rowIncremented(String column, num amount) {
    if (!_row.containsKey(column)) {
      return null;
    }
    final cast = modelDefinition.casts[column];
    try {
      final raw = _row[column];
      final value = cast == null ? raw : cast.get(raw);
      if (value == null) {
        return (value: null);
      }
      final sum = _sum(column, value, amount);
      return (value: cast == null ? sum : cast.set(sum));
    } on Object {
      return null;
    }
  }

  /// [column] once [increment] added [amount], or null when the model
  /// holds no value for it (the model then takes [amount] as it is).
  ///
  /// The value is a number, or text PHP takes for one, as
  /// `$model->hits + 1` adds to it in Laravel: digits with an optional
  /// sign, fraction and exponent, with only PHP's white space (space, tab,
  /// line breaks, vertical tab, form feed) around them; `"5"` gives the
  /// integer 6. Other text throws an [ArgumentError], also text that only
  /// starts as a number (`"5abc"`, which PHP adds to with a warning), and
  /// hexadecimal, `NaN` and `Infinity`, which Dart's parsers would take.
  /// A [Cast.decimalString] value is added to exactly, digit for digit,
  /// and rounded at the cast's places as the cast rounds what is set.
  Object? _incremented(String column, num amount) {
    if (!_attributes.containsKey(column)) {
      return null;
    }
    final value = getAttr<Object?>(column);
    return value == null ? null : _sum(column, value, amount);
  }

  /// [value] of [column] plus [amount], as [_incremented] describes.
  Object _sum(String column, Object value, num amount) {
    final String? text = switch (value) {
      num() => null,
      final String raw => _phpTrim(raw),
      _ => throw _notANumber(column, value),
    };
    final cast = modelDefinition.casts[column];
    if (cast is DecimalStringCast && text != null) {
      final held = DecimalText.tryParse(text);
      if (held == null) {
        throw _notANumber(column, value);
      }
      return (held + _decimal(amount)).toFixed(cast.places);
    }
    if (text != null && !DecimalText.isNumeric(text)) {
      throw _notANumber(column, value);
    }
    final current = text == null
        ? value as num
        : int.tryParse(text) ?? double.parse(text);
    // An int stays an int when the sum is whole (a double sum stays a
    // double: int + double is a double in Dart).
    final next = current + amount;
    return current is int && next is double && next == next.truncate()
        ? next.toInt()
        : next;
  }

  static ArgumentError _notANumber(String column, Object value) =>
      ArgumentError.value(
        value,
        column,
        'increment() of a value that is not a number',
      );

  /// [text] without the white space PHP allows around a numeric string:
  /// " \t\n\r\v\f", and no other (not a no-break space, which Dart's
  /// `trim()` removes).
  static String _phpTrim(String text) {
    bool space(int unit) => unit == 0x20 || (unit >= 0x09 && unit <= 0x0D);
    var start = 0;
    var end = text.length;
    while (start < end && space(text.codeUnitAt(start))) {
      start++;
    }
    while (end > start && space(text.codeUnitAt(end - 1))) {
      end--;
    }
    return text.substring(start, end);
  }

  /// [amount] digit for digit: the shortest number that reads back as it.
  static DecimalText _decimal(num amount) {
    if (!amount.isFinite) {
      throw ArgumentError.value(amount, 'amount', 'not a finite number');
    }
    return DecimalText.tryParse('$amount')!;
  }

  /// [increment] on a model that does not exist: by its current key, with
  /// no event, and the model takes the values.
  Future<int> _incrementByCurrentKey(
    String column,
    num amount,
    Map<String, Object?> extra,
  ) async {
    // As given: what the caller's map holds once the write is awaited may
    // differ from what was written.
    final given = Map<String, Object?>.of(extra);
    // Encrypted, as the model takes them. The row's value of a path is not
    // known, and writing the path alone would lose it.
    final sent = <String, Object?>{};
    for (final MapEntry(key: name, :value) in given.entries) {
      final encrypted = modelDefinition.encryptedColumn(name);
      if (encrypted != null && name.contains('->')) {
        throw ArgumentError.value(
          name,
          'extra',
          'increment() of a model that does not exist with a path into the '
              'encrypted column [$encrypted]',
        );
      }
      sent[name] = encrypted == null
          ? value
          : modelDefinition.casts[encrypted]!.set(value);
    }
    // Read before the write: a value that is not a number writes nothing.
    final next = _incremented(column, amount) ?? amount;
    final affected = await _query().whereKey(key).builder.increment(
      column,
      amount,
      {
        ...sent,
        if (modelDefinition.timestamps)
          modelDefinition.updatedAt: switch ((
            modelDefinition.casts[modelDefinition.updatedAt],
            modelDefinition.dateFormat,
          )) {
            // As setAttr writes it when the model is saved.
            (final ZonedDateTimeCast cast, null) => cast.set(_now()),
            (final ZonedDateTimeCast cast, final format?) => setWithDateFormat(
              cast,
              _now(),
              format,
            ),
            (_, final format?) => formatPhpDate(_now(), format),
            _ => _now(),
          },
      },
    );
    _writableAttributes[column] = next;
    given.forEach(setAttr);
    syncOriginal();
    return affected;
  }

  /// Subtracts [amount] from [column] in the database and on the model.
  Future<int> decrement(
    String column, [
    num amount = 1,
    Map<String, Object?> extra = const {},
  ]) => increment(column, -amount, extra);

  /// A copy that does not exist yet (Laravel's `replicate`): the
  /// attributes without the key, the [ModelDefinition.uniqueIds], the
  /// timestamps, the generated columns ([ModelDefinition.generated]), the
  /// through key alias of a has-many-through read and [except], and the
  /// loaded relations.
  ///
  /// `deleted_at` is left out only on a model with soft deletes, so the
  /// copy is not born trashed (Laravel copies it there too); on another
  /// model it is a column like any other. The relations are copied as
  /// Laravel's `setRelations($this->relations)` does: the same related
  /// models, in a map of the copy's own.
  Model replicate({List<String> except = const []}) {
    final copy = modelDefinition.factory()..attachDatabase(_db);
    final skip = {
      modelDefinition.primaryKey,
      ...modelDefinition.uniqueIds.keys,
      modelDefinition.createdAt,
      modelDefinition.updatedAt,
      if (modelDefinition.softDeletes) modelDefinition.deletedAt,
      HasManyThrough.throughKeyAlias,
      ...except,
    };
    for (final entry in _attributes.entries) {
      if (!skip.contains(entry.key) &&
          !modelDefinition.isGenerated(entry.key)) {
        copy._writableAttributes[entry.key] = _lent(
          entry.value,
          _original[entry.key],
        );
      }
    }
    copy._relations = RelationMap.of(_relations);
    copy._relationsShared = false;
    return copy;
  }

  /// Whether [other] is the same row.
  bool isSameAs(Model other) =>
      other.table == table && other.key != null && other.key == key;

  /// Whether [other] is a different row than this model.
  bool isNot(Model other) => !isSameAs(other);

  Future<void> _touchOwners() async {
    for (final name in modelDefinition.touches) {
      final relation = modelDefinition.relation(name);
      final owner = switch (relation) {
        BelongsTo<Model>() => await relation.queryFor(this, database).first(),
        MorphTo()
            when (attributes[relation.morphType] ?? '') != '' &&
                attributes[relation.foreignKey] != null =>
          await relation.queryFor(this, database).first(),
        _ => null,
      };
      await owner?.touch();
    }
  }

  // ---------------------------------------------------------------------------
  // Relations
  // ---------------------------------------------------------------------------

  /// Whether [name] was loaded.
  bool relationLoaded(String name) => _relations.containsKey(name);

  /// Stores a loaded relation result.
  void setRelation(String name, Object? value) =>
      _writableRelations[name] = value;

  /// A loaded relation (`List<Post>` / `ModelCollection<Post>` for *-many,
  /// the model or `null` for *-one). Throws when not loaded and
  /// [preventLazyLoading] is on.
  R related<R>(String name) {
    if (!_relations.containsKey(name)) {
      if (preventLazyLoading) {
        throw StateError(
          'Relation [$name] on [$table] was not eager loaded (preventLazyLoading).',
        );
      }
      // The way out, in the typed form `model:sync` generates when the
      // name allows it (`loadPosts()`, `with_([User.rels.posts])`).
      final typed = RegExp(r'^[A-Za-z]\w*$').hasMatch(name)
          ? 'await load${name[0].toUpperCase()}${name.substring(1)}() or '
                "load(['$name']), or eager load it with "
                'with_([$runtimeType.rels.$name])'
          : "await load(['$name']), or eager load it with with_(['$name'])";
      throw StateError('Relation [$name] on [$table] is not loaded: $typed.');
    }
    return _relations[name] as R;
  }

  /// A query scoped to the relation [name] (`user.relatedQuery<Post>('posts')`).
  ModelQuery<R> relatedQuery<R extends Model>(String name) {
    final relation = modelDefinition.requireRelation(name);
    return relation.queryFor(this, database) as ModelQuery<R>;
  }

  /// Loads [relations] (list or map with constraints) onto this model.
  Future<Model> load(Object relations) async {
    final batch = _batches[this];
    final names = batch == null ? null : _plainNames(relations);
    if (names != null) {
      for (final name in names) {
        await batch!.load(this, name);
      }
      return this;
    }
    if (batch != null) {
      // This load replaces what a sibling's brought in.
      for (final key in ModelQuery.parseWith(relations).keys) {
        batch.takePreloaded(this, key.split('.').first);
      }
    }
    await modelDefinition.eagerLoad([this], relations, db: _db);
    return this;
  }

  /// Loads the relations that are not loaded yet: names, or the model's typed
  /// relations, which are names at run time. Of `posts.comments`, the
  /// comments of the posts that lack them when the posts are there.
  Future<Model> loadMissing(List<Object> relations) async {
    final batch = _batches[this];
    final missing = <String>[];
    for (final relation in [
      for (final r in relations) QueryBuilder.columnName(r, 'relations'),
    ]) {
      final (:root, :nested) = _rootOf(relation);
      if (!relationLoaded(root)) {
        missing.add(relation);
      } else {
        batch?.takePreloaded(this, root);
        if (nested != null) {
          await loadMissingOn([this], relation);
        }
      }
    }
    final names = batch == null ? null : _plainNames(missing);
    if (names != null) {
      for (final name in names) {
        await batch!.load(this, name);
      }
    } else if (missing.isNotEmpty) {
      await modelDefinition.eagerLoad([this], missing, db: _db);
    }
    return this;
  }

  /// The first relation of the path [relation] without its columns, and the
  /// rest of the path.
  static ({String root, String? nested}) _rootOf(String relation) {
    final dot = relation.indexOf('.');
    final head = dot == -1 ? relation : relation.substring(0, dot);
    return (
      root: head.split(':').first.trim(),
      // A dot in the columns (`posts:posts.id`) is none of the path.
      nested: dot == -1 || head.contains(':')
          ? null
          : relation.substring(dot + 1),
    );
  }

  /// Loads the path [relation] on those of [models] that lack its first
  /// relation, and the rest of it under the others, as Laravel's `loadMissingRelation`.
  @internal
  static Future<void> loadMissingOn(List<Model> models, String relation) async {
    if (models.isEmpty) {
      return;
    }
    final modelDefinition = models.first.modelDefinition;
    if (models.any((m) => !identical(m.modelDefinition, modelDefinition))) {
      for (final group in _byDefinition(models)) {
        await loadMissingOn(group, relation);
      }
      return;
    }
    final (:root, :nested) = _rootOf(relation);
    final lacking = <Model>[];
    final having = <Model>[];
    for (final model in models) {
      (model.relationLoaded(root) ? having : lacking).add(model);
    }
    // A list can hold models of more than one database.
    final byDatabase = <DatabaseManager, List<Model>>{};
    for (final model in lacking) {
      byDatabase.putIfAbsent(model.database, () => []).add(model);
    }
    for (final MapEntry(key: db, value: group) in byDatabase.entries) {
      await modelDefinition.eagerLoad(group, [relation], db: db);
    }
    if (nested == null || having.isEmpty) {
      return;
    }
    // Of a MorphTo each type has relations of its own.
    final children = modelDefinition.requireRelation(root).loadedModels(having);
    for (final group in _byDefinition(children)) {
      await loadMissingOn(group, nested);
    }
  }

  /// Each of [models] once, in lists of one definition each.
  static Iterable<List<Model>> _byDefinition(Iterable<Model> models) {
    final groups = <ModelDefinition<Model>, Set<Model>>{};
    for (final model in models) {
      groups.putIfAbsent(model.modelDefinition, Set<Model>.identity).add(model);
    }
    return [
      for (final group in groups.values) [...group],
    ];
  }

  /// Attaches [related] through a `BelongsToMany` relation [name].
  Future<void> attach(
    String name,
    Object ids, {
    Map<String, Object?> pivot = const {},
  }) {
    final relation = modelDefinition.requireRelation(name);
    if (relation is! BelongsToMany<Model>) {
      throw StateError('Relation [$name] is not BelongsToMany.');
    }
    return relation.attach(this, database, ids, pivot);
  }

  /// Detaches [ids] (or all) through a `BelongsToMany` relation [name].
  Future<int> detach(String name, [Object? ids]) {
    final relation = modelDefinition.requireRelation(name);
    if (relation is! BelongsToMany<Model>) {
      throw StateError('Relation [$name] is not BelongsToMany.');
    }
    return relation.detach(this, database, ids);
  }

  BelongsToMany<Model> _pivotRelation(String name) {
    final relation = modelDefinition.requireRelation(name);
    if (relation is! BelongsToMany<Model>) {
      throw StateError('Relation [$name] is not BelongsToMany.');
    }
    return relation;
  }

  /// [sync] that leaves the other rows.
  Future<Map<String, List<Object?>>> syncWithoutDetaching(
    String name,
    Object ids,
  ) => _pivotRelation(name).syncWithoutDetaching(this, database, ids);

  /// Attaches the [ids] that are not attached, detaches those that are.
  Future<Map<String, List<Object?>>> toggle(String name, Object ids) =>
      _pivotRelation(name).toggle(this, database, ids);

  /// Updates the pivot row of [id], a key or a model.
  Future<int> updateExistingPivot(
    String name,
    Object id,
    Map<String, Object?> attributes,
  ) => _pivotRelation(name).updateExistingPivot(this, database, id, attributes);

  /// Syncs pivot rows through a `BelongsToMany` relation [name].
  Future<Map<String, List<Object?>>> sync(
    String name,
    Object ids, {
    bool detaching = true,
  }) {
    final relation = modelDefinition.requireRelation(name);
    if (relation is! BelongsToMany<Model>) {
      throw StateError('Relation [$name] is not BelongsToMany.');
    }
    return relation.sync(this, database, ids, detaching: detaching);
  }

  // ---------------------------------------------------------------------------
  // Events
  // ---------------------------------------------------------------------------

  /// Whether nobody hears the events of this model now. Asked at each event:
  /// an observer may turn them off for the next.
  ///
  /// An event before a write that nobody hears still takes its turn
  /// (`await null`): what the caller sets on the model right after an
  /// unawaited `save()` is part of that save, as with an observer.
  bool get _unheard => modelDefinition.observers.isEmpty || !_eventsEnabled;

  Future<bool> _fire(ModelEvent event) async {
    if (!_eventsEnabled) {
      return true;
    }
    for (final observer in modelDefinition.observers) {
      final result = await observer.handle(event, this);
      if (result == false) {
        return false;
      }
    }
    return true;
  }

  Future<bool> _fireEvent(ModelEvent event) {
    final allowed = _allowed;
    if (allowed != null && _unheard) {
      return allowed;
    }
    return _fire(event);
  }

  /// What [fireEvent] returns when nobody observes, while [fireRetrieved]
  /// calls it: set and cleared within that one synchronous call.
  static Future<bool>? _allowed;

  /// Whether one of [models], just read, does anything for `retrieved`.
  @internal
  static bool anyHearsRetrieved(List<Model> models) {
    for (final model in models) {
      if (!_ModelClass.of(model).fires ||
          model.modelDefinition.observers.isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  /// Fires `retrieved` on [model], one of many a query read. Returns null
  /// when there is nothing to wait for, without making a future (#750).
  /// [allowed] is a future of `true` that the query made in its own zone,
  /// for an overridden [fireEvent] that waits for `super.fireEvent`.
  @internal
  static Future<bool>? fireRetrieved(Model model, Future<bool> allowed) {
    _allowed = allowed;
    try {
      final fired = model.fireEvent(ModelEvent.retrieved);
      return identical(fired, allowed) ? null : fired;
    } finally {
      _allowed = null;
    }
  }

  /// Runs [body] with model events disabled: those of this instance, until
  /// the last of the calls that run at once is done.
  Future<R> withoutEvents<R>(Future<R> Function() body) async {
    _eventsOff[this] = (_eventsOff[this] ?? 0) + 1;
    try {
      return await body();
    } finally {
      final others = _eventsOff[this]! - 1;
      _eventsOff[this] = others == 0 ? null : others;
    }
  }

  // ---------------------------------------------------------------------------
  // Serialization
  // ---------------------------------------------------------------------------

  /// Hides [attributes] from [toJson] for this instance.
  Model makeHidden(List<String> attributes) {
    (_hiddenExtra ??= {}).addAll(attributes);
    _visibleExtra?.removeAll(attributes);
    return this;
  }

  /// Shows [attributes] in [toJson] for this instance, even when hidden.
  ///
  /// As Eloquent's `makeVisible`: the attributes are no longer hidden, and
  /// they join the model's `visible` list only when it has one. A model
  /// without a `visible` list keeps showing every other attribute.
  Model makeVisible(List<String> attributes) {
    (_visibleExtra ??= {}).addAll(attributes);
    _hiddenExtra?.removeAll(attributes);
    return this;
  }

  /// Adds the accessors [attributes] to [toJson] for this instance.
  Model append(List<String> attributes) {
    (_appendsExtra ??= {}).addAll(attributes);
    return this;
  }

  /// Attributes with casts applied (no hidden filtering).
  Map<String, Object?> toMap() => {
    for (final key in _attributes.keys) key: getAttr<Object?>(key),
  };

  Map<String, Object?> _toJson() {
    final open = _jsonOpen;
    if (open != null) {
      return _toJsonOnce(open);
    }
    if (_jsonDepth > 0) {
      return _toJsonMap();
    }
    try {
      return _toJsonMap();
    } catch (_) {
      if (!_jsonLoops) {
        rethrow;
      }
    }
    // Found far below: begun again, so the first model met a second time
    // is the one written without its relations. By the outermost model, when
    // that one writes itself ([writeJson]).
    _jsonLoops = false;
    if (_jsonDirect) {
      throw StateError('The loaded relations of [$runtimeType] have no end.');
    }
    try {
      return _toJsonOnce(_jsonOpen = Set.identity());
    } finally {
      _jsonOpen = null;
    }
  }

  /// [_toJsonMap] with the models being written kept in [open].
  Map<String, Object?> _toJsonOnce(Set<Model> open) {
    if (open.add(this)) {
      try {
        return _toJsonMap();
      } finally {
        open.remove(this);
      }
    }
    if (!_jsonAgain.add(this)) {
      throw StateError(
        'The appended attributes of [$runtimeType] lead back to it, so its '
        'JSON would have no end. Hide one of them (makeHidden).',
      );
    }
    try {
      return _toJsonMap(relations: false);
    } finally {
      _jsonAgain.remove(this);
    }
  }

  Map<String, Object?> _toJsonMap({bool relations = true}) {
    final visible = _visibleNames;
    final hidden = _hiddenNames;
    bool show(String key) => _shows(key, visible, hidden);

    // When every attribute shows, a copy of them in one block, in which only
    // the values JSON writes differently are written over (#750). A shared
    // map does not change while an accessor or a cast runs.
    final attributes = _attributes;
    final copied = _attributesShared && visible.isEmpty && hidden.isEmpty;
    final result = copied
        ? Map<String, Object?>.of(attributes)
        : <String, Object?>{};
    for (final MapEntry(:key, value: raw) in attributes.entries) {
      if (copied || show(key)) {
        final value = _serializeAttribute(key, raw);
        if (!copied || !identical(value, raw)) {
          result[key] = value;
        }
      }
    }
    if (_appendedNames case final appends?) {
      for (final key in appends) {
        if (show(key)) {
          result[key] = _serializeHeld(getAttr<Object?>(key));
        }
      }
    }
    if (!relations) {
      return result;
    }
    final snake = modelDefinition.snakeAttributes ?? snakeAttributes;
    for (final entry in _relations.entries) {
      if (show(entry.key)) {
        result[snake ? _snake(entry.key) : entry.key] = _serializeHeld(
          entry.value,
        );
      }
    }
    if (pivot case final pivot? when show('pivot')) {
      result['pivot'] = _pivotJson(pivot);
    }
    return result;
  }

  /// [pivot] with its timestamps as dates when it has a `created_at`, as
  /// Laravel's pivot model writes them (`AsPivot::hasTimestampAttributes`),
  /// and its other columns as they are.
  static Map<String, Object?> _pivotJson(Map<String, Object?> pivot) =>
      pivot.containsKey('created_at')
      ? {
          for (final MapEntry(:key, :value) in pivot.entries)
            key: key == 'created_at' || key == 'updated_at'
                ? switch (value) {
                    final String text => _timestampJson(text),
                    final DatabaseDateTime date => jsonDate(date.plain),
                    _ => value,
                  }
                : value,
        }
      : pivot;

  /// The names `toJson` is held to, or none when every one shows. What
  /// `makeVisible` named joins the `visible` list of a model that has one.
  /// Without such a list every attribute is visible, and the names must not
  /// become a list of their own (`HidesAttributes::makeVisible`).
  Set<String> get _visibleNames => modelDefinition.visible.isEmpty
      ? const <String>{}
      : {...modelDefinition.visible, ...?_visibleExtra};

  /// The names `toJson` leaves out: the definition's list itself when
  /// nothing was hidden or shown on this instance, rather than a new set
  /// per model.
  Iterable<String> get _hiddenNames =>
      _hiddenExtra == null && _visibleExtra == null
      ? modelDefinition.hidden
      : ({...modelDefinition.hidden, ...?_hiddenExtra}
          ..removeAll(_visibleExtra ?? const <String>{}));

  /// The names `toJson` adds, or null for none.
  Set<String>? get _appendedNames =>
      modelDefinition.appends.isEmpty && _appendsExtra == null
      ? null
      : {...modelDefinition.appends, ...?_appendsExtra};

  static bool _shows(
    String key,
    Set<String> visible,
    Iterable<String> hidden,
  ) => (visible.isEmpty || visible.contains(key)) && !hidden.contains(key);

  /// [key] as `toJson` writes it. A [Cast.dateTimeFormat] attribute, and a
  /// [Cast.dateTimeIn] or [Cast.dateIn] attribute with a format, is
  /// formatted unless an accessor replaces it: Laravel skips the cast of a
  /// mutated attribute (`addCastAttributesToArray`).
  ///
  /// A date the driver gave as SQL text (MySQL, MariaDB, SQLite), [raw],
  /// is cast to a `DateTime` only to be written as `jsonDate`: its text is
  /// rewritten instead, without [getAttr] (as Laravel's `attributesToArray`
  /// reads a cast date without `getAttribute`), and any other text goes the
  /// long way. The timestamps the model writes go out the same without a
  /// cast. The cast and the accessors are read from the definition
  /// each time, so a change to them after it was built counts (#750).
  Object? _serializeAttribute(String key, Object? raw) {
    if (raw is String) {
      final cast = modelDefinition.casts[key];
      if ((cast is DateTimeCast || cast is DateCast) &&
          !modelDefinition.accessors.containsKey(key)) {
        final json = _jsonOfSqlDate(raw, dateOnly: cast is DateCast);
        if (json != null) {
          return json;
        }
      }
    }
    final value = getAttr<Object?>(key);
    if (value is DateTime && !modelDefinition.accessors.containsKey(key)) {
      final formatted = switch (modelDefinition.casts[key]) {
        final DateTimeFormatCast cast => cast.serialize(value),
        final ZonedDateTimeCast cast => cast.serialize(value),
        final ZonedDateCast cast => cast.serialize(value),
        _ => null,
      };
      if (formatted != null) {
        return formatted;
      }
    }
    // The driver's text of a timestamp the model writes, as the DateTime it
    // held before the row was read again.
    if (value is String &&
        identical(value, raw) &&
        _isTimestamp(key) &&
        modelDefinition.casts[key] == null &&
        !modelDefinition.accessors.containsKey(key)) {
      return _timestampJson(value);
    }
    return _serialize(value);
  }

  /// The driver's text of a timestamp, [value], as JSON has the date.
  static Object? _timestampJson(String value) =>
      _jsonOfSqlDate(value, dateOnly: false) ??
      _serialize(
        // With an offset. Anything else that reads as a date (a zero date, a
        // number) would come out as another one.
        _sqlDateStart.hasMatch(value) ? parseDateTime(value) ?? value : value,
      );

  static final RegExp _sqlDateStart = RegExp(
    r'^[0-9]{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01])[ T][0-9]{2}:',
  );

  /// `jsonDate(parseDateTime(text))`, or of its day alone when [dateOnly]
  /// (`Cast.date`), for `Y-m-d` and `Y-m-d H:i:s` (or with `T`) with a
  /// fraction of one to six digits: the date's fields copied into
  /// `Y-m-dTH:i:s.uZ`. Null for any other text, a field out of range among
  /// it (which [parseDateTime] carries over), for the cast to read.
  static String? _jsonOfSqlDate(String text, {required bool dateOnly}) {
    final length = text.length;
    if (length != 10 && (length < 19 || length == 20 || length > 26) ||
        text.codeUnitAt(4) != 0x2D ||
        text.codeUnitAt(7) != 0x2D) {
      return null;
    }
    // Copy digits as we check them. Only digit positions change, and every
    // successful call writes them all, even after a partial, rejected date.
    final out = _sqlDateUnits;
    final year = _copySqlDigits(text, out, 0, 4);
    final month = _copySqlDigits(text, out, 5, 2);
    final day = _copySqlDigits(text, out, 8, 2);
    if (year < 0 || month < 1 || month > 12 || day < 1) {
      return null;
    }
    final days = month == 2
        ? (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28)
        : const [31, 0, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1];
    if (day > days) {
      return null;
    }
    if (length > 10) {
      final separator = text.codeUnitAt(10);
      if (separator != 0x20 && separator != 0x54 ||
          text.codeUnitAt(13) != 0x3A ||
          text.codeUnitAt(16) != 0x3A) {
        return null;
      }
      final hour = _copySqlDigits(text, out, 11, 2);
      final minute = _copySqlDigits(text, out, 14, 2);
      final second = _copySqlDigits(text, out, 17, 2);
      if (hour < 0 || hour > 23 || minute < 0 || minute > 59) {
        return null;
      }
      if (second < 0 || second > 59) {
        return null;
      }
      if (length > 19 &&
          (text.codeUnitAt(19) != 0x2E ||
              _copySqlDigits(text, out, 20, length - 20) < 0)) {
        return null;
      }
    }
    if (dateOnly || length == 10) {
      out[11] = out[12] = 0x30;
      out[14] = out[15] = 0x30;
      out[17] = out[18] = 0x30;
    }
    // Right-pad the fractional seconds to six digits.
    final padFrom = dateOnly || length <= 19 ? 20 : length;
    for (var at = padFrom; at < 26; at++) {
      out[at] = 0x30;
    }
    return String.fromCharCodes(out);
  }

  /// `0000-00-00T00:00:00.000000Z`, whose digits [_jsonOfSqlDate] writes.
  static final Uint8List _sqlDateUnits = Uint8List.fromList(
    '0000-00-00T00:00:00.000000Z'.codeUnits,
  );

  /// Copies [count] ASCII digits from [text] into [out] at the same offset
  /// and returns their value, or -1 on the first non-digit.
  static int _copySqlDigits(String text, Uint8List out, int start, int count) {
    var value = 0;
    for (var at = start; at < start + count; at++) {
      final unit = text.codeUnitAt(at);
      final digit = unit - 0x30;
      if (digit < 0 || digit > 9) {
        return -1;
      }
      out[at] = unit;
      value = value * 10 + digit;
    }
    return value;
  }

  /// Writes [model] to [out] as the JSON of its [toJson], without building
  /// that map; false, with [out] to be taken back to where it was, for a
  /// model that has to go through it.
  @internal
  static bool writeJson(Model model, JsonUtf8Writer out) {
    final outer = _jsonDirect;
    _jsonDirect = true;
    try {
      return _writeModel(model, out);
    } finally {
      _jsonDirect = outer;
    }
  }

  bool get _usesFrameworkJson =>
      toJson == super.toJson && getAttr == super.getAttr;
  bool get _usesFrameworkHydration => hydrateFrom == super.hydrateFrom;
  bool get _usesFrameworkEvents => fireEvent == super.fireEvent;

  /// Laravel's `Str::snake` on a relation name, kept once per name.
  static String _snake(String name) => _snakeNames.putIfAbsent(
    name,
    () => name
        .replaceAllMapped(RegExp('(.)(?=[A-Z])'), (m) => '${m[1]}_')
        .toLowerCase(),
  );
  static final Map<String, String> _snakeNames = <String, String>{};

  /// [value], a relation or an append of this model, as [_serialize] writes
  /// it. Relations that lead back to this model would be written without an
  /// end: from [_jsonLoopDepth] on the models on the way are kept, and one
  /// met again ends the writing, which [toJson] begins anew. A loop always
  /// gets there, and the JSON of an ordinary answer keeps nothing.
  Object? _serializeHeld(Object? value) {
    if (value == null) {
      return null;
    }
    if (_jsonOpen != null) {
      return _serialize(value);
    }
    final deep = _jsonDepth >= _jsonLoopDepth;
    if (deep && !_jsonDeep.add(this)) {
      _jsonLoops = true;
      throw StateError(
        'The loaded relations of [$runtimeType] lead back to it.',
      );
    }
    _jsonDepth++;
    try {
      return _serialize(value);
    } finally {
      _jsonDepth--;
      if (deep) {
        _jsonDeep.remove(this);
      }
    }
  }

  static const int _jsonLoopDepth = 64;
  static int _jsonDepth = 0;
  static final Set<Model> _jsonDeep = Set.identity();

  // Whether [_jsonDeep] met a model again, and the models being written
  // from then on: those with their relations, and those without.
  static bool _jsonLoops = false;
  static Set<Model>? _jsonOpen;
  static final Set<Model> _jsonAgain = Set.identity();

  // Whether a model writes itself now: a loop below it is begun again by
  // its `toJson`, which the writer falls back to, not by one on the way.
  static bool _jsonDirect = false;

  /// A value as `toJson` writes it, through collections: a [Model] (also
  /// inside any `Iterable` or string-keyed `Map`, at any depth) becomes its
  /// `toJson`, a [DateTime] its JSON date, an [Enum] its name, a [BigInt] its
  /// text. Laravel's `toArray` does the same through `Arrayable` collections
  /// and arrays.
  /// Any other [JsonSerializable] keeps its own `toJson`, even when it is an
  /// `Iterable` (as Laravel calls an `Arrayable`'s own `toArray`).
  static Object? _serialize(Object? value) => switch (value) {
    Model() => value.toJson(),
    JsonSerializable() => value.toJson(),
    DateTime() => jsonDate(value),
    Enum() => value.name,
    BigInt() => '$value',
    RawExpression() => value.sql,
    Map<String, Object?>() => {
      for (final MapEntry(:key, :value) in value.entries)
        key: _serialize(value),
    },
    Iterable<Object?>() => [for (final item in value) _serialize(item)],
    null || String() || num() || bool() => value,
    _ => pgValueText(value) ?? value,
  };

  @override
  Response toResponse(Request request) =>
      switch (encodeModelJson(this, Response.jsonValue)) {
        final bytes? => Response.bytes(bytes, contentType: 'application/json'),
        // Also where it failed: what `toJson` throws reaches the handler as it
        // is, not inside a JsonUnsupportedObjectError.
        null => Response.json(toJson()),
      };

  @override
  String toString() => '$runtimeType(${modelDefinition.primaryKey}: $key)';

  static DateTime _now() => Clock.now().toUtc();

  /// [values] as written to the row: under the model's `dateFormat`, an
  /// uncast timestamp ([ModelDefinition.createdAt], `updatedAt`,
  /// `deletedAt`) holding a [DateTime] is written in that format, while the
  /// model keeps the [DateTime], as a fresh read gives it.
  Map<String, Object?> _forWrite(Map<String, Object?> values) {
    final format = modelDefinition.dateFormat;
    if (format == null) {
      return values;
    }
    return {
      for (final MapEntry(:key, :value) in values.entries)
        key:
            value is DateTime &&
                modelDefinition.casts[key] == null &&
                _isTimestamp(key)
            ? formatPhpDate(value, format)
            : value,
    };
  }
}

/// Base for "not found" model errors (kept separate from HTTP so it can be
/// mapped by the exception handler).
class RecordNotFound implements Exception {
  /// A not found error with [message].
  const RecordNotFound(this.message);

  /// What was not found.
  final String message;
  @override
  String toString() => message;
}

/// Convenience alias used by generated code.
typedef Models<T extends Model> = ModelCollection<T>;

/// The names a [Model] was given beyond those of its definition.
final class _OwnNames {
  Set<String>? hidden;
  Set<String>? visible;
  Set<String>? appends;
}

/// What a [Model] keeps for its writes alone, made by the first of them.
final class _Writes {
  /// What the row holds, from the moment a save or increment wrote it until
  /// its observers have run and `_original` takes it: they still see the
  /// state before the write, while a save, increment or
  /// [Model.keyForSaveQuery] in one of them goes by the row. Null otherwise.
  /// Replaced, never changed in place, as `_original` is.
  Map<String, Object?>? written;

  /// Columns written by a save whose observer then threw: the row holds
  /// the value or, when a transaction rolled back, the one before. The next
  /// save writes them whatever they are.
  Set<String> unsure = const {};

  /// The keys the row may have after such a save changed it: the one from
  /// before and the new one. [Model._findRow] asks the database which. Null
  /// when the key is known.
  Set<Object?>? unsureKeys;

  /// The keys the row had and got in the writes whose observers are running,
  /// [writing] of them, one inside the other. When one throws, a rollback
  /// can have put the row back to any of them.
  Set<Object?> keysWritten = const {};
  int writing = 0;

  /// The columns written meanwhile by the inner ones: a rollback takes them
  /// back too.
  Set<String> columnsWritten = const {};

  /// The insert that is on its way.
  _PendingInsert? inserting;

  /// What the last save changed ([Model.getChanges]).
  Map<String, Object?> changes = const {};

  /// Whether a [Model.forceDelete] is at its delete.
  bool isForceDeleting = false;

  /// Whether the [Model.save] that begins now is that of [Model.restore],
  /// which inserts nothing.
  bool isRestoring = false;
}

/// An insert that a [Model.save] has sent.
final class _PendingInsert {
  _PendingInsert(this.transaction, this.values);

  /// The level it is part of ([DatabaseManager.transactionOn]).
  final Object? transaction;

  /// What the row holds once it is there, but for the key the database makes.
  final Map<String, Object?> values;

  /// Made by another save that waits for it, and completed once it has ended,
  /// also when it was refused: its error belongs to the save that sent it, and
  /// would not reach one in another error zone.
  Completer<void>? waited;

  /// Its error, unless the database refused it.
  (Object, StackTrace)? failure;
}
