import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:daravel/daravel.dart';

import 'activity.dart';
import 'activity_log.dart';
import 'log_options.dart';

/// Logs a model's changes (Spatie's `LogsActivity` trait). Daravel has no
/// boot hooks, so the model also lists an [ActivityLogObserver]:
///
/// ```dart
/// final class Assessment extends Model with LogsActivity {
///   static final ModelDefinition<Assessment> definition = ModelDefinition(
///     table: 'assessments',
///     factory: Assessment.new,
///     observers: [ActivityLogObserver<Assessment>()],
///   );
///
///   @override
///   LogOptions get activitylogOptions =>
///       LogOptions.defaults().logOnly(['score', 'status']).logOnlyDirty();
/// }
/// ```
base mixin LogsActivity on Model {
  /// What to record (Spatie's `getActivitylogOptions()`).
  LogOptions get activitylogOptions;

  bool _loggingEnabled = true;

  /// Whether this instance's events are logged ([disableLogging]).
  bool get enableLoggingModelsEvents => _loggingEnabled;

  /// Stops logging this instance's events.
  LogsActivity disableLogging() {
    _loggingEnabled = false;
    return this;
  }

  /// Logs the model's activity again after `disableLogging`.
  LogsActivity enableLogging() {
    _loggingEnabled = true;
    return this;
  }

  /// The activities about this model.
  ModelQuery<Activity> activities() => Activity.query().forSubject(this);

  /// Changes an activity about this model before it is saved.
  void tapActivity(Activity activity, String eventName) {}
}

/// The activities a model caused (Spatie's `CausesActivity`), typically a
/// user.
base mixin CausesActivity on Model {
  /// The activities this model caused.
  ModelQuery<Activity> actions() => Activity.query().causedBy(this);
}

/// Records the events of a [LogsActivity] model: `created`, `updated`,
/// `deleted`, and `restored` when it soft deletes, as Spatie does.
/// [recordEvents] replaces that list (Spatie's `$recordEvents`) and
/// [doNotRecordEvents] removes from it.
///
/// The activity is written in the model's transaction, so a rollback
/// removes it with the change it describes.
///
/// The causer is looked up before the model's row is written: when the
/// user cannot be read, the write fails with nothing written, so a client
/// that sends the request again does not make the change twice.
final class ActivityLogObserver<T extends Model> extends ModelObserver<T> {
  /// Logs the lifecycle events of models using `LogsActivity`.
  const ActivityLogObserver({
    this.recordEvents,
    this.doNotRecordEvents = const [],
  });

  /// The events logged; every one when null.
  final List<String>? recordEvents;

  /// Events never logged.
  final List<String> doNotRecordEvents;

  static final Expando<Map<String, Object?>> _oldAttributes = Expando();

  /// The causer of each event under way, found before the row was written.
  static final Expando<Map<String, ({Model? model})>> _causers = Expando();

  /// The events logged for [model].
  List<String> eventsToBeRecorded(Model model) => [
    for (final event
        in recordEvents ??
            [
              'created',
              'updated',
              'deleted',
              if (model.modelDefinition.softDeletes) 'restored',
            ])
      if (!doNotRecordEvents.contains(event)) event,
  ];

  static LogsActivity _logging(Model model) => model is LogsActivity
      ? model
      : throw StateError(
          'ActivityLogObserver is listed on ${model.runtimeType}, which does '
          'not mix in LogsActivity.',
        );

  @override
  Future<bool?> creating(T model) => _findCauser(model, 'created');

  @override
  Future<bool?> deleting(T model) => _findCauser(model, 'deleted');

  /// `deleted` for Spatie: Laravel fires `deleting` and `deleted` for a
  /// `forceDelete()` too, Daravel events of their own.
  @override
  Future<bool?> forceDeleting(T model) => _findCauser(model, 'deleted');

  @override
  Future<bool?> restoring(T model) => _findCauser(model, 'restored');

  /// Keeps the values before the update, read from [Model.original] when
  /// `updating` runs. By `updated` the original still holds them, as in
  /// Laravel, but an `updated` observer that ran first and saved the model
  /// again has synced it.
  @override
  Future<bool?> updating(T model) async {
    await _findCauser(model, 'updated');
    if (eventsToBeRecorded(model).contains('updated')) {
      final before = model.modelDefinition.factory()
        ..hydrateFrom(Map.of(model.original));
      _oldAttributes[model] = await logChanges(
        before,
        _logging(model).activitylogOptions,
      );
    }
    return null;
  }

  @override
  Future<bool?> created(T model) => _record(model, 'created');

  @override
  Future<bool?> updated(T model) => _record(model, 'updated');

  @override
  Future<bool?> deleted(T model) => _record(model, 'deleted');

  @override
  Future<bool?> forceDeleted(T model) => _record(model, 'deleted');

  @override
  Future<bool?> restored(T model) => _record(model, 'restored');

  /// Looks the causer of [event] up before the row is written, when the
  /// event will be logged. What is kept is used by [_record], so a guard
  /// that does not keep its user is not asked again after the write.
  Future<bool?> _findCauser(T model, String event) async {
    // Of a write that failed after this, and was never recorded.
    _causers[model]?.remove(event);
    if (!eventsToBeRecorded(model).contains(event)) {
      return null;
    }
    final logging = _logging(model);
    final definition = model.modelDefinition;
    final changed = {
      ...model.getDirty().keys,
      // Set once the observers have run.
      if (definition.timestamps) definition.updatedAt,
    };
    // An insert is always asked for: it writes a key and timestamps the
    // model does not hold yet.
    if (event == 'created'
        ? !_logs(logging)
        : !_shouldLogEvent(
            logging,
            event,
            logging.activitylogOptions,
            changed,
          )) {
      return null;
    }
    final outer = Zone.current[_Lookup.key] as _Lookup?;
    for (var under = outer; under != null; under = under.outer) {
      if (under.isFor(model, event)) {
        under.askedItself = true;
        throw under;
      }
    }
    final lookup = _Lookup(model.runtimeType, event, outer);
    try {
      final causer = await runZoned(
        ActivityLog.resolveCauser,
        zoneValues: {_Lookup.key: lookup},
      );
      if (!lookup.askedItself) {
        (_causers[model] ??= {})[event] = (model: causer);
      }
    } on Object {
      if (!lookup.askedItself) {
        rethrow;
      }
    } finally {
      lookup.done = true;
    }
    return null;
  }

  /// Also in cancelled work: the change is made, and must not be missing.
  Future<bool?> _record(T model, String event) =>
      CancellationToken.uncancellable(() => _write(model, event));

  Future<bool?> _write(T model, String event) async {
    final causer = _causers[model]?.remove(event);
    if (!eventsToBeRecorded(model).contains(event)) {
      return null;
    }
    final logging = _logging(model);
    final options = logging.activitylogOptions;
    final old = _oldAttributes[model];
    _oldAttributes[model] = null;
    // What Laravel's getDirty() holds during these events: every attribute
    // on `created` (nothing is original yet), what the update wrote on
    // `updated`.
    final changed = event == 'created'
        ? model.attributes.keys
        : model.getChanges().keys;
    if (!_shouldLogEvent(logging, event, options, changed)) {
      return null;
    }
    final changes = await attributeValuesToBeLogged(
      model,
      event,
      options,
      oldAttributes: old ?? const {},
      events: eventsToBeRecorded(model),
    );
    final description = options.descriptionForEvent?.call(event) ?? event;
    if (description.isEmpty) {
      return null;
    }
    final empty = _isEmpty(changes['attributes']) && _isEmpty(changes['old']);
    if (empty && !options.submitsEmptyLogs) {
      return null;
    }
    final logger = activity(options.logName)
        .event(event)
        .performedOn(model)
        .withProperties(changes);
    if (causer != null) {
      causer.model == null
          ? logger.causedByAnonymous()
          : logger.causedBy(causer.model);
    }
    await logger.log(description);
    return null;
  }

  static bool _logs(LogsActivity model) =>
      model.enableLoggingModelsEvents && !ActivityLog.disabled;

  static bool _isEmpty(Object? value) =>
      value == null || (value is Map && value.isEmpty);

  /// Whether [event] is logged for a write of the columns [changed].
  bool _shouldLogEvent(
    LogsActivity model,
    String event,
    LogOptions options,
    Iterable<String> changed,
  ) {
    if (!_logs(model)) {
      return false;
    }
    if (event != 'created' && event != 'updated') {
      return true;
    }
    final definition = model.modelDefinition;
    // A restore saves deleted_at alone; `restored` describes it.
    if (definition.softDeletes &&
        changed.contains(definition.deletedAt) &&
        changed.length == 1) {
      return false;
    }
    return changed.any((key) => !options.ignoredChanges.contains(key));
  }
}

/// A causer being looked up before a write.
///
/// A guard may write a logged model while it finds the user (an account made
/// at the first visit). The look-up then asks the guard, which finds no row
/// yet and writes again, without end. The write inside throws the look-up
/// it repeats: that ends the guard's second try before it writes, the first
/// write goes on, and its activity asks for the causer after it, when the
/// guard finds the row.
final class _Lookup extends Error {
  _Lookup(this._model, this._event, this.outer);

  static const Object key = #daravelActivityLogLookup;

  final Type _model;
  final String _event;

  /// The look-up this one runs in.
  final _Lookup? outer;

  /// Whether the guard came back to the write this look-up is for.
  bool askedItself = false;

  /// Work the guard left running keeps the zone after the look-up.
  bool done = false;

  bool isFor(Model model, String event) =>
      !done && model.runtimeType == _model && event == _event;
}

/// The `attributes` (and on updates `old`) Spatie stores for [event]
/// (`attributeValuesToBeLogged`): the logged attributes as the database
/// holds them after the change, read again as Spatie does (`fresh()`), so
/// defaults filled by the database are included.
Future<Map<String, Object?>> attributeValuesToBeLogged(
  Model model,
  String event,
  LogOptions options, {
  Map<String, Object?> oldAttributes = const {},
  List<String> events = const ['created', 'updated', 'deleted'],
}) async {
  if (attributesToBeLogged(model, options).isEmpty) {
    return {};
  }
  final source = model.exists ? await model.fresh() ?? model : model;
  var attributes = await logChanges(source, options);
  Map<String, Object?>? old;
  if (events.contains('updated') && event == 'updated') {
    old = {for (final key in attributes.keys) key: null, ...oldAttributes};
  }
  if (options.onlyDirty && old != null) {
    final before = old;
    attributes = {
      for (final MapEntry(:key, :value) in attributes.entries)
        if (!before.containsKey(key) ||
            !const DeepCollectionEquality().equals(value, before[key]))
          key: value,
    };
    old = {
      for (final key in attributes.keys)
        if (before.containsKey(key)) key: before[key],
    };
  }
  if (events.contains('deleted') && event == 'deleted') {
    // What the model holds is logged (read again if it still exists), but
    // its key is the one its row was deleted by, as `subject_id` is.
    final primaryKey = model.modelDefinition.primaryKey;
    if (attributes.containsKey(primaryKey)) {
      attributes = {...attributes, primaryKey: model.keyForSaveQuery};
    }
    return {'old': attributes};
  }
  return {'attributes': attributes, 'old': ?old};
}

/// The attributes [options] log for [model] (Spatie's
/// `attributesToBeLogged`), in order and without repeats.
List<String> attributesToBeLogged(Model model, LogOptions options) {
  final definition = model.modelDefinition;
  final attributes = <String>{};
  if (options.logsFillable) {
    attributes.addAll(definition.fillable);
  }
  if (options.logsUnguarded && !definition.guarded.contains('*')) {
    attributes.addAll(
      model.attributes.keys.where((key) => !definition.guarded.contains(key)),
    );
  }
  if (options.attributes.isNotEmpty) {
    attributes.addAll(options.attributes.where((name) => name != '*'));
    if (options.attributes.contains('*')) {
      attributes.addAll(model.attributes.keys);
    }
  }
  attributes.removeAll(options.exceptAttributes);
  return attributes.toList();
}

/// The values of the logged attributes of [model] (Spatie's `logChanges`):
/// casts and accessors applied, dates as Laravel serializes them
/// (`2026-01-02T03:04:05.000000Z`), enums as stored.
Future<Map<String, Object?>> logChanges(Model model, LogOptions options) async {
  final changes = <String, Object?>{};
  for (final attribute in attributesToBeLogged(model, options)) {
    if (attribute.contains('->')) {
      _setPath(
        changes,
        attribute.replaceAll('->', '.').split('.'),
        _jsonValue(model, attribute),
      );
      continue;
    }
    if (attribute.contains('.')) {
      for (final MapEntry(:key, :value) in (await _relatedValue(
        model,
        attribute,
      )).entries) {
        changes.putIfAbsent(key, () => value);
      }
      continue;
    }
    changes[attribute] = _value(
      model,
      attribute,
      raw: options.rawValues.contains(attribute),
    );
  }
  return changes;
}

/// [attribute] as the model gives it, or PostgreSQL's `infinity` as its text
/// where a date cast refuses it: the row is already written when this is
/// read, and what was written must be logged.
Object? _attribute(Model model, String attribute) {
  try {
    return model.getAttr<Object?>(attribute);
  } on FormatException {
    final raw = model.attributes[attribute];
    if (raw == 'infinity' || raw == '-infinity') {
      return raw;
    }
    rethrow;
  }
}

Object? _value(Model model, String attribute, {bool raw = false}) {
  final value = raw
      ? _rawValue(model, attribute)
      : _attribute(model, attribute);
  if (value == null) {
    return null;
  }
  if (_isDate(model.modelDefinition, attribute)) {
    final date = value is DateTime ? value : parseDateTime(value);
    return date == null
        ? value
        : jsonDate(date is DatabaseDateTime ? date.plain : date);
  }
  if (value is DateTime) {
    return jsonDate(value);
  }
  if (value is Enum) {
    return model.attributes[attribute];
  }
  return value;
}

/// [attribute] as stored. Of a JSON column that is its text, which PHP reads
/// from every database (`getAttributeFromArray`); the PostgreSQL driver gives
/// the value decoded.
Object? _rawValue(Model model, String attribute) {
  final value = model.attributes[attribute];
  return switch (model.modelDefinition.casts[attribute]) {
    // It leaves JSON text as it is.
    final JsonCast json => json.set(value),
    _ => value is Map ? jsonEncode(value) : value,
  };
}

bool _isDate(ModelDefinition<Model> definition, String attribute) =>
    (definition.timestamps &&
        (attribute == definition.createdAt ||
            attribute == definition.updatedAt)) ||
    (definition.softDeletes && attribute == definition.deletedAt) ||
    definition.casts[attribute] is DateTimeCast ||
    definition.casts[attribute] is DateCast;

/// `author.name` or `author.company.name`: the relations are loaded when
/// they were not.
Future<Map<String, Object?>> _relatedValue(
  Model model,
  String attribute,
) async {
  final names = attribute.split('.');
  final column = names.removeLast();
  Model? current = model;
  final path = <String>[];
  for (final name in names) {
    final relation = _relationName(current!, name);
    path.add(relation);
    if (!current.relationLoaded(relation)) {
      await current.load(relation);
    }
    current = current.related<Model?>(relation);
    if (current == null) {
      break;
    }
  }
  final value = current == null ? null : _attribute(current, column);
  return {
    [...path, column].join('.'): value is DateTime ? jsonDate(value) : value,
  };
}

String _relationName(Model model, String name) {
  final declared = model.modelDefinition.relationNames.toSet();
  return [
        name,
        Str.snake(name),
        Str.camel(name),
      ].firstWhereOrNull(declared.contains) ??
      name;
}

/// `meta->color` or `meta->colors.main`: a value inside a JSON attribute.
Object? _jsonValue(Model model, String attribute) {
  final [column, ...path] = attribute.split('->');
  var value = model.getAttr<Object?>(column);
  if (value is String) {
    try {
      value = jsonDecode(value);
    } on FormatException {
      return null;
    }
  }
  return dataGet(value, path.join('->').replaceAll('->', '.'));
}

void _setPath(Map<String, Object?> target, List<String> path, Object? value) {
  var current = target;
  for (final key in path.take(path.length - 1)) {
    current = switch (current[key]) {
      final Map<String, Object?> nested => nested,
      _ => current[key] = <String, Object?>{},
    };
  }
  current[path.last] = value;
}
