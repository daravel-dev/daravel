import '../query_executor.dart';
import 'blueprint.dart';

/// PostgreSQL DDL grammar.
final class PostgresSchemaGrammar extends SchemaGrammar {
  /// The PostgreSQL schema grammar.
  const PostgresSchemaGrammar();

  @override
  SqlDialect get dialect => SqlDialect.postgres;

  @override
  String get autoIncrementClause => ' PRIMARY KEY';

  @override
  String typeFor(ColumnDefinition column) => switch (column.type) {
    .increments => 'BIGSERIAL',
    .string => 'VARCHAR(${column.length ?? 255})',
    .char => 'CHAR(${column.length ?? 255})',
    .text || .mediumText || .longText => 'TEXT',
    .integer => 'INTEGER',
    .tinyInteger || ColumnType.smallInteger => 'SMALLINT',
    .bigInteger => 'BIGINT',
    .decimal => 'DECIMAL(${column.precision ?? 8}, ${column.scale ?? 2})',
    .float => 'FLOAT${_fraction(column)}',
    .doublePrecision => 'DOUBLE PRECISION',
    .boolean => 'BOOLEAN',
    .date => 'DATE',
    .dateTime ||
    .timestamp => 'TIMESTAMP${_fraction(column)} WITHOUT TIME ZONE',
    .time => 'TIME${_fraction(column)} WITHOUT TIME ZONE',
    .json => 'JSONB',
    .uuid => 'UUID',
    .binary => 'BYTEA',
    .enumeration => 'VARCHAR(255)',
    .vector => column.length == null ? 'vector' : 'vector(${column.length})',
    .tsvector => 'tsvector',
  };

  /// `(p)` for a precision of [column], as Laravel's `PostgresGrammar`
  /// writes it: none for a null precision, which keeps PostgreSQL's 6.
  static String _fraction(ColumnDefinition column) =>
      column.precision == null ? '' : '(${column.precision})';

  static final RegExp _collationName = RegExp(
    r'^[A-Za-z0-9_][A-Za-z0-9_.@ -]*$',
  );

  /// In quotes as Laravel's `PostgresGrammar::modifyCollate`, with the
  /// letters that the names of `pg_collation` have beside those of [wrap]:
  /// `nb_NO.utf8`, `und-x-icu`, `ca_ES@valencia`.
  @override
  String collateClause(ColumnDefinition column) {
    final name = column.collationName;
    if (name == null) {
      return '';
    }
    if (!_collationName.hasMatch(name)) {
      throw ArgumentError.value(name, 'collation', 'Invalid collation name');
    }
    return ' COLLATE "$name"';
  }

  @override
  String compileVectorIndex(String table, IndexDefinition index) =>
      'CREATE INDEX ${wrap(index.nameFor(table))} ON ${wrap(table)} USING hnsw '
      '(${index.columns.map((c) => '${wrap(c)} vector_cosine_ops').join(', ')})';

  /// [value] as a literal: `TRUE` or `FALSE` for a bool, and a text with a
  /// backslash as `E'...'`, which means the same whatever
  /// `standard_conforming_strings` says.
  @override
  String literal(Object? value) {
    if (value is bool) {
      return value ? 'TRUE' : 'FALSE';
    }
    final text = super.literal(value);
    return text.contains(r'\') ? 'E${text.replaceAll(r'\', r'\\')}' : text;
  }

  @override
  List<Object?> tableBindings(String table) {
    final segments = table.split('.');
    if (segments.length > 2) {
      throw ArgumentError.value(
        table,
        'table',
        'Three-part references are not supported',
      );
    }
    return segments.length == 2 ? segments : <Object?>[null, table];
  }

  @override
  String compileTableExists() =>
      'SELECT c.relname AS name FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace '
      r"WHERE n.nspname = COALESCE($1::text, current_schema()) AND c.relname = $2::text AND c.relkind IN ('r', 'p')";

  @override
  String compileViewExists() =>
      'SELECT c.relname AS name FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace '
      r"WHERE n.nspname = COALESCE($1::text, current_schema()) AND c.relname = $2::text AND c.relkind IN ('v', 'm')";

  @override
  String compileListTables() =>
      // The system's are told by their schema, not their name: `pg_` is
      // reserved for schemas, and a table `pg_orders` is the application's.
      'SELECT tablename AS name FROM pg_tables WHERE schemaname = current_schema() '
      "AND schemaname NOT IN ('pg_catalog', 'information_schema') "
      "AND left(schemaname, 3) <> 'pg_'";

  /// The columns of a table from `information_schema.columns`, with
  /// `is_generated` and `generation_expression` (null on a column that is
  /// not generated, whose `column_default` is null in turn when it is).
  /// Virtual or stored is in [compileGeneratedColumns].
  ///
  /// The type is `data_type`, but for a time or timestamp column, whose
  /// type is `format_type` of `pg_attribute` as in Laravel's
  /// `PostgresGrammar::compileColumns`, with its precision:
  /// `timestamp(3) without time zone`.
  @override
  String compileColumns() =>
      'SELECT c.column_name AS name, '
      "CASE WHEN c.data_type LIKE 'time%' THEN (SELECT format_type(a.atttypid, a.atttypmod) "
      "FROM pg_attribute a WHERE a.attrelid = format('%I.%I', c.table_schema, c.table_name)::regclass "
      'AND a.attname = c.column_name) ELSE c.data_type END AS type, '
      'c.is_nullable AS nullable, c.column_default AS dflt, '
      'c.is_generated AS generated, c.generation_expression AS expression, '
      'c.is_identity AS identity, '
      // Not `pg_index.indkey`, which has the columns of `INCLUDE` too.
      'EXISTS (SELECT 1 FROM pg_constraint k '
      'JOIN pg_attribute a ON a.attrelid = k.conrelid AND a.attnum = ANY(k.conkey) '
      "WHERE k.contype = 'p' AND k.conrelid = format('%I.%I', c.table_schema, c.table_name)::regclass "
      'AND a.attname = c.column_name) AS pkey '
      r'FROM information_schema.columns c WHERE c.table_schema = COALESCE($1::text, current_schema()) AND c.table_name = $2::text ORDER BY c.ordinal_position';

  /// The generated columns of a table and their `pg_attribute.attgenerated`
  /// as `kind`: `s` stored, `v` virtual (PostgreSQL 18), as Laravel's
  /// `PostgresGrammar::compileColumns` reads it. Bound as
  /// [compileColumns]. `Schema.getColumns` runs it only for a table that
  /// has a generated column: the column is missing before PostgreSQL 12.
  String compileGeneratedColumns() =>
      'SELECT a.attname AS name, a.attgenerated::text AS kind '
      'FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid '
      'JOIN pg_namespace n ON n.oid = c.relnamespace '
      r'WHERE n.nspname = COALESCE($1::text, current_schema()) AND c.relname = $2::text '
      "AND a.attnum > 0 AND NOT a.attisdropped AND a.attgenerated <> ''";

  /// Laravel 13's `PostgresGrammar::compileForeignKeys`, the schema bound
  /// as for [compileColumns], and the actions cast to `text` (the same
  /// letters; the Dart driver does not decode the one-byte `"char"` type).
  @override
  String compileForeignKeys() =>
      'select c.conname as name, '
      "string_agg(la.attname, ',' order by conseq.ord) as columns, "
      'fn.nspname as foreign_schema, fc.relname as foreign_table, '
      "string_agg(fa.attname, ',' order by conseq.ord) as foreign_columns, "
      // ::text: the driver returns the one-byte "char" type undecoded.
      'c.confupdtype::text as on_update, c.confdeltype::text as on_delete '
      'from pg_constraint c '
      'join pg_class tc on c.conrelid = tc.oid '
      'join pg_namespace tn on tn.oid = tc.relnamespace '
      'join pg_class fc on c.confrelid = fc.oid '
      'join pg_namespace fn on fn.oid = fc.relnamespace '
      'join lateral unnest(c.conkey) with ordinality as conseq(num, ord) on true '
      'join pg_attribute la on la.attrelid = c.conrelid and la.attnum = conseq.num '
      'join pg_attribute fa on fa.attrelid = c.confrelid and fa.attnum = c.confkey[conseq.ord] '
      r"where c.contype = 'f' and tc.relname = $2::text "
      r'and tn.nspname = COALESCE($1::text, current_schema()) '
      'group by c.conname, fn.nspname, fc.relname, c.confupdtype, c.confdeltype';

  /// PostgreSQL reports an action as one letter; Laravel's
  /// `PostgresProcessor::processForeignKeys` names it.
  @override
  String? foreignKeyAction(String? raw) => switch (raw?.toLowerCase()) {
    'a' => 'no action',
    'r' => 'restrict',
    'c' => 'cascade',
    'n' => 'set null',
    'd' => 'set default',
    _ => null,
  };

  /// A quoted string or `NULL` with its casts, as PostgreSQL reports a
  /// literal default: `'draft'::character varying`, `'-1'::integer`,
  /// `'{}'::text[]`, `NULL::character varying`.
  static final RegExp _castLiteral = RegExp(
    r"^(?:'(?:[^']|'')*'|null)"
    r'(?:::(?:"[^"]+"|[A-Za-z_][\w .]*)(?:\(\d+(?:,\s*\d+)?\))?(?:\[\])*)+$',
    caseSensitive: false,
  );

  /// A negative number, as PostgreSQL reports one in parentheses: `(-1)`.
  static final RegExp _negativeNumber = RegExp(
    r'^\(\s*-\s*(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\s*\)$',
  );

  /// The default of a serial column; in quotes, as each name the server
  /// prints, when its `quote_all_identifiers` is on.
  static final RegExp _nextval = RegExp(r'^"?nextval"?\(');

  /// A name in quotes that needs none: it has them with that setting only.
  /// (The type `"char"` is another than `char`.)
  static final RegExp _plainName = RegExp(r'"((?!char")[a-z_][a-z0-9_$]*)"');

  @override
  ColumnInfo columnInfo(Map<String, Object?> row) {
    final dflt = row['dflt'] as String?;
    return ColumnInfo(
      name: row['name'] as String,
      type: (row['type'] as String).replaceAllMapped(
        _plainName,
        (match) => match[1]!,
      ),
      primary: row['pkey'] == true,
      nullable: row['nullable'] == 'YES',
      defaultValue: dflt,
      defaultIsExpression:
          dflt != null &&
          !SchemaGrammar.isLiteralDefault(dflt) &&
          !_castLiteral.hasMatch(dflt.trim()) &&
          !_negativeNumber.hasMatch(dflt.trim()),
      // A serial column (nextval) or an identity one.
      autoIncrement:
          (dflt != null && _nextval.hasMatch(dflt)) || row['identity'] == 'YES',
      // Laravel's `PostgresProcessor::processColumns`: `v` virtual, `s`
      // stored; before PostgreSQL 18 every generated column is stored.
      generation: row['generated'] == 'ALWAYS'
          ? ColumnGeneration(
              type: row['kind'] == 'v'
                  ? ColumnGenerationType.virtual
                  : ColumnGenerationType.stored,
              expression: row['expression'] as String?,
            )
          : null,
    );
  }

  /// Stored only, as Laravel's `PostgresGrammar`: PostgreSQL has virtual
  /// generated columns from version 18 only.
  @override
  String generatedClause(
    ColumnDefinition column,
    ColumnGeneration generation,
  ) => generation.type == ColumnGenerationType.virtual
      ? throw UnsupportedError(
          'Column [${column.name}]: Daravel writes stored generated columns '
          'only on PostgreSQL, as Laravel does: use storedAs().',
        )
      : super.generatedClause(column, generation);

  @override
  String compileDrop(String table) => 'DROP TABLE ${wrap(table)} CASCADE';

  @override
  String compileDropIfExists(String table) =>
      'DROP TABLE IF EXISTS ${wrap(table)} CASCADE';

  @override
  List<String> compileChange(String table, ColumnDefinition column) {
    if (column.generation != null) {
      throw UnsupportedError(
        'Column [${column.name}]: PostgreSQL makes no column generated with '
        'ALTER COLUMN. Drop the column and add it again.',
      );
    }
    final t = wrap(table);
    final c = wrap(column.name);
    return <String>[
      'ALTER TABLE $t ALTER COLUMN $c TYPE ${typeFor(column)}${collateClause(column)}',
      'ALTER TABLE $t ALTER COLUMN $c ${column.isNullable ? 'DROP NOT NULL' : 'SET NOT NULL'}',
      if (column.hasDefault)
        'ALTER TABLE $t ALTER COLUMN $c SET${defaultClause(column)}'
      else
        'ALTER TABLE $t ALTER COLUMN $c DROP DEFAULT',
    ];
  }

  @override
  List<String> compileCreate(Blueprint blueprint) => <String>[
    ...super.compileCreate(blueprint),
    ..._comments(blueprint.table, blueprint.columns),
  ];

  @override
  List<String> compileAlter(Blueprint blueprint) => <String>[
    ...super.compileAlter(blueprint),
    ..._comments(blueprint.table, blueprint.addedColumns),
    ..._comments(blueprint.table, blueprint.changedColumns),
  ];

  Iterable<String> _comments(String table, List<ColumnDefinition> columns) => [
    for (final column in columns)
      if (column.commentText case final text?)
        'COMMENT ON COLUMN ${wrap(table)}.${wrap(column.name)} IS ${literal(text)}',
  ];
}

/// MySQL/MariaDB DDL grammar.
final class MySqlSchemaGrammar extends SchemaGrammar {
  /// The MySQL schema grammar, or MariaDB's with [dialect].
  const MySqlSchemaGrammar([
    this.dialect = SqlDialect.mysql,
    this.nativeUuid = false,
  ]);

  @override
  final SqlDialect dialect;

  /// Whether [Blueprint.uuid] is the server's own `UUID` type, which MariaDB
  /// has since 10.7, not `CHAR(36)`. A [SchemaBuilder] on a `mariadb`
  /// connection asks the server for its version.
  final bool nativeUuid;

  /// [value] as a literal, its backslashes doubled: one starts an escape in
  /// a string of MySQL, unless the `sql_mode` has `NO_BACKSLASH_ESCAPES`.
  @override
  String literal(Object? value) => super.literal(value).replaceAll(r'\', r'\\');

  /// On MySQL, in parentheses when it needs them (8.0.13 takes an
  /// expression default only so); MariaDB takes it either way and gets it
  /// as given (#540).
  @override
  String defaultExpression(String expression) =>
      dialect == SqlDialect.mysql &&
          SchemaGrammar.needsDefaultParentheses(expression, mysql: true)
      ? '($expression)'
      : expression;

  @override
  String compileVectorIndex(String table, IndexDefinition index) =>
      dialect == .mariadb
      ? 'ALTER TABLE ${wrap(table)} ADD VECTOR INDEX '
            '${wrap(index.nameFor(table))} '
            '(${index.columns.map(wrap).join(', ')}) M=6 DISTANCE=cosine'
      : super.compileVectorIndex(table, index);

  @override
  String get quoteOpen => '`';

  @override
  String get quoteClose => '`';

  @override
  String get autoIncrementClause =>
      ' UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY';

  /// `PRIMARY KEY (...)` without a name, as Laravel's `MySqlGrammar` writes
  /// it: MySQL names every primary key `PRIMARY`, but still checks the name
  /// given against its 64 character limit, which `<table>_<columns>_primary`
  /// soon passes.
  @override
  String compilePrimaryKey(IndexDefinition key) =>
      'PRIMARY KEY (${key.columns.map(wrap).join(', ')})';

  @override
  bool get supportsUnsigned => true;

  /// As Laravel's `MySqlGrammar`, a nullable generated column gets no null
  /// clause: MariaDB refuses `NULL` and `NOT NULL` on one. A generated
  /// column that is not nullable is `NOT NULL` on MySQL and refused on
  /// MariaDB.
  @override
  String nullClause(ColumnDefinition column) {
    if (column.generation == null) {
      return super.nullClause(column);
    }
    if (column.isNullable) {
      return '';
    }
    if (dialect == .mariadb) {
      throw UnsupportedError(
        'Column [${column.name}]: MariaDB has no NOT NULL generated column. '
        'Give it nullable().',
      );
    }
    return ' NOT NULL';
  }

  /// One statement with the indexes in it, but for a vector index. MySQL
  /// commits each statement, so a process that ended between the table and a
  /// `CREATE UNIQUE INDEX` left a table without it, and
  /// `Schema.createIfNotExists` passed over that table ever after.
  @override
  List<String> compileCreate(Blueprint blueprint) {
    final indexes = [...columnIndexes(blueprint), ...blueprint.indexes];
    final parts = <String>[
      for (final column in blueprint.columns) compileColumn(column),
      if (blueprint.primaryKey case final key?) compilePrimaryKey(key),
      for (final index in indexes)
        if (!index.vector)
          '${index.unique ? 'UNIQUE ' : ''}INDEX '
              '${wrap(index.nameFor(blueprint.table))} '
              '(${index.columns.map(wrap).join(', ')})',
      for (final key in blueprint.foreignKeys)
        compileForeignClause(blueprint.table, key),
    ];
    return <String>[
      'CREATE TABLE ${wrap(blueprint.table)} (${parts.join(', ')})'
          '${tableOptions(blueprint)}',
      for (final index in indexes)
        if (index.vector) compileIndex(blueprint.table, index),
    ];
  }

  @override
  bool get enumAsCheck => false;

  @override
  String get createSuffix =>
      ' DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci';

  /// What the blueprint names, in place of both of [createSuffix]: a
  /// character set alone takes the collation the server has for it, and a
  /// collation alone brings its character set. (Laravel adds the
  /// connection's own other to it, which the server refuses when the two
  /// do not belong together.)
  @override
  String tableOptions(Blueprint blueprint) {
    final charset = blueprint.charsetName;
    final collation = blueprint.collationName;
    if (charset == null && collation == null) {
      return createSuffix;
    }
    return '${charset == null ? '' : ' DEFAULT CHARACTER SET ${wrap(charset)}'}'
        '${collation == null ? '' : ' COLLATE ${wrap(collation)}'}';
  }

  /// With `CHARACTER SET` in front, which is part of the type there.
  @override
  String collateClause(ColumnDefinition column) => switch (column.charsetName) {
    null => super.collateClause(column),
    final name => ' CHARACTER SET ${wrap(name)}${super.collateClause(column)}',
  };

  @override
  String typeFor(ColumnDefinition column) => switch (column.type) {
    .increments => 'BIGINT',
    .string => 'VARCHAR(${column.length ?? 255})',
    .char => 'CHAR(${column.length ?? 255})',
    .text => 'TEXT',
    .mediumText => 'MEDIUMTEXT',
    .longText => 'LONGTEXT',
    .integer => 'INT',
    .tinyInteger => 'TINYINT',
    .smallInteger => 'SMALLINT',
    .bigInteger => 'BIGINT',
    .decimal => 'DECIMAL(${column.precision ?? 8}, ${column.scale ?? 2})',
    .float => 'FLOAT${_fraction(column)}',
    .doublePrecision => 'DOUBLE',
    .boolean => 'TINYINT(1)',
    .date => 'DATE',
    .dateTime => 'DATETIME${_fraction(column)}',
    .time => 'TIME${_fraction(column)}',
    .timestamp => 'TIMESTAMP${_fraction(column)}',
    .json => 'JSON',
    .uuid => nativeUuid ? 'UUID' : 'CHAR(36)',
    .binary => 'BLOB',
    .enumeration => 'ENUM(${column.allowed.map(literal).join(', ')})',
    .vector => column.length == null ? 'vector' : 'vector(${column.length})',
    .tsvector => throw UnsupportedError('tsvector needs PostgreSQL.'),
  };

  /// `(p)` for a precision of [column] above 0, as Laravel's
  /// `MySqlGrammar` writes it: `DATETIME` for 0 or null.
  static String _fraction(ColumnDefinition column) =>
      switch (column.precision) {
        final p? when p > 0 => '($p)',
        _ => '',
      };

  /// `CURRENT_TIMESTAMP(p)` for [ColumnDefinition.useCurrent] on a date
  /// column with a precision: MySQL and MariaDB refuse a default of another
  /// precision than the column's. `(CURDATE())` on a [Blueprint.date]
  /// column, as Laravel's `MySqlGrammar::typeDate`.
  @override
  String defaultClause(ColumnDefinition column) => switch (column.type) {
    .date when column.usesCurrent => ' DEFAULT (CURDATE())',
    .dateTime || .timestamp
        when column.usesCurrent && _fraction(column).isNotEmpty =>
      ' DEFAULT CURRENT_TIMESTAMP${_fraction(column)}',
    _ => super.defaultClause(column),
  };

  @override
  String compileTableExists() =>
      'SELECT table_name AS name FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = ?';

  @override
  String compileViewExists() =>
      'SELECT table_name AS name FROM information_schema.views WHERE table_schema = DATABASE() AND table_name = ?';

  @override
  String compileListTables() =>
      // Views are not tables, as in Laravel's `MySqlGrammar::compileTables`.
      'SELECT table_name AS name FROM information_schema.tables WHERE table_schema = DATABASE() '
      "AND table_type IN ('BASE TABLE', 'SYSTEM VERSIONED')";

  @override
  String compileColumns() =>
      // Every column is aliased: MySQL 8 names information_schema columns in
      // upper case (EXTRA), MariaDB in lower case.
      'SELECT column_name AS name, column_type AS type, is_nullable AS nullable, '
      'column_default AS dflt, extra AS extra, column_key AS ckey, '
      // VERSION(): a mysql connection may reach MariaDB, which reports
      // defaults its own way (ColumnInfo.defaultIsExpression).
      'generation_expression AS expression, VERSION() AS server '
      'FROM information_schema.columns WHERE table_schema = DATABASE() AND table_name = ? ORDER BY ordinal_position';

  /// Laravel 13's `MySqlGrammar::compileForeignKeys`, in the current
  /// database (Laravel's `schema()`, a synonym of `DATABASE()`).
  @override
  String compileForeignKeys() =>
      'select kc.constraint_name as `name`, '
      'group_concat(kc.column_name order by kc.ordinal_position) as `columns`, '
      'kc.referenced_table_schema as `foreign_schema`, '
      'kc.referenced_table_name as `foreign_table`, '
      'group_concat(kc.referenced_column_name order by kc.ordinal_position) as `foreign_columns`, '
      'rc.update_rule as `on_update`, '
      'rc.delete_rule as `on_delete` '
      'from information_schema.key_column_usage kc join information_schema.referential_constraints rc '
      'on kc.constraint_schema = rc.constraint_schema and kc.constraint_name = rc.constraint_name '
      'where kc.table_schema = DATABASE() and kc.table_name = ? and kc.referenced_table_name is not null '
      'and rc.constraint_schema = DATABASE() and rc.table_name = ? '
      'group by kc.constraint_name, kc.referenced_table_schema, kc.referenced_table_name, rc.update_rule, rc.delete_rule';

  @override
  List<Object?> foreignKeyBindings(String table) => <Object?>[table, table];

  @override
  ColumnInfo columnInfo(Map<String, Object?> row) => ColumnInfo(
    name: row['name'] as String,
    type: row['type'] as String,
    nullable: row['nullable'] == 'YES',
    defaultValue: row['dflt'] as String?,
    defaultIsExpression: _defaultIsExpression(row),
    autoIncrement: '${row['extra']}'.contains('auto_increment'),
    primary: row['ckey'] == 'PRI',
    generation: _generation(row),
    onUpdate: _onUpdate('${row['extra']}'),
  );

  /// MySQL has `on update CURRENT_TIMESTAMP(6)` in `extra`, between other
  /// words (`DEFAULT_GENERATED`, `INVISIBLE`), and MariaDB
  /// `on update current_timestamp(6)`, with `()` for no digits.
  static String? _onUpdate(String extra) =>
      switch (_updated.firstMatch(extra)) {
        null => null,
        final match when (int.tryParse(match[1] ?? '') ?? 0) > 0 =>
          'CURRENT_TIMESTAMP(${match[1]})',
        _ => 'CURRENT_TIMESTAMP',
      };

  static final RegExp _updated = RegExp(
    r'\bon update current_timestamp(?:\((\d*)\))?',
    caseSensitive: false,
  );

  /// MySQL marks an expression default `DEFAULT_GENERATED` in `extra` and
  /// reports a literal string bare; MariaDB marks nothing, and quotes a
  /// literal string where an expression stays bare. MariaDB is a `mariadb`
  /// connection's server, or one whose version says so.
  bool _defaultIsExpression(Map<String, Object?> row) {
    final dflt = row['dflt'] as String?;
    if (dflt == null) {
      return false;
    }
    if (dialect == .mariadb ||
        '${row['server']}'.toLowerCase().contains('mariadb')) {
      return !SchemaGrammar.isLiteralDefault(dflt);
    }
    return '${row['extra']}'.toUpperCase().contains('DEFAULT_GENERATED');
  }

  /// Laravel's `MySqlProcessor::processColumns`: a column with a
  /// `generation_expression` is generated, `STORED GENERATED` in `extra`
  /// (MariaDB's `PERSISTENT` too) is stored and anything else virtual.
  /// One difference: for an `extra` that is neither `VIRTUAL GENERATED`
  /// nor `STORED GENERATED`, Laravel's `type` is null, while
  /// [ColumnGeneration.type] cannot be null and says virtual. MySQL 8.4
  /// and MariaDB 11.4 report one of the two.
  static ColumnGeneration? _generation(Map<String, Object?> row) {
    final expression = row['expression'];
    if (expression == null || '$expression'.isEmpty) {
      return null;
    }
    final extra = '${row['extra']}'.toUpperCase();
    return ColumnGeneration(
      type: extra.contains('STORED') || extra.contains('PERSISTENT')
          ? ColumnGenerationType.stored
          : ColumnGenerationType.virtual,
      expression: '$expression',
    );
  }

  @override
  String compileDropIndex(String table, String name) =>
      'DROP INDEX ${wrap(name)} ON ${wrap(table)}';

  @override
  String compileDropForeign(String table, String name) =>
      'ALTER TABLE ${wrap(table)} DROP FOREIGN KEY ${wrap(name)}';

  @override
  String compileRename(String from, String to) =>
      'RENAME TABLE ${wrap(from)} TO ${wrap(to)}';

  /// With `ON UPDATE CURRENT_TIMESTAMP(p)` for
  /// [ColumnDefinition.useCurrentOnUpdate], of the types that Laravel's
  /// `MySqlGrammar` gives it: `typeDateTime` and `typeTimestamp`.
  @override
  String compileColumn(ColumnDefinition column) {
    final buffer = StringBuffer(super.compileColumn(column));
    if (column.usesCurrentOnUpdate &&
        (column.type == .dateTime || column.type == .timestamp)) {
      buffer.write(' ON UPDATE CURRENT_TIMESTAMP${_fraction(column)}');
    }
    if (column.commentText case final text?) {
      buffer.write(' COMMENT ${literal(text)}');
    }
    return buffer.toString();
  }

  @override
  List<String> compileChange(String table, ColumnDefinition column) => <String>[
    'ALTER TABLE ${wrap(table)} MODIFY ${compileColumn(column)}',
  ];
}
