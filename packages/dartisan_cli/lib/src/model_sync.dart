import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;

import 'generator.dart';
import 'region_format.dart';
import 'source_text.dart';
import 'stubs.dart';

/// What `model:sync` needs from a model source file.
final class ModelSource {
  /// What `model:sync` reads from a model file.
  const ModelSource({
    required this.className,
    required this.table,
    required this.casts,
    required this.primaryKey,
    required this.authenticatable,
    this.defaults = const <String>{},
    this.relations = const <ModelRelation>[],
    this.fillable = const <String>[],
    this.guarded = const <String>['*'],
    this.dateFormat,
    this.generated,
    this.generatedFromStatic = false,
    this.timestampColumns = const <String>{},
    this.managedColumns = const {'created_at', 'updated_at', 'deleted_at'},
    this.staticMethods = const <String>{},
  });

  /// Parses `final class X extends Model`, `table: '...'`, the casts map
  /// and the primary key (regex-based; generated layout assumed).
  static ModelSource? parse(String source) {
    final className = RegExp(r'class\s+(\w+)\s+extends\s+Model\b')
        .firstMatch(source)
        ?.group(1);
    final table = RegExp(r"table:\s*'([^']+)'").firstMatch(source)?.group(1);
    if (className == null || table == null) {
      return null;
    }
    final casts = <String, String>{
      for (final m in RegExp(r"'(\w+)'\s*:\s*Cast\.(\w+)").allMatches(source))
        m.group(1)!: m.group(2)!,
    };
    final primaryKey =
        RegExp(r"primaryKey:\s*'([^']+)'").firstMatch(source)?.group(1) ?? 'id';
    final attributes = RegExp(
      r'\battributes:\s*(?:const\s*)?(?:<[^>]*>\s*)?\{([^}]*)\}',
    ).firstMatch(source)?.group(1);
    // Without the lines that are comments, for what an option left out means.
    final code = source.replaceAll(RegExp(r'^\s*//.*$', multiLine: true), '');
    String? option(String name, String value) =>
        RegExp('\\b$name:\\s*$value').firstMatch(code)?.group(1);
    String column(String name, String byDefault) =>
        option(name, "'([^']+)'") ?? byDefault;
    return ModelSource(
      className: className,
      table: table,
      casts: casts,
      primaryKey: primaryKey,
      authenticatable: source.contains('AuthenticatableModel'),
      defaults: {
        if (attributes != null)
          for (final m in RegExp(r"'(\w+)'\s*:").allMatches(attributes))
            m.group(1)!,
      },
      relations: [
        for (final m in _relationEntry.allMatches(source))
          (name: m.group(1)!, kind: m.group(2)!, related: m.group(3)),
      ],
      fillable: _stringList(source, 'fillable') ?? const <String>[],
      guarded: _stringList(source, 'guarded') ?? const <String>['*'],
      dateFormat: RegExp(r"dateFormat:\s*'([^']*)'")
          .firstMatch(source)
          ?.group(1),
      generated: _stringList(source, 'generated'),
      generatedFromStatic: RegExp(
        r'\bgenerated:\s*(?:\w+\.)?generatedColumns\b',
      ).hasMatch(source),
      timestampColumns: {
        // A value that is not written out is not known: no date then.
        if ((option('timestamps', r'(\w+)') ?? 'true') == 'true') ...[
          column('createdAt', 'created_at'),
          column('updatedAt', 'updated_at'),
        ],
        if (option('softDeletes', r'(\w+)') == 'true')
          column('deletedAt', 'deleted_at'),
      },
      managedColumns: {
        if (option('timestamps', r'(\w+)') != 'false') ...[
          column('createdAt', 'created_at'),
          column('updatedAt', 'updated_at'),
        ],
        if ((option('softDeletes', r'(\w+)') ?? 'false') != 'false')
          column('deletedAt', 'deleted_at'),
      },
      staticMethods: {
        ..._staticsOf(source, className),
        // An empty region, which a sync fills.
        if (source.contains(_emptyStatics))
          ..._staticsOf(
            'class $className {\n${staticLines(className).join('\n')}\n}',
            className,
          ),
      },
    );
  }

  /// The names of the static members of [className] in [source].
  static Iterable<String> _staticsOf(String source, String className) sync* {
    final unit = parseString(content: source, throwIfDiagnostics: false).unit;
    for (final declaration in unit.declarations) {
      if (declaration
          case ClassDeclaration(
            :final namePart,
            body: BlockClassBody(:final members),
          )
          when namePart.typeName.lexeme == className) {
        for (final member in members) {
          switch (member) {
            case MethodDeclaration(isStatic: true, :final name):
              yield name.lexeme;
            case FieldDeclaration(isStatic: true, :final fields):
              yield* fields.variables.map((field) => field.name.lexeme);
            default:
          }
        }
      }
    }
  }

  static final RegExp _emptyStatics = RegExp('$_staticsStart\\s*$_staticsEnd');

  /// The strings of the `[key]: [...]` list in [source], or null when it
  /// declares none.
  static List<String>? _stringList(String source, String key) {
    final list = RegExp(
      '\\b$key:\\s*(?:const\\s*)?(?:<String>\\s*)?\\[([^\\]]*)\\]',
    ).firstMatch(source)?.group(1);
    return list == null
        ? null
        : [for (final m in RegExp(r"'([^']*)'").allMatches(list)) m.group(1)!];
  }

  /// The model's class name.
  final String className;

  /// Its table.
  final String table;

  /// Its casts, by column.
  final Map<String, String> casts;

  /// Its primary key.
  final String primaryKey;

  /// Whether it is an authenticatable user.
  final bool authenticatable;

  /// The columns its `attributes:` map gives a default.
  final Set<String> defaults;

  /// Its relations, from `relations: {'posts': () => HasMany<Post>(...)}`.
  final List<ModelRelation> relations;

  /// Its `fillable:` list (empty when not declared).
  final List<String> fillable;

  /// Its `guarded:` list (`['*']` when not declared).
  final List<String> guarded;

  /// Its `dateFormat:` (null when not declared).
  final String? dateFormat;

  /// Its `generated:` list when it is written out, null otherwise.
  final List<String>? generated;

  /// Whether it passes `generated: generatedColumns`, the list `model:sync`
  /// writes.
  final bool generatedFromStatic;

  /// The columns the model writes its timestamps to: `created_at` and
  /// `updated_at` unless it has `timestamps: false`, `deleted_at` with
  /// `softDeletes: true`, under the names its definition gives them.
  final Set<String> timestampColumns;

  /// The columns the framework writes, which get no setter and are no
  /// parameter of `createWith`: [timestampColumns], and also those that the
  /// source may have (`timestamps: stamped`).
  final Set<String> managedColumns;

  /// The static members of the class, methods (`query`, `find`, `where`) as
  /// well as getters and fields: an accessor of the same name does not
  /// compile.
  final Set<String> staticMethods;

  /// Whether [column] may be mass assigned, as `ModelDefinition.isFillable`
  /// decides (`test/model_sync_fillable_test.dart` keeps the two equal).
  bool isFillable(String column) {
    if (fillable.contains(column)) {
      return true;
    }
    if (fillable.isNotEmpty || guarded.contains('*')) {
      return false;
    }
    if (column.contains('.') || column.startsWith('_')) {
      return false;
    }
    if (guarded.isEmpty) {
      return true;
    }
    if (!_plainIdentifier.hasMatch(column)) {
      return false;
    }
    final lower = column.toLowerCase();
    return !guarded.any((g) => g.toLowerCase() == lower);
  }

  static final RegExp _plainIdentifier = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');
}

/// One entry of a model's `relations:` map: its `name`, the relation class
/// (`kind`, `HasMany`) and the `related` model (null for `MorphTo`).
typedef ModelRelation = ({String name, String kind, String? related});

/// `'posts': () => HasMany<Post>(`, as `make:model` and the guide write it.
final RegExp _relationEntry = RegExp(
  r"'(\w+)'\s*:\s*\(\)\s*=>\s*(HasMany|HasOne|BelongsToMany|BelongsTo|"
  r"HasManyThrough|HasOneThrough|MorphMany|MorphOne|MorphToMany|MorphedByMany|"
  r"MorphTo)(?:<(\w+)>)?\(",
);

/// Accessor names that would clash with `Model`/`Authenticatable` members
/// or Dart keywords; those columns are skipped with a warning.
const Set<String> reservedAccessors = <String>{
  'key',
  'table',
  'attributes',
  'original',
  'relations',
  'exists',
  'pivot',
  'database',
  'modelDefinition',
  'wasRecentlyCreated',
  'keyForSaveQuery',
  'isForceDeleting',
  'hashCode',
  'runtimeType',
  'authIdentifier',
  'authIdentifierName',
  'authPassword',
  'authPasswordName',
  'rememberToken',
  // What model:sync writes, and the static that every model has: an instance
  // member of the same name does not compile.
  'cols',
  'rels',
  'generatedColumns',
  'definition',
  'createWith',
  'makeWith',
  'fillWith',
  'updateWith',
  // The methods of Model: a getter over one does not compile either.
  'getAttr',
  'fireEvent',
  'toJson',
  'fill',
  'forceFill',
  'getDirty',
  'getChanges',
  'save',
  'saveUntouched',
  'saveQuietly',
  'updateQuietly',
  'deleteQuietly',
  'update',
  'delete',
  'forceDelete',
  'restore',
  'refresh',
  'fresh',
  'touch',
  'increment',
  'decrement',
  'replicate',
  'related',
  'relatedQuery',
  'load',
  'loadMissing',
  'attach',
  'detach',
  'syncWithoutDetaching',
  'toggle',
  'updateExistingPivot',
  'sync',
  'withoutEvents',
  'makeHidden',
  'makeVisible',
  'append',
  'toMap',
  'toResponse',
  'toString',
  'hydrateFrom',
  'attachDatabase',
  'setAttr',
  'hasAttribute',
  'isDirty',
  'isClean',
  'wasChanged',
  'syncOriginal',
  'isSameAs',
  'isNot',
  'relationLoaded',
  'setRelation',
  'class',
  'default',
  'new',
  'switch',
  'case',
  'if',
  'else',
  'for',
  'while',
  'do',
  'return',
  'var',
  'final',
  'const',
  'void',
  'null',
  'true',
  'false',
  'this',
  'super',
  'is',
  'in',
  'try',
  'catch',
  'throw',
  'enum',
  'extends',
  'with',
  'assert',
  'break',
  'continue',
  'rethrow',
};

/// Result of rendering the accessor region.
final class AccessorPlan {
  /// The accessor [lines] to write, and [warnings] about columns skipped.
  const AccessorPlan(this.lines, this.warnings);

  /// The accessor lines.
  final List<String> lines;

  /// What could not be generated.
  final List<String> warnings;
}

/// The scale of `decimal(8,2)` / `NUMERIC(8, 2)`.
final RegExp _decimalScale = RegExp(r'\(\s*\d+\s*,\s*(\d+)\s*\)');

/// The name of a column type as a database reports it, in lower case: the
/// text before the first `(`, so that no length, no scale and no value of
/// an `enum('a','b')` or `set('a','b')` is part of it.
String _typeName(String type) {
  final open = type.indexOf('(');
  return (open < 0 ? type : type.substring(0, open)).trim().toLowerCase();
}

/// What a column holds when the model does not cast it.
enum _Stored { boolean, integer, float, decimal, temporal, json, bytes, text }

/// What `daravel_mysql` hands over for a MySQL or MariaDB column of the type
/// [name] (`information_schema.columns.column_type` up to its first space,
/// so without `unsigned`), and for the aliases the servers accept:
///
/// - `year` and `bit` are numbers: `MySqlDriver` reads them with the integers;
/// - the spatial types are bytes: `mysql_dart` keeps a GEOMETRY as it receives
///   it (`columnShouldBeBinary`), and the driver passes it on;
/// - a name that is not listed below is text: `char`, `varchar`, the `text`
///   types, `enum`, `set`, `uuid`.
///
/// `test/model_sync_types_integration_test.dart` of this package compares
/// each kind with what a real server returns.
_Stored _mysqlStored(String name) => switch (name) {
  'bool' || 'boolean' => .boolean,
  'tinyint' ||
  'smallint' ||
  'mediumint' ||
  'int' ||
  'integer' ||
  'bigint' ||
  'serial' ||
  'bit' ||
  'year' => .integer,
  'float' || 'double' || 'real' => .float,
  'decimal' || 'numeric' => .decimal,
  'date' || 'datetime' || 'timestamp' || 'time' => .temporal,
  'json' => .json,
  'tinyblob' ||
  'blob' ||
  'mediumblob' ||
  'longblob' ||
  'binary' ||
  'varbinary' ||
  'geometry' ||
  'point' ||
  'linestring' ||
  'polygon' ||
  'multipoint' ||
  'multilinestring' ||
  'multipolygon' ||
  'geometrycollection' ||
  'geomcollection' => .bytes,
  _ => .text,
};

/// What a SQLite column declared as [name] holds. A declared type is free
/// text there (`UNSIGNED BIG INT`, `NVARCHAR`), and SQLite itself reads it
/// by the letters it holds (https://sqlite.org/datatype3.html, 3.1): `INT`
/// anywhere is an integer, `REAL`, `FLOA` or `DOUB` a float. No value can
/// stand in it: SQLite takes numbers only between the parentheses.
_Stored _declaredStored(String name) {
  if (name.contains('bool')) {
    return .boolean;
  }
  if (name.contains('int') || name == 'serial' || name == 'bigserial') {
    return .integer;
  }
  if (name.contains('real') || name.contains('floa') || name.contains('doub')) {
    return .float;
  }
  if (name.startsWith('decimal') || name.startsWith('numeric')) {
    return .decimal;
  }
  if (name.contains('date') || name.contains('time')) {
    return .temporal;
  }
  if (name.contains('json')) {
    return .json;
  }
  if (name.contains('blob') ||
      name.contains('bytea') ||
      name.contains('binary')) {
    return .bytes;
  }
  return .text;
}

/// What `model:sync` says of a date column without a cast, whose driver
/// gives text.
const String _dateHint = 'add Cast.dateTime for a DateTime accessor';

/// Maps a column to a Dart type: casts win, then the database type, read
/// from the type's name ([_typeName]) and never from the values of an enum
/// or a set, which are a `String` whatever they are called.
/// Booleans, dates and JSON without a cast stay raw (with a hint) on SQLite
/// and MySQL, which return them as integers and strings; PostgreSQL returns
/// them as Dart values. A decimal without a cast is `Object?`: MySQL returns
/// it as a string and SQLite as a number, so no one type holds for both.
({String type, String? hint}) dartTypeFor(
  ColumnInfo column,
  String? cast, {
  SqlDialect dialect = SqlDialect.sqlite,
}) {
  switch (cast) {
    case 'dateTime' ||
        'date' ||
        'immutableDateTime' ||
        'dateTimeFormat' ||
        'dateTimeIn' ||
        'dateIn':
      return (type: 'DateTime', hint: null);
    case 'boolean' || 'bool':
      return (type: 'bool', hint: null);
    case 'integer' || 'int':
      return (type: 'int', hint: null);
    case 'double' || 'float' || 'decimal':
      return (type: 'double', hint: null);
    case 'decimalString':
      return (type: 'String', hint: null);
    case 'json' || 'array' || 'map' || 'encryptedJson':
      return (type: 'Object', hint: null);
    case 'string' || 'encrypted':
      return (type: 'String', hint: null);
  }
  if (dialect == SqlDialect.postgres) {
    return (type: _postgresType(column.type.toLowerCase()), hint: null);
  }
  final name = _typeName(column.type);
  final stored = dialect.isMySqlFamily
      ? _mysqlStored(name.split(' ').first)
      : _declaredStored(name);
  switch (stored) {
    case .boolean:
      return (type: 'Object', hint: 'add Cast.boolean for a bool accessor');
    case .integer:
      return (type: 'int', hint: null);
    case .float:
      return (type: 'double', hint: null);
    case .decimal:
      final places = _decimalScale.firstMatch(column.type)?.group(1) ?? '2';
      return (
        type: 'Object',
        hint:
            'add Cast.decimalString($places) for a String accessor, as '
            "Laravel's decimal:$places (MySQL returns a string, SQLite a number)",
      );
    case .temporal:
      return (type: 'String', hint: _dateHint);
    case .json:
      return (type: 'Object', hint: 'add Cast.json for decoded access');
    case .bytes:
      return (type: 'List<int>', hint: null);
    case .text:
      return (type: 'String', hint: null);
  }
}

/// What the PostgreSQL driver returns for a column of [dataType]
/// (`information_schema.columns.data_type`, or `format_type` with a
/// precision for a time or timestamp column: `timestamp(3) without time
/// zone`); `Object` for the types without a plain Dart value (`time`,
/// `interval`, arrays, enums).
String _postgresType(String dataType) =>
    switch (dataType.replaceFirst(_timePrecision, '')) {
      'boolean' => 'bool',
      'smallint' || 'integer' || 'bigint' => 'int',
      'real' || 'double precision' => 'double',
      'numeric' => 'String',
      'date' ||
      'timestamp without time zone' ||
      'timestamp with time zone' => 'DateTime',
      'character varying' ||
      'character' ||
      'text' ||
      'uuid' ||
      'inet' ||
      'cidr' ||
      'macaddr' => 'String',
      'macaddr8' => 'String',
      'bytea' => 'List<int>',
      _ => 'Object',
    };

/// The precision of a PostgreSQL `time(p)` or `timestamp(p)` type.
final RegExp _timePrecision = RegExp(r'(?<=^time(?:stamp)?)\(\d\)');

/// The digits of a second a MySQL, MariaDB or PostgreSQL column of [type]
/// keeps, and whether it is a time of day: `datetime(3)`, `time(3)`,
/// `timestamp(6) with time zone`, and on PostgreSQL a time or timestamp
/// without a precision, which keeps 6. Null for none or another type.
({int digits, bool time})? _fraction(String type, SqlDialect dialect) {
  final text = type.trim().toLowerCase();
  final match = RegExp(
    r'^(datetime|timestamp|time)(?:\((\d)\))?(?: with(?:out)? time zone)?$',
  ).firstMatch(text);
  if (match == null) {
    return null;
  }
  final digits = match.group(2) != null
      ? int.parse(match.group(2)!)
      : dialect == SqlDialect.postgres && match.group(1) != 'datetime'
      ? 6
      : 0;
  return digits == 0 ? null : (digits: digits, time: match.group(1) == 'time');
}

/// The model's `dateFormat` keeps a fraction of a second: a `v` or `u`
/// that no backslash escapes.
bool _keepsFraction(String? format) =>
    format != null && RegExp(r'(?<!\\)[vu]').hasMatch(format);

/// The members of `Object`, which a record field may not be named after.
const Set<String> _objectMembers = <String>{
  'hashCode',
  'runtimeType',
  'toString',
  'noSuchMethod',
};

/// Dart's reserved words, which are not identifiers at all.
const Set<String> _reservedWords = <String>{
  'assert', 'break', 'case', 'catch', 'class', 'const', 'continue', //
  'default', 'do', 'else', 'enum', 'extends', 'false', 'final', 'finally',
  'for', 'if', 'in', 'is', 'new', 'null', 'rethrow', 'return', 'super',
  'switch', 'this', 'throw', 'true', 'try', 'var', 'void', 'while', 'with',
};

/// What `model:sync` names one column: its accessor `getter` (null when the
/// column gets none) and its `field` in the `cols` record.
typedef ColumnNames = ({ColumnInfo column, String? getter, String field});

/// The names of [columns], from one rule so `user.x` and `User.cols.x`
/// always mean the same column: a column whose camelCase name is free and
/// not reserved gets that name as its accessor and its `cols` field. The
/// others (a `Model` member, a keyword, a name an earlier column took) get
/// no accessor, and a `cols` field from [Naming.camel] made valid for a
/// record: `c` before a leading digit, `Column` after an `Object` member, a
/// reserved word or a taken name, then a number until it is free. The
/// result follows the order of [columns], so it is the same on every sync.
///
/// The names in [reserved] get no accessor either: a model's
/// [ModelSource.staticMethods].
List<ColumnNames> columnNames(
  List<ColumnInfo> columns, {
  Set<String> reserved = const {},
}) {
  final taken = <String>{};
  final getters = <String?>[
    for (final column in columns)
      switch (Naming.camel(column.name)) {
        final name
            when _identifier.hasMatch(name) &&
                !reservedAccessors.contains(name) &&
                !reserved.contains(name) &&
                !_objectMembers.contains(name) &&
                taken.add(name) =>
          name,
        _ => null,
      },
  ];
  return [
    for (var i = 0; i < columns.length; i++)
      (
        column: columns[i],
        getter: getters[i],
        field: getters[i] ?? _freeField(Naming.camel(columns[i].name), taken),
      ),
  ];
}

/// A Dart identifier that is not private (no leading `_` or digit).
final RegExp _identifier = RegExp(r'^[A-Za-z$][A-Za-z0-9_$]*$');

String _freeField(String camel, Set<String> taken) {
  var base = camel.isEmpty ? 'column' : camel;
  if (RegExp(r'^[0-9]').hasMatch(base)) {
    base = 'c$base';
  }
  if (_objectMembers.contains(base) || _reservedWords.contains(base)) {
    base = '${base}Column';
  }
  var name = base;
  if (taken.contains(name)) {
    name = '${base}Column';
  }
  for (var n = 2; taken.contains(name); n++) {
    name = '${base}Column$n';
  }
  taken.add(name);
  return name;
}

/// The Dart type `model:sync` gives [column] of [model]: its cast or
/// database type, nullable as the column is; [idType] for the primary key
/// with `--typed-ids`, and for a foreign key the typed id of the model it
/// references ([foreignIds], column → `AssessmentId`, from
/// [foreignIdTypes]), unless the model casts that column itself.
String columnType(
  ModelSource model,
  ColumnInfo column, {
  SqlDialect dialect = SqlDialect.sqlite,
  String? idType,
  Map<String, String> foreignIds = const {},
}) {
  if (idType != null && column.name == model.primaryKey) {
    return idType;
  }
  final foreign = foreignIds[column.name];
  if (foreign != null && !model.casts.containsKey(column.name)) {
    return column.nullable ? '$foreign?' : foreign;
  }
  final mapped = _mappedType(model, column, dialect);
  return mapped.type == 'Object'
      ? 'Object?'
      : (column.nullable ? '${mapped.type}?' : mapped.type);
}

/// [dartTypeFor] of [column] with the cast [model] gives it. A timestamp the
/// model writes itself needs none to be a `DateTime`: `getAttr` reads the
/// text SQLite and MySQL give for it as one, as Laravel's `getDates()` does.
({String type, String? hint}) _mappedType(
  ModelSource model,
  ColumnInfo column,
  SqlDialect dialect,
) {
  final cast = model.casts[column.name];
  final mapped = dartTypeFor(column, cast, dialect: dialect);
  return cast == null &&
          mapped.hint == _dateHint &&
          model.timestampColumns.contains(column.name)
      ? (type: 'DateTime', hint: null)
      : mapped;
}

/// The `static const cols = (...)` lines of [model] for [names]: one typed
/// column token per column (`User.cols.email`). Empty without columns.
List<String> colsLines(
  ModelSource model,
  List<ColumnNames> names, {
  SqlDialect dialect = SqlDialect.sqlite,
  String? idType,
  Map<String, String> foreignIds = const {},
}) => names.isEmpty
    ? const <String>[]
    : [
        '  /// The columns of `${model.table}`, for typed queries: '
            '`${model.className}.cols.${names.first.field}`.',
        '  static const cols = (',
        for (final (:column, getter: _, :field) in names)
          '    $field: ModelColumn<${model.className}, '
              '${columnType(model, column, dialect: dialect, idType: idType, foreignIds: foreignIds)}>'
              "(${dartString(column.name)}),",
        '  );',
      ];

/// Accessor lines for [columns] (getters for all, setters except for the
/// primary key, timestamps and generated columns), typed for the
/// [dialect] the columns come from, after the `cols` record of
/// [colsLines]. With [idType] (`--typed-ids`) the primary key getter
/// returns that extension type instead, and with [foreignIds] each foreign
/// key the typed id of the model it references ([columnType]).
AccessorPlan planAccessors(
  ModelSource model,
  List<ColumnInfo> columns, {
  SqlDialect dialect = SqlDialect.sqlite,
  String? idType,
  Map<String, String> foreignIds = const {},
}) {
  final names = columnNames(columns, reserved: model.staticMethods);
  final lines = <String>[
    ...colsLines(
      model,
      names,
      dialect: dialect,
      idType: idType,
      foreignIds: foreignIds,
    ),
  ];
  final warnings = <String>[];
  final generated = generatedPlan(model, columns);
  lines.addAll(generated.lines);
  warnings.addAll(generated.warnings);
  for (final (:column, :getter, :field) in names) {
    switch (_fraction(column.type, dialect)) {
      case (digits: _, time: true):
        warnings.add(
          'Column [${column.name}] keeps fractions of a second '
          '(${column.type}): no date cast writes a time, so give it the '
          "fraction as text ('10:00:00.123').",
        );
      case (:final digits, time: false) when !_keepsFraction(model.dateFormat):
        warnings.add(
          'Column [${column.name}] keeps fractions of a second '
          '(${column.type}), which the model writes in whole seconds: give '
          "it ModelDefinition(dateFormat: 'Y-m-d H:i:s.${digits > 3 ? 'u' : 'v'}').",
        );
      case _:
    }
    if (getter == null) {
      final camel = Naming.camel(column.name);
      warnings.add(
        names.any((other) => other.getter == camel)
            ? 'Skipped column [${column.name}]: accessor `$camel` is '
                  'already the accessor of another column; use '
                  '${model.className}.cols.$field.'
            : 'Skipped column [${column.name}]: accessor `$camel` clashes '
                  'with a Model member or keyword, or is not a Dart name; '
                  'use ${model.className}.cols.$field.',
      );
      continue;
    }
    final mapped = _mappedType(model, column, dialect);
    if (mapped.hint != null) {
      warnings.add('Column [${column.name}]: ${mapped.hint}.');
    }
    final type = columnType(
      model,
      column,
      dialect: dialect,
      idType: idType,
      foreignIds: foreignIds,
    );
    if (column.generation != null && !type.endsWith('?')) {
      warnings.add(
        'Column [${column.name}] is generated by the database, which a '
        'model made with create() or createWith() does not see: `$getter` '
        'throws until refresh().',
      );
    } else if (column.defaultValue != null &&
        !type.endsWith('?') &&
        !column.autoIncrement &&
        column.name != model.primaryKey &&
        !model.defaults.contains(column.name)) {
      warnings.add(
        'Column [${column.name}] has a database default that a model made '
        'with create() does not see: `$getter` throws until refresh(). '
        "Declare it in ModelDefinition(attributes: {${dartString(column.name)}: ...}).",
      );
    }
    lines.add("  $type get $getter => getAttr(${dartString(column.name)});");
    // The database computes a generated column and refuses a value for it.
    final writable =
        column.name != model.primaryKey &&
        !model.managedColumns.contains(column.name) &&
        column.generation == null;
    if (writable) {
      lines.add(
        "  set $getter($type value) => setAttr(${dartString(column.name)}, value);",
      );
    }
  }
  final writes = typedWriteLines(
    model,
    names,
    dialect: dialect,
    idType: idType,
    foreignIds: foreignIds,
  );
  lines.addAll(writes.lines);
  warnings.addAll(writes.warnings);
  final relations = relationLines(model, {for (final n in names) ?n.getter});
  lines.addAll(relations.lines);
  warnings.addAll(relations.warnings);
  return AccessorPlan(lines, warnings);
}

/// The `static const List<String> generatedColumns` line of [model], the
/// generated columns of [columns] for `ModelDefinition(generated:)` (#904),
/// and a warning when its definition passes another list or none. Written
/// when the table has generated columns, and when the definition passes it
/// (then empty), so the model compiles.
AccessorPlan generatedPlan(ModelSource model, List<ColumnInfo> columns) {
  final generated = [
    for (final column in columns)
      if (column.generation != null) column.name,
  ];
  final lines = <String>[
    if (generated.isNotEmpty || model.generatedFromStatic) ...[
      '  /// The generated columns of `${model.table}`, which '
          '`ModelDefinition.generated` takes.',
      '  static const List<String> generatedColumns = '
          '[${generated.map(dartString).join(', ')}];',
    ],
  ];
  final warnings = <String>[];
  final pass = '`generated: ${model.className}.generatedColumns`';
  final declared = model.generated;
  if (!model.generatedFromStatic) {
    if (declared == null) {
      if (generated.isNotEmpty) {
        warnings.add(
          generated.length == 1
              ? 'Column [${generated.single}] is generated: pass $pass to '
                    'the ModelDefinition of ${model.className}, so saves '
                    'leave it out.'
              : 'Columns [${generated.join(', ')}] are generated: pass $pass '
                    'to the ModelDefinition of ${model.className}, so saves '
                    'leave them out.',
        );
      }
    } else if (!_sameNames(declared, generated)) {
      warnings.add(
        'ModelDefinition(generated:) of ${model.className} lists '
        '[${declared.join(', ')}], but the generated columns of '
        '${model.table} are [${generated.join(', ')}]: pass $pass.',
      );
    }
  }
  return AccessorPlan(lines, warnings);
}

/// Whether [a] and [b] name the same columns, in any order and letter case.
bool _sameNames(List<String> a, List<String> b) {
  final left = {for (final name in a) name.toLowerCase()};
  final right = {for (final name in b) name.toLowerCase()};
  return left.length == right.length && left.containsAll(right);
}

/// The loaders `Model` has; a relation loader of the same name would
/// hide them.
const Set<String> _modelLoaders = {'load', 'loadMissing'};

/// The relation classes whose result is a collection; the others give one
/// model or null.
const Set<String> _manyRelations = {
  'HasMany',
  'BelongsToMany',
  'HasManyThrough',
  'MorphMany',
  'MorphToMany',
  'MorphedByMany',
};

/// The relations of [model] that get a `rels` entry, and why the others do
/// not: a name that is not a Dart name, is reserved, or is already a column
/// accessor in [columnGetters].
({List<ModelRelation> kept, List<String> warnings}) _typedRelations(
  ModelSource model,
  Set<String> columnGetters,
) {
  final kept = <ModelRelation>[];
  final warnings = <String>[];
  for (final relation in model.relations) {
    final name = relation.name;
    if (!_identifier.hasMatch(name) ||
        reservedAccessors.contains(name) ||
        model.staticMethods.contains(name) ||
        _objectMembers.contains(name) ||
        _reservedWords.contains(name)) {
      warnings.add(
        'Skipped relation [$name]: not a Dart name, or it clashes with a '
        'Model member or keyword.',
      );
    } else if (columnGetters.contains(name)) {
      warnings.add(
        'Skipped relation [$name]: `$name` is already a column accessor.',
      );
    } else {
      kept.add(relation);
    }
  }
  return (kept: kept, warnings: warnings);
}

/// The relation path extension of [model] (Blueprint #155 Rev. 1): one
/// getter per relation with a `rels` entry, on any relation path that ends
/// at [model], so `User.rels.posts.comments` is `posts.comments`, checked
/// at each step. A relation named like a member of `RelationToken`
/// ([relationTokenMembers]) gets no getter, since the member would always
/// win, and a warning; `nested(...)` reaches it. A `MorphTo` relation gets
/// a getter whose model is `Model`, where the path stops: no extension is
/// ever written on `RelationToken<Root, Model>`.
///
/// [AccessorPlan.lines] is the top-level code for the
/// `<dartisan:relation-path>` region, empty when no relation qualifies.
AccessorPlan relationPathPlan(ModelSource model, Set<String> columnGetters) {
  final (:kept, warnings: _) = _typedRelations(model, columnGetters);
  final warnings = <String>[];
  final getters = <ModelRelation>[];
  for (final relation in kept) {
    if (relationTokenMembers.contains(relation.name)) {
      warnings.add(
        'Relation [${relation.name}]: no relation path getter, since '
        '`${relation.name}` is a member of RelationToken; use '
        '.nested(${model.className}.rels.${relation.name}).',
      );
    } else {
      getters.add(relation);
    }
  }
  if (getters.isEmpty) {
    return AccessorPlan(const [], warnings);
  }
  final className = model.className;
  // The type parameter must not hide a type the extension names: a model
  // called Root would otherwise read RelationToken<Root, Root>.
  final named = {className, for (final r in getters) r.related ?? 'Model'};
  var root = 'Root';
  for (var n = 1; named.contains(root); n++) {
    root = n == 1 ? 'PathRoot' : 'PathRoot$n';
  }
  return AccessorPlan([
    '/// The relations of [$className] after any relation path that ends at',
    '/// one: the path, then `${getters.first.name}` (written by `dartisan '
        'model:sync`',
    '/// from `$className.rels`).',
    'extension ${className}RelationPath<$root extends Model>',
    '    on RelationToken<$root, $className> {',
    for (final (i, r) in getters.indexed) ...[
      if (i > 0) '',
      '  /// The path, then `${r.name}`: `<path>.${r.name}`.',
      '  RelationToken<$root, ${r.related ?? 'Model'}> get ${r.name} =>',
      '      nested($className.rels.${r.name});',
    ],
    '}',
  ], warnings);
}

/// Whether [source], a model file, has the relation path extension of
/// [className], whatever its type parameter is named.
bool hasRelationPath(String source, String className) =>
    source.contains('extension ${className}RelationPath<');

/// The keys of the `relations:` map of [source] that [ModelSource.parse]
/// did not read as a relation (a closure with a body, a relation built by a
/// helper): they get no `rels` entry, getter or path, and `model:sync`
/// says so instead of leaving them out silently.
List<String> unreadRelations(String source, ModelSource model) {
  final read = {for (final r in model.relations) r.name};
  return [
    for (final key in _relationKeys(source))
      if (!read.contains(key)) key,
  ];
}

/// The string keys at the top level of the `relations: {...}` map.
///
/// A light scan, enough for a warning: it skips line comments and plain
/// quoted strings, but not block comments (`/* ... */`) or raw and
/// triple-quoted strings, where a quote or bracket can mislead it.
List<String> _relationKeys(String source) {
  final start = RegExp(r'\brelations:\s*(?:const\s*)?(?:<[^>{]*>\s*)?\{')
      .firstMatch(source);
  if (start == null) {
    return const [];
  }
  final keys = <String>[];
  var depth = 1;
  var i = start.end;
  while (i < source.length && depth > 0) {
    final char = source[i];
    if (char == "'" || char == '"') {
      // A string literal; at the map's own level, followed by `:`, a key.
      final quote = char;
      final from = i + 1;
      i++;
      while (i < source.length && source[i] != quote) {
        i += source[i] == r'\' ? 2 : 1;
      }
      final text = source.substring(from, i.clamp(from, source.length));
      i++;
      if (depth == 1) {
        var j = i;
        while (j < source.length && source[j].trim().isEmpty) {
          j++;
        }
        if (j < source.length && source[j] == ':') {
          keys.add(text);
        }
      }
      continue;
    }
    if (char == '/' && i + 1 < source.length && source[i + 1] == '/') {
      // A line comment.
      final end = source.indexOf('\n', i);
      i = end < 0 ? source.length : end;
      continue;
    }
    if (char == '{' || char == '(' || char == '[') {
      depth++;
    } else if (char == '}' || char == ')' || char == ']') {
      depth--;
    }
    i++;
  }
  return keys;
}

const String _relationPathStart = '// <dartisan:relation-path>';
const String _relationPathEnd = '// </dartisan:relation-path>';

/// Replaces the `<dartisan:relation-path>` region of [source] with [code]
/// (empty when the model has no relation for a path), or, when the file
/// has no region and [code] is not empty, appends the region after the
/// class: the extension is a top-level declaration.
String replaceRelationPath(String source, String code) {
  final body = code.trimRight();
  final start = source.indexOf(_relationPathStart);
  final end = source.indexOf(_relationPathEnd);
  if (start != -1 && end > start) {
    return '${source.substring(0, start + _relationPathStart.length)}\n'
        '${body.isEmpty ? '' : '$body\n'}'
        '${source.substring(end)}';
  }
  if (body.isEmpty) {
    return source;
  }
  final base = source.endsWith('\n') ? source : '$source\n';
  return '$base\n$_relationPathStart\n$body\n$_relationPathEnd\n';
}

/// The `static const rels = (...)` record of [model] (`User.rels.posts`),
/// then a typed getter (`user.posts`) and loader (`user.loadPosts()`) per
/// relation. A relation whose name is not a Dart name, is reserved, or is
/// already a column accessor in [columnGetters] is left out with a warning;
/// a loader that would clash with a `Model` member (`loadMissing`) is left
/// out alone.
AccessorPlan relationLines(ModelSource model, Set<String> columnGetters) {
  final (:kept, :warnings) = _typedRelations(model, columnGetters);
  if (kept.isEmpty) {
    return AccessorPlan(const [], warnings);
  }
  final className = model.className;
  String related(ModelRelation r) => r.related ?? 'Model';
  final lines = <String>[
    '  /// The relations of `$className`, for typed eager loading: '
        '`$className.rels.${kept.first.name}`.',
    '  static const rels = (',
    for (final r in kept)
      "    ${r.name}: RelationToken<$className, ${related(r)}>('${r.name}'),",
    '  );',
  ];
  // What a loader must not be: a Model loader, a column accessor, a
  // relation getter or an earlier loader (each would be a second member
  // of that name, which does not compile).
  final owners = <String, String>{
    for (final name in _modelLoaders) name: 'Model.$name',
    for (final getter in columnGetters) getter: 'the column accessor $getter',
    for (final r in kept) r.name: 'the relation ${r.name}',
  };
  for (final r in kept) {
    final many = _manyRelations.contains(r.kind);
    final type = many ? 'ModelCollection<${related(r)}>' : '${related(r)}?';
    lines.add("  $type get ${r.name} => related('${r.name}');");
    final loader = 'load${r.name[0].toUpperCase()}${r.name.substring(1)}';
    final owner = owners[loader];
    if (owner != null) {
      warnings.add(
        'Relation [${r.name}]: no $loader(), the name of $owner; use '
        'load([$className.rels.${r.name}]).',
      );
      continue;
    }
    owners[loader] = 'the loader of the relation ${r.name}';
    lines
      ..add('  Future<$type> $loader() async {')
      ..add('    await load([rels.${r.name}]);')
      ..add('    return ${r.name};')
      ..add('  }');
  }
  return AccessorPlan(lines, warnings);
}

/// `createWith`, `makeWith`, `fillWith` and `updateWith` of [model]: the
/// mass-assignable columns as typed named parameters (W9.13), through
/// `create`, `make`, `fill` and `update`, so fillable, events and
/// timestamps are those of the map forms.
///
/// A column is a parameter when it has an accessor, is not the primary key,
/// a timestamp or a generated column ([ColumnInfo.generation]), and is
/// fillable under the model's `fillable:` and `guarded:` lists as
/// `ModelDefinition.isFillable` reads them, so `fill` never drops one. It
/// is `required` in `createWith`/`makeWith` when it is `NOT NULL` with no
/// database default and no `attributes:` default. In `fillWith`/
/// `updateWith` every parameter is optional, and a nullable column is a
/// [Patch] so it can be set to null. Without a fillable column nothing is
/// written, and [AccessorPlan.warnings] says why.
AccessorPlan typedWriteLines(
  ModelSource model,
  List<ColumnNames> names, {
  SqlDialect dialect = SqlDialect.sqlite,
  String? idType,
  Map<String, String> foreignIds = const {},
}) {
  final params = [
    for (final (:column, :getter, field: _) in names)
      if (getter != null &&
          column.name != model.primaryKey &&
          !model.managedColumns.contains(column.name) &&
          column.generation == null &&
          model.isFillable(column.name))
        (
          column: column,
          getter: getter,
          type: columnType(
            model,
            column,
            dialect: dialect,
            idType: idType,
            foreignIds: foreignIds,
          ),
          required:
              !column.nullable &&
              column.defaultValue == null &&
              !column.autoIncrement &&
              !model.defaults.contains(column.name),
        ),
  ];
  final className = model.className;
  if (params.isEmpty) {
    return AccessorPlan(const [], [
      '$className: no fillable column (fillable: [], guarded: '
          "${model.guarded.map((g) => "'$g'").toList()}); createWith, makeWith, "
          'fillWith and updateWith not generated.',
    ]);
  }
  String base(String type) =>
      type.endsWith('?') ? type.substring(0, type.length - 1) : type;
  final createParams = [
    for (final p in params)
      p.required
          ? '    required ${base(p.type)} ${p.getter},'
          : '    ${base(p.type)}? ${p.getter},',
  ];
  final createMap = [
    for (final p in params)
      p.required
          ? "    ${dartString(p.column.name)}: ${p.getter},"
          : "    ${dartString(p.column.name)}: ?${p.getter},",
  ];
  final patchParams = [
    for (final p in params)
      p.column.nullable
          ? '    Patch<${base(p.type)}?> ${p.getter} = const Patch.absent(),'
          : '    ${base(p.type)}? ${p.getter},',
  ];
  final patchMap = [
    for (final p in params)
      p.column.nullable
          ? "    if (${p.getter}.isPresent) ${dartString(p.column.name)}: "
                '${p.getter}.value,'
          : "    ${dartString(p.column.name)}: ?${p.getter},",
  ];
  // Only a nullable column is a Patch parameter; the doc mentions Patch
  // only when there is one.
  final hasPatch = params.any((p) => p.column.nullable);
  return AccessorPlan([
    '  /// Creates and saves a `$className` (`create` with a map, checked by',
    '  /// the compiler): a `required` column has no default.',
    '  static Future<$className> createWith({',
    ...createParams,
    '  }) => definition.query().create(<String, Object?>{',
    ...createMap,
    '  });',
    '  /// [createWith] without saving (`make`).',
    '  static $className makeWith({',
    ...createParams,
    '  }) => definition.query().make(<String, Object?>{',
    ...createMap,
    '  });',
    if (hasPatch) ...[
      '  /// Fills the given columns (`fill`); `Patch(null)` sets a nullable',
      '  /// one to null.',
    ] else
      '  /// Fills the given columns (`fill`).',
    '  $className fillWith({',
    ...patchParams,
    '  }) {',
    '    fill(<String, Object?>{',
    ...patchMap.map((l) => '  $l'),
    '    });',
    '    return this;',
    '  }',
    if (hasPatch) ...[
      '  /// Updates the given columns and saves (`update`); `Patch(null)` sets',
      '  /// a nullable one to null.',
    ] else
      '  /// Updates the given columns and saves (`update`).',
    '  Future<bool> updateWith({',
    ...patchParams,
    '  }) => update(<String, Object?>{',
    ...patchMap,
    '  });',
  ], const []);
}

const String _accessorsStart = '// <dartisan:accessors>';
const String _accessorsEnd = '// </dartisan:accessors>';

/// Replaces the accessor region of [source]; `null` when the markers are
/// missing.
String? replaceAccessors(String source, List<String> lines) {
  final start = source.indexOf(_accessorsStart);
  final end = source.indexOf(_accessorsEnd);
  if (start == -1 || end == -1 || end < start) {
    return null;
  }
  final lineStart = source.lastIndexOf('\n', end - 1) + 1;
  final indent = source.substring(lineStart, end);
  return '${source.substring(0, start + _accessorsStart.length)}\n'
      '${lines.join('\n')}\n'
      '${indent.trim().isEmpty ? indent : ''}'
      '${source.substring(end)}';
}

const String _staticsStart = '// <dartisan:statics>';
const String _staticsEnd = '// </dartisan:statics>';

/// The query shortcuts `make:model` writes into the statics region of
/// [className] (`User.find(1)`, `User.where(...)`). With [idType]
/// (`--typed-ids`), `find` and `findOrFail` take that type.
List<String> staticLines(String className, {String? idType}) => [
  '  static ModelQuery<$className> query() => definition.query();',
  '  static Future<$className?> find(${idType ?? 'Object'} id) => '
      'query().find(id);',
  '  static Future<$className> findOrFail(${idType ?? 'Object'} id) => '
      'query().findOrFail(id);',
  '  static Future<$className> create(Map<String, Object?> attributes) =>',
  '      query().create(attributes);',
  '  static Future<ModelCollection<$className>> all() => query().get();',
  ...whereStaticLines(className),
];

/// The `where` static of [className]. Its optional arguments default to
/// [QueryBuilder.absent], so `User.where('a', '<>')` (two arguments) and
/// `User.where('a', '<>', null)` (`IS NOT NULL`) reach the query builder
/// apart.
List<String> whereStaticLines(String className) => [
  '  static ModelQuery<$className> where(',
  '    Object column, [',
  '    Object? operatorOrValue = QueryBuilder.absent,',
  '    Object? value = QueryBuilder.absent,',
  '  ]) => query().where(column, operatorOrValue, value);',
];

/// A `where` static written before `QueryBuilder.absent` (Daravel 1.27 and
/// earlier): it passes `null` on for a left-out argument, so two and three
/// arguments look the same to the query builder.
final RegExp _nullForwardingWhere = RegExp(
  r'static\s+ModelQuery<\w+>\s+where\(\s*Object\s+\w+,\s*\[\s*Object\?\s+(\w+),'
  r'\s*Object\?\s+(\w+),?\s*\]\s*\)\s*=>\s*query\(\)\.where\(',
);

/// The warning `model:sync` prints for a model whose statics region still
/// holds a `where` static that passes `null` on, with the lines to paste
/// instead; null when the region has none.
String? whereStaticWarning(String source, String className) {
  final start = source.indexOf(_staticsStart);
  final end = source.indexOf(_staticsEnd);
  if (start == -1 || end < start) {
    return null;
  }
  final match = _nullForwardingWhere.firstMatch(source.substring(start, end));
  if (match == null || match[0]!.contains('QueryBuilder.absent')) {
    return null;
  }
  return '$className: the where static passes null on for a left-out '
      "argument, so $className.where('a', '<>') and "
      "$className.where('a', '<>', null) look the same. Replace it with:\n"
      '${whereStaticLines(className).join('\n')}';
}

/// Fills an empty statics region of [source] with [staticLines]. A region
/// that holds anything belongs to the application and is left alone, as is
/// a source without the markers: both return [source] unchanged. [lines]
/// replaces [staticLines] (`model:sync` passes them formatted).
String fillStatics(
  String source,
  String className, {
  String? idType,
  List<String>? lines,
}) {
  final start = source.indexOf(_staticsStart);
  final end = source.indexOf(_staticsEnd);
  if (start == -1 || end == -1 || end < start) {
    return source;
  }
  if (source.substring(start + _staticsStart.length, end).trim().isNotEmpty) {
    return source;
  }
  final lineStart = source.lastIndexOf('\n', end - 1) + 1;
  final indent = source.substring(lineStart, end);
  return '${source.substring(0, start + _staticsStart.length)}\n'
      '${(lines ?? staticLines(className, idType: idType)).join('\n')}\n'
      '${indent.trim().isEmpty ? indent : ''}'
      '${source.substring(end)}';
}

/// `find(Object id)` and `findOrFail(Object id)` as `make:model` writes them.
final RegExp _untypedFinders = RegExp(
  r'(\b(?:find|findOrFail)\(\s*)Object(\s+id\s*\))',
);

/// Retypes the generated `find(Object id)` and `findOrFail(Object id)` of
/// the statics region of [source] to take [idType] (`--typed-ids`). Other
/// statics, and code outside the region, are left alone.
String typeStatics(String source, String idType) {
  final start = source.indexOf(_staticsStart);
  final end = source.indexOf(_staticsEnd);
  if (start == -1 || end == -1 || end < start) {
    return source;
  }
  final region = source
      .substring(start, end)
      .replaceAllMapped(
        _untypedFinders,
        (m) => '${m.group(1)}$idType${m.group(2)}',
      );
  return '${source.substring(0, start)}$region${source.substring(end)}';
}

/// The reverse of [typeStatics], for a model whose typed id was removed
/// (its `<dartisan:ids>` region deleted): `find(UserId id)` and
/// `findOrFail(UserId id)` in the statics region take `Object` again, so
/// the file does not name a type that is gone. Other statics are left
/// alone.
String untypeStatics(String source, String idType) {
  final start = source.indexOf(_staticsStart);
  final end = source.indexOf(_staticsEnd);
  if (start == -1 || end == -1 || end < start) {
    return source;
  }
  final typed = RegExp(
    r'(\b(?:find|findOrFail)\(\s*)' + RegExp.escape(idType) + r'(\s+id\s*\))',
  );
  final region = source
      .substring(start, end)
      .replaceAllMapped(typed, (m) => '${m.group(1)}Object${m.group(2)}');
  return '${source.substring(0, start)}$region${source.substring(end)}';
}

/// Whether [source] has opted in to typed ids: it holds a
/// `<dartisan:ids>` region (`--typed-ids` wrote it). `model:sync` keeps
/// such a model typed without the flag; deleting the region (and the
/// `idType:` of its definition) opts it out.
bool hasTypedIds(String source) =>
    source.contains(_idsStart) && source.contains(_idsEnd);

/// A model as [foreignIdTypes] sees it: its class, table, primary key,
/// typed id (`null` when it has none) and file name (`assessment.dart`).
typedef TypedModel = ({
  String className,
  String table,
  String primaryKey,
  String? idType,
  String file,
});

/// The typed foreign keys of [model], from the foreign keys of its table
/// ([keys], `Schema.getForeignKeys`) and the project's models by table
/// ([byTable]):
/// - `types`: column → typed id of the referenced model
///   (`assessment_id` → `AssessmentId`) for a one-column key to that
///   model's primary key (or to its table with no column named), when the
///   model has a typed id; a key to [model]'s own table takes its own;
/// - `files`: the model files those types are declared in, other than
///   [file] itself, with the typed id each provides
///   (`assessment.dart` → `AssessmentId`), for [addModelImports];
/// - `notes`: what was left untyped and why, one line each (a referenced
///   model without a typed id; a table two models share);
/// - `unmodelled`: keys to a table no model in `lib/app/models` maps,
///   left untyped and counted (one summary line for the run).
///
/// Left untyped without a note: a composite key, a key to another column
/// than the primary key, and a column [model] casts itself (`casts:`
/// wins). A polymorphic key (`*_type` + `*_id`) has no foreign key
/// constraint, so it never shows up here.
({
  Map<String, String> types,
  Map<String, String> files,
  List<String> notes,
  int unmodelled,
})
foreignIdTypes(
  ModelSource model,
  String file,
  List<ForeignKeyInfo> keys,
  Map<String, List<TypedModel>> byTable,
) {
  final types = <String, String>{};
  final files = <String, String>{};
  final notes = <String>[];
  var unmodelled = 0;
  for (final key in keys) {
    if (key.columns.length != 1 || key.foreignColumns.length > 1) {
      continue;
    }
    final column = key.columns.single;
    if (model.casts.containsKey(column)) {
      continue;
    }
    final targets = byTable[key.foreignTable] ?? const <TypedModel>[];
    if (targets.isEmpty) {
      unmodelled++;
      continue;
    }
    if (targets.length > 1) {
      notes.add(
        '[$column]: table [${key.foreignTable}] has more than one model '
        '(${targets.map((t) => t.className).join(', ')}); left untyped.',
      );
      continue;
    }
    final target = targets.single;
    if (key.foreignColumns case [final referenced]
        when referenced != target.primaryKey) {
      continue;
    }
    final idType = target.idType;
    if (idType == null) {
      notes.add(
        '[$column]: ${target.className} has no typed id; left untyped.',
      );
      continue;
    }
    types[column] = idType;
    if (target.file != file) {
      files[target.file] = idType;
    }
  }
  return (types: types, files: files, notes: notes, unmodelled: unmodelled);
}

/// [source] with an import of each model file in [idTypes] (file → the
/// typed id it declares, `assessment.dart` → `AssessmentId`) whose typed
/// id it does not see yet. It sees it through an import without a prefix
/// of the file itself, or of the models barrel `models.dart` when
/// [barrel] (its text) exports the file, whose `show`/`hide` lets the
/// name through. Each import added is one line in the import block, at
/// its sorted place when the block is sorted (`dart:`, `package:`, then
/// relative, each alphabetically), otherwise after the last import; no
/// import is removed or moved. `added` names the imports added.
///
/// The files of [idTypes], and [from], the file [source] is, are paths
/// from `lib/app/models`: `assessment.dart`, a subfolder's
/// `billing/invoice.dart`, a module's `../billing/models/invoice.dart`
/// (#480). An import is relative to [from], and an import of the file
/// from `package:` counts too.
({String source, List<String> added}) addModelImports(
  String source,
  Map<String, String> idTypes, {
  String? barrel,
  String from = 'model.dart',
}) {
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  final imports = unit.directives.whereType<ImportDirective>().toList();
  bool lets(ImportDirective import, String name) => import.combinators.every(
    (c) => switch (c) {
      ShowCombinator(:final shownNames) => shownNames.any(
        (n) => n.name == name,
      ),
      HideCombinator(:final hiddenNames) => !hiddenNames.any(
        (n) => n.name == name,
      ),
    },
  );
  // Every path from lib/ (`app/models/user.dart`).
  String fromLib(String fromModels) =>
      p.posix.normalize(p.posix.join('app/models', fromModels));
  final directory = p.posix.dirname(fromLib(from));
  String? imported(String uri) {
    if (uri.startsWith('package:')) {
      final slash = uri.indexOf('/');
      return slash < 0 ? null : uri.substring(slash + 1);
    }
    return uri.contains(':')
        ? null
        : p.posix.normalize(p.posix.join(directory, uri));
  }

  bool modelUri(String uri, String file) => imported(uri) == fromLib(file);
  bool exported(String file) =>
      barrel != null &&
      RegExp(
        "^export\\s+'${RegExp.escape(p.posix.normalize(file))}'\\s*;",
        multiLine: true,
      ).hasMatch(barrel);
  bool sees(String file, String idType) => imports.any((import) {
    final uri = import.uri.stringValue ?? '';
    if (import.prefix != null || !lets(import, idType)) {
      return false;
    }
    return modelUri(uri, file) ||
        (modelUri(uri, 'models.dart') && exported(file));
  });
  final missing = [
    for (final MapEntry(key: file, value: idType) in idTypes.entries)
      if (!sees(file, idType)) p.posix.relative(fromLib(file), from: directory),
  ]..sort();
  if (missing.isEmpty) {
    return (source: source, added: const []);
  }
  int group(String uri) => uri.startsWith('dart:')
      ? 0
      : uri.startsWith('package:')
      ? 1
      : 2;
  int compare(String a, String b) {
    final byGroup = group(a).compareTo(group(b));
    return byGroup != 0 ? byGroup : a.compareTo(b);
  }

  final uris = [for (final i in imports) i.uri.stringValue ?? ''];
  var sorted = true;
  for (var i = 1; i < uris.length; i++) {
    sorted &= compare(uris[i - 1], uris[i]) <= 0;
  }
  final inserts = <(int, int, String)>[];
  for (final (index, file) in missing.indexed) {
    final line = "import '$file';";
    if (imports.isEmpty) {
      final library = unit.directives.whereType<LibraryDirective>();
      inserts.add(
        library.isEmpty
            ? (0, index, '$line\n${index == missing.length - 1 ? '\n' : ''}')
            : (library.first.end, index, '\n${index == 0 ? '\n' : ''}$line'),
      );
      continue;
    }
    final after = sorted
        ? imports.where((i) => compare(i.uri.stringValue ?? '', file) > 0)
        : const <ImportDirective>[];
    inserts.add(
      after.isEmpty
          ? (imports.last.end, index, '\n$line')
          : (after.first.offset, index, '$line\n'),
    );
  }
  // From the last offset back, so earlier offsets stay valid; at one
  // offset the later file first, so the files end up in order.
  inserts.sort(
    (a, b) => a.$1 != b.$1 ? b.$1.compareTo(a.$1) : b.$2.compareTo(a.$2),
  );
  var result = source;
  for (final (offset, _, text) in inserts) {
    result = result.replaceRange(offset, offset, text);
  }
  return (source: result, added: missing);
}

const String _idsStart = '// <dartisan:ids>';
const String _idsEnd = '// </dartisan:ids>';

/// The name of [className]'s typed id (`UserId`).
String idTypeName(String className) => '${className}Id';

/// The typed id of [model] for `--typed-ids`: the representation (`int` or
/// `String`) of its primary key among [columns], or a `warning` when the
/// key has no column or another type.
({String? representation, String? warning}) typedIdRepresentation(
  ModelSource model,
  List<ColumnInfo> columns, {
  SqlDialect dialect = SqlDialect.sqlite,
}) {
  for (final column in columns) {
    if (column.name != model.primaryKey) {
      continue;
    }
    final type = dartTypeFor(
      column,
      model.casts[column.name],
      dialect: dialect,
    ).type;
    if (type == 'int' || type == 'String') {
      return (representation: type, warning: null);
    }
    return (
      representation: null,
      warning:
          'Primary key [${model.primaryKey}] is a $type, not an int or a '
          'String: no typed id.',
    );
  }
  return (
    representation: null,
    warning: 'No column for primary key [${model.primaryKey}]: no typed id.',
  );
}

/// The values the `model.id` stub is rendered with.
Map<String, String> idStubValues(String className, String representation) => {
  'class': className,
  'idType': representation,
  'idParse': representation == 'int'
      ? 'int.parse(raw)'
      : "raw.isEmpty ? throw const FormatException('Empty id.') : raw",
};

/// Replaces the `<dartisan:ids>` region of [source] with [code], or appends
/// the region at the end of the file when it has none (extension types are
/// top-level declarations, so the region sits outside the class).
String replaceIds(String source, String code) {
  final body = code.trimRight();
  final start = source.indexOf(_idsStart);
  final end = source.indexOf(_idsEnd);
  if (start != -1 && end > start) {
    return '${source.substring(0, start + _idsStart.length)}\n'
        '$body\n'
        '${source.substring(end)}';
  }
  final base = source.endsWith('\n') ? source : '$source\n';
  return '$base\n$_idsStart\n$body\n$_idsEnd\n';
}

/// What `model:sync` makes of one model file.
typedef ModelSync = ({
  String? source,
  AccessorPlan plan,
  List<String> warnings,
});

/// Syncs [source] (a model file parsed as [model]) with its table's
/// [columns]: fills an empty statics region and rewrites the accessors.
/// With [idStub] (the `model.id` template, for a model opted in to typed
/// ids), also writes the typed id into the `<dartisan:ids>` region and
/// types the primary key getter, `find` and `findOrFail` with it; without
/// it a `find(UserId id)` left from an opt-out takes `Object` again
/// ([untypeStatics]). [foreignIds] types foreign keys ([foreignIdTypes]).
/// `source` is `null` when the file has no accessors region.
///
/// With [formatter] (`model:sync` passes the project's), the code written
/// into each region is laid out as `dart format` would, so a synced model
/// stays format-clean; code outside the regions is never touched. A region
/// the formatter cannot parse is written as generated, with a warning.
ModelSync syncModelSource(
  String source,
  ModelSource model,
  List<ColumnInfo> columns, {
  SqlDialect dialect = SqlDialect.sqlite,
  String? idStub,
  RegionFormatter? formatter,
  Map<String, String> foreignIds = const {},
}) {
  final warnings = <String>[?whereStaticWarning(source, model.className)];
  List<String> members(List<String> lines, String region) {
    if (formatter == null) {
      return lines;
    }
    final formatted = formatter.members(lines.join('\n'));
    if (formatter.lastFailure != null) {
      warnings.add(
        'The $region region could not be formatted (${formatter.lastFailure}); '
        'written as generated.',
      );
    }
    return formatted.split('\n');
  }

  String? idType;
  var next = source;
  if (idStub != null) {
    final typed = typedIdRepresentation(model, columns, dialect: dialect);
    if (typed.warning != null) {
      warnings.add(typed.warning!);
    }
    final representation = typed.representation;
    if (representation != null) {
      idType = idTypeName(model.className);
      var ids = renderStub(
        idStub,
        idStubValues(model.className, representation),
      );
      if (formatter != null) {
        ids = formatter.topLevel(ids);
        if (formatter.lastFailure != null) {
          warnings.add(
            'The ids region could not be formatted '
            '(${formatter.lastFailure}); written as generated.',
          );
        }
      }
      next = replaceIds(
        typeStatics(
          fillStatics(
            next,
            model.className,
            idType: idType,
            lines: members(
              staticLines(model.className, idType: idType),
              'statics',
            ),
          ),
          idType,
        ),
        ids,
      );
    }
  }
  if (idType == null) {
    next = fillStatics(
      untypeStatics(next, idTypeName(model.className)),
      model.className,
      lines: members(staticLines(model.className), 'statics'),
    );
  }
  final plan = planAccessors(
    model,
    columns,
    dialect: dialect,
    idType: idType,
    foreignIds: foreignIds,
  );
  warnings.insertAll(0, plan.warnings);
  for (final key in unreadRelations(source, model)) {
    warnings.add(
      'Relation [$key] could not be read: model:sync reads '
      "`'$key': () => HasMany<Post>(...)` and the other relation classes "
      'written that way, so it has no rels entry, getter or relation path; '
      "the string '$key' still loads it.",
    );
  }
  final accessors = replaceAccessors(next, members(plan.lines, 'accessors'));
  if (accessors == null) {
    return (source: null, plan: plan, warnings: warnings);
  }
  final paths = relationPathPlan(model, {
    for (final n in columnNames(columns, reserved: model.staticMethods))
      ?n.getter,
  });
  warnings.addAll(paths.warnings);
  var code = paths.lines.join('\n');
  if (formatter != null && code.isNotEmpty) {
    code = formatter.topLevel(code);
    if (formatter.lastFailure != null) {
      warnings.add(
        'The relation-path region could not be formatted '
        '(${formatter.lastFailure}); written as generated.',
      );
    }
  }
  return (
    source: replaceRelationPath(accessors, code),
    plan: plan,
    warnings: warnings,
  );
}
