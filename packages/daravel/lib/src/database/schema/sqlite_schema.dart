import '../../foundation/cancellation.dart';
import '../query_executor.dart';
import 'blueprint.dart';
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

final class _ExistingColumn {
  _ExistingColumn({
    required this.name,
    required this.type,
    required this.notNull,
    required this.defaultSql,
    required this.primaryKey,
    required this.autoIncrement,
    this.generated,
  });

  String name;
  String type;
  bool notNull;
  String? defaultSql;
  bool primaryKey;
  bool autoIncrement;

  /// How SQLite computes the column, or null: the rebuild defines it again
  /// and leaves it out of the copy.
  final ColumnGeneration? generated;

  _ExistingColumn withGeneration(ColumnGeneration generated) => _ExistingColumn(
    name: name,
    type: type,
    notNull: notNull,
    defaultSql: defaultSql,
    primaryKey: primaryKey,
    autoIncrement: autoIncrement,
    generated: generated,
  );
}

final class _ExistingIndex {
  _ExistingIndex({
    required this.name,
    required this.unique,
    required this.columns,
    required this.auto,
  });

  String name;
  final bool unique;
  final List<String> columns;

  /// Auto-generated by a UNIQUE/PRIMARY constraint (not a CREATE INDEX).
  final bool auto;
}

final class _ExistingForeignKey {
  _ExistingForeignKey({
    required this.table,
    required this.from,
    required this.to,
    required this.onDelete,
    required this.onUpdate,
  });

  String table;
  final List<String> from;
  final List<String> to;
  final String onDelete;
  final String onUpdate;
}

/// Rebuilds a SQLite table to apply changes `ALTER TABLE` cannot express
/// (the documented 12-step procedure, as Laravel/Doctrine do): copy the
/// rows aside, drop the table, create it with the new definition, copy the
/// rows back, recreate the indexes.
///
/// With foreign keys on, `DROP TABLE` deletes every row first and runs the
/// `ON DELETE` actions of the tables that reference it (`CASCADE` deletes
/// their rows, `SET NULL` clears their keys); `defer_foreign_keys` defers
/// checks, not actions. So, as SQLite's ALTER TABLE page says, foreign
/// keys are turned off around the rebuild, `PRAGMA foreign_key_check`
/// must report no new violation of this table or of those referencing it
/// before the rebuild is kept, and foreign keys are turned on again.
/// Laravel 12's `SQLiteGrammar::compileAlter` turns them off and on too,
/// without the check.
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

  /// Applies [blueprint]'s changes by copying the table into a new one,
  /// as SQLite cannot alter most columns in place.
  Future<void> rebuild(Blueprint blueprint) async {
    final table = blueprint.table;
    final columns = await _columns(table, dropping: blueprint.dropColumns);
    final indexes = await _indexes(table);
    final foreignKeys = await _foreignKeys(table);
    final selectSources = <String, String>{
      for (final c in columns) c.name: c.name,
    };

    // Renames.
    for (final (from, to) in blueprint.renameColumns) {
      final column = columns.firstWhere(
        (c) => c.name == from,
        orElse: () =>
            throw StateError('Column [$from] does not exist on [$table].'),
      );
      column.name = to;
      selectSources[to] = selectSources.remove(from)!;
      // ALTER TABLE ... RENAME COLUMN renames it in generated expressions
      // too.
      for (final (i, other) in columns.indexed) {
        if (other.generated case ColumnGeneration(
          :final type,
          :final expression?,
        )) {
          columns[i] = other.withGeneration(
            ColumnGeneration(
              type: type,
              expression: sqliteRenameColumnReferences(
                expression,
                from,
                to,
                grammar.wrap,
              ),
            ),
          );
        }
      }
      for (final index in indexes) {
        _replace(index.columns, from, to);
      }
      for (final key in foreignKeys) {
        _replace(key.from, from, to);
      }
    }
    // Drops.
    for (final name in blueprint.dropColumns) {
      columns.removeWhere((c) => c.name == name);
      selectSources.remove(name);
      indexes.removeWhere((i) => i.columns.contains(name));
      foreignKeys.removeWhere((k) => k.from.contains(name));
    }
    // Changes.
    for (final change in blueprint.changedColumns) {
      final index = columns.indexWhere((c) => c.name == change.name);
      if (index == -1) {
        throw StateError('Column [${change.name}] does not exist on [$table].');
      }
      columns[index] = _fromDefinition(change);
      if (change.isUnique &&
          !indexes.any(
            (i) =>
                i.unique &&
                i.columns.length == 1 &&
                i.columns.first == change.name,
          )) {
        indexes.add(
          _ExistingIndex(
            name: '${table}_${change.name}_unique',
            unique: true,
            columns: [change.name],
            auto: false,
          ),
        );
      }
    }
    // Additions.
    for (final added in blueprint.addedColumns) {
      columns.add(_fromDefinition(added));
      if (added.isUnique) {
        indexes.add(
          _ExistingIndex(
            name: '${table}_${added.name}_unique',
            unique: true,
            columns: [added.name],
            auto: false,
          ),
        );
      }
      if (added.hasIndex) {
        indexes.add(
          _ExistingIndex(
            name: '${table}_${added.name}_index',
            unique: false,
            columns: [added.name],
            auto: false,
          ),
        );
      }
    }
    for (final index in blueprint.indexes) {
      indexes.add(
        _ExistingIndex(
          name: index.nameFor(table),
          unique: index.unique,
          columns: index.columns,
          auto: false,
        ),
      );
    }
    for (final name in blueprint.dropIndexes) {
      indexes.removeWhere((i) => i.name == name);
    }
    // Foreign keys.
    for (final name in blueprint.dropForeignKeys) {
      foreignKeys.removeWhere(
        (k) => '${table}_${k.from.join('_')}_foreign' == name,
      );
    }
    for (final key in blueprint.foreignKeys) {
      foreignKeys.add(
        _ExistingForeignKey(
          table:
              key.referencedTable ??
              (throw StateError('Foreign key is missing .on(table).')),
          from: key.columns,
          to: key.referencedColumns,
          onDelete: key.onDeleteAction ?? 'NO ACTION',
          onUpdate: key.onUpdateAction ?? 'NO ACTION',
        ),
      );
    }

    final definition = <String>[
      for (final column in columns) _compileExisting(column),
      for (final index in indexes.where((i) => i.auto && i.unique))
        'UNIQUE (${index.columns.map(grammar.wrap).join(', ')})',
      for (final key in foreignKeys)
        'FOREIGN KEY (${key.from.map(grammar.wrap).join(', ')}) REFERENCES ${grammar.wrap(key.table)} '
            '(${key.to.map(grammar.wrap).join(', ')}) ON DELETE ${key.onDelete} ON UPDATE ${key.onUpdate}',
    ];
    // SQLite refuses an insert into a generated column: it computes them
    // in the new table.
    final targetColumns = columns
        .where((c) => c.generated == null && selectSources.containsKey(c.name))
        .toList();

    final foreignKeysOn = await _foreignKeysOn();
    var switchedOff = false;
    if (foreignKeysOn) {
      // A no-op inside a transaction: read it back. Whole, or a cancel in
      // the middle would leave them off for good.
      switchedOff = await CancellationToken.unbroken(() async {
        await _executor.execute('PRAGMA foreign_keys = OFF');
        return !await _foreignKeysOn();
      });
      if (!switchedOff) {
        await _refuseActions(table);
      }
    }
    try {
      await _copyThrough(
        table,
        definition,
        targetColumns,
        selectSources,
        indexes,
        check: switchedOff,
      );
    } finally {
      if (switchedOff) {
        // Or the connection goes back to the pool without them.
        await CancellationToken.uncancellable(
          () => _executor.execute('PRAGMA foreign_keys = ON'),
        );
      }
    }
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
        'SELECT 1 FROM ${grammar.wrap(child)} WHERE '
        '${from.map((c) => '${grammar.wrap(c)} IS NOT NULL').join(' AND ')} '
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
    final name = table.toLowerCase();
    final result = <({String child, List<Map<String, Object?>> key})>[];
    final tables = await _executor.select(
      // `_` escaped, as in [compileListTables]: `sqlitex` is a table too.
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      r"AND name NOT LIKE 'sqlite\_%' ESCAPE '\'",
    );
    for (final row in tables) {
      final child = row['name'] as String;
      if (child.toLowerCase() == name) {
        // Its own rows are copied aside before the drop, and
        // `foreign_key_check` of the table itself covers a self-reference.
        continue;
      }
      final keys = <Object?, List<Map<String, Object?>>>{};
      for (final key in await _executor.select(
        'PRAGMA foreign_key_list(${grammar.wrap(child)})',
      )) {
        keys.putIfAbsent(key['id'], () => []).add(key);
      }
      for (final key in keys.values) {
        if ('${key.first['table']}'.toLowerCase() == name) {
          result.add((child: child, key: key));
        }
      }
    }
    return result;
  }

  /// The violations of [table]'s own foreign keys, and of the foreign keys
  /// of [children] that reference it, counted per child, parent and key:
  /// `PRAGMA foreign_key_check` of those tables only, so a broken key
  /// elsewhere in the database does not count.
  Future<Map<String, int>> _violations(
    String table,
    Set<String> children,
  ) async {
    final counts = <String, int>{};
    final name = table.toLowerCase();
    for (final checked in [table, ...children]) {
      for (final row in await _executor.select(
        'PRAGMA foreign_key_check(${grammar.wrap(checked)})',
      )) {
        final child = '${row['table']}';
        final parent = '${row['parent']}';
        if (child.toLowerCase() == name || parent.toLowerCase() == name) {
          final key = '$child -> $parent (key ${row['fkid']})';
          counts[key] = (counts[key] ?? 0) + 1;
        }
      }
    }
    return counts;
  }

  Future<void> _copyThrough(
    String table,
    List<String> definition,
    List<_ExistingColumn> targetColumns,
    Map<String, String> selectSources,
    List<_ExistingIndex> indexes, {
    required bool check,
  }) async {
    final children = check
        ? {for (final (:child, key: _) in await _referencingKeys(table)) child}
        : const <String>{};
    final before = check
        ? await _violations(table, children)
        : const <String, int>{};
    // With foreign keys on (inside a transaction), dropping a referenced
    // table increments SQLite's *deferred* foreign key violation counter;
    // re-inserting the parent rows into the recreated table decrements it
    // again (the savepoint acts as BEGIN on its own).
    final backup = '__daravel_backup_$table';
    await _executor.execute('SAVEPOINT daravel_rebuild');
    try {
      await _executor.execute('PRAGMA defer_foreign_keys = ON');
      await _executor.execute(
        'CREATE TABLE ${grammar.wrap(backup)} AS SELECT * FROM ${grammar.wrap(table)}',
      );
      await _executor.execute('DROP TABLE ${grammar.wrap(table)}');
      await _executor.execute(
        'CREATE TABLE ${grammar.wrap(table)} (${definition.join(', ')})',
      );
      if (targetColumns.isNotEmpty) {
        await _executor.execute(
          'INSERT INTO ${grammar.wrap(table)} (${targetColumns.map((c) => grammar.wrap(c.name)).join(', ')}) '
          'SELECT ${targetColumns.map((c) => grammar.wrap(selectSources[c.name]!)).join(', ')} FROM ${grammar.wrap(backup)}',
        );
      }
      await _executor.execute('DROP TABLE ${grammar.wrap(backup)}');
      for (final index in indexes.where((i) => !i.auto)) {
        await _executor.execute(
          'CREATE ${index.unique ? 'UNIQUE ' : ''}INDEX ${grammar.wrap(index.name)} ON '
          '${grammar.wrap(table)} (${index.columns.map(grammar.wrap).join(', ')})',
        );
      }
      if (check) {
        final after = await _violations(table, children);
        final added = [
          for (final MapEntry(:key, :value) in after.entries)
            if (value > (before[key] ?? 0))
              '$key: ${value - (before[key] ?? 0)}',
        ];
        if (added.isNotEmpty) {
          throw StateError(
            'Rebuilding [$table] would break foreign keys '
            '(PRAGMA foreign_key_check): ${added.join(', ')} new '
            'violation(s). Nothing was changed.',
          );
        }
      }
      await _executor.execute('RELEASE SAVEPOINT daravel_rebuild');
    } catch (_) {
      await CancellationToken.uncancellable(() async {
        await _executor.execute('ROLLBACK TO SAVEPOINT daravel_rebuild');
        await _executor.execute('RELEASE SAVEPOINT daravel_rebuild');
      });
      rethrow;
    }
  }

  static void _replace(List<String> list, String from, String to) {
    for (var i = 0; i < list.length; i++) {
      if (list[i] == from) {
        list[i] = to;
      }
    }
  }

  _ExistingColumn _fromDefinition(ColumnDefinition column) {
    grammar.checkGenerated(column);
    return _ExistingColumn(
      name: column.name,
      type:
          grammar.typeFor(column) +
          (column.type == .enumeration
              ? ' CHECK (${grammar.wrap(column.name)} IN (${column.allowed.map(grammar.literal).join(', ')}))'
              : ''),
      notNull: !column.isNullable && !column.isAutoIncrement,
      defaultSql: column.hasDefault
          ? grammar.defaultClause(column).replaceFirst(' DEFAULT ', '')
          : null,
      primaryKey: column.isPrimary || column.isAutoIncrement,
      autoIncrement: column.isAutoIncrement,
      generated: column.generation,
    );
  }

  String _compileExisting(_ExistingColumn column) {
    final buffer = StringBuffer()
      ..write(grammar.wrap(column.name))
      ..write(' ')
      ..write(column.type);
    if (column.generated case final generated?) {
      // A generated column has no default and is not a primary key.
      if (column.notNull) {
        buffer.write(' NOT NULL');
      }
      buffer.write(
        ' GENERATED ALWAYS AS (${generated.expression}) '
        '${generated.type == ColumnGenerationType.stored ? 'STORED' : 'VIRTUAL'}',
      );
      return buffer.toString();
    }
    if (column.primaryKey) {
      buffer.write(' PRIMARY KEY');
      if (column.autoIncrement) {
        buffer.write(' AUTOINCREMENT');
      }
    }
    if (column.notNull) {
      buffer.write(' NOT NULL');
    }
    if (column.defaultSql case final defaultSql?) {
      // PRAGMA table_info reports an expression default without the
      // parentheses SQLite needs around it (#540).
      buffer.write(' DEFAULT ${grammar.defaultExpression(defaultSql)}');
    }
    return buffer.toString();
  }

  /// The columns of [table], generated ones included (`table_xinfo`, as
  /// `Schema.getColumns` reads them) with their expression from the
  /// `CREATE TABLE` SQL, so the rebuilt table defines them again. One whose
  /// expression cannot be read throws a [StateError] before anything is
  /// written: the rebuilt table would lose it. One the blueprint is
  /// [dropping] is left out instead.
  Future<List<_ExistingColumn>> _columns(
    String table, {
    List<String> dropping = const [],
  }) async {
    final rows = await sqliteTableColumns(_executor, grammar.wrap(table));
    if (rows.isEmpty) {
      throw StateError('Table [$table] does not exist.');
    }
    final sqlRows = await _executor.select(
      "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?",
      [table],
    );
    final createSql = sqlRows.isEmpty ? '' : '${sqlRows.first['sql']}';
    final autoIncrement = createSql.toUpperCase().contains('AUTOINCREMENT');
    final expressions = sqliteGenerationExpressions(createSql);
    final columns = <_ExistingColumn>[];
    for (final row in rows) {
      final name = row['name'] as String;
      final hidden = row['hidden'];
      ColumnGeneration? generated;
      if (hidden == 2 || hidden == 3) {
        final expression = expressions[name];
        if (expression == null) {
          if (dropping.contains(name)) {
            continue;
          }
          throw StateError(
            'Column [$name] of [$table] is generated, but its expression '
            'could not be read from the CREATE TABLE statement: rebuilding '
            'the table would drop it.',
          );
        }
        generated = ColumnGeneration(
          type: hidden == 3
              ? ColumnGenerationType.stored
              : ColumnGenerationType.virtual,
          expression: expression,
        );
      } else if (hidden == 1) {
        continue;
      }
      columns.add(
        _ExistingColumn(
          name: name,
          type: row['type'] as String,
          notNull: row['notnull'] == 1,
          defaultSql: row['dflt_value'] as String?,
          primaryKey: row['pk'] != 0,
          autoIncrement: row['pk'] != 0 && autoIncrement,
          generated: generated,
        ),
      );
    }
    return columns;
  }

  Future<List<_ExistingIndex>> _indexes(String table) async {
    final rows = await _executor.select(
      'PRAGMA index_list(${grammar.wrap(table)})',
    );
    final result = <_ExistingIndex>[];
    for (final row in rows) {
      final name = row['name'] as String;
      final origin = '${row['origin']}';
      if (origin == 'pk') {
        continue;
      }
      final columns = await _executor.select(
        'PRAGMA index_info(${grammar.wrap(name)})',
      );
      result.add(
        _ExistingIndex(
          name: name,
          unique: row['unique'] == 1,
          columns: [for (final c in columns) c['name'] as String],
          auto: origin == 'u' || name.startsWith('sqlite_autoindex'),
        ),
      );
    }
    return result;
  }

  Future<List<_ExistingForeignKey>> _foreignKeys(String table) async {
    final rows = await _executor.select(
      'PRAGMA foreign_key_list(${grammar.wrap(table)})',
    );
    final grouped = <Object?, _ExistingForeignKey>{};
    for (final row in rows) {
      final key = grouped.putIfAbsent(
        row['id'],
        () => _ExistingForeignKey(
          table: row['table'] as String,
          from: [],
          to: [],
          onDelete: '${row['on_delete']}',
          onUpdate: '${row['on_update']}',
        ),
      );
      key.from.add(row['from'] as String);
      key.to.add(row['to'] as String);
    }
    return grouped.values.toList();
  }
}
