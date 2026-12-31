import '../../foundation/cancellation.dart';
import '../query_executor.dart';
import 'blueprint.dart';
import 'sqlite_ddl.dart';
import 'sqlite_generated.dart';

/// SQLite DDL grammar.
final class SqliteSchemaGrammar extends SchemaGrammar {
  /// The SQLite schema grammar.
  const SqliteSchemaGrammar();

  @override
  SqlDialect get dialect => SqlDialect.sqlite;

  /// In parentheses unless it is a literal, a bare word or already in
  /// them: SQLite takes an expression default only so (#540).
  @override
  String defaultExpression(String expression) =>
      SchemaGrammar.needsDefaultParentheses(expression)
      ? '($expression)'
      : expression;

  @override
  bool get skipsVectorIndex => true;

  @override
  String get autoIncrementClause => ' PRIMARY KEY AUTOINCREMENT NOT NULL';

  @override
  String typeFor(ColumnDefinition column) => switch (column.type) {
    .increments => 'INTEGER',
    .string => 'VARCHAR(${column.length ?? 255})',
    .char => 'VARCHAR(${column.length ?? 255})',
    .text || .mediumText || .longText => 'TEXT',
    .integer || .tinyInteger || .smallInteger || .bigInteger => 'INTEGER',
    .decimal => 'NUMERIC(${column.precision ?? 8}, ${column.scale ?? 2})',
    .float => 'FLOAT',
    .doublePrecision => 'DOUBLE',
    .boolean => 'TINYINT(1)',
    .date => 'DATE',
    .dateTime || ColumnType.timestamp => 'DATETIME',
    .time => 'TIME',
    .json => 'TEXT',
    .uuid => 'VARCHAR(36)',
    .binary => 'BLOB',
    .enumeration => 'VARCHAR(255)',
    .vector || .tsvector => 'TEXT',
  };

  @override
  String compileTableExists() =>
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?";

  @override
  String compileViewExists() =>
      "SELECT name FROM sqlite_master WHERE type = 'view' AND name = ?";

  @override
  String compileListTables() =>
      // `_` escaped: a wildcard would leave `sqlitedata` out as well.
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      r"AND name NOT LIKE 'sqlite\_%' ESCAPE '\'";

  /// The columns of a table, generated ones included (`hidden` 2 virtual,
  /// 3 stored) as in Laravel's `SQLiteGrammar::compileColumns`; the hidden
  /// columns of a virtual table (`hidden` 1) stay out. [columnInfo] reads
  /// the generation from `hidden`; the expression is in the `CREATE TABLE`
  /// SQL, which `Schema.getColumns` reads as well.
  @override
  String compileColumns() =>
      'select * from pragma_table_xinfo(?) where hidden <> 1 order by cid';

  /// Laravel 13's `SQLiteGrammar::compileForeignKeys`: one row per foreign
  /// key of `pragma_foreign_key_list`, with no name (SQLite has none to
  /// report).
  @override
  String compileForeignKeys() =>
      'select group_concat("from") as columns, '
      "'main' as foreign_schema, \"table\" as foreign_table, "
      'group_concat("to") as foreign_columns, on_update, on_delete '
      "from (select * from pragma_foreign_key_list(?, 'main') "
      'order by id desc, seq) '
      'group by id, "table", on_update, on_delete';

  static final RegExp _doubleQuoted = RegExp(r'^"(?:[^"]|"")*"$');

  /// A bare word, a string to SQLite (`DEFAULT draft`), but for the
  /// current time, date and timestamp.
  static final RegExp _bareWord = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

  static final RegExp _currentTime = RegExp(
    r'^current_(?:time|date|timestamp)$',
    caseSensitive: false,
  );

  /// A hexadecimal integer (`0x10`).
  static final RegExp _hexNumber = RegExp(r'^[+-]?0[xX][0-9A-Fa-f]+$');

  static bool _literal(String dflt) {
    final text = dflt.trim();
    return SchemaGrammar.isLiteralDefault(text) ||
        _doubleQuoted.hasMatch(text) ||
        _hexNumber.hasMatch(text) ||
        (_bareWord.hasMatch(text) && !_currentTime.hasMatch(text));
  }

  @override
  ColumnInfo columnInfo(Map<String, Object?> row) => ColumnInfo(
    name: row['name'] as String,
    type: row['type'] as String,
    nullable: row['notnull'] == 0,
    defaultValue: row['dflt_value'] as String?,
    defaultIsExpression: switch (row['dflt_value']) {
      // A double-quoted string is a literal to SQLite (a legacy schema's),
      // and so is a bare word or a hexadecimal number.
      final String dflt => !_literal(dflt),
      _ => false,
    },
    primary: row['pk'] != 0,
    autoIncrement: row['autoincrement'] == true,
    generation: switch (row['hidden']) {
      2 => ColumnGeneration(
        type: ColumnGenerationType.virtual,
        expression: row['expression'] as String?,
      ),
      3 => ColumnGeneration(
        type: ColumnGenerationType.stored,
        expression: row['expression'] as String?,
      ),
      _ => null,
    },
  );

  @override
  String compileDropForeign(String table, String name) =>
      throw UnsupportedError(
        'SQLite drops foreign keys by rebuilding the table.',
      );

  @override
  List<String> compileChange(String table, ColumnDefinition column) =>
      throw UnsupportedError('SQLite changes columns by rebuilding the table.');

  /// Whether [blueprint] needs the table-rebuild path on this SQLite version.
  bool requiresRebuild(Blueprint blueprint, SqliteVersion version) {
    if (blueprint.changedColumns.isNotEmpty ||
        blueprint.primaryKey != null ||
        blueprint.foreignKeys.isNotEmpty ||
        blueprint.dropForeignKeys.isNotEmpty) {
      return true;
    }
    // ALTER TABLE adds no stored generated column to a table with rows.
    if (blueprint.addedColumns.any(
      (c) =>
          c.isUnique ||
          c.isPrimary ||
          c.isAutoIncrement ||
          c.generation?.type == ColumnGenerationType.stored,
    )) {
      return true;
    }
    if (blueprint.dropColumns.isNotEmpty && !version.atLeast(3, 35)) {
      return true;
    }
    if (blueprint.renameColumns.isNotEmpty && !version.atLeast(3, 25)) {
      return true;
    }
    return false;
  }
}

/// Parsed `sqlite_version()`.
final class SqliteVersion {
  /// The version [major].[minor].[patch].
  const SqliteVersion(this.major, this.minor, this.patch);

  /// Parses `3.45.1`.
  factory SqliteVersion.parse(String text) {
    final parts = text.split('.').map((p) => int.tryParse(p) ?? 0).toList();
    return SqliteVersion(
      parts.isNotEmpty ? parts[0] : 0,
      parts.length > 1 ? parts[1] : 0,
      parts.length > 2 ? parts[2] : 0,
    );
  }

  /// The major version.
  final int major;

  /// The minor version.
  final int minor;

  /// The patch version.
  final int patch;

  /// Whether this is [major].[minor] or newer.
  bool atLeast(int major, int minor) =>
      this.major > major || (this.major == major && this.minor >= minor);

  @override
  String toString() => '$major.$minor.$patch';
}

/// An index of the table that is rebuilt.
final class _Index {
  _Index({
    required this.name,
    required this.unique,
    required this.partial,
    required this.columns,
    required this.sql,
  });

  final String name;
  final bool unique;

  /// Whether it has a `WHERE`.
  final bool partial;

  /// Its columns, null for an expression.
  final List<String?> columns;

  /// The statement that makes it, or null when it comes with a `UNIQUE` of
  /// the `CREATE TABLE`.
  String? sql;
}

/// Rebuilds a SQLite table to apply changes `ALTER TABLE` cannot express,
/// by the procedure of SQLite's ALTER TABLE page ("Making Other Kinds Of
/// Table Schema Changes"): foreign keys off, a transaction, a new table
/// with the rows of the old one, its indexes and triggers made again, a
/// foreign key check, and foreign keys on again.
///
/// The new `CREATE TABLE` is the old one's own text with the changed parts
/// replaced, so what the blueprint does not name stays as it was written:
/// `CHECK`, `COLLATE`, conflict clauses, foreign keys, generated columns,
/// `STRICT`, `WITHOUT ROWID`. Indexes and triggers are made again from
/// their own SQL (#983); rowids and the `AUTOINCREMENT` counter are
/// carried over. Laravel 13 builds the table and its indexes from the
/// pragmas, which report none of that.
///
/// What would no longer work with the new table is refused by name, and
/// nothing is changed: an index, a trigger or a view that reads a dropped
/// column.
///
/// In one step this differs from SQLite's page: the rows are copied aside
/// and back into a table created under its own name, instead of into a new
/// table that is then renamed. In a transaction foreign keys cannot be
/// turned off. There, dropping a table that others reference counts a
/// violation per row, and only inserting the rows into a table of that
/// name takes them back. A rename would also fail on every view of the
/// table, which has no table at that moment. The old table is never
/// renamed, which is what SQLite's page warns about.
///
/// With foreign keys on, `DROP TABLE` deletes every row first and runs the
/// `ON DELETE` actions of the tables that reference it (`CASCADE` deletes
/// their rows, `SET NULL` clears their keys); `defer_foreign_keys` defers
/// checks, not actions. So foreign keys are turned off around the rebuild,
/// `PRAGMA foreign_key_check` must report no new violation of this table or
/// of those referencing it before the rebuild is kept, and foreign keys are
/// turned on again. Laravel 13's `SQLiteGrammar::compileAlter` turns them
/// off and on too, without the check.
///
/// Inside a transaction SQLite ignores `PRAGMA foreign_keys`. There the
/// rebuild keeps foreign keys on and defers their checks (the parent rows
/// come back before the end), and refuses to run with a [StateError] when
/// a table with an `ON DELETE CASCADE`, `SET NULL` or `SET DEFAULT`
/// reference to this one has rows the drop would change.
final class SqliteTableRebuilder {
  /// A rebuilder on a SQLite connection.
  SqliteTableRebuilder(this._executor, {SqliteSchemaGrammar? grammar})
    : grammar = grammar ?? const SqliteSchemaGrammar();

  final QueryExecutor _executor;

  /// The grammar writing the new table.
  final SqliteSchemaGrammar grammar;

  /// What to tell the person who runs the migration once [rebuild] is done:
  /// a line for each list of an `enumeration` that went with none in its
  /// place.
  final List<String> notices = [];

  /// Applies [blueprint]'s changes by copying the table into a new one,
  /// as SQLite cannot alter most columns in place.
  Future<void> rebuild(Blueprint blueprint) async {
    final table = await _storedName(blueprint.table);
    // Read again under the lock; a table that cannot be read is refused
    // here, before anything is written.
    await _parse(
      table,
      await sqliteTableColumns(_executor, _quote(table)),
      blueprint.dropColumns,
    );
    final foreignKeysOn = await _foreignKeysOn();
    var switchedOff = false;
    if (foreignKeysOn) {
      // A no-op inside a transaction: read it back. Whole, or a cancel in
      // the middle would leave them off for good.
      switchedOff = await CancellationToken.unbroken(() async {
        await _executor.execute('PRAGMA foreign_keys = OFF');
        try {
          return !await _foreignKeysOn();
        } catch (_) {
          // Nobody would turn them on again.
          await _executor.execute('PRAGMA foreign_keys = ON');
          rethrow;
        }
      });
      if (!switchedOff) {
        await _refuseActions(table);
      }
    }
    try {
      await _executor.execute('SAVEPOINT daravel_rebuild');
      try {
        // With foreign keys on (inside a transaction), dropping a
        // referenced table increments SQLite's *deferred* foreign key
        // violation counter; re-inserting the parent rows into the
        // recreated table decrements it again (the savepoint acts as BEGIN
        // on its own).
        await _executor.execute('PRAGMA defer_foreign_keys = ON');
        await _rebuild(table, blueprint, check: switchedOff);
        await _executor.execute('RELEASE SAVEPOINT daravel_rebuild');
      } catch (_) {
        try {
          await CancellationToken.uncancellable(() async {
            await _executor.execute('ROLLBACK TO SAVEPOINT daravel_rebuild');
            await _executor.execute('RELEASE SAVEPOINT daravel_rebuild');
          });
        } on Object {
          // After some errors (an I/O error, a full disk) SQLite can have
          // rolled the whole transaction back itself, savepoint included.
          // The first error says what happened.
        }
        rethrow;
      }
    } finally {
      if (switchedOff) {
        // Or the connection goes back to the pool without them.
        await CancellationToken.uncancellable(
          () => _executor.execute('PRAGMA foreign_keys = ON'),
        );
      }
    }
  }

  /// [name] as a quoted identifier. The names of a database that is already
  /// there can hold any character, which [SqliteSchemaGrammar.wrap]
  /// refuses for the new ones.
  static String _quote(String name) => '"${name.replaceAll('"', '""')}"';

  /// The name of [table] as `sqlite_master` spells it.
  Future<String> _storedName(String table) async {
    final temporary = await _executor.select(
      'SELECT 1 FROM sqlite_temp_master '
      "WHERE type IN ('table', 'view') AND name = ? COLLATE NOCASE",
      [table],
    );
    if (temporary.isNotEmpty) {
      throw StateError(
        'Cannot rebuild [$table]: a temporary table or view of that name '
        'stands in front of it on this connection.',
      );
    }
    final rows = await _executor.select(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      'AND name = ? COLLATE NOCASE',
      [table],
    );
    if (rows.isEmpty) {
      throw StateError('Table [$table] does not exist.');
    }
    return rows.first['name'] as String;
  }

  Future<void> _rebuild(
    String table,
    Blueprint blueprint, {
    required bool check,
  }) async {
    final quoted = _quote(table);
    final backup = _quote('__daravel_backup_$table');
    // The savepoint only reads until its first write. Taking the write lock
    // before the schema is read keeps another connection from changing the
    // table in between, or from making the first write fail.
    await _executor.execute('CREATE TABLE $backup (locked)');
    await _executor.execute('DROP TABLE $backup');

    final broken = await _brokenObjects(table);
    await _renameColumns(table, blueprint);

    final existing = await sqliteTableColumns(_executor, quoted);
    final sql = await _parse(table, existing, blueprint.dropColumns);
    final indexes = await _indexes(table);
    final triggers = await _triggers(table);
    final counters = sql.columns.any(_autoIncrements)
        ? await _executor.select(
            'SELECT seq FROM sqlite_sequence WHERE name = ?',
            [table],
          )
        : const <Map<String, Object?>>[];
    final rowid = sql.isWithoutRowid ? null : _rowidName(sql);

    await _dropIndexes(sql, indexes, blueprint);
    _dropColumns(table, sql, indexes, blueprint.dropColumns);
    _changeColumns(sql, indexes, blueprint);
    _changeForeignKeys(sql, blueprint);
    _writeStrings(sql, indexes);

    final children = check
        ? {for (final (:child, key: _) in await _referencingKeys(table)) child}
        : const <String>{};
    final before = check
        ? await _violations(table, children)
        : const <String, int>{};

    // SQLite refuses an insert into a generated column: it computes them
    // in the new table. A dropped column has nothing to give to a new one of
    // its name.
    final sources = {
      for (final row in existing)
        if (row['name'] as String case final name
            when !blueprint.dropColumns.any((c) => sqliteSameName(c, name)))
          sqliteFold(name): name,
    };
    final copied = [
      for (final column in sql.columns)
        if (!column.isGenerated)
          if (sources[sqliteFold(column.name)] case final source?)
            (from: _quote(source), to: _quote(column.name)),
    ];
    // Two columns of one name would take each other's values.
    var savedName = '__daravel_rowid';
    while (existing.any(
      (c) => sqliteSameName(c['name'] as String, savedName),
    )) {
      savedName += '_';
    }
    final savedRowid = _quote(savedName);
    await _executor.execute(
      'CREATE TABLE $backup AS SELECT '
      '${[rowid == null ? 'NULL AS $savedRowid' : '$rowid AS $savedRowid', for (final c in copied) '${c.from} AS ${c.from}'].join(', ')} '
      'FROM $quoted${rowid == null ? '' : ' ORDER BY $rowid'}',
    );
    await _executor.execute('DROP TABLE $quoted');
    await _executor.execute('$sql');
    final keyIsRowid = await _keyIsRowid(table);
    await _checkKey(
      table,
      blueprint,
      backup: backup,
      sources: sources,
      before: {
        for (final column in existing)
          if (column['pk'] != 0) column['name'],
      },
      isRowid: keyIsRowid,
    );
    // An INTEGER PRIMARY KEY is the rowid itself, and is copied (or, when
    // it is new, numbers the rows) as a column.
    final newRowid = rowid == null || sql.isWithoutRowid || keyIsRowid
        ? null
        : _rowidName(sql);
    if (copied.isNotEmpty || newRowid != null) {
      // OR ABORT: an ON CONFLICT REPLACE or IGNORE of the table must not
      // take rows away in the copy.
      await _executor.execute(
        'INSERT OR ABORT INTO $quoted '
        '(${[?newRowid, for (final c in copied) c.to].join(', ')}) SELECT '
        '${[if (newRowid != null) savedRowid, for (final c in copied) c.from].join(', ')} '
        'FROM $backup',
      );
    } else if (sql.isWithoutRowid ? null : _rowidName(sql) case final name?) {
      // No column stays, but the rows do: the new key numbers them.
      await _executor.execute(
        'INSERT OR ABORT INTO $quoted ($name) SELECT NULL FROM $backup',
      );
    } else if ((await _executor.select('SELECT 1 FROM $backup LIMIT 1'))
        .isNotEmpty) {
      throw StateError(
        'Cannot rebuild [$table]: it has rows, and none of its columns stays '
        'to carry them over. Add the new columns first, fill them, and drop '
        'the old ones in a later change. Nothing was changed.',
      );
    }
    await _executor.execute('DROP TABLE $backup');
    if (counters.isNotEmpty && sql.columns.any(_autoIncrements)) {
      // DROP TABLE took the counter with it, and the copy set it to the
      // highest id there is: the ids of deleted rows would come back.
      await _executor.execute('DELETE FROM sqlite_sequence WHERE name = ?', [
        table,
      ]);
      await _executor.execute(
        'INSERT INTO sqlite_sequence (name, seq) VALUES (?, ?)',
        [table, counters.first['seq']],
      );
    }
    for (final index in indexes) {
      if (index.sql case final sql?) {
        await _executor.execute(sql);
      }
    }
    // After the copy, which must not run them.
    for (final trigger in triggers) {
      await _executor.execute(trigger);
    }

    if (check) {
      final after = await _violations(table, children);
      final added = [
        for (final MapEntry(:key, :value) in after.entries)
          if (value > (before[key] ?? 0)) '$key: ${value - (before[key] ?? 0)}',
      ];
      if (added.isNotEmpty) {
        throw StateError(
          'Rebuilding [$table] would break foreign keys '
          '(PRAGMA foreign_key_check): ${added.join(', ')} new '
          'violation(s). Nothing was changed.',
        );
      }
    }
    for (final MapEntry(key: object, value: error) in (await _brokenObjects(
      table,
    )).entries) {
      if (!broken.containsKey(object)) {
        throw StateError(
          'Rebuilding [$table] would break the $object: $error. Drop what '
          'reads the old table before the change, and create it again after '
          'it. Nothing was changed.',
        );
      }
    }
  }

  /// Refuses a primary key over a row that has no value for it. SQLite takes
  /// a NULL there, and makes up a number for it where the key [isRowid]. A
  /// NULL in a key that was there [before] stays, unless it would get a number
  /// now; only `id()` asks for the numbers.
  Future<void> _checkKey(
    String table,
    Blueprint blueprint, {
    required String backup,
    required Map<String, String> sources,
    required Set<Object?> before,
    required bool isRowid,
  }) async {
    for (final column in await sqliteTableColumns(_executor, _quote(table))) {
      final name = column['name'] as String;
      if (column['pk'] == 0 ||
          blueprint.columns.any(
            (c) => c.isAutoIncrement && sqliteSameName(c.name, name),
          )) {
        continue;
      }
      final source = sources[sqliteFold(name)];
      final value = '${column['dflt_value'] ?? 'NULL'}'.toUpperCase();
      if (!isRowid &&
          (source == null ? value != 'NULL' : before.contains(source))) {
        continue;
      }
      final empty = await _executor.select(
        'SELECT 1 FROM $backup'
        '${source == null ? '' : ' WHERE ${_quote(source)} IS NULL'} LIMIT 1',
      );
      if (empty.isNotEmpty) {
        final why = source == null
            ? 'it is new, and the rows that are there have no value of their '
                  'own for it. Add it with nullable(), fill it, and make it the '
                  "key in a later change, or use table.id('$name'), which "
                  'numbers the rows.'
            : 'it is NULL in a row. Give every row a value first.';
        throw StateError(
          'Column [$name] of [$table] cannot be in the primary key: $why '
          'Nothing was changed.',
        );
      }
    }
  }

  /// Renames with SQLite's own `RENAME COLUMN`, which also renames the
  /// column in indexes, triggers, views, `CHECK`s, generated columns and
  /// the foreign keys of other tables.
  Future<void> _renameColumns(String table, Blueprint blueprint) async {
    if (blueprint.renameColumns.isEmpty) {
      return;
    }
    final version = SqliteVersion.parse(
      '${(await _executor.select('SELECT sqlite_version() AS v')).first['v']}',
    );
    if (!version.atLeast(3, 25)) {
      throw StateError(
        'Renaming a column of [$table] needs SQLite 3.25 or newer, and this '
        'is $version.',
      );
    }
    for (final (from, to) in blueprint.renameColumns) {
      final columns = await sqliteTableColumns(_executor, _quote(table));
      if (!columns.any((c) => sqliteSameName(c['name'] as String, from))) {
        throw StateError('Column [$from] does not exist on [$table].');
      }
      await _executor.execute(
        'ALTER TABLE ${_quote(table)} RENAME COLUMN ${_quote(from)} '
        'TO ${grammar.wrap(to)}',
      );
    }
  }

  /// The `CREATE TABLE` of [table] in parts, checked against [existing],
  /// the columns SQLite reports. A statement that cannot be read, or does
  /// not say how a generated column is computed, throws a [StateError]: the
  /// rebuilt table would lose it. One the blueprint is [dropping] does not
  /// matter.
  Future<SqliteTableSql> _parse(
    String table,
    List<Map<String, Object?>> existing,
    List<String> dropping,
  ) async {
    final rows = await _executor.select(
      "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?",
      [table],
    );
    final SqliteTableSql sql;
    try {
      sql = SqliteTableSql.parse('${rows.firstOrNull?['sql'] ?? ''}');
    } on FormatException catch (error) {
      throw StateError(
        'Cannot rebuild [$table]: its CREATE TABLE statement could not be '
        'read (${error.message}). A virtual table cannot be rebuilt.',
      );
    }
    final names = [for (final row in existing) row['name'] as String];
    if (names.length != sql.columns.length ||
        names.indexed.any((n) => sql.columns[n.$1].name != n.$2)) {
      throw StateError(
        'Cannot rebuild [$table]: its CREATE TABLE statement was read as '
        'having the columns ${[for (final c in sql.columns) c.name].join(', ')}, and SQLite '
        'reports ${names.join(', ')}.',
      );
    }
    for (final (i, row) in existing.indexed) {
      final generated = row['hidden'] == 2 || row['hidden'] == 3;
      if (generated &&
          !sql.columns[i].isGenerated &&
          !dropping.any((c) => sqliteSameName(c, names[i]))) {
        throw StateError(
          'Column [${names[i]}] of [$table] is generated, but its expression '
          'could not be read from the CREATE TABLE statement: rebuilding '
          'the table would drop it.',
        );
      }
    }
    return sql;
  }

  static bool _autoIncrements(SqliteColumnSql column) => column.clauses.any(
    (c) => c.kind == SqliteClauseKind.primaryKey && c.hasWord('AUTOINCREMENT'),
  );

  /// A name of the rowid that no column of [sql] has; null when all three
  /// are taken, and then nothing can read the rowids either.
  static String? _rowidName(SqliteTableSql sql) =>
      const ['rowid', '_rowid_', 'oid']
          .where((n) => !sql.columns.any((c) => sqliteSameName(c.name, n)))
          .firstOrNull;

  /// Whether the primary key of [table] is an alias of the rowid: one
  /// `INTEGER` column, for which SQLite makes no index (it makes one for
  /// `INTEGER PRIMARY KEY DESC`, which is no alias).
  Future<bool> _keyIsRowid(String table) async {
    final key = [
      for (final row in await sqliteTableColumns(_executor, _quote(table)))
        if (row['pk'] != 0) '${row['type']}'.toUpperCase(),
    ];
    if (key.length != 1 || key.single != 'INTEGER') {
      return false;
    }
    final indexes = await _executor.select(
      'PRAGMA index_list(${_quote(table)})',
    );
    return !indexes.any((i) => i['origin'] == 'pk');
  }

  /// The indexes of [table], but for the one of its primary key, those
  /// made with `CREATE INDEX` in the order they were made.
  Future<List<_Index>> _indexes(String table) async {
    final statements = await _executor.select(
      "SELECT name, sql FROM sqlite_master WHERE type = 'index' "
      'AND tbl_name = ? AND sql IS NOT NULL ORDER BY rowid',
      [table],
    );
    final listed = {
      for (final row in await _executor.select(
        'PRAGMA index_list(${_quote(table)})',
      ))
        row['name'] as String: row,
    };
    Future<_Index> read(String name, String? sql) async => _Index(
      name: name,
      sql: sql,
      unique: listed[name]?['unique'] == 1,
      partial: listed[name]?['partial'] == 1,
      columns: [
        // No name for an expression.
        for (final c in await _executor.select(
          'PRAGMA index_info(${_quote(name)})',
        ))
          c['name'] as String?,
      ],
    );
    return [
      for (final row in statements)
        await read(row['name'] as String, row['sql'] as String),
      for (final MapEntry(:key, :value) in listed.entries)
        if (value['origin'] == 'u') await read(key, null),
    ];
  }

  /// The statements that make the triggers of [table] again, temporary ones
  /// included: `DROP TABLE` drops them too.
  Future<List<String>> _triggers(String table) async => [
    for (final row in await _executor.select(
      "SELECT sql FROM sqlite_master WHERE type = 'trigger' "
      'AND tbl_name = ? COLLATE NOCASE ORDER BY rowid',
      [table],
    ))
      row['sql'] as String,
    for (final row in await _executor.select(
      "SELECT sql FROM sqlite_temp_master WHERE type = 'trigger' "
      'AND tbl_name = ? COLLATE NOCASE ORDER BY rowid',
      [table],
    ))
      // Stored without its TEMP.
      (row['sql'] as String).replaceFirst(
        RegExp(r'^CREATE\s+(?:TEMP(?:ORARY)?\s+)?', caseSensitive: false),
        'CREATE TEMP ',
      ),
  ];

  /// The views and triggers that name [table] and do not work, with the
  /// error. SQLite reads them only when they are used, so each is compiled
  /// (`EXPLAIN` runs nothing): a view with a `SELECT`, a trigger with the
  /// statement that fires it. That compiles every trigger of its table, so
  /// when it fails each is tried without the others: one that was broken
  /// before must not hide one the change breaks.
  Future<Map<String, String>> _brokenObjects(String table) async {
    final result = <String, String>{};
    Future<String?> compile(String sql) async {
      try {
        await _executor.select('EXPLAIN $sql');
        return null;
      } on QueryException catch (error) {
        return '${error.previous}'.split('\n').first.trim();
      } on OperationCancelledException {
        // Says nothing about the object.
        rethrow;
      } on Exception catch (error) {
        return '$error'.split('\n').first.trim();
      }
    }

    // By table: every trigger, and by event those that name [table].
    final triggers = <String, Set<String>>{};
    final fired = <(String, String), List<({String object, String quoted})>>{};
    for (final (schema, master) in const [
      ('main', 'sqlite_master'),
      ('temp', 'sqlite_temp_master'),
    ]) {
      for (final row in await _executor.select(
        'SELECT type, name, tbl_name, sql FROM $master '
        "WHERE type IN ('view', 'trigger') ORDER BY rowid",
      )) {
        final sql = '${row['sql']}';
        final name = row['name'] as String;
        final target = row['tbl_name'] as String;
        final quoted = '$schema.${_quote(name)}';
        final object =
            '${schema == 'temp' ? 'temporary ' : ''}${row['type']} [$name]';
        if (row['type'] == 'trigger') {
          (triggers[sqliteFold(target)] ??= {}).add(quoted);
        }
        if (!sql.toLowerCase().contains(table.toLowerCase())) {
          continue;
        }
        if (row['type'] == 'view') {
          if (await compile('SELECT * FROM $quoted') case final error?) {
            result[object] = error;
          }
          continue;
        }
        // The first of the three words is the event: the name before it
        // could be quoted, and then it is no word.
        final event = sqliteTokens(sql)
            .skip(3)
            .where((t) => t.kind == SqliteTokenKind.word)
            .map((t) => t.text.toUpperCase())
            .firstWhere(
              const {'INSERT', 'UPDATE', 'DELETE'}.contains,
              orElse: () => 'INSERT',
            );
        (fired[(target, event)] ??= []).add((object: object, quoted: quoted));
      }
    }
    for (final MapEntry(key: (target, event), value: named) in fired.entries) {
      final into = _quote(target);
      final columns = [
        if (event == 'UPDATE')
          for (final row in await sqliteTableColumns(_executor, into))
            if (row['hidden'] == null || row['hidden'] == 0)
              _quote(row['name'] as String),
      ];
      final sql = switch (event) {
        'UPDATE' =>
          'UPDATE $into SET ${columns.map((c) => '$c = $c').join(', ')}',
        'DELETE' => 'DELETE FROM $into',
        _ => 'INSERT INTO $into DEFAULT VALUES',
      };
      if (await compile(sql) == null) {
        continue;
      }
      for (final trigger in named) {
        await _executor.execute('SAVEPOINT daravel_probe');
        for (final other in triggers[sqliteFold(target)]!) {
          if (other != trigger.quoted) {
            await _executor.execute('DROP TRIGGER $other');
          }
        }
        final error = await compile(sql);
        await _executor.execute('ROLLBACK TO SAVEPOINT daravel_probe');
        await _executor.execute('RELEASE SAVEPOINT daravel_probe');
        if (error != null) {
          result[trigger.object] = error;
        }
      }
    }
    return result;
  }

  /// Takes out the indexes [blueprint] drops, and the `UNIQUE` constraints
  /// whose own index it names.
  Future<void> _dropIndexes(
    SqliteTableSql sql,
    List<_Index> indexes,
    Blueprint blueprint,
  ) async {
    for (final name in blueprint.dropIndexes) {
      for (final index in [...indexes]) {
        if (!sqliteSameName(index.name, name)) {
          continue;
        }
        indexes.remove(index);
        if (index.sql != null) {
          continue;
        }
        final columns = [for (final c in index.columns) c!];
        sql.constraints.removeWhere(
          (c) => c.kind == SqliteClauseKind.unique && c.isOn(columns),
        );
        for (final column in sql.columns) {
          if (columns.length == 1 &&
              sqliteSameName(column.name, columns.single)) {
            column.clauses.removeWhere(
              (c) => c.kind == SqliteClauseKind.unique,
            );
          }
        }
      }
    }
  }

  /// Takes out [dropped], with the indexes and the unique and foreign key
  /// constraints on them.
  static void _dropColumns(
    String table,
    SqliteTableSql sql,
    List<_Index> indexes,
    List<String> dropped,
  ) {
    for (final name in dropped) {
      if (!sql.columns.any((c) => sqliteSameName(c.name, name))) {
        continue;
      }
      sql.columns.removeWhere((c) => sqliteSameName(c.name, name));
      sql.constraints.removeWhere((c) {
        if (c.kind == SqliteClauseKind.check || !c.names(name)) {
          return false;
        }
        if (c.kind == SqliteClauseKind.primaryKey && c.columns.length > 1) {
          throw StateError(
            'Cannot drop [$name] of [$table]: it is part of the primary key '
            '(${c.columns.join(', ')}).',
          );
        }
        return true;
      });
      indexes.removeWhere(
        (i) => i.columns.any((c) => c != null && sqliteSameName(c, name)),
      );
      for (final index in indexes) {
        if (index.sql case final text?
            when sqliteReads(
              text.substring(sqliteIndexColumnsStart(text)),
              name,
            )) {
          throw StateError(
            'Cannot drop [$name] of [$table]: the index [${index.name}] '
            'reads it in its WHERE or in an expression. Drop the index in '
            'the same change, or first.',
          );
        }
      }
      // SQLite itself refuses the new table when an expression reads the
      // column, but a library built to allow double-quoted strings reads
      // `"name"` as the text name from then on.
      for (final clause in [
        ...sql.constraints,
        for (final column in sql.columns) ...column.clauses,
      ]) {
        if (clause.kind == SqliteClauseKind.check ||
            clause.kind == SqliteClauseKind.generated) {
          clause.mapExpression((expression) {
            if (sqliteTokens(expression).any((t) => t.text.startsWith('"')) &&
                sqliteReads(expression, name)) {
              throw StateError(
                'Cannot drop [$name] of [$table]: '
                '${clause.text.trim()} reads it.',
              );
            }
            return expression;
          });
        }
      }
    }
  }

  void _changeColumns(
    SqliteTableSql sql,
    List<_Index> indexes,
    Blueprint blueprint,
  ) {
    final table = blueprint.table;
    void addIndex(String name, List<String> columns, {required bool unique}) =>
        indexes.add(
          _Index(
            name: name,
            unique: unique,
            partial: false,
            columns: columns,
            sql:
                'CREATE ${unique ? 'UNIQUE ' : ''}INDEX ${grammar.wrap(name)} '
                'ON ${_quote(table)} (${columns.map(grammar.wrap).join(', ')})',
          ),
        );

    for (final change in blueprint.changedColumns) {
      final at = sql.columns.indexWhere(
        (c) => sqliteSameName(c.name, change.name),
      );
      if (at == -1) {
        throw StateError('Column [${change.name}] does not exist on [$table].');
      }
      final old = sql.columns[at];
      if (change.type != .enumeration) {
        if (sqliteEnumCheck(old, strict: sql.isStrict) case final list?) {
          notices.add(
            'SQLite: change() of $table.${change.name} dropped '
            '${list.text.trim()}, the list of an enumeration. A list of '
            'your own stays when it has a name (CONSTRAINT ... CHECK).',
          );
        }
      }
      sql.columns[at] = _define(change, sql, old: old);
      bool has({required bool unique}) => indexes.any(
        (i) =>
            (i.unique || !unique) &&
            !i.partial &&
            i.columns.length == 1 &&
            i.columns.first != null &&
            sqliteSameName(i.columns.first!, change.name),
      );
      if (change.isUnique && !has(unique: true)) {
        addIndex('${table}_${change.name}_unique', [change.name], unique: true);
      }
      if (change.hasIndex && !has(unique: false)) {
        addIndex('${table}_${change.name}_index', [change.name], unique: false);
      }
    }
    for (final added in blueprint.addedColumns) {
      sql.columns.add(_define(added, sql));
      if (added.isUnique) {
        addIndex('${table}_${added.name}_unique', [added.name], unique: true);
      }
      if (added.hasIndex) {
        addIndex('${table}_${added.name}_index', [added.name], unique: false);
      }
    }
    if (blueprint.primaryKey case final key?) {
      sql.constraints.add(
        SqliteClause(
          SqliteClauseKind.primaryKey,
          ' ${grammar.compilePrimaryKey(key)}',
          columns: key.columns,
        ),
      );
    }
    for (final index in blueprint.indexes) {
      addIndex(index.nameFor(table), index.columns, unique: index.unique);
    }
  }

  void _changeForeignKeys(SqliteTableSql sql, Blueprint blueprint) {
    final table = blueprint.table;
    for (final name in blueprint.dropForeignKeys) {
      bool on(List<String> columns) =>
          '${table}_${columns.join('_')}_foreign' == name;
      final keys = [
        for (final key in sql.constraints)
          if (key.kind == SqliteClauseKind.foreignKey)
            (key: key, columns: key.columns, column: null),
        for (final column in sql.columns)
          for (final key in column.clauses)
            if (key.kind == SqliteClauseKind.foreignKey)
              (key: key, columns: [column.name], column: column),
      ];
      // The key of that name, else the one without a name on the columns the
      // name says, else one there that another tool gave another name.
      final plain = keys.where((k) => k.key.name == null);
      final found = [
        keys.where((k) => k.key.name == name),
        keys.where(
          (k) => k.key.name != null && sqliteSameName(k.key.name!, name),
        ),
        plain.where((k) => on(k.columns)),
        keys.where((k) => on(k.columns)),
      ].firstWhere((k) => k.isNotEmpty, orElse: () => const []).toList();
      // One that is written twice is one key.
      if ({for (final k in found) (k.key.name, k.key.text.trim())}.length > 1) {
        throw StateError(
          'dropForeign() finds ${found.length} foreign keys on [$table] that '
          '[$name] may mean: '
          '${found.map((k) => k.key.text.trim()).join('; ')}. Give the name '
          'of the one to drop; one without a name goes with its column, or '
          'when the table is made again. Nothing was changed.',
        );
      }
      for (final (:key, columns: _, :column) in found) {
        if (column == null) {
          sql.constraints.remove(key);
        } else {
          column.removeForeignKey(key);
        }
      }
    }
    for (final key in blueprint.foreignKeys) {
      sql.constraints.add(
        SqliteClause(
          SqliteClauseKind.foreignKey,
          ' ${grammar.compileForeignClause(table, key)}',
          columns: key.columns,
        ),
      );
    }
  }

  /// Writes the double-quoted strings of a legacy schema as strings, in
  /// what is made again.
  static void _writeStrings(SqliteTableSql sql, List<_Index> indexes) {
    final names = [for (final c in sql.columns) c.name];
    SqliteClause write(SqliteClause clause) =>
        clause.kind == SqliteClauseKind.check ||
            clause.kind == SqliteClauseKind.generated
        ? clause.mapExpression((e) => sqliteStringsQuoted(e, names))
        : clause;
    for (final (i, clause) in sql.constraints.indexed) {
      sql.constraints[i] = write(clause);
    }
    for (final column in sql.columns) {
      for (final (i, clause) in column.clauses.indexed) {
        column.clauses[i] = write(clause);
      }
    }
    for (final index in indexes) {
      if (index.sql case final text?) {
        final start = sqliteIndexColumnsStart(text);
        index.sql =
            text.substring(0, start) +
            sqliteStringsQuoted(text.substring(start), names);
      }
    }
  }

  /// The definition of [column], new in the table [sql] or in place of
  /// [old]. As in Laravel, `change()` states the type, `NOT NULL`, the
  /// default and `AUTOINCREMENT` anew. What a blueprint has no word for, or
  /// states apart from the column, stays: the primary key, `UNIQUE`,
  /// foreign keys, the collation unless [column] names one, and `CHECK`s, but
  /// for the list of values of an enum column ([sqliteEnumCheck]).
  SqliteColumnSql _define(
    ColumnDefinition column,
    SqliteTableSql sql, {
    SqliteColumnSql? old,
  }) {
    grammar.checkGenerated(column);
    final name = grammar.wrap(column.name);
    final type = grammar.typeFor(column);
    final key = column.isPrimary || column.isAutoIncrement;
    final list = old == null
        ? null
        : sqliteEnumCheck(old, strict: sql.isStrict);
    final kept = <SqliteClause>[
      if (old != null)
        for (final clause in old.clauses)
          if (clause.kind != SqliteClauseKind.nullOrDefault &&
              clause.kind != SqliteClauseKind.generated &&
              !(clause.kind == SqliteClauseKind.collate &&
                  column.collationName != null) &&
              !identical(clause, list))
            clause.kind == SqliteClauseKind.primaryKey
                ? clause.without('AUTOINCREMENT')
                : clause,
    ];
    final keyAt = kept.indexWhere((c) => c.kind == SqliteClauseKind.primaryKey);
    SqliteClause primaryKey(String text) => SqliteClause(
      SqliteClauseKind.primaryKey,
      '$text${column.isAutoIncrement ? ' AUTOINCREMENT' : ''}',
    );
    if (keyAt != -1) {
      // Up to its last word: a comment after it would take in what follows.
      final text = kept[keyAt].text;
      kept[keyAt] = primaryKey(text.substring(0, sqliteTokens(text).last.end));
    } else if (key) {
      kept.insert(0, primaryKey('PRIMARY KEY'));
      // It said the same as a constraint of the table.
      sql.constraints.removeWhere(
        (c) => c.kind == SqliteClauseKind.primaryKey && c.isOn([column.name]),
      );
    }
    return SqliteColumnSql(
      column.name,
      ' $name ${sql.isStrict ? _strictType(type) : type}',
      [
        if (column.generation case final generation?)
          SqliteClause(
            SqliteClauseKind.generated,
            grammar.generatedClause(column, generation),
          ),
        ...kept,
        if (column.collationName != null)
          SqliteClause(SqliteClauseKind.collate, grammar.collateClause(column)),
        if (!column.isNullable && !column.isAutoIncrement)
          const SqliteClause(SqliteClauseKind.nullOrDefault, 'NOT NULL'),
        if (column.hasDefault)
          SqliteClause(
            SqliteClauseKind.nullOrDefault,
            grammar.defaultClause(column),
          ),
        if (column.type == .enumeration)
          SqliteClause(
            SqliteClauseKind.check,
            'CHECK ($name IN '
            '(${column.allowed.map(grammar.literal).join(', ')}))',
          ),
      ],
    );
  }

  /// [type] for a `STRICT` table, which knows only a few: by the affinity
  /// SQLite gives the name, with dates as the text they are stored as.
  static String _strictType(String type) {
    final upper = type.toUpperCase();
    bool has(String part) => upper.contains(part);
    if (has('INT')) {
      return 'INTEGER';
    }
    if (has('CHAR') || has('TEXT') || has('DATE') || has('TIME')) {
      return 'TEXT';
    }
    return has('BLOB') ? 'BLOB' : 'REAL';
  }

  Future<bool> _foreignKeysOn() async =>
      '${(await _executor.select('PRAGMA foreign_keys')).first.values.first}' ==
      '1';

  /// Throws when dropping [table] with foreign keys on would run an
  /// `ON DELETE` action on rows of another table.
  Future<void> _refuseActions(String table) async {
    final actions = <String>[];
    for (final (:child, :key) in await _referencingKeys(table)) {
      final action = '${key.first['on_delete']}'.toUpperCase();
      if (!const {'CASCADE', 'SET NULL', 'SET DEFAULT'}.contains(action)) {
        continue;
      }
      final from = [for (final k in key) k['from'] as String];
      final referenced = await _executor.select(
        'SELECT 1 FROM main.${_quote(child)} WHERE '
        '${from.map((c) => '${_quote(c)} IS NOT NULL').join(' AND ')} '
        'LIMIT 1',
      );
      if (referenced.isNotEmpty) {
        actions.add('$child (${from.join(', ')}) ON DELETE $action');
      }
    }
    if (actions.isNotEmpty) {
      throw StateError(
        'Cannot rebuild [$table] inside a transaction: dropping it with '
        'foreign keys on would run ${actions.join('; ')} on existing rows, '
        'and SQLite cannot turn foreign keys off inside a transaction. Run '
        'the change outside a transaction (a migration with '
        '`bool get withinTransaction => false`), or turn foreign keys off '
        '(PRAGMA foreign_keys = OFF) before the transaction begins.',
      );
    }
  }

  /// The foreign keys of the other tables that reference [table], each as
  /// its rows of `PRAGMA foreign_key_list` (one per column).
  Future<List<({String child, List<Map<String, Object?>> key})>>
  _referencingKeys(String table) async {
    final name = sqliteFold(table);
    final result = <({String child, List<Map<String, Object?>> key})>[];
    final tables = await _executor.select(
      // `_` escaped, as in [compileListTables]: `sqlitex` is a table too.
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      r"AND name NOT LIKE 'sqlite\_%' ESCAPE '\'",
    );
    for (final row in tables) {
      final child = row['name'] as String;
      if (sqliteFold(child) == name) {
        // Its own rows are copied aside before the drop, and
        // `foreign_key_check` of the table itself covers a self-reference.
        continue;
      }
      final keys = <Object?, List<Map<String, Object?>>>{};
      for (final key in await _executor.select(
        'PRAGMA main.foreign_key_list(${_quote(child)})',
      )) {
        keys.putIfAbsent(key['id'], () => []).add(key);
      }
      for (final key in keys.values) {
        if (sqliteFold('${key.first['table']}') == name) {
          result.add((child: child, key: key));
        }
      }
    }
    return result;
  }

  /// The violations of [table]'s own foreign keys, and of the foreign keys
  /// of [children] that reference it, counted per child, parent and key
  /// columns (SQLite numbers the keys anew when the change adds or drops
  /// one, and a violation that was there before would count as new):
  /// `PRAGMA foreign_key_check` of those tables only, so a broken key
  /// elsewhere in the database does not count.
  Future<Map<String, int>> _violations(
    String table,
    Set<String> children,
  ) async {
    final counts = <String, int>{};
    final name = sqliteFold(table);
    for (final checked in [table, ...children]) {
      final columns = <Object?, List<Object?>>{};
      for (final key in await _executor.select(
        'PRAGMA main.foreign_key_list(${_quote(checked)})',
      )) {
        (columns[key['id']] ??= []).add(key['from']);
      }
      for (final row in await _executor.select(
        'PRAGMA main.foreign_key_check(${_quote(checked)})',
      )) {
        final child = '${row['table']}';
        final parent = '${row['parent']}';
        if (sqliteFold(child) == name || sqliteFold(parent) == name) {
          final key = '$child -> $parent (${columns[row['fkid']]?.join(', ')})';
          counts[key] = (counts[key] ?? 0) + 1;
        }
      }
    }
    return counts;
  }
}
