part of 'model.dart';

/// What a class of models does its own way, asked once per class: a method
/// it overrides is called for every model of it, one it does not is the
/// framework's, whose work can be done for many models at once.
///
/// The tear-off of `super.toJson` in [Model] is the framework's method and
/// that of `this.toJson` the one a call reaches: they are equal when nothing
/// in between overrides it.
final class _ModelClass {
  _ModelClass(Model model)
    : writesJson = model._usesFrameworkJson && model is! List && model is! Map,
      hydrates = model._usesFrameworkHydration,
      fires = model._usesFrameworkEvents;

  /// Whether a model can write its JSON itself ([Model.writeJson]): its
  /// `toJson` and `getAttr` are the framework's.
  final bool writesJson;

  /// Whether `hydrateFrom` is the framework's.
  final bool hydrates;

  /// Whether `fireEvent` is the framework's.
  final bool fires;

  static final Map<Type, _ModelClass> _known = {};

  static _ModelClass of(Model model) {
    final type = model.runtimeType;
    final last = _last;
    if (last != null && identical(last.$1, type)) {
      return last.$2;
    }
    final found = _known[type] ??= _ModelClass(model);
    _last = (type, found);
    return found;
  }

  /// The class asked for last: the models of a result are of one.
  static (Type, _ModelClass)? _last;
}

/// How `toJson` writes the value of an attribute, by its cast. A value the
/// kind does not name (`"5"` in an integer column) goes through
/// [Model._serializeAttribute], as every value of [_JsonKind.any] does.
enum _JsonKind {
  /// No cast: a string, a number, a boolean, as it is.
  plain(JsonCellForm.plain),

  /// [Cast.integer], from an `int`.
  integer(JsonCellForm.integer),

  /// [Cast.decimal], from a `double`.
  double(JsonCellForm.other),

  /// [Cast.boolean], from a boolean or a number.
  boolean(JsonCellForm.other),

  /// [Cast.string], from a string.
  string(JsonCellForm.string),

  /// [Cast.dateTime], and a timestamp without a cast: from the text of a
  /// date or a `DateTime`.
  dateTime(JsonCellForm.dateTime),

  /// [Cast.date], as [dateTime].
  date(JsonCellForm.date),

  /// Any other cast, and an accessor.
  any(JsonCellForm.other);

  const _JsonKind(this.form);

  /// How [JsonCells] writes it.
  final JsonCellForm form;
}

/// An attribute as `toJson` writes it.
final class _JsonColumn {
  const _JsonColumn(
    this.key,
    this.kind, {
    required this.shown,
    required this.runsCode,
  });

  final JsonKey key;
  final _JsonKind kind;

  /// Whether its accessor or cast is code of the application, which may
  /// change the model while it is written.
  final bool runsCode;

  /// Whether the definition's `hidden` and `visible` let it show.
  final bool shown;
}

/// A relation as `toJson` writes it.
final class _JsonRelation {
  _JsonRelation(this.relation, this.name, {required this.shown})
    : key = JsonKey(name);

  final String relation;

  /// The name in the JSON: [relation], in snake case unless told otherwise.
  final String name;
  final JsonKey key;

  /// Whether the definition's `hidden` and `visible` let it show.
  final bool shown;

  /// The columns last found to hold no [name].
  ColumnTable? _apartFrom;

  /// Whether [attributes] hold an attribute of this [name].
  bool meets(Map<String, Object?> attributes) {
    final table = attributes is RowMap ? attributes.columns : null;
    if (table == null) {
      return attributes.containsKey(name);
    }
    if (identical(table, _apartFrom)) {
      return false;
    }
    if (table.indexOf(name) != null) {
      return true;
    }
    _apartFrom = table;
    return false;
  }
}

/// How the models of one definition are written, worked out from it once
/// and checked against it once per response ([_JsonPlan.of]): its casts and
/// its lists can be changed after it was built (#750).
final class _JsonPlan {
  _JsonPlan(this.definition)
    : casts = Map.of(definition.casts),
      accessors = Set.of(definition.accessors.keys),
      hidden = List.of(definition.hidden),
      visible = List.of(definition.visible),
      snake = definition.snakeAttributes ?? Model.snakeAttributes;

  final ModelDefinition<Model> definition;

  /// Whether [model] writes itself, by its class: asked for one class again
  /// and again, as a definition has one.
  bool writes(Model model) {
    final type = model.runtimeType;
    if (!identical(type, _type)) {
      _type = type;
      _writes = _ModelClass.of(model).writesJson;
    }
    return _writes;
  }

  Type? _type;
  bool _writes = false;

  final Map<String, Cast> casts;
  final Set<String> accessors;

  // The same as lists, which are gone through for every response.
  late final List<String> _castNames = List.of(casts.keys, growable: false);
  late final List<Cast> _castValues = List.of(casts.values, growable: false);
  late final List<String> _accessorNames = List.of(accessors, growable: false);
  final List<String> hidden;
  final List<String> visible;

  /// Whether the relations' names are written in snake case.
  final bool snake;

  final Map<String, _JsonColumn> _columns = {};
  final List<(ColumnTable, List<_JsonColumn>)> _tables = [];

  /// The column tables kept; past them the oldest goes.
  static const int _keptTables = 8;

  static final Expando<_JsonPlan> _plans = Expando();

  /// The plan of [definition].
  static _JsonPlan of(ModelDefinition<Model> definition) {
    final known = _plans[definition];
    return known != null && known._holds()
        ? known
        : _plans[definition] = _JsonPlan(definition);
  }

  bool _holds() {
    final definition = this.definition;
    if (definition.casts.length != casts.length ||
        definition.accessors.length != accessors.length ||
        snake != (definition.snakeAttributes ?? Model.snakeAttributes) ||
        !_same(definition.hidden, hidden) ||
        !_same(definition.visible, visible)) {
      return false;
    }
    // As many as there were, and each of those: no other can be among them.
    for (var i = 0; i < _castNames.length; i++) {
      if (!identical(definition.casts[_castNames[i]], _castValues[i])) {
        return false;
      }
    }
    for (var i = 0; i < _accessorNames.length; i++) {
      if (!definition.accessors.containsKey(_accessorNames[i])) {
        return false;
      }
    }
    return true;
  }

  static bool _same(List<String> a, List<String> b) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) {
        return false;
      }
    }
    return true;
  }

  /// Whether the definition lets [name] show.
  bool shows(String name) =>
      (visible.isEmpty || visible.contains(name)) && !hidden.contains(name);

  /// The relation [name] as a member.
  _JsonRelation relation(String name) {
    final last = _lastRelation;
    return last != null && identical(last.relation, name)
        ? last
        : _lastRelation = _relationOf(name);
  }

  // Apart: the closure takes an object also where it is not reached.
  _JsonRelation _relationOf(String name) => _kept<_JsonRelation>(
    _relations,
    name,
    () => _JsonRelation(
      name,
      snake ? Model._snake(name) : name,
      shown: shows(name),
    ),
  );

  _JsonRelation? _lastRelation;
  final Map<String, _JsonRelation> _relations = {};

  /// The key of an append, or of the pivot.
  JsonKey member(String name) => _kept(_members, name, () => JsonKey(name));
  final Map<String, JsonKey> _members = {};

  _JsonColumn column(String name) => _kept(
    _columns,
    name,
    () => _JsonColumn(
      JsonKey(name),
      _kindOf(name),
      shown: shows(name),
      runsCode:
          accessors.contains(name) ||
          casts[name] is CustomCast ||
          // The encrypter is one of the container.
          casts[name] is EncryptedCast ||
          // An enum may have a `toJson` of its own.
          casts[name] is EnumCast,
    ),
  );

  /// What [made] has for [name], or what [make] gives, kept there.
  static T _kept<T>(Map<String, T> made, String name, T Function() make) {
    final known = made[name];
    if (known != null) {
      return known;
    }
    if (made.length >= _keptNames) {
      made.clear();
    }
    assert(() {
      final tally = JsonModelTally.instance;
      tally.names = math.max(tally.names, made.length + 1);
      return true;
    }(), 'counts');
    return made[name] = make();
  }

  /// The names kept of each sort: an unguarded model, or a query, can be
  /// given names without end.
  static const int _keptNames = 1000;

  _JsonKind _kindOf(String name) {
    if (accessors.contains(name)) {
      return _JsonKind.any;
    }
    return switch (casts[name]) {
      null => Model._isTimestampOf(definition, name) ? .dateTime : .plain,
      IntCast() => .integer,
      DoubleCast() => .double,
      BoolCast() => .boolean,
      StringCast() => .string,
      DateTimeCast() => .dateTime,
      DateCast() => .date,
      _ => .any,
    };
  }

  /// The columns of [table], in its order.
  List<_JsonColumn> table(ColumnTable table) {
    if (identical(table, _lastTable)) {
      return _lastColumns;
    }
    final before = _lastTable;
    final columns = _lastColumns;
    _lastColumns = identical(table, _olderTable)
        ? _olderColumns
        : _columnsOf(table);
    _lastTable = table;
    _olderTable = before;
    _olderColumns = columns;
    return _lastColumns;
  }

  // Two of them: a comment and the one it answers come from two results, and
  // are written by turns.
  ColumnTable? _lastTable, _olderTable;
  List<_JsonColumn> _lastColumns = const [], _olderColumns = const [];

  /// The columns of [table] as the writer of Daravel takes them.
  JsonRow row(ColumnTable table) {
    if (identical(table, _lastRowTable)) {
      return _lastRow!;
    }
    final before = _lastRowTable;
    final row = _lastRow;
    _lastRow = identical(table, _olderRowTable) ? _olderRow : _rowOf(table);
    _lastRowTable = table;
    _olderRowTable = before;
    _olderRow = row;
    return _lastRow!;
  }

  JsonRow _rowOf(ColumnTable table) {
    final columns = this.table(table);
    final kinds = table.kinds!;
    assert(++JsonModelTally.instance.plans > 0, 'counts');
    return JsonRow([
      for (var i = 0; i < columns.length; i++)
        (
          key: columns[i].key,
          form: columns[i].kind.form,
          cellKind: kinds[i],
          shown: columns[i].shown,
        ),
    ]);
  }

  ColumnTable? _lastRowTable, _olderRowTable;
  JsonRow? _lastRow, _olderRow;

  /// The columns of [table] as [writer] wants them.
  Uint8List cells(JsonCells writer, ColumnTable table) {
    if (identical(table, _lastCellTable) && identical(writer, _cellWriter)) {
      return _lastCells;
    }
    final columns = this.table(table);
    final kinds = table.kinds!;
    _lastCellTable = table;
    _cellWriter = writer;
    return _lastCells = writer.plan([
      for (var i = 0; i < columns.length; i++)
        (
          cellKind: kinds[i],
          form: columns[i].shown ? columns[i].kind.form : JsonCellForm.hidden,
          key: columns[i].key.bytes,
        ),
    ]);
  }

  ColumnTable? _lastCellTable;
  JsonCells? _cellWriter;
  Uint8List _lastCells = Uint8List(0);

  List<_JsonColumn> _columnsOf(ColumnTable table) {
    for (final (known, columns) in _tables) {
      // Of a driver that makes a table per result: the same names, the same
      // columns.
      if (identical(known, table) || _same(known.names, table.names)) {
        return columns;
      }
    }
    if (_tables.length == _keptTables) {
      _tables.removeAt(0);
    }
    final columns = [for (final name in table.names) column(name)];
    _tables.add((table, columns));
    return columns;
  }
}

/// The plans one response uses, each checked when it is first asked for and
/// again after code of the application ran.
final class _JsonPlans implements JsonWriterState {
  final List<_JsonPlan> _checked = [];

  /// The plans [writer] uses.
  static _JsonPlans of(JsonUtf8Writer writer) => switch (writer.modelState) {
    final _JsonPlans plans => plans,
    _ => writer.modelState = _JsonPlans(),
  };

  _JsonPlan plan(ModelDefinition<Model> definition) {
    for (var i = 0; i < _checked.length; i++) {
      final plan = _checked[i];
      if (identical(plan.definition, definition)) {
        return plan;
      }
    }
    final plan = _JsonPlan.of(definition);
    _checked.add(plan);
    return plan;
  }

  /// Code of the application ran: whatever was worked out before may be
  /// out of date.
  @override
  void clear() {
    _cleared++;
    _checked.clear();
    _written.clear();
    _places.clear();
  }

  int _cleared = 0;

  // The related models written so far and where: the author of ten chirps is
  // one object, whose bytes are copied after the first time. A model holds
  // its place in the list ([Model._jsonPlace]), which counts only when the
  // list has it there.
  final List<Model> _written = [];
  final List<int> _places = [];

  void remember(Model model, int start, int end) {
    model._jsonPlace = _written.length;
    _written.add(model);
    _places
      ..add(start)
      ..add(end);
  }

  // The related models being written, from a depth on that only a loop
  // reaches in an ordinary answer: one met again leads back to itself.
  int _depth = 0;
  final Set<Model> _deep = Set.identity();

  /// [model], a relation, is being written. Throws for one that is on the
  /// way already: `toJson` ends such a loop, and the writer turns to it.
  void enter(Model model) {
    if (++_depth > Model._jsonLoopDepth && !_deep.add(model)) {
      throw StateError('The loaded relations of a model lead back to it');
    }
  }

  void leave(Model model) {
    if (_depth-- > Model._jsonLoopDepth) {
      _deep.remove(model);
    }
  }

  bool writeAgain(Model model, JsonUtf8Writer out) {
    final place = model._jsonPlace;
    if (place >= _written.length || !identical(_written[place], model)) {
      return false;
    }
    out.writeCopy(_places[2 * place], _places[2 * place + 1]);
    return true;
  }
}

/// Writes models as the bytes of the JSON of their `toJson`, without that
/// map and the ones in it.
///
/// What is written, and when a method of the application runs, follows
/// [Model.toJson] step for step: the attributes as they were when it began,
/// the appends, the relations, the pivot. Two members of one name, where
/// `toJson` puts the later value in the earlier one's place, are left to
/// `toJson`.
///
/// Returns false, with nothing written and no code of the application run,
/// for a model that has to go through `toJson`.
bool _writeModel(Model model, JsonUtf8Writer out) {
  final plans = _JsonPlans.of(out);
  final definition = model.modelDefinition;
  var plan = plans.plan(definition);
  if (!plan.writes(model)) {
    assert(++JsonModelTally.instance.left > 0, 'counts');
    return false;
  }
  final attributes = model._attributes;
  var appends = model._appendedNames;
  var relations = model._relations;
  // The one relation most models with any have, taken out of the map once.
  final only = appends == null && model.pivot == null ? relations.only : null;
  if (only != null
      ? plan.relation(only).meets(attributes)
      : _namesMeet(model, plan, attributes, appends)) {
    assert(++JsonModelTally.instance.left > 0, 'counts');
    return false;
  }
  bool Function(String name)? shows;
  if (model._hiddenExtra != null || model._visibleExtra != null) {
    final visible = model._visibleNames;
    final hidden = model._hiddenNames;
    shows = (name) => Model._shows(name, visible, hidden);
  }
  final start = out.length;
  // Whether code of the application may have run since the attributes were
  // taken: what they hold is then asked for each one, as `toJson` does.
  var live = false;
  if (attributes is RowMap && attributes.columns != null) {
    final table = attributes.columns!;
    final buffer = attributes.buffer;
    final row = attributes.row;
    final columns = plan.table(table);
    final cells = buffer == null || shows != null ? null : JsonCells.current;
    for (var i = 0; i < columns.length; i++) {
      if (buffer != null && shows == null && !live) {
        i = cells == null
            ? out.writeRow(plan.row(table), buffer, row, i)
            : out.writeCells(cells, plan.cells(cells, table), buffer, row, i);
        if (i == columns.length) {
          break;
        }
      }
      final column = columns[i];
      if (shows == null ? column.shown : shows(table.names[i])) {
        // What a native engine or the row left.
        if (buffer != null &&
            !live &&
            (cells != null || shows != null) &&
            out.writeCell(plan.row(table), buffer, row, i)) {
          continue;
        }
        out.writeKey(column.key);
        assert(
          buffer == null || ++JsonModelTally.instance.values > 0,
          'counts',
        );
        final raw = attributes.cell(i);
        if (live || !_writeRaw(column.kind, raw, out)) {
          live =
              _writeAny(model, table.names[i], column, raw, out, plans) || live;
        }
      }
    }
  } else {
    live = _writeAttributes(model, attributes, plan, shows, out, plans);
  }
  if (live) {
    // An accessor may have added one.
    appends = model._appendedNames;
    plan = plans.plan(definition);
  }
  if (appends != null) {
    for (final name in appends) {
      if (shows == null ? plan.shows(name) : shows(name)) {
        final value = Model._serialize(model.getAttr<Object?>(name));
        plans.clear();
        out
          ..writeKey(plan.member(name))
          ..writeValue(value);
      }
    }
    live = true;
    plan = plans.plan(definition);
  }
  if (live) {
    if (_namesMeet(model, plan, attributes, appends)) {
      // Set by an accessor. The whole model starts again, through `toJson`.
      throw StateError('Two members of one name');
    }
    // It may have changed them, in a map of the model's own from then on.
    relations = model._relations;
  }
  if (only != null && !live) {
    final relation = plan.relation(only);
    if (shows == null ? relation.shown : shows(only)) {
      out.writeKey(relation.key);
      _writeRelation(relations.first, out, plans);
    }
  } else if (relations.isNotEmpty) {
    _writeRelations(relations, plan, shows, out, plans);
  }
  if (model.pivot case final pivot?
      when shows == null ? plan.shows('pivot') : shows('pivot')) {
    out
      ..writeKey(plan.member('pivot'))
      ..writeValue(Model._pivotJson(pivot));
  }
  out.closeObject(start);
  assert(++JsonModelTally.instance.direct > 0, 'counts');
  return true;
}

/// Writes the [attributes] of a model that holds an ordinary map. True when
/// code of the application may have run.
///
/// Apart from [_writeModel], as is [_writeRelations]: what a closure shares
/// with the function around it stands in an object on the heap, which each
/// model would make and read, also one that has no use for the closure.
bool _writeAttributes(
  Model model,
  Map<String, Object?> attributes,
  _JsonPlan plan,
  bool Function(String name)? shows,
  JsonUtf8Writer out,
  _JsonPlans plans,
) {
  var live = false;
  attributes.forEach((name, raw) {
    final column = plan.column(name);
    if (shows == null ? column.shown : shows(name)) {
      out.writeKey(column.key);
      if (live || !_writeRaw(column.kind, raw, out)) {
        live = _writeAny(model, name, column, raw, out, plans) || live;
      }
    }
  });
  return live;
}

/// Writes [relations] in their order.
void _writeRelations(
  Map<String, Object?> relations,
  _JsonPlan plan,
  bool Function(String name)? shows,
  JsonUtf8Writer out,
  _JsonPlans plans,
) => relations.forEach((name, value) {
  final relation = plan.relation(name);
  if (shows == null ? relation.shown : shows(name)) {
    out.writeKey(relation.key);
    _writeRelation(value, out, plans);
  }
});

/// Writes the attribute [name], whose value [raw] is none [_writeRaw]
/// writes, as `toJson` has it. True when code of the application may have
/// run for it.
@pragma('vm:never-inline')
bool _writeAny(
  Model model,
  String name,
  _JsonColumn column,
  Object? raw,
  JsonUtf8Writer out,
  _JsonPlans plans,
) {
  final value = model._serializeAttribute(name, raw);
  // What a driver gives has no code of the application in it.
  final ran =
      column.runsCode ||
      !(raw == null ||
          raw is String ||
          raw is num ||
          raw is bool ||
          raw is DateTime && raw is! JsonSerializable);
  if (ran) {
    plans.clear();
  }
  out.writeValue(value);
  return ran;
}

/// Whether two members of [model]'s JSON have one name.
bool _namesMeet(
  Model model,
  _JsonPlan plan,
  Map<String, Object?> attributes,
  Set<String>? appends,
) {
  final relations = model._relations;
  final pivot = model.pivot != null;
  if (appends == null && !pivot && relations.length < 2) {
    return relations.isNotEmpty && _isMet(relations, plan, attributes);
  }
  final names = {...?appends};
  var count = names.length;
  if (pivot) {
    names.add('pivot');
    count++;
  }
  for (final name in relations.keys) {
    names.add(plan.relation(name).name);
    count++;
  }
  return names.length != count || names.any(attributes.containsKey);
}

/// [_namesMeet] for at most one relation: without the iterator `keys.first`
/// takes.
bool _isMet(
  Map<String, Object?> relations,
  _JsonPlan plan,
  Map<String, Object?> attributes,
) {
  var meets = false;
  relations.forEach((name, _) => meets = plan.relation(name).meets(attributes));
  return meets;
}

void _writeRelation(Object? value, JsonUtf8Writer out, _JsonPlans plans) {
  switch (value) {
    case null:
      out.writeNull();
    case final Model model:
      if (plans.writeAgain(model, out)) {
        assert(++JsonModelTally.instance.direct > 0, 'counts');
        return;
      }
      final start = out.length;
      final cleared = plans._cleared;
      plans.enter(model);
      final written = _writeModel(model, out);
      plans.leave(model);
      if (!written) {
        final json = model.toJson();
        plans.clear();
        out.writeValue(json);
      } else if (plans._cleared == cleared) {
        // An accessor that ran for it runs again the next time.
        plans.remember(model, start, out.length);
      }
    case final ModelCollection<Model> models:
      out.writeByte(0x5B); // [
      for (var i = 0; i < models.length; i++) {
        if (i > 0) {
          out.writeByte(0x2C); // ,
        }
        _writeRelation(models[i], out, plans);
      }
      out.writeByte(0x5D); // ]
    default:
      final json = Model._serialize(value);
      plans.clear();
      out.writeValue(json);
  }
}

/// Writes [raw] when [kind] names it.
@pragma('vm:prefer-inline')
bool _writeRaw(_JsonKind kind, Object? raw, JsonUtf8Writer out) {
  if (kind == .any) {
    return false;
  }
  if (raw == null) {
    out.writeNull();
    return true;
  }
  switch (kind) {
    case .plain:
      if (raw is String) {
        out.writeString(raw);
        return true;
      }
      if (raw is int) {
        out.writeInt(raw);
        return true;
      }
      if (raw is bool) {
        out.writeBool(raw);
        return true;
      }
      return false;
    case .integer:
      if (raw is int) {
        out.writeInt(raw);
        return true;
      }
      return false;
    case .double:
      if (raw is double && raw.isFinite) {
        out.writeDouble(raw);
        return true;
      }
      return false;
    case .boolean:
      if (raw is bool) {
        out.writeBool(raw);
        return true;
      }
      if (raw is num) {
        out.writeBool(raw != 0);
        return true;
      }
      return false;
    case .string:
      if (raw is String) {
        out.writeString(raw);
        return true;
      }
      return false;
    case .dateTime || .date:
      final dateOnly = kind == .date;
      if (raw is String) {
        return out.writeSqlDate(raw, dateOnly: dateOnly);
      }
      if (raw is DateTime && raw is! JsonSerializable) {
        if (!dateOnly) {
          return out.writeDate(raw.microsecondsSinceEpoch);
        }
        if (raw.isUtc) {
          final micros = raw.microsecondsSinceEpoch;
          return out.writeDate(micros - micros % Duration.microsecondsPerDay);
        }
      }
      return false;
    case .any:
      return false;
  }
}
