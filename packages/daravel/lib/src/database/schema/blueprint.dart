import 'package:meta/meta.dart';

import '../query_executor.dart';
import 'schema_grammars.dart';
import 'sqlite_schema.dart';

/// Column types supported by the schema builder.
enum ColumnType {
  /// An auto-incrementing integer primary key ([Blueprint.id]).
  increments,

  /// `VARCHAR(length)` ([Blueprint.string]).
  string,

  /// Fixed-length `CHAR(length)` ([Blueprint.char]).
  char,

  /// `TEXT` ([Blueprint.text]).
  text,

  /// `MEDIUMTEXT` on MySQL, `TEXT` elsewhere ([Blueprint.mediumText]).
  mediumText,

  /// `LONGTEXT` on MySQL, `TEXT` elsewhere ([Blueprint.longText]).
  longText,

  /// A 32-bit integer ([Blueprint.integer]).
  integer,

  /// An 8-bit integer ([Blueprint.tinyInteger]).
  tinyInteger,

  /// A 16-bit integer ([Blueprint.smallInteger]).
  smallInteger,

  /// A 64-bit integer ([Blueprint.bigInteger]).
  bigInteger,

  /// A fixed-point number with a precision and scale ([Blueprint.decimal]).
  decimal,

  /// A floating point number ([Blueprint.float]).
  float,

  /// A double-precision floating point number ([Blueprint.doublePrecision]).
  doublePrecision,

  /// A boolean; `TINYINT(1)` on MySQL, an integer on SQLite ([Blueprint.boolean]).
  boolean,

  /// A date without a time ([Blueprint.date]).
  date,

  /// A date and time ([Blueprint.dateTime]).
  dateTime,

  /// A time of day ([Blueprint.time]).
  time,

  /// A timestamp ([Blueprint.timestamp], [Blueprint.timestamps]).
  timestamp,

  /// JSON; `JSONB` on PostgreSQL, text on SQLite ([Blueprint.json]).
  json,

  /// A UUID; `UUID` on PostgreSQL and MariaDB 10.7, `CHAR(36)` elsewhere
  /// ([Blueprint.uuid]).
  uuid,

  /// Binary data: `BLOB` or `BYTEA` ([Blueprint.binary]).
  binary,

  /// One of a fixed list of strings ([Blueprint.enumeration]).
  enumeration,

  /// A vector of numbers for similarity search ([Blueprint.vector]).
  vector,

  /// A PostgreSQL full text `tsvector` ([Blueprint.tsvector]).
  tsvector,
}

/// A column being defined (or changed) inside a [Blueprint].
final class ColumnDefinition {
  /// A column named [name] of [type]; [Blueprint]'s column methods create
  /// it, so application code rarely calls this.
  ColumnDefinition(
    this.name,
    this.type, {
    this.length,
    this.precision,
    this.scale,
    this.allowed = const <String>[],
  });

  /// The column name.
  final String name;

  /// The column type.
  final ColumnType type;

  /// The length of a string or char column, or the dimensions of a vector.
  final int? length;

  /// The total number of digits of a decimal column, or the digits of a
  /// fraction of a second of a date and time, timestamp or time column
  /// (null for the database's own default).
  final int? precision;

  /// The digits after the decimal point of a decimal column.
  final int? scale;

  /// Allowed values for [ColumnType.enumeration].
  final List<String> allowed;

  bool _nullable = false;
  bool _unique = false;
  bool _primary = false;
  bool _index = false;
  bool _unsigned = false;
  bool _useCurrent = false;
  bool _useCurrentOnUpdate = false;
  bool _hasDefault = false;
  bool _change = false;
  Object? _defaultValue;
  String? _defaultRaw;
  Map<SqlDialect, String> _defaultRawFor = const {};
  String? _comment;
  String? _charset;
  String? _collation;
  ColumnGeneration? _generation;

  /// Whether the column accepts `NULL` ([nullable]).
  bool get isNullable => _nullable;

  /// Whether the column has a unique index ([unique]).
  bool get isUnique => _unique;

  /// Whether the column is the primary key ([primary]).
  bool get isPrimary => _primary;

  /// Whether the column has a plain index ([index]).
  bool get hasIndex => _index;

  /// Whether the column is `UNSIGNED` on MySQL ([unsigned]).
  bool get isUnsigned => _unsigned;

  /// Whether the column defaults to `CURRENT_TIMESTAMP` ([useCurrent]).
  bool get usesCurrent => _useCurrent;

  /// Whether MySQL and MariaDB set the column to the current time when an
  /// update changes its row ([useCurrentOnUpdate]).
  bool get usesCurrentOnUpdate => _useCurrentOnUpdate;

  /// Whether the column has any default: a value, raw SQL or the current time.
  bool get hasDefault => _hasDefault || _defaultRaw != null || _useCurrent;

  /// The default given to [defaultTo].
  Object? get defaultValue => _defaultValue;

  /// The raw SQL default given to [defaultRaw], for every database it does
  /// not name another for.
  String? get rawDefault => _defaultRaw;

  /// The raw SQL default for [dialect]: the one [defaultRaw] names for it
  /// (`mysql:` serves MariaDB too, unless `mariadb:` is given), else
  /// [rawDefault].
  String? rawDefaultFor(SqlDialect dialect) => _defaultRaw == null
      ? null
      : _defaultRawFor[dialect] ??
            (dialect == SqlDialect.mariadb
                ? _defaultRawFor[SqlDialect.mysql]
                : null) ??
            _defaultRaw;

  /// The comment given to [comment].
  String? get commentText => _comment;

  /// The character set given to [charset].
  String? get charsetName => _charset;

  /// The collation given to [collation].
  String? get collationName => _collation;

  /// Whether this modifies an existing column ([change]).
  bool get isChange => _change;

  /// How the database computes the column ([virtualAs], [storedAs]), or
  /// null for a column that holds what is written to it.
  ColumnGeneration? get generation => _generation;

  /// Whether the column is an auto-incrementing primary key.
  bool get isAutoIncrement => type == .increments;

  /// Allows `NULL` in the column (`->nullable()`); `nullable(false)` makes it
  /// `NOT NULL` again when changing a column.
  ColumnDefinition nullable([bool value = true]) {
    _nullable = value;
    return this;
  }

  /// Adds a unique index on the column (`->unique()`).
  ColumnDefinition unique() {
    _unique = true;
    return this;
  }

  /// Makes the column the primary key (`->primary()`).
  ColumnDefinition primary() {
    _primary = true;
    return this;
  }

  /// Adds an index on the column (`->index()`).
  ColumnDefinition index() {
    _index = true;
    return this;
  }

  /// Makes the column `UNSIGNED` on MySQL; other databases ignore it.
  ColumnDefinition unsigned() {
    _unsigned = true;
    return this;
  }

  /// The column's default value (`->default($value)`), written as a SQL
  /// literal.
  ColumnDefinition defaultTo(Object? value) {
    _hasDefault = true;
    _defaultValue = value;
    return this;
  }

  /// Raw SQL default (`defaultRaw('CURRENT_TIMESTAMP')`, Laravel's
  /// `->default(DB::raw(...))`), written as given: never take it from
  /// input.
  ///
  /// An expression is rarely written the same way on every database, so
  /// [sqlite], [postgres], [mysql] (MySQL, and MariaDB unless [mariadb] is
  /// given) and [mariadb] replace [expression] on theirs: a default a
  /// Laravel-owned MariaDB table has (`DEFAULT unix_timestamp()`) can be
  /// declared once and still build the SQLite test database (#540).
  ///
  /// ```dart
  /// table.integer('ts_created_at').nullable().defaultRaw(
  ///   'unix_timestamp()',
  ///   sqlite: "CAST(strftime('%s', 'now') AS INTEGER)",
  ///   postgres: 'extract(epoch from now())::integer',
  /// );
  /// ```
  ///
  /// SQLite and MySQL take an expression default only in parentheses: on
  /// them, an expression that needs them gets them (`DEFAULT
  /// (unix_timestamp())` on MySQL 8). A literal (`0`, `'draft'`, `NULL`),
  /// the current time (`CURRENT_TIMESTAMP`, with `ON UPDATE ...` on MySQL)
  /// and an expression already in parentheses are written as given, as is
  /// every expression on PostgreSQL and MariaDB. MySQL takes
  /// `CURRENT_DATE` and `CURRENT_TIME` only in parentheses, and gets them.
  ColumnDefinition defaultRaw(
    String expression, {
    String? sqlite,
    String? postgres,
    String? mysql,
    String? mariadb,
  }) {
    _defaultRaw = expression;
    _defaultRawFor = {
      SqlDialect.sqlite: ?sqlite,
      SqlDialect.postgres: ?postgres,
      SqlDialect.mysql: ?mysql,
      SqlDialect.mariadb: ?mariadb,
    };
    return this;
  }

  /// The current time as the default: `DEFAULT CURRENT_TIMESTAMP`, or the
  /// current day for a [Blueprint.date] column.
  ColumnDefinition useCurrent() {
    _useCurrent = true;
    return this;
  }

  /// On MySQL and MariaDB, sets a date and time or timestamp column to the
  /// current time when an update changes its row and gives it no value:
  /// `ON UPDATE CURRENT_TIMESTAMP`, with the column's precision, whether it
  /// has a default or not. PostgreSQL and SQLite have no such column and
  /// ignore it, as in Laravel, and so does a column of another type.
  ///
  /// Like the rest of a column, a [change] drops it unless it is named
  /// again.
  ColumnDefinition useCurrentOnUpdate() {
    _useCurrentOnUpdate = true;
    return this;
  }

  /// A comment on the column (`->comment('...')`). SQLite keeps none.
  ColumnDefinition comment(String text) {
    _comment = text;
    return this;
  }

  /// The character set of a text column on MySQL and MariaDB
  /// (`->charset('latin1')`): `CHARACTER SET latin1`. PostgreSQL and SQLite
  /// have none for a column and ignore it, as in Laravel.
  ///
  /// The name takes letters, digits and `_`; any other is an
  /// `ArgumentError` when the migration runs.
  ColumnDefinition charset(String name) {
    _charset = name;
    return this;
  }

  /// The collation of a text column (`->collation('utf8mb4_bin')`), by which
  /// it compares and sorts, on every database, each with names of its own:
  /// `utf8mb4_bin` on MySQL, `C` or `en-x-icu` on PostgreSQL, `NOCASE` on
  /// SQLite.
  ///
  /// The name takes letters, digits and `_`, and on PostgreSQL `.`, `-`,
  /// `@` and a space too (`nb_NO.utf8`); any other is an `ArgumentError`
  /// when the migration runs.
  ///
  /// A [change] that does not name it again gives the column the default
  /// one, as in Laravel, except on SQLite, where a changed column keeps
  /// its own.
  ColumnDefinition collation(String name) {
    _collation = name;
    return this;
  }

  /// Makes the column a virtual generated column, computed from
  /// [expression] when a row is read (`->virtualAs($expression)`):
  /// `GENERATED ALWAYS AS (expression) VIRTUAL` on MySQL, MariaDB and
  /// SQLite. PostgreSQL gets stored generated columns only, as in Laravel,
  /// so the schema grammar refuses it there: use [storedAs].
  ///
  /// [expression] is SQL written into the statement as it is: never build
  /// it from input. A generated column takes no default, and MariaDB has no
  /// `NOT NULL` one: give it [nullable] there.
  ColumnDefinition virtualAs(String expression) {
    _generation = ColumnGeneration(
      type: ColumnGenerationType.virtual,
      expression: expression,
    );
    return this;
  }

  /// Makes the column a stored generated column, computed from
  /// [expression] when a row is written and kept on disk
  /// (`->storedAs($expression)`): `GENERATED ALWAYS AS (expression)
  /// STORED` on every database. As for [virtualAs], [expression] is written
  /// as it is.
  ColumnDefinition storedAs(String expression) {
    _generation = ColumnGeneration(
      type: ColumnGenerationType.stored,
      expression: expression,
    );
    return this;
  }

  /// Marks the column as a modification of an existing column
  /// (`Schema.table` only).
  ColumnDefinition change() {
    _change = true;
    return this;
  }
}

/// A `foreignId()` column that can be `constrained()`.
final class ForeignIdDefinition extends ColumnDefinition {
  /// A foreign id column of `blueprint`; created by [Blueprint.foreignId].
  ForeignIdDefinition(super.name, super.type, this._blueprint);

  final Blueprint _blueprint;

  /// Adds a foreign key to [table] (guessed from the column name:
  /// `user_id` → `users`) referencing [column].
  ForeignKeyDefinition constrained([String? table, String column = 'id']) {
    final target = table ?? guessTable(name);
    return _blueprint.foreign([name]).references(column).on(target);
  }

  /// `user_id` → `users`, `category_id` → `categories`.
  static String guessTable(String column) {
    final base = column.endsWith('_id')
        ? column.substring(0, column.length - 3)
        : column;
    if (base.endsWith('y') && !base.endsWith('ey')) {
      return '${base.substring(0, base.length - 1)}ies';
    }
    if (base.endsWith('s') ||
        base.endsWith('x') ||
        base.endsWith('ch') ||
        base.endsWith('sh')) {
      return '${base}es';
    }
    return '${base}s';
  }

  @override
  ForeignIdDefinition nullable([bool value = true]) {
    super.nullable(value);
    return this;
  }
}

/// A foreign key constraint.
final class ForeignKeyDefinition {
  /// A foreign key on [columns]; created by [Blueprint.foreign] and
  /// [ForeignIdDefinition.constrained].
  ForeignKeyDefinition(this.columns, {this._name});

  /// The local columns of the key.
  final List<String> columns;
  final String? _name;

  /// The columns it references in [referencedTable] (`id` by default).
  List<String> referencedColumns = const <String>['id'];

  /// The table it references ([on]).
  String? referencedTable;

  /// The `ON DELETE` action ([onDelete]), upper case.
  String? onDeleteAction;

  /// The `ON UPDATE` action ([onUpdate]), upper case.
  String? onUpdateAction;

  /// Constraint name (`<table>_<columns>_foreign` when unset).
  String nameFor(String table) =>
      _name ?? '${table}_${columns.join('_')}_foreign';

  /// The referenced column, or a list of columns (`->references('id')`).
  ForeignKeyDefinition references(Object column) {
    referencedColumns = column is List<String> ? column : <String>['$column'];
    return this;
  }

  /// The referenced table (`->on('users')`).
  ForeignKeyDefinition on(String table) {
    referencedTable = table;
    return this;
  }

  /// The action when the referenced row is deleted: `cascade`, `restrict`,
  /// `set null` or `no action`.
  ForeignKeyDefinition onDelete(String action) {
    onDeleteAction = action.toUpperCase();
    return this;
  }

  /// The action when the referenced key changes.
  ForeignKeyDefinition onUpdate(String action) {
    onUpdateAction = action.toUpperCase();
    return this;
  }

  /// Deletes the rows when the referenced row is deleted.
  ForeignKeyDefinition cascadeOnDelete() => onDelete('cascade');

  /// Refuses to delete a referenced row while rows point at it.
  ForeignKeyDefinition restrictOnDelete() => onDelete('restrict');

  /// Sets the column to `NULL` when the referenced row is deleted.
  ForeignKeyDefinition nullOnDelete() => onDelete('set null');

  /// Updates the column when the referenced key changes.
  ForeignKeyDefinition cascadeOnUpdate() => onUpdate('cascade');
}

/// A table-level index.
final class IndexDefinition {
  /// An index on [columns]; [unique] makes it a unique index.
  const IndexDefinition(
    this.columns, {
    required this.unique,
    this.name,
    this.vector = false,
  });

  /// The indexed columns, in order.
  final List<String> columns;

  /// Whether the index is unique.
  final bool unique;

  /// The index name; Laravel's `<table>_<columns>_<kind>` when null.
  final String? name;

  /// An approximate index for distance queries ([Blueprint.vectorIndex]).
  final bool vector;

  /// The index name in [table]: [name], or `<table>_<columns>_index`,
  /// `_unique` or `_vectorindex` as Laravel names it.
  String nameFor(String table) =>
      name ??
      '${table}_${columns.join('_')}_'
          '${vector
              ? 'vectorindex'
              : unique
              ? 'unique'
              : 'index'}';
}

/// Collects column, index and foreign key definitions for `Schema.create`
/// and the change commands for `Schema.table`.
final class Blueprint {
  /// A blueprint for [table]; [alter] when it changes an existing table.
  /// `Schema.create` and `Schema.table` create it for the callback.
  Blueprint(this.table, {this.alter = false});

  /// The table being created or changed.
  final String table;

  /// Whether this blueprint modifies an existing table.
  final bool alter;

  /// The columns added or changed, in order.
  final List<ColumnDefinition> columns = <ColumnDefinition>[];

  /// The table-level indexes ([index], [unique], [vectorIndex]).
  final List<IndexDefinition> indexes = <IndexDefinition>[];

  /// The foreign keys ([foreign], [ForeignIdDefinition.constrained]).
  final List<ForeignKeyDefinition> foreignKeys = <ForeignKeyDefinition>[];

  /// A primary key over several columns ([primary]), when creating.
  IndexDefinition? primaryKey;

  /// Columns to drop ([dropColumn]).
  final List<String> dropColumns = <String>[];

  /// Columns to rename, as (from, to) ([renameColumn]).
  final List<(String, String)> renameColumns = <(String, String)>[];

  /// Indexes to drop by name ([dropIndex], [dropUnique]).
  final List<String> dropIndexes = <String>[];

  /// Foreign keys to drop by name ([dropForeign]).
  final List<String> dropForeignKeys = <String>[];

  /// The character set given to [charset].
  String? get charsetName => _charset;
  String? _charset;

  /// The collation given to [collation].
  String? get collationName => _collation;
  String? _collation;

  /// Columns being added (not changed).
  List<ColumnDefinition> get addedColumns =>
      columns.where((c) => !c.isChange).toList();

  /// Columns being changed.
  List<ColumnDefinition> get changedColumns =>
      columns.where((c) => c.isChange).toList();

  ColumnDefinition _add(ColumnDefinition column) {
    columns.add(column);
    return column;
  }

  /// Auto-incrementing primary key.
  ColumnDefinition id([String name = 'id']) =>
      _add(ColumnDefinition(name, ColumnType.increments));

  /// UUID primary key (client generated). `UUID` on PostgreSQL, and on
  /// MariaDB from 10.7 with the `mariadb` driver; `CHAR(36)` on MySQL and
  /// with the `mysql` driver, as in Laravel. A foreign key needs the type of
  /// the column it refers to: `char('user_id', length: 36)` for one that is
  /// `CHAR(36)`.
  ColumnDefinition uuid([String name = 'uuid']) =>
      _add(ColumnDefinition(name, ColumnType.uuid));

  /// ULID column (26 chars).
  ColumnDefinition ulid([String name = 'ulid']) =>
      _add(ColumnDefinition(name, ColumnType.char, length: 26));

  /// `BIGINT UNSIGNED` style foreign key column; chain `.constrained()`.
  ForeignIdDefinition foreignId(String name) {
    final column = ForeignIdDefinition(name, ColumnType.bigInteger, this)
      ..unsigned();
    columns.add(column);
    return column;
  }

  /// UUID foreign key column; chain `.constrained()`.
  ForeignIdDefinition foreignUuid(String name) {
    final column = ForeignIdDefinition(name, ColumnType.uuid, this);
    columns.add(column);
    return column;
  }

  /// Polymorphic columns `{name}_type` (string) and `{name}_id` (unsigned
  /// big integer) with a composite index, as Laravel's `morphs()` creates.
  void morphs(String name, {String? indexName}) =>
      _morphs(name, unsignedBigInteger, nullable: false, indexName: indexName);

  /// [morphs] with both columns nullable.
  void nullableMorphs(String name, {String? indexName}) =>
      _morphs(name, unsignedBigInteger, nullable: true, indexName: indexName);

  /// [morphs] with a UUID `{name}_id`.
  void uuidMorphs(String name, {String? indexName}) =>
      _morphs(name, uuid, nullable: false, indexName: indexName);

  /// [uuidMorphs] with both columns nullable.
  void nullableUuidMorphs(String name, {String? indexName}) =>
      _morphs(name, uuid, nullable: true, indexName: indexName);

  /// [morphs] with a ULID `{name}_id`.
  void ulidMorphs(String name, {String? indexName}) =>
      _morphs(name, ulid, nullable: false, indexName: indexName);

  /// [ulidMorphs] with both columns nullable.
  void nullableUlidMorphs(String name, {String? indexName}) =>
      _morphs(name, ulid, nullable: true, indexName: indexName);

  void _morphs(
    String name,
    ColumnDefinition Function(String name) id, {
    required bool nullable,
    String? indexName,
  }) {
    final type = string('${name}_type');
    final key = id('${name}_id');
    if (nullable) {
      type.nullable();
      key.nullable();
    }
    index(['${name}_type', '${name}_id'], name: indexName);
  }

  /// A `VARCHAR` column of up to [length] characters (`$table->string()`).
  ColumnDefinition string(String name, {int length = 255}) =>
      _add(ColumnDefinition(name, ColumnType.string, length: length));

  /// A fixed-length `CHAR` column of [length] characters.
  ColumnDefinition char(String name, {int length = 255}) =>
      _add(ColumnDefinition(name, ColumnType.char, length: length));

  /// A `TEXT` column.
  ColumnDefinition text(String name) =>
      _add(ColumnDefinition(name, ColumnType.text));

  /// `MEDIUMTEXT` on MySQL (16 MB), `TEXT` elsewhere.
  ColumnDefinition mediumText(String name) =>
      _add(ColumnDefinition(name, ColumnType.mediumText));

  /// `LONGTEXT` on MySQL (4 GB), `TEXT` elsewhere.
  ColumnDefinition longText(String name) =>
      _add(ColumnDefinition(name, ColumnType.longText));

  /// A 32-bit integer column.
  ColumnDefinition integer(String name) =>
      _add(ColumnDefinition(name, ColumnType.integer));

  /// An 8-bit integer column.
  ColumnDefinition tinyInteger(String name) =>
      _add(ColumnDefinition(name, ColumnType.tinyInteger));

  /// A 16-bit integer column.
  ColumnDefinition smallInteger(String name) =>
      _add(ColumnDefinition(name, ColumnType.smallInteger));

  /// A 64-bit integer column.
  ColumnDefinition bigInteger(String name) =>
      _add(ColumnDefinition(name, ColumnType.bigInteger));

  /// An unsigned 64-bit integer column (unsigned on MySQL only).
  ColumnDefinition unsignedBigInteger(String name) =>
      bigInteger(name).unsigned();

  /// An unsigned 32-bit integer column (unsigned on MySQL only).
  ColumnDefinition unsignedInteger(String name) => integer(name).unsigned();

  /// A fixed-point column of [precision] digits, [scale] of them after the
  /// point: `decimal('price', precision: 10, scale: 2)`.
  ColumnDefinition decimal(String name, {int precision = 8, int scale = 2}) =>
      _add(
        ColumnDefinition(
          name,
          ColumnType.decimal,
          precision: precision,
          scale: scale,
        ),
      );

  /// A floating point column of [precision] bits, double precision unless
  /// told otherwise, as Laravel's: `precision: 24` or less makes a
  /// single-precision one on PostgreSQL, MySQL and MariaDB. SQLite's are
  /// always double.
  ColumnDefinition float(String name, {int? precision = 53}) =>
      _add(ColumnDefinition(name, ColumnType.float, precision: precision));

  /// A double-precision floating point column (`$table->double()`).
  ColumnDefinition doublePrecision(String name) =>
      _add(ColumnDefinition(name, ColumnType.doublePrecision));

  /// A boolean column.
  ColumnDefinition boolean(String name) =>
      _add(ColumnDefinition(name, ColumnType.boolean));

  /// A date column.
  ColumnDefinition date(String name) =>
      _add(ColumnDefinition(name, ColumnType.date));

  /// A date and time column, keeping [precision] digits of a fraction of a
  /// second (`dateTime($column, precision: 3)`): `TIMESTAMP(p)` on
  /// PostgreSQL, `DATETIME(p)` on MySQL and MariaDB (plain `DATETIME` for
  /// 0), ignored on SQLite. Null leaves the database's default (6 digits on
  /// PostgreSQL, 0 on MySQL); [ArgumentError] outside 0 to 6.
  ColumnDefinition dateTime(String name, {int? precision = 0}) => _add(
    ColumnDefinition(
      name,
      ColumnType.dateTime,
      precision: _fraction(precision),
    ),
  );

  /// A time of day column, with [precision] as for [dateTime]: `TIME(p)`.
  ColumnDefinition time(String name, {int? precision = 0}) => _add(
    ColumnDefinition(name, ColumnType.time, precision: _fraction(precision)),
  );

  /// A timestamp column, with [precision] as for [dateTime]: `TIMESTAMP(p)`
  /// on PostgreSQL, MySQL and MariaDB, where [ColumnDefinition.useCurrent]
  /// writes `CURRENT_TIMESTAMP(p)`, as the column's precision must match.
  ColumnDefinition timestamp(String name, {int? precision = 0}) => _add(
    ColumnDefinition(
      name,
      ColumnType.timestamp,
      precision: _fraction(precision),
    ),
  );

  /// [precision] when it is null or 0 to 6, the digits PostgreSQL, MySQL
  /// and MariaDB keep of a second.
  static int? _fraction(int? precision) {
    if (precision != null && (precision < 0 || precision > 6)) {
      throw ArgumentError.value(
        precision,
        'precision',
        'Fractions of a second have 0 to 6 digits',
      );
    }
    return precision;
  }

  /// A JSON column: `JSONB` on PostgreSQL, `JSON` on MySQL, text on SQLite.
  ColumnDefinition json(String name) =>
      _add(ColumnDefinition(name, ColumnType.json));

  /// Laravel's `jsonb()`; the same as [json], which is already `JSONB` on
  /// PostgreSQL.
  ColumnDefinition jsonb(String name) => json(name);

  /// A `pgvector` column of [dimensions] numbers. SQLite stores it as text, so
  /// a migration still runs in tests, without distance queries.
  ColumnDefinition vector(String name, {int? dimensions}) =>
      _add(ColumnDefinition(name, ColumnType.vector, length: dimensions));

  /// A PostgreSQL `tsvector` column; text on SQLite.
  ColumnDefinition tsvector(String name) =>
      _add(ColumnDefinition(name, ColumnType.tsvector));

  /// A binary column: `BLOB` or `BYTEA`.
  ColumnDefinition binary(String name) =>
      _add(ColumnDefinition(name, ColumnType.binary));

  /// Enum column (emulated with a CHECK constraint where needed).
  ColumnDefinition enumeration(String name, List<String> allowed) =>
      _add(ColumnDefinition(name, ColumnType.enumeration, allowed: allowed));

  /// Nullable `created_at` / `updated_at` columns, with [precision] as for
  /// [timestamp].
  void timestamps({int? precision = 0}) {
    timestamp('created_at', precision: precision).nullable();
    timestamp('updated_at', precision: precision).nullable();
  }

  /// Nullable `deleted_at` column for soft deletes, with [precision] as for
  /// [timestamp].
  ColumnDefinition softDeletes([
    String name = 'deleted_at',
    int? precision = 0,
  ]) => timestamp(name, precision: precision).nullable();

  /// Nullable `remember_token` column.
  ColumnDefinition rememberToken() =>
      string('remember_token', length: 100).nullable();

  /// An HNSW index with cosine distance, as Laravel's `vectorIndex`. SQLite
  /// has none, and goes without.
  void vectorIndex(String column, {String? name}) => indexes.add(
    IndexDefinition([column], unique: false, name: name, vector: true),
  );

  /// An index on [columns], named `<table>_<columns>_index` unless [name] is
  /// given.
  void index(List<String> columns, {String? name}) =>
      indexes.add(IndexDefinition(columns, unique: false, name: name));

  /// A unique index on [columns], named `<table>_<columns>_unique` unless
  /// [name] is given.
  void unique(List<String> columns, {String? name}) =>
      indexes.add(IndexDefinition(columns, unique: true, name: name));

  /// A primary key over [columns] (`$table->primary([...])`), named as
  /// Laravel names it unless [name] is given: `<table>_<columns>_primary`.
  void primary(List<String> columns, {String? name}) =>
      primaryKey = IndexDefinition(
        columns,
        unique: true,
        name: name ?? '${table}_${columns.join('_')}_primary',
      );

  /// Starts a foreign key on [columns]; chain `.references().on()`.
  ForeignKeyDefinition foreign(List<String> columns, {String? name}) {
    final key = ForeignKeyDefinition(columns, name: name);
    foreignKeys.add(key);
    return key;
  }

  /// The default character set of the table that `Schema.create` makes on
  /// MySQL and MariaDB (`$table->charset('latin1')`), in place of `utf8mb4`,
  /// with the collation the server has for it unless [collation] names
  /// one. `Schema.table`, PostgreSQL and SQLite ignore it, as in Laravel.
  /// For the name, see [ColumnDefinition.charset].
  void charset(String name) => _charset = name;

  /// The default collation of the table that `Schema.create` makes on MySQL
  /// and MariaDB (`$table->collation('utf8mb4_bin')`), in place of
  /// `utf8mb4_unicode_ci`; it brings its character set. `Schema.table`,
  /// PostgreSQL and SQLite ignore it, as in Laravel. For the name, see
  /// [ColumnDefinition.charset].
  void collation(String name) => _collation = name;

  // --- change commands (Schema.table) ---------------------------------------

  /// Drops a column, or a list of columns (`Schema.table` only).
  void dropColumn(Object names) =>
      dropColumns.addAll(names is List<String> ? names : <String>['$names']);

  /// Renames the column [from] to [to] (`Schema.table` only).
  void renameColumn(String from, String to) => renameColumns.add((from, to));

  /// Drops the index named [name].
  void dropIndex(String name) => dropIndexes.add(name);

  /// Drops the unique index named [name].
  void dropUnique(String name) => dropIndexes.add(name);

  /// Drops a foreign key by constraint name or by its columns.
  void dropForeign(Object nameOrColumns) => dropForeignKeys.add(
    nameOrColumns is List<String>
        ? '${table}_${nameOrColumns.join('_')}_foreign'
        : '$nameOrColumns',
  );

  /// Drops the soft delete column ([softDeletes]).
  void dropSoftDeletes([String name = 'deleted_at']) => dropColumn(name);

  /// Drops `created_at` and `updated_at` ([timestamps]).
  void dropTimestamps() => dropColumn(const ['created_at', 'updated_at']);
}

/// Column metadata returned by `Schema.getColumns`.
final class ColumnInfo {
  /// Metadata of one column, as `Schema.getColumns` returns it.
  const ColumnInfo({
    required this.name,
    required this.type,
    required this.nullable,
    this.defaultValue,
    this.defaultIsExpression = false,
    this.autoIncrement = false,
    this.primary = false,
    this.generation,
    this.onUpdate,
  });

  /// The column name.
  final String name;

  /// The column type as the database reports it, such as `varchar(255)`.
  final String type;

  /// Whether the column accepts `NULL`.
  final bool nullable;

  /// The default as the database reports it, or null.
  final String? defaultValue;

  /// Whether [defaultValue] is an expression the database evaluates for
  /// each row (`unix_timestamp()`, `CURRENT_TIMESTAMP`, `nextval(...)`),
  /// not a literal (`'draft'`, `0`, `NULL`): what `defaultRaw` writes
  /// against what `defaultTo` writes. Each database reports the two its
  /// own way: MySQL marks an expression `DEFAULT_GENERATED`, and MariaDB,
  /// PostgreSQL and SQLite quote a literal string where an expression
  /// stays bare.
  final bool defaultIsExpression;

  /// Whether the column auto-increments.
  final bool autoIncrement;

  /// Whether the column is (part of) the primary key.
  final bool primary;

  /// How the database computes the column, or null for a column that holds
  /// what is written to it: the `generation` key of Laravel's
  /// `Schema::getColumns()`.
  ///
  /// The database refuses a value for a generated column on insert and
  /// update; `model:sync` gives one a getter only.
  final ColumnGeneration? generation;

  /// What MySQL or MariaDB sets the column to when an `UPDATE` changes its
  /// row and names no value for it (Laravel's `useCurrentOnUpdate()`):
  /// `CURRENT_TIMESTAMP`, or with the digits of a second
  /// `CURRENT_TIMESTAMP(6)`, however the server spells it. Null for a column
  /// without that, and on PostgreSQL and SQLite, which have no such thing.
  final String? onUpdate;

  @override
  String toString() =>
      'ColumnInfo($name $type${nullable ? ' null' : ''}'
      '${generation == null ? '' : ' $generation'})';
}

/// Whether a generated column is computed when read or kept on disk: the
/// `generation.type` of Laravel's `Schema::getColumns()`.
enum ColumnGenerationType {
  /// Computed when the row is read (`VIRTUAL`).
  virtual,

  /// Computed when the row is written and kept on disk (`STORED`, MariaDB's
  /// `PERSISTENT`).
  stored,
}

/// How a generated column is computed, as `Schema.getColumns` reports it in
/// [ColumnInfo.generation]: Laravel's
/// `['type' => 'virtual'|'stored', 'expression' => ...]`.
final class ColumnGeneration {
  /// A generated column of [type], computed by [expression].
  const ColumnGeneration({required this.type, this.expression});

  /// Virtual or stored.
  final ColumnGenerationType type;

  /// The expression as the database reports it (MySQL adds backticks,
  /// PostgreSQL its own parentheses and casts; SQLite's is the text of the
  /// `CREATE TABLE` statement), or null when it could not be read.
  final String? expression;

  @override
  bool operator ==(Object other) =>
      other is ColumnGeneration &&
      other.type == type &&
      other.expression == expression;

  @override
  int get hashCode => Object.hash(type, expression);

  @override
  String toString() =>
      '${type.name} generated'
      '${expression == null ? '' : ' as ($expression)'}';
}

/// A foreign key of a table, as `Schema.getForeignKeys` returns it, in the
/// shape of Laravel's `Schema::getForeignKeys`: [name] (null on SQLite,
/// which does not report it), the [columns] and the [foreignColumns] of
/// [foreignTable] they reference, in order, and the actions
/// ([onUpdate], [onDelete]) in lower case (`cascade`, `set null`,
/// `no action`, ...).
final class ForeignKeyInfo {
  /// One foreign key, as `Schema.getForeignKeys` returns it.
  const ForeignKeyInfo({
    required this.name,
    required this.columns,
    required this.foreignSchema,
    required this.foreignTable,
    required this.foreignColumns,
    required this.onUpdate,
    required this.onDelete,
  });

  /// The constraint name, or null (SQLite).
  final String? name;

  /// The referencing columns of this table, in order.
  final List<String> columns;

  /// The schema of [foreignTable] (`main` on SQLite).
  final String? foreignSchema;

  /// The referenced table.
  final String foreignTable;

  /// The referenced columns, matching [columns] one by one.
  final List<String> foreignColumns;

  /// The `ON UPDATE` action, in lower case.
  final String? onUpdate;

  /// The `ON DELETE` action, in lower case.
  final String? onDelete;

  @override
  String toString() =>
      'ForeignKeyInfo(${columns.join(',')} -> '
      '$foreignTable(${foreignColumns.join(',')}))';
}

/// Compiles blueprints into DDL for one dialect.
abstract class SchemaGrammar {
  /// Grammars are stateless; [forDialect] picks one.
  const SchemaGrammar();

  static final RegExp _identifier = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

  /// The database dialect this grammar writes for.
  SqlDialect get dialect;

  /// The character that opens a quoted identifier: `"`, or a backtick on
  /// MySQL.
  String get quoteOpen => '"';

  /// The character that closes a quoted identifier.
  String get quoteClose => '"';

  /// Quotes an identifier after validating its characters (never trusts
  /// input: an invalid identifier throws instead of being interpolated).
  String wrap(String identifier) {
    if (!_identifier.hasMatch(identifier)) {
      throw ArgumentError.value(
        identifier,
        'identifier',
        'Invalid SQL identifier',
      );
    }
    return '$quoteOpen$identifier$quoteClose';
  }

  /// Quotes [name], which the database itself gave for a table or a key,
  /// whatever characters it has: another tool may have made it.
  @internal
  String wrapExisting(String name) =>
      '$quoteOpen${name.replaceAll(quoteClose, quoteClose * 2)}$quoteClose';

  /// Picks the grammar for [dialect].
  static SchemaGrammar forDialect(SqlDialect dialect) => switch (dialect) {
    .sqlite => const SqliteSchemaGrammar(),
    .postgres => const PostgresSchemaGrammar(),
    .mysql => const MySqlSchemaGrammar(),
    .mariadb => const MySqlSchemaGrammar(SqlDialect.mariadb),
  };

  // --- hooks -----------------------------------------------------------------

  /// SQL type for [column].
  String typeFor(ColumnDefinition column);

  /// Clause appended to an auto-increment column (after the type).
  String get autoIncrementClause;

  /// Whether `UNSIGNED` is supported.
  bool get supportsUnsigned => false;

  /// Whether inline `UNIQUE` on a column is used (else a unique index).
  bool get inlineUnique => false;

  /// Whether enum columns need a CHECK constraint.
  bool get enumAsCheck => true;

  /// The bindings of [compileTableExists], [compileViewExists] and
  /// [compileColumns] for [table].
  List<Object?> tableBindings(String table) => <Object?>[table];

  /// Query returning one row when the table exists ([tableBindings]).
  String compileTableExists();

  /// Query returning one row when the view exists ([tableBindings]).
  String compileViewExists();

  /// Query listing user table names (column `name`).
  String compileListTables();

  /// Query returning raw column rows of a table ([tableBindings]).
  String compileColumns();

  /// Normalizes a raw column row from [compileColumns].
  ColumnInfo columnInfo(Map<String, Object?> row);

  /// Query returning one row per foreign key of a table
  /// ([foreignKeyBindings]): `name`, `columns` and `foreign_columns`
  /// (comma-separated, in order), `foreign_schema`, `foreign_table`,
  /// `on_update`, `on_delete`, as Laravel 13's `compileForeignKeys`.
  ///
  /// The grammars of Daravel implement it; a grammar written elsewhere
  /// that does not throws [UnsupportedError], and callers that only use
  /// the keys as a hint (`model:sync` typing a foreign key) carry on
  /// without them.
  String compileForeignKeys() => throw UnsupportedError(
    'This schema grammar ($runtimeType) does not report foreign keys.',
  );

  /// The bindings of [compileForeignKeys] for [table].
  List<Object?> foreignKeyBindings(String table) => tableBindings(table);

  /// Normalizes a raw row from [compileForeignKeys], as Laravel's
  /// `processForeignKeys`.
  ///
  /// A key whose referenced columns the DDL leaves out (`REFERENCES parent`
  /// on SQLite, which then means its primary key) has empty
  /// [ForeignKeyInfo.foreignColumns]; Laravel 13 gives `['']` there
  /// (`explode` of null).
  ForeignKeyInfo foreignKeyInfo(Map<String, Object?> row) {
    String? text(String key) => row[key] == null ? null : '${row[key]}';
    List<String> names(String key) =>
        row[key] == null ? const <String>[] : '${row[key]}'.split(',');
    return ForeignKeyInfo(
      name: text('name'),
      columns: names('columns'),
      foreignSchema: text('foreign_schema'),
      foreignTable: '${row['foreign_table']}',
      foreignColumns: names('foreign_columns'),
      onUpdate: foreignKeyAction(text('on_update')),
      onDelete: foreignKeyAction(text('on_delete')),
    );
  }

  /// A referential action as Laravel reports it: in lower case.
  String? foreignKeyAction(String? raw) => raw?.toLowerCase();

  /// `ALTER TABLE ... RENAME TO ...` for `Schema.rename`.
  String compileRename(String from, String to) =>
      'ALTER TABLE ${wrap(from)} RENAME TO ${wrap(to)}';

  /// `DROP TABLE IF EXISTS` for `Schema.dropIfExists`.
  String compileDropIfExists(String table) =>
      'DROP TABLE IF EXISTS ${wrap(table)}';

  /// `DROP TABLE` for `Schema.drop`.
  String compileDrop(String table) => 'DROP TABLE ${wrap(table)}';

  /// Drops the index [name] of [table].
  String compileDropIndex(String table, String name) =>
      'DROP INDEX ${wrap(name)}';

  /// Drops the foreign key [name] of [table].
  String compileDropForeign(String table, String name) =>
      'ALTER TABLE ${wrap(table)} DROP CONSTRAINT ${wrap(name)}';

  /// [value] as a SQL literal in a `DEFAULT` clause: strings quoted with
  /// quotes doubled, booleans as `1` or `0`.
  String literal(Object? value) => switch (value) {
    null => 'NULL',
    bool() => value ? '1' : '0',
    num() => '$value',
    _ => "'${'$value'.replaceAll("'", "''")}'",
  };

  // --- shared compilation ----------------------------------------------------

  /// `name TYPE [NULL|NOT NULL] [DEFAULT ...] [UNIQUE] [PRIMARY KEY]`.
  String compileColumn(ColumnDefinition column) {
    checkGenerated(column);
    final buffer = StringBuffer()
      ..write(wrap(column.name))
      ..write(' ')
      ..write(typeFor(column));
    if (supportsUnsigned && column.isUnsigned && !column.isAutoIncrement) {
      buffer.write(' UNSIGNED');
    }
    buffer.write(collateClause(column));
    if (column.isAutoIncrement) {
      buffer.write(autoIncrementClause);
      return buffer.toString();
    }
    if (column.generation case final generation?) {
      buffer.write(generatedClause(column, generation));
    }
    buffer.write(nullClause(column));
    buffer.write(defaultClause(column));
    if (column.isUnique && inlineUnique) {
      buffer.write(' UNIQUE');
    }
    if (column.isPrimary) {
      buffer.write(' PRIMARY KEY');
    }
    if (column.type == .enumeration && enumAsCheck) {
      buffer.write(
        ' CHECK (${wrap(column.name)} IN (${column.allowed.map(literal).join(', ')}))',
      );
    }
    return buffer.toString();
  }

  /// Throws an [ArgumentError] when the generated [column] is an
  /// auto-increment key ([Blueprint.id]), whose value the database already
  /// makes, or has a default, which no database takes on a generated
  /// column.
  void checkGenerated(ColumnDefinition column) {
    if (column.generation == null) {
      return;
    }
    if (column.isAutoIncrement) {
      throw ArgumentError(
        'Column [${column.name}] is an auto-increment key, which cannot be '
        'generated.',
      );
    }
    if (column.hasDefault) {
      throw ArgumentError(
        'Column [${column.name}] is generated, and a generated column takes '
        'no default.',
      );
    }
  }

  /// `GENERATED ALWAYS AS (...) VIRTUAL` or `STORED` for the [generation]
  /// of [column], written after its type (and `UNSIGNED`) and before
  /// [nullClause], where MySQL needs it.
  String generatedClause(
    ColumnDefinition column,
    ColumnGeneration generation,
  ) =>
      ' GENERATED ALWAYS AS (${generation.expression}) '
      '${generation.type == ColumnGenerationType.stored ? 'STORED' : 'VIRTUAL'}';

  /// ` COLLATE name` after the type of a column with a
  /// [ColumnDefinition.collation], its name quoted by [wrap]; empty for a
  /// column without one.
  String collateClause(ColumnDefinition column) =>
      switch (column.collationName) {
        null => '',
        final name => ' COLLATE ${wrap(name)}',
      };

  /// ` NULL` or ` NOT NULL` for [column].
  String nullClause(ColumnDefinition column) =>
      column.isNullable ? ' NULL' : ' NOT NULL';

  /// [expression], a raw default ([ColumnDefinition.defaultRaw]), as this
  /// database takes it after `DEFAULT`: as given here; in parentheses on
  /// SQLite and MySQL when it needs them ([needsDefaultParentheses]).
  String defaultExpression(String expression) => expression;

  /// Whether [expression], a raw default, must be put in parentheses after
  /// `DEFAULT` on SQLite, or on MySQL with [mysql]: neither takes an
  /// expression there bare (MySQL from 8.0.13, which added expression
  /// defaults). Not for a literal (a number, `'text'`, `X'00'`) or an
  /// expression already in one pair of parentheses. On SQLite not for a
  /// bare word either (`NULL`, `TRUE`, `CURRENT_DATE`) nor a double-quoted
  /// string (`"draft"`, which a legacy schema reads back from `PRAGMA
  /// table_info`). On MySQL the only bare words are `NULL`, `TRUE`, `FALSE`
  /// and the current time, with a precision and `ON UPDATE`
  /// (`CURRENT_TIMESTAMP(6) ON UPDATE CURRENT_TIMESTAMP(6)`, `NOW()`,
  /// `LOCALTIME`, `LOCALTIMESTAMP`): `CURRENT_DATE` and `CURRENT_TIME` need
  /// parentheses there. Everything else would be refused as a syntax
  /// error, so the parentheses change no default that worked.
  static bool needsDefaultParentheses(String expression, {bool mysql = false}) {
    final text = expression.trim();
    if (text.isEmpty || _wrapped(text) || _literalDefault.hasMatch(text)) {
      return false;
    }
    if (mysql) {
      return !_mysqlBareWord.hasMatch(text) &&
          !_mysqlCurrentTime.hasMatch(text);
    }
    return !_sqliteBareWord.hasMatch(text);
  }

  /// Whether [reported], a default as a database reports it in
  /// `Schema.getColumns`, is a literal: a number, a single-quoted string,
  /// a hex or bit string (`X'00'`, `b'1'`), `NULL`, `TRUE` or `FALSE`.
  /// Anything else is an expression the database evaluates
  /// ([ColumnInfo.defaultIsExpression]); each grammar adds the literals
  /// its database reports its own way.
  static bool isLiteralDefault(String reported) {
    final text = reported.trim();
    return _literalDefault.hasMatch(text) || _mysqlBareWord.hasMatch(text);
  }

  static final RegExp _literalDefault = RegExp(
    r'^(?:[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?'
    r"|'(?:[^']|'')*'"
    r"|[xXbB]'[0-9A-Fa-f]*')$",
  );

  static final RegExp _sqliteBareWord = RegExp(
    r'^(?:[A-Za-z_][A-Za-z0-9_]*|"[^"]*")$',
  );

  static final RegExp _mysqlBareWord = RegExp(
    r'^(?:null|true|false)$',
    caseSensitive: false,
  );

  static final RegExp _mysqlCurrentTime = RegExp(
    r'^(?:current_timestamp|now|localtime|localtimestamp)(?:\s*\(\s*\d*\s*\))?'
    r'(?:\s+on\s+update\s+(?:current_timestamp|now|localtime|localtimestamp)'
    r'(?:\s*\(\s*\d*\s*\))?)?$',
    caseSensitive: false,
  );

  /// Whether [text] is one parenthesized expression: its first `(` closes
  /// at its last character, quotes skipped.
  static bool _wrapped(String text) {
    if (!text.startsWith('(') || !text.endsWith(')')) {
      return false;
    }
    var depth = 0;
    String? quote;
    for (var i = 0; i < text.length; i++) {
      final char = text[i];
      if (quote != null) {
        if (char == quote) {
          quote = null;
        }
        continue;
      }
      switch (char) {
        case "'" || '"' || '`':
          quote = char;
        case '(':
          depth++;
        case ')':
          depth--;
          if (depth == 0 && i != text.length - 1) {
            return false;
          }
      }
    }
    return depth == 0 && quote == null;
  }

  /// The `DEFAULT` clause of [column], or an empty string without one.
  String defaultClause(ColumnDefinition column) {
    if (column.usesCurrent) {
      return column.type == .date
          ? ' DEFAULT CURRENT_DATE'
          : ' DEFAULT CURRENT_TIMESTAMP';
    }
    if (column.rawDefaultFor(dialect) case final raw?) {
      return ' DEFAULT ${defaultExpression(raw)}';
    }
    if (column.hasDefault) {
      return ' DEFAULT ${literal(column.defaultValue)}';
    }
    return '';
  }

  /// Inline `CONSTRAINT ... FOREIGN KEY` clause.
  String compileForeignClause(String table, ForeignKeyDefinition key) {
    final target = key.referencedTable;
    if (target == null) {
      throw StateError(
        'Foreign key on [${key.columns.join(', ')}] is missing .on(table).',
      );
    }
    final buffer = StringBuffer(
      'CONSTRAINT ${wrap(key.nameFor(table))} FOREIGN KEY (${key.columns.map(wrap).join(', ')}) '
      'REFERENCES ${wrap(target)} (${key.referencedColumns.map(wrap).join(', ')})',
    );
    if (key.onDeleteAction != null) {
      buffer.write(' ON DELETE ${key.onDeleteAction}');
    }
    if (key.onUpdateAction != null) {
      buffer.write(' ON UPDATE ${key.onUpdateAction}');
    }
    return buffer.toString();
  }

  /// `CREATE [UNIQUE] INDEX` for [index] on [table].
  String compileIndex(String table, IndexDefinition index) => index.vector
      ? compileVectorIndex(table, index)
      : 'CREATE ${index.unique ? 'UNIQUE ' : ''}INDEX ${wrap(index.nameFor(table))} ON '
            '${wrap(table)} (${index.columns.map(wrap).join(', ')})';

  /// Whether [compileVectorIndex] gives a statement. Without it a vector index
  /// is left out, as SQLite does, or refused, as MySQL does.
  bool get skipsVectorIndex => false;

  /// The statement creating a vector [index]; dialects with one override it.
  String compileVectorIndex(String table, IndexDefinition index) =>
      throw UnsupportedError('Vector indexes need PostgreSQL or MariaDB.');

  /// Indexes implied by `.index()` / `.unique()` column modifiers.
  List<IndexDefinition> columnIndexes(Blueprint blueprint) => [
    for (final column in blueprint.addedColumns)
      if (column.hasIndex)
        IndexDefinition(
          [column.name],
          unique: false,
          vector: column.type == .vector,
        ),
    for (final column in blueprint.addedColumns)
      if (column.isUnique && !inlineUnique)
        IndexDefinition([column.name], unique: true),
  ];

  /// The statements creating [blueprint]'s table and its indexes.
  List<String> compileCreate(Blueprint blueprint) {
    final parts = <String>[
      for (final column in blueprint.columns) compileColumn(column),
      if (blueprint.primaryKey case final key?) compilePrimaryKey(key),
      for (final key in blueprint.foreignKeys)
        compileForeignClause(blueprint.table, key),
    ];
    return <String>[
      'CREATE TABLE ${wrap(blueprint.table)} (${parts.join(', ')})${tableOptions(blueprint)}',
      for (final index in [...columnIndexes(blueprint), ...blueprint.indexes])
        if (!index.vector || !skipsVectorIndex)
          compileIndex(blueprint.table, index),
    ];
  }

  /// The table constraint of a composite primary [key] in `CREATE TABLE`:
  /// `CONSTRAINT <name> PRIMARY KEY (...)`.
  String compilePrimaryKey(IndexDefinition key) =>
      'CONSTRAINT ${wrap(key.name!)} PRIMARY KEY '
      '(${key.columns.map(wrap).join(', ')})';

  /// Text appended to `CREATE TABLE`, such as MySQL's engine and charset.
  String get createSuffix => '';

  /// What `CREATE TABLE` of [blueprint] ends with: [createSuffix], unless
  /// the database takes a [Blueprint.charset] or [Blueprint.collation].
  String tableOptions(Blueprint blueprint) => createSuffix;

  /// ALTER statements for [blueprint] (PostgreSQL/MySQL style; SQLite uses
  /// [SqliteTableRebuilder] when needed).
  List<String> compileAlter(Blueprint blueprint) {
    final table = wrap(blueprint.table);
    return <String>[
      for (final name in blueprint.dropForeignKeys)
        compileDropForeign(blueprint.table, name),
      for (final name in blueprint.dropIndexes)
        compileDropIndex(blueprint.table, name),
      for (final name in blueprint.dropColumns)
        'ALTER TABLE $table DROP COLUMN ${wrap(name)}',
      for (final (from, to) in blueprint.renameColumns)
        'ALTER TABLE $table RENAME COLUMN ${wrap(from)} TO ${wrap(to)}',
      for (final column in blueprint.addedColumns)
        'ALTER TABLE $table ADD COLUMN ${compileColumn(column)}',
      for (final column in blueprint.changedColumns)
        ...compileChange(blueprint.table, column),
      for (final key in blueprint.foreignKeys)
        'ALTER TABLE $table ADD ${compileForeignClause(blueprint.table, key)}',
      for (final index in [...columnIndexes(blueprint), ...blueprint.indexes])
        if (!index.vector || !skipsVectorIndex)
          compileIndex(blueprint.table, index),
    ];
  }

  /// Statements altering an existing column to match [column].
  List<String> compileChange(String table, ColumnDefinition column);
}
