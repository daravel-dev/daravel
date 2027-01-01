import 'dart:io';

import 'package:meta/meta.dart';

import '../../foundation/cancellation.dart';
import '../query_executor.dart';
import '../run_at_once.dart';
import 'blueprint.dart';
import 'migration.dart';
import 'postgres_value_checks.dart';
import 'schema_grammars.dart';
import 'sqlite_ddl.dart';
import 'sqlite_generated.dart';
import 'sqlite_schema.dart';

// No member of SchemaGrammar: a class that implements it would lack it.
extension on SchemaGrammar {
  /// Quotes [name], which the database itself gave for a table or a key,
  /// whatever characters it has: another tool may have made it.
  String wrapExisting(String name) =>
      '$quoteOpen${name.replaceAll(quoteClose, quoteClose * 2)}$quoteClose';
}

/// Executes schema operations against a [QueryExecutor] (`Schema::create`,
/// `Schema::table`, `Schema::dropIfExists`, `Schema::hasTable`...).
final class SchemaBuilder {
  /// A schema builder on a connection, with the grammar of its dialect.
  SchemaBuilder(this._executor, {SchemaGrammar? grammar})
    : grammar = grammar ?? SchemaGrammar.forDialect(_executor.dialect);

  final QueryExecutor _executor;

  /// The grammar writing the DDL.
  final SchemaGrammar grammar;
  SqliteVersion? _sqliteVersion;
  SchemaGrammar? _mariaDb;

  /// Whether this works on [connection] of [manager] (a `DatabaseManager`).
  @internal
  bool isOn(Object manager, String connection) => switch (_executor) {
    final QueryExceptionExecutor executor =>
      identical(executor.manager, manager) &&
          executor.connectionName == connection,
    _ => false,
  };

  /// How many times a schema builder of this isolate created, altered,
  /// renamed or dropped a table: what the column types read for route
  /// model binding are checked against.
  static int get changes => _changes;
  static int _changes = 0;

  /// Runs [change], then counts it, whether it worked or not.
  static Future<T> _changing<T>(Future<T> Function() change) async {
    try {
      return await change();
    } finally {
      _changes++;
    }
  }

  /// Creates [table] using the columns defined by [define].
  Future<void> create(
    String table,
    void Function(Blueprint table) define,
  ) async {
    final blueprint = Blueprint(table);
    refuseFuture(define(blueprint) as Object?);
    if (blueprint.columns.isEmpty) {
      throw ArgumentError('Table [$table] must define at least one column.');
    }
    await _changing(() async {
      final g = await _grammarFor(blueprint);
      for (final statement in g.compileCreate(blueprint)) {
        await _executor.execute(statement);
      }
    });
  }

  /// Creates [table] unless it exists.
  Future<void> createIfNotExists(
    String table,
    void Function(Blueprint table) define,
  ) async {
    if (!await hasTable(table)) {
      await create(table, define);
    }
  }

  /// Alters [table] with the commands recorded by [define]. On SQLite,
  /// changes that `ALTER TABLE` cannot express rebuild the table.
  Future<void> table(
    String table,
    void Function(Blueprint table) define,
  ) async {
    final blueprint = Blueprint(table, alter: true);
    refuseFuture(define(blueprint) as Object?);
    await _changing(() async {
      final g = await _grammarFor(blueprint);
      if (g is SqliteSchemaGrammar) {
        final version = await _sqlite();
        if (g.requiresRebuild(blueprint, version)) {
          final rebuilder = SqliteTableRebuilder(_executor, grammar: g);
          await rebuilder.rebuild(blueprint);
          rebuilder.notices.forEach(stderr.writeln);
          return;
        }
      }
      final valueChecks =
          g is PostgresSchemaGrammar &&
              (blueprint.changedColumns.isNotEmpty ||
                  blueprint.renameColumns.isNotEmpty)
          ? PostgresValueChecks(_executor, g)
          : null;
      final checks = await valueChecks?.plan(blueprint);
      final indexes = [
        for (final index in _changedIndexes(blueprint))
          if (!index.vector || !g.skipsVectorIndex)
            (index, g.compileIndex(blueprint.table, index)),
      ];
      final alter = g.compileAlter(blueprint);
      if (g.dialect == .postgres && blueprint.dropIndexes.isNotEmpty) {
        // Laravel's unique() is a constraint there, and its index goes only
        // with it.
        final constraints = await _uniqueConstraints(g, blueprint.table);
        for (final (i, name) in blueprint.dropIndexes.indexed) {
          // PostgreSQL cuts a longer name to 63 bytes, here as in the table; a
          // name has only ASCII.
          final kept = name.length > 63 ? name.substring(0, 63) : name;
          if (constraints.contains(kept)) {
            alter[blueprint.dropForeignKeys.length + i] =
                'ALTER TABLE ${g.wrap(blueprint.table)} '
                'DROP CONSTRAINT ${g.wrap(name)}';
          }
        }
      }
      // [SchemaGrammar.compileAlter] drops, renames, then does the rest.
      final renamed =
          blueprint.dropForeignKeys.length +
          blueprint.dropIndexes.length +
          blueprint.dropColumns.length +
          blueprint.renameColumns.length;
      // Last, for a key made here may be what they refer to.
      final foreignKeys = {
        for (final key in blueprint.foreignKeys)
          'ALTER TABLE ${g.wrap(blueprint.table)} '
              'ADD ${g.compileForeignClause(blueprint.table, key)}',
      };
      for (final statement in [
        ...alter.take(renamed),
        ...?valueChecks?.renames,
        ...alter.skip(renamed).where((s) => !foreignKeys.contains(s)),
        ...?checks,
      ]) {
        await _executor.execute(statement);
      }
      // Asked now that indexes and columns have been dropped and renamed.
      for (final (index, statement) in indexes) {
        if (!await _hasIndex(g, blueprint.table, index)) {
          await _executor.execute(statement);
        }
      }
      if (g.dialect == .postgres) {
        // The other databases take the key in the definition of the column.
        for (final column in blueprint.changedColumns) {
          if (column.isPrimary && !await _isKey(blueprint.table, column.name)) {
            await _executor.execute(
              'ALTER TABLE ${g.wrap(blueprint.table)} '
              'ADD PRIMARY KEY (${g.wrap(column.name)})',
            );
          }
        }
      }
      for (final statement in foreignKeys) {
        await _executor.execute(statement);
      }
      // Beside the lines of `migrate`, not in a log nobody has open.
      valueChecks?.notices.forEach(stderr.writeln);
    });
  }

  /// What `unique()` and `index()` of a changed column ask for, as Laravel's
  /// `Blueprint::addFluentIndexes`.
  static List<IndexDefinition> _changedIndexes(Blueprint blueprint) => [
    for (final column in blueprint.changedColumns) ...[
      if (column.isUnique) IndexDefinition([column.name], unique: true),
      if (column.hasIndex)
        IndexDefinition(
          [column.name],
          unique: false,
          vector: column.type == .vector,
        ),
    ],
  ];

  /// Whether [table] has an index on just the column of [index], a unique one
  /// if it is, of whatever name. Laravel does not ask, and a second `change()`
  /// of a unique column fails there.
  Future<bool> _hasIndex(
    SchemaGrammar g,
    String table,
    IndexDefinition index,
  ) async {
    final column = index.columns.single;
    final rows = g.dialect == .postgres
        ? await _executor.select(
            'SELECT 1 AS found FROM pg_index i JOIN pg_attribute a '
            r'ON a.attrelid = i.indrelid AND a.attname = $2::text '
            r'WHERE i.indrelid = to_regclass($1::text) '
            'AND i.indnkeyatts = 1 AND i.indkey[0] = a.attnum '
            'AND i.indpred IS NULL AND i.indisvalid'
            '${index.unique ? ' AND i.indisunique' : ''} LIMIT 1',
            [g.wrap(table), column],
          )
        : await _executor.select(
            'SELECT index_name AS name FROM information_schema.statistics '
            'WHERE table_schema = DATABASE() AND table_name = ? '
            'GROUP BY index_name '
            'HAVING COUNT(*) = 1 AND MAX(column_name) = ? '
            'AND MAX(sub_part) IS NULL'
            '${index.unique ? ' AND MAX(non_unique) = 0' : ''} LIMIT 1',
            [...g.tableBindings(table), column],
          );
    return rows.isNotEmpty;
  }

  /// The names of the unique constraints of [table] on PostgreSQL.
  Future<Set<Object?>> _uniqueConstraints(SchemaGrammar g, String table) async {
    final rows = await _executor.select(
      'SELECT conname::text AS name FROM pg_constraint '
      r"WHERE conrelid = to_regclass($1::text) AND contype = 'u'",
      [g.wrap(table)],
    );
    return {for (final row in rows) row['name']};
  }

  /// Whether [column] alone is the primary key of [table].
  Future<bool> _isKey(String table, String column) async {
    final key = (await getColumns(table)).where((c) => c.primary);
    return key.length == 1 && key.single.name == column;
  }

  /// Drops [table]; fails when it does not exist. One that a foreign key of
  /// another table refers to is refused on PostgreSQL, MySQL and MariaDB, and
  /// on PostgreSQL one that a view reads, as in Laravel.
  Future<void> drop(String table) =>
      _changing(() => _executor.execute(grammar.compileDrop(table)));

  /// Creates the `pgvector` extension (`Schema::ensureVectorExtensionExists`).
  Future<void> ensureVectorExtensionExists({String? schema}) =>
      ensureExtensionExists('vector', schema: schema);

  /// Creates a PostgreSQL extension unless it exists.
  Future<void> ensureExtensionExists(String name, {String? schema}) {
    if (grammar.dialect != .postgres) {
      throw UnsupportedError('Extensions are only supported by PostgreSQL.');
    }
    final into = schema == null ? '' : ' SCHEMA ${grammar.wrap(schema)}';
    return _executor.execute(
      'CREATE EXTENSION IF NOT EXISTS ${grammar.wrap(name)}$into',
    );
  }

  /// Drops [table] when it exists; what is refused: as [drop].
  Future<void> dropIfExists(String table) =>
      _changing(() => _executor.execute(grammar.compileDropIfExists(table)));

  /// The rollback of a migration that keeps a table it finds, for that table
  /// may be Laravel's: drops [table] only when it has no rows. One with rows
  /// stays, and a line on stderr says so, with the statement that drops it.
  /// So does one that another migration than [by], this one, is recorded to have
  /// made (one of its name too where the record is not [isOwn]), or may have
  /// (`..._create_<table>_table`, or of [madeWith] for a table that
  /// some releases of Laravel make in the migration of another): Laravel would
  /// not make it again. Rows that [signIn] whoever has the id they hold are
  /// told as such: a table of users that is made anew begins at 1 again.
  ///
  /// PostgreSQL locks the table before it looks, so a row that comes meanwhile
  /// is seen, but not at REPEATABLE READ or above, where the transaction of the
  /// migration goes on seeing the table as it was when it began. Rows that row
  /// level security hides are an error. A transaction of SQLite keeps other
  /// writers out. On MySQL and MariaDB, whose DDL ends a transaction, a row that
  /// comes between the look and the drop goes with the table.
  @internal
  Future<void> dropUnlessFilled(
    String table, {
    required String by,
    bool isOwn = true,
    String? madeWith,
    bool signIn = false,
  }) async {
    if (!await hasTable(table)) {
      return;
    }
    final name = grammar.wrap(table);
    Future<bool> hasRows() async =>
        (await _executor.select('SELECT 1 FROM $name LIMIT 1')).isNotEmpty;
    const signsIn =
        'Its rows sign in whoever has the id they hold: drop it too if the '
        'table of the users is made anew. ';
    if (await _otherMaker({table, ?madeWith}, by, isOwn: isOwn)
        case final other?) {
      stderr.writeln(
        'The rollback left the table [$table], because the migration [$other] '
        'is recorded, which may have made it. '
        '${signIn && await hasRows() ? signsIn : ''}'
        'To drop it, run: ${grammar.compileDrop(table)}',
      );
      return;
    }
    final bool filled;
    if (grammar.dialect == .postgres) {
      // One statement, so it holds the lock outside a transaction too.
      await _changing(
        () => _executor.execute(
          'DO \$daravel\$ BEGIN '
          'SET LOCAL row_security = off; '
          'LOCK TABLE $name IN ACCESS EXCLUSIVE MODE; '
          'IF NOT EXISTS (SELECT 1 FROM $name) THEN '
          '${grammar.compileDrop(table)}; END IF; '
          'END \$daravel\$',
        ),
      );
      filled = await hasTable(table);
    } else {
      filled = await hasRows();
      if (!filled) {
        await drop(table);
      }
    }
    if (filled) {
      stderr.writeln(
        'The rollback left the table [$table], because it has rows. '
        '${signIn ? signsIn : ''}'
        'To drop it with them, run: ${grammar.compileDrop(table)}',
      );
    }
  }

  /// What [table], when it is there, lacks of the columns of [define], with the
  /// statements that add them; none when it has them all. A column that takes
  /// no NULL and has no default is added as one that does, for the rows that
  /// are there.
  @internal
  Future<List<String>> lacking(
    String table,
    void Function(Blueprint table) define,
  ) async {
    final found = {
      for (final column in await getColumns(table)) column.name.toLowerCase(),
    };
    if (found.isEmpty) {
      return const [];
    }
    final made = Blueprint(table);
    define(made);
    final add = Blueprint(table, alter: true);
    for (final column in made.columns) {
      if (!found.contains(column.name.toLowerCase())) {
        add.columns.add(column.hasDefault ? column : column.nullable());
      }
    }
    if (add.columns.isEmpty) {
      return const [];
    }
    return [
      'The table [$table] was made without '
          '${add.columns.map((column) => '[${column.name}]').join(', ')}, '
          'which this application reads and writes. To add what is missing, run: '
          '${(await _grammarFor(add)).compileAlter(add).join('; ')}',
    ];
  }

  /// The recorded migration, not [by], whose name says that it makes one of
  /// [tables]. Where the record is not [isOwn], [by] is another one too: the
  /// same migration of another application. A table of that name on a connection
  /// of its own may be that of another tool.
  Future<String?> _otherMaker(
    Set<String> tables,
    String by, {
    required bool isOwn,
  }) async {
    if (!await hasColumn(Migrator.table, 'migration')) {
      return null;
    }
    final rows = await _executor.select(
      'SELECT ${grammar.wrap('migration')} FROM ${grammar.wrap(Migrator.table)}',
    );
    for (final row in rows) {
      final name = '${row['migration']}';
      if (name == by
          ? !isOwn
          : tables.any((table) => name.endsWith('_create_${table}_table'))) {
        return name;
      }
    }
    return null;
  }

  /// Renames the table [from] to [to].
  Future<void> rename(String from, String to) => _changing(() async {
    final checks = grammar.dialect == .postgres
        ? await PostgresValueChecks(_executor, grammar).planRename(from, to)
        : const <String>[];
    for (final statement in [grammar.compileRename(from, to), ...checks]) {
      await _executor.execute(statement);
    }
  });

  /// Whether the table [table] exists.
  Future<bool> hasTable(String table) async {
    final rows = await _executor.select(
      grammar.compileTableExists(),
      grammar.tableBindings(table),
    );
    return rows.isNotEmpty;
  }

  /// Whether the view [view] exists (`schema.view` on PostgreSQL, like
  /// [hasTable]).
  Future<bool> hasView(String view) async {
    final rows = await _executor.select(
      grammar.compileViewExists(),
      grammar.tableBindings(view),
    );
    return rows.isNotEmpty;
  }

  /// Whether [table] has the column [column].
  Future<bool> hasColumn(String table, String column) async =>
      (await getColumns(table)).any((c) => c.name == column);

  /// Whether [table] has every one of [columns].
  Future<bool> hasColumns(String table, List<String> columns) async {
    final existing = (await getColumns(table)).map((c) => c.name).toSet();
    return columns.every(existing.contains);
  }

  /// Column metadata for [table] (empty when the table does not exist).
  ///
  /// Generated columns are listed on every database, with
  /// [ColumnInfo.generation] (virtual or stored, and the expression) as in
  /// Laravel's `Schema::getColumns()`. On SQLite that takes `table_xinfo`
  /// (Laravel reads `pragma_table_xinfo` too): `table_info` leaves them
  /// out. The hidden columns of a virtual table (`hidden` 1) stay out, as
  /// `table_info` left them out; Laravel lists them. A SQLite library
  /// older than 3.26 has no `table_xinfo` and answers it with no rows: then
  /// `table_info` is read, and there is no generated column to miss, since
  /// SQLite has them from 3.31.
  Future<List<ColumnInfo>> getColumns(String table) async {
    final g = grammar;
    final rows = g is SqliteSchemaGrammar
        ? [
            for (final row in await sqliteTableColumns(
              _executor,
              g.wrapExisting(table),
            ))
              if (row['hidden'] != 1) row,
          ]
        : await _executor.select(g.compileColumns(), g.tableBindings(table));
    if (g is SqliteSchemaGrammar && rows.isNotEmpty) {
      final sql = await _executor.select(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?",
        <Object?>[table],
      );
      final createSql = sql.isEmpty ? '' : '${sql.first['sql']}';
      // SQLite takes the bare word for nothing else, no name either.
      final auto = sqliteTokens(createSql)
          .any((token) => token.isWord('AUTOINCREMENT'));
      final expressions = rows.any((r) => r['hidden'] == 2 || r['hidden'] == 3)
          ? sqliteGenerationExpressions(createSql)
          : const <String, String>{};
      return [
        for (final row in rows)
          g.columnInfo({
            ...row,
            'autoincrement': auto && row['pk'] != 0,
            'expression': expressions[row['name']],
          }),
      ];
    }
    if (g is PostgresSchemaGrammar &&
        rows.any((r) => r['generated'] == 'ALWAYS')) {
      // Virtual or stored is only in pg_attribute.attgenerated, which a
      // server before PostgreSQL 12 does not have: it is read only for a
      // table with generated columns, which such a server cannot have.
      final kinds = {
        for (final row in await _executor.select(
          g.compileGeneratedColumns(),
          g.tableBindings(table),
        ))
          row['name']: row['kind'],
      };
      return [
        for (final row in rows)
          g.columnInfo({...row, 'kind': kinds[row['name']]}),
      ];
    }
    return [for (final row in rows) g.columnInfo(row)];
  }

  /// The foreign keys of [table], as Laravel's `Schema::getForeignKeys`
  /// (empty when it has none or does not exist).
  Future<List<ForeignKeyInfo>> getForeignKeys(String table) async {
    final g = grammar;
    final rows = await _executor.select(
      g.compileForeignKeys(),
      g.foreignKeyBindings(table),
    );
    return [for (final row in rows) g.foreignKeyInfo(row)];
  }

  /// Names of the user tables.
  Future<List<String>> getTables() async {
    final rows = await _executor.select(grammar.compileListTables());
    return [for (final row in rows) row['name'] as String];
  }

  /// Drops every user table (used by `migrate:fresh`), whatever foreign
  /// keys join them.
  ///
  /// SQLite turns foreign keys off around the drops. PostgreSQL drops all in
  /// one statement with `CASCADE`, so all or none, but for the
  /// `spatial_ref_sys` of PostGIS, which cannot be dropped without it, as
  /// Laravel does. MySQL and MariaDB first drop every foreign key of the
  /// database, then the tables in one `DROP TABLE`. Laravel sets
  /// `FOREIGN_KEY_CHECKS = 0` instead, which holds for one session only: on
  /// a pool the drops can run on another connection, and the connection
  /// that took the setting would go back to the pool with its checks off.
  Future<void> dropAllTables() => _changing(_dropAllTables);

  Future<void> _dropAllTables() async {
    final tables = await getTables();
    if (grammar.dialect.isMySqlFamily) {
      final keys = await _executor.select(
        'SELECT table_name AS tbl, constraint_name AS name '
        'FROM information_schema.table_constraints '
        "WHERE table_schema = DATABASE() AND constraint_type = 'FOREIGN KEY'",
      );
      for (final key in keys) {
        await _executor.execute(
          'ALTER TABLE ${grammar.wrapExisting('${key['tbl']}')} '
          'DROP FOREIGN KEY ${grammar.wrapExisting('${key['name']}')}',
        );
      }
      if (tables.isNotEmpty) {
        await _executor.execute(
          'DROP TABLE IF EXISTS '
          '${tables.map(grammar.wrapExisting).join(', ')}',
        );
      }
      return;
    }
    if (grammar.dialect == .postgres) {
      tables.remove('spatial_ref_sys');
      if (tables.isNotEmpty) {
        await _executor.execute(
          'DROP TABLE IF EXISTS '
          '${tables.map(grammar.wrapExisting).join(', ')} CASCADE',
        );
      }
      return;
    }
    if (grammar is SqliteSchemaGrammar) {
      await _executor.execute('PRAGMA foreign_keys = OFF');
    }
    try {
      for (final table in tables) {
        await _executor.execute(
          'DROP TABLE IF EXISTS ${grammar.wrapExisting(table)}',
        );
      }
    } finally {
      if (grammar is SqliteSchemaGrammar) {
        // Or the connection goes on without them.
        await CancellationToken.uncancellable(
          () => _executor.execute('PRAGMA foreign_keys = ON'),
        );
      }
    }
  }

  /// [grammar], or on MariaDB from 10.7 the one that writes its `UUID` type
  /// for a [blueprint] with such a column (Laravel's
  /// `MariaDbGrammar::typeUuid`). The server is asked for its version once,
  /// and only for that.
  Future<SchemaGrammar> _grammarFor(Blueprint blueprint) async {
    final g = grammar;
    if (g is! MySqlSchemaGrammar ||
        g.dialect != .mariadb ||
        g.nativeUuid ||
        !blueprint.columns.any((column) => column.type == .uuid)) {
      return g;
    }
    return _mariaDb ??= await _mariaDbGrammar(g);
  }

  Future<SchemaGrammar> _mariaDbGrammar(MySqlSchemaGrammar g) async {
    final rows = await _executor.select('SELECT VERSION() AS v');
    // MariaDB once announced itself as `5.5.5-10.x` to old clients.
    final version = RegExp(r'^(?:5\.5\.5-)?(\d+)\.(\d+)')
        .firstMatch('${rows.first['v']}');
    if (version == null) {
      return g;
    }
    final (major, minor) = (int.parse(version[1]!), int.parse(version[2]!));
    return major > 10 || major == 10 && minor >= 7
        ? MySqlSchemaGrammar(g.dialect, true)
        : g;
  }

  Future<SqliteVersion> _sqlite() async {
    final cached = _sqliteVersion;
    if (cached != null) {
      return cached;
    }
    final rows = await _executor.select('SELECT sqlite_version() AS v');
    return _sqliteVersion = SqliteVersion.parse('${rows.first['v']}');
  }
}
