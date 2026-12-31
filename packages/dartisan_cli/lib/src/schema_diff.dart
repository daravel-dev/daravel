import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart' show MySQLServerException;
import 'package:meta/meta.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' show Database, OpenMode, sqlite3;

import '../dartisan_cli.dart';
import 'schema_keys.dart';

/// What differs between the schema the migrations build and a database.
enum SchemaDifferenceKind {
  /// A table the migrations create is not in the database.
  missingTable('table missing'),

  /// A table of the database no migration creates.
  extraTable('table not in migrations'),

  /// A column the migrations create is not in the database.
  missingColumn('column missing'),

  /// A column of the database no migration creates.
  extraColumn('column not in migrations'),

  /// The column type differs.
  type('type'),

  /// One accepts `NULL` and the other does not.
  nullable('nullable'),

  /// The default differs, in value or in being an expression.
  defaultValue('default'),

  /// The generation (virtual or stored, and the expression) differs.
  generation('generated'),

  /// One auto-increments and the other does not.
  autoIncrement('auto increment'),

  /// The server sets one when an update changes its row (`ON UPDATE
  /// CURRENT_TIMESTAMP`, MySQL and MariaDB) and the other not, or with
  /// another precision.
  onUpdate('on update'),

  /// A key, an index or a check that the migrations create is not in the
  /// database, or is another one there.
  missingKey('key missing'),

  /// A key, an index or a check of the database that no migration creates.
  extraKey('key not in migrations');

  const SchemaDifferenceKind(this.label);

  /// How `schema:diff` names it.
  final String label;
}

/// One difference between the schema the migrations build ([expected]) and
/// a database ([actual]), as `schema:diff` lists it.
final class SchemaDifference {
  /// A difference of [kind] in [table], at [column] unless it is the
  /// whole table's.
  const SchemaDifference(
    this.table,
    this.column,
    this.kind, {
    this.expected = '',
    this.actual = '',
  });

  /// The table.
  final String table;

  /// The column, or null for a table, a key, an index or a check.
  final String? column;

  /// What differs.
  final SchemaDifferenceKind kind;

  /// What the migrations build, as text (empty when they build nothing).
  final String expected;

  /// What the database has, as text (empty when it has nothing).
  final String actual;

  @override
  bool operator ==(Object other) =>
      other is SchemaDifference &&
      other.table == table &&
      other.column == column &&
      other.kind == kind &&
      other.expected == expected &&
      other.actual == actual;

  @override
  int get hashCode => Object.hash(table, column, kind, expected, actual);

  @override
  String toString() =>
      'SchemaDifference($table${column == null ? '' : '.$column'} '
      '${kind.label}: $expected -> $actual)';
}

/// The columns of each table of [db], by table name: every table but the
/// `migrations` ledger (and SQLite's own, which `Schema.getTables` leaves
/// out), or only [tables]. A string default is in quotes, on MySQL too,
/// which reports it without them.
Future<Map<String, List<ColumnInfo>>> readSchema(
  DatabaseManager db, {
  Set<String>? tables,
}) async {
  final executor = await db.executor();
  final schema = SchemaBuilder(executor);
  final names = [
    for (final table in await schema.getTables())
      if (table != Migrator.table && (tables == null || tables.contains(table)))
        table,
  ]..sort();
  final columns = {
    for (final table in names) table: await schema.getColumns(table),
  };
  ColumnInfo changed(ColumnInfo column, {String? type, String? defaultValue}) =>
      ColumnInfo(
        name: column.name,
        type: type ?? column.type,
        nullable: column.nullable,
        defaultValue: defaultValue ?? column.defaultValue,
        defaultIsExpression: column.defaultIsExpression,
        autoIncrement: column.autoIncrement,
        primary: column.primary,
        generation: column.generation,
        onUpdate: column.onUpdate,
      );
  if (await _server(schema.grammar.dialect, executor) == 'mysql') {
    // `null`, `0` and `(x)` are strings there when the column has them.
    for (final MapEntry(key: table, value: seen) in columns.entries) {
      columns[table] = [
        for (final column in seen)
          if (column.defaultValue case final value?
              when !column.defaultIsExpression &&
                  _mySqlString.hasMatch(column.type))
            changed(column, defaultValue: "'${value.replaceAll("'", "''")}'")
          else
            column,
      ];
    }
  }
  if (schema.grammar.dialect == SqlDialect.postgres) {
    // information_schema.columns lists only the columns the role was
    // granted: a column it cannot see would never differ. pg_attribute
    // lists them all to every role, and with the whole type, as Laravel's
    // `PostgresGrammar::compileColumns` reads it: `data_type` has no length
    // (`character varying`), and only `ARRAY` for any array.
    for (final MapEntry(key: table, value: seen) in columns.entries) {
      // By its name in the schema information_schema read, any name.
      final rows = await db.select(
        'SELECT a.attname AS name, '
        // Without the quotes that quote_all_identifiers gives a type.
        "replace(format_type(a.atttypid, a.atttypmod), '\"', '') AS type "
        'FROM pg_attribute a '
        'JOIN pg_class c ON c.oid = a.attrelid '
        'JOIN pg_namespace n ON n.oid = c.relnamespace '
        'WHERE n.nspname = current_schema() AND c.relname = ? '
        'AND a.attnum > 0 AND NOT a.attisdropped',
        [table],
      );
      if (rows.length != seen.length) {
        throw StateError(
          'the role sees ${seen.length} of the ${rows.length} columns of '
          '$table: grant it SELECT on the whole table to compare it',
        );
      }
      final types = {for (final row in rows) row['name']: '${row['type']}'};
      columns[table] = [
        for (final column in seen) changed(column, type: types[column.name]),
      ];
    }
  }
  return columns;
}

/// The types of MySQL whose literal default is written in quotes.
final RegExp _mySqlString = RegExp(r'^(?:char|varchar|enum|set|date|time)');

/// What differs between [expected] (the tables the migrations build) and
/// [actual] (a database's), table by table and column by column.
///
/// Tables and columns come in [expected]'s order, each table's missing
/// columns where the migrations have them and its extra columns after;
/// the tables only [actual] has come last.
///
/// With [ignoreTypeCase] (SQLite, whose types are the text of the `CREATE
/// TABLE`: `varchar` from Laravel, `VARCHAR` from Daravel) types that
/// differ only in case are the same, and so are those that differ in a
/// length (`varchar` from Laravel, `VARCHAR(255)` from Daravel), which
/// SQLite reads over; only `tinyint(1)`, a boolean to `model:sync`, is not
/// `tinyint`. That a primary key of `INTEGER(8)` is not the rowid is told by
/// the keys. A default, the text of the `CREATE TABLE` too, is compared as
/// the value the column takes from it:
/// `draft` is `'draft'`, `0x10` is 16, and in an integer column Laravel's
/// `'0'` is 0. With [exactLiteralDefaults] (MySQL
/// and MariaDB, which write a literal default back as the server stores
/// it) a default that is no expression is
/// compared as it is: `'true'` and `'TRUE'` are two strings there.
List<SchemaDifference> diffSchemas(
  Map<String, List<ColumnInfo>> expected,
  Map<String, List<ColumnInfo>> actual, {
  bool ignoreTypeCase = false,
  bool exactLiteralDefaults = false,
}) {
  final differences = <SchemaDifference>[];
  for (final MapEntry(key: table, value: columns) in expected.entries) {
    final live = actual[table];
    if (live == null) {
      differences.add(
        SchemaDifference(table, null, SchemaDifferenceKind.missingTable),
      );
      continue;
    }
    final byName = {for (final column in live) column.name: column};
    for (final column in columns) {
      final other = byName[column.name];
      if (other == null) {
        differences.add(
          SchemaDifference(
            table,
            column.name,
            SchemaDifferenceKind.missingColumn,
            expected: column.type,
          ),
        );
        continue;
      }
      for (final (kind, describe, compare) in _compared) {
        final (want, have) = (describe(column), describe(other));
        final same = kind == SchemaDifferenceKind.type && ignoreTypeCase
            ? _sqliteType(column) == _sqliteType(other)
            : kind == SchemaDifferenceKind.defaultValue && ignoreTypeCase
            ? _sqliteDefault(column) == _sqliteDefault(other)
            : kind == SchemaDifferenceKind.defaultValue &&
                  exactLiteralDefaults &&
                  !column.defaultIsExpression &&
                  !other.defaultIsExpression
            ? column.defaultValue == other.defaultValue
            : compare == null
            ? want == have
            : compare(column) == compare(other);
        if (!same) {
          differences.add(
            SchemaDifference(
              table,
              column.name,
              kind,
              expected: want,
              actual: have,
            ),
          );
        }
      }
    }
    final names = {for (final column in columns) column.name};
    for (final column in live) {
      if (!names.contains(column.name)) {
        differences.add(
          SchemaDifference(
            table,
            column.name,
            SchemaDifferenceKind.extraColumn,
            actual: column.type,
          ),
        );
      }
    }
  }
  for (final table in actual.keys) {
    if (!expected.containsKey(table)) {
      differences.add(
        SchemaDifference(table, null, SchemaDifferenceKind.extraTable),
      );
    }
  }
  return differences;
}

/// What [diffSchemas] compares of a column found on both sides: how it
/// is shown, and, when the text shown is not what is compared, what is.
final List<
  (
    SchemaDifferenceKind,
    String Function(ColumnInfo),
    Object? Function(ColumnInfo)?,
  )
>
_compared = [
  (SchemaDifferenceKind.type, (c) => c.type, null),
  (SchemaDifferenceKind.nullable, (c) => c.nullable ? 'yes' : 'no', null),
  (
    SchemaDifferenceKind.defaultValue,
    (c) => switch (c.defaultValue) {
      null => 'none',
      final value when c.defaultIsExpression => '$value (expression)',
      final value when _plainLiteral.hasMatch(value) => value,
      // A bare word of SQLite, which is a string there, is not taken for
      // one of the above.
      final value => "'${value.replaceAll("'", "''")}'",
    },
    // The value and its kind, not their text: no default is not the
    // literal `none`.
    _postgresDefault,
  ),
  (
    SchemaDifferenceKind.generation,
    (c) => switch (c.generation) {
      null => 'none',
      final g => '${g.type.name} ${g.expression ?? ''}'.trimRight(),
    },
    null,
  ),
  (
    SchemaDifferenceKind.autoIncrement,
    (c) => c.autoIncrement ? 'yes' : 'no',
    null,
  ),
  (SchemaDifferenceKind.onUpdate, (c) => c.onUpdate ?? 'none', null),
];

/// A literal default that says itself what it is: in quotes, a number, a
/// bit string, `NULL`, `TRUE` or `FALSE`, with PostgreSQL's cast or not.
final RegExp _plainLiteral = RegExp(
  r"""^(?:['"(]|[xXbB]'|[+-]?\.?\d|(?:null|true|false)(?:::|$))""",
  caseSensitive: false,
);

/// The type of [column] as SQLite takes it: in any case, a length without a
/// meaning but for `tinyint(1)`.
String _sqliteType(ColumnInfo column) {
  final lower = column.type.toLowerCase();
  return RegExp(r'^tinyint\s*\(\s*1\s*\)$').hasMatch(lower)
      ? 'tinyint(1)'
      : bareSqliteType(lower);
}

/// [type] in lower case without its length.
String bareSqliteType(String type) =>
    type.toLowerCase().replaceFirst(RegExp(r'\s*\([^)]*\)$'), '');

/// The value that [column], of SQLite, takes from its default, null for
/// none as for `NULL`: the literal, however it is spelled, turned into what
/// a column of its type stores (SQLite's type affinity). An expression, or
/// a blob, is a record of its text, which no value equals.
Object? _sqliteDefault(ColumnInfo column) {
  final text = (column.defaultValue ?? 'NULL').trim();
  if (column.defaultIsExpression) {
    return (_normalizeDefault(text),);
  }
  final value = switch (text.toUpperCase()) {
    'NULL' => null,
    'TRUE' => 1,
    'FALSE' => 0,
    final blob when blob.startsWith("X'") => (blob,),
    _ when text.startsWith("'") || text.startsWith('"') =>
      text.substring(1, text.length - 1).replaceAll(text[0] * 2, text[0]),
    // Not all that Dart reads as a number: NaN is a word.
    _ when _decimal.hasMatch(text) || _hexadecimal.hasMatch(text) =>
      num.tryParse(text) ?? text,
    _ => text,
  };
  final type = column.type.toUpperCase();
  if (!type.contains('INT')) {
    if (type.contains('CHAR') ||
        type.contains('CLOB') ||
        type.contains('TEXT')) {
      return value is num ? '$value' : value;
    }
    if (type.contains('BLOB') || type.isEmpty) {
      // Kept as it is: 1 and 1.0 are two values there.
      return value is num ? (value is int, value) : value;
    }
  }
  return value is String && _decimal.hasMatch(value)
      ? num.tryParse(value) ?? value
      : value;
}

/// The value of the default of [column], of PostgreSQL, null for none as for
/// `NULL`: a literal without a cast to the type of the column, since the
/// server writes Laravel's `default '0'` of a `smallint` as `'0'::smallint`
/// and `DEFAULT 0` as `0`; and a number without the cast to an integer or
/// `numeric` that the server gives `DEFAULT -1` in any column of numbers.
/// Another cast can change the value (`'0.1'::real` in a `double
/// precision`), as one with a length can, and stays. An expression is a
/// record of its text.
Object? _postgresDefault(ColumnInfo column) {
  final text = (column.defaultValue ?? 'NULL').trim();
  if (column.defaultIsExpression) {
    return (_normalizeDefault(text),);
  }
  final cast = _castLiteral.firstMatch(text);
  final bare = cast?[1] ?? text;
  if (bare.toUpperCase() == 'NULL') {
    return null;
  }
  final to = cast?[2]?.replaceAll('"', '');
  if (to != null &&
      to != column.type.replaceFirst(RegExp(r'\([\d,]+\)'), '') &&
      !(_exactType.hasMatch(to) && _numberType.hasMatch(column.type))) {
    return (bare, to);
  }
  final value = bare.startsWith("'")
      ? bare.substring(1, bare.length - 1).replaceAll("''", "'")
      : _normalizeDefault(bare).replaceAll(RegExp(r'[()\s]'), '');
  // Not as a `num`: a numeric has more digits than that keeps. One without a
  // scale of its own keeps the zeros too: 1.00 is stored and shown so.
  return column.type != 'numeric' &&
          _numberType.hasMatch(column.type) &&
          _fraction.hasMatch(value)
      ? value.replaceFirst(RegExp(r'\.?0*$'), '')
      : value;
}

final RegExp _castLiteral = RegExp(
  r"^('(?:[^']|'')*'|null)::([^'()]+)$",
  caseSensitive: false,
);

final RegExp _exactType = RegExp(r'^(?:smallint|integer|bigint|numeric)$');

final RegExp _fraction = RegExp(r'^[+-]?\d*\.\d*$');

final RegExp _numberType = RegExp(
  r'^(?:smallint|integer|bigint|numeric|real|double)\b',
);

final RegExp _hexadecimal = RegExp(r'^[+-]?0[xX][0-9a-fA-F]+$');

final RegExp _decimal = RegExp(
  r'^\s*[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\s*$',
);

/// [value], a default as a database reports it, with the SQL keywords
/// that may come in any case (`current_timestamp`, `null`) in capitals,
/// what is in quotes left as it is: SQLite reports a default as it
/// was written.
String _normalizeDefault(String value) {
  final out = StringBuffer();
  var at = 0;
  while (at < value.length) {
    final quote = value.indexOf(_quote, at);
    final plain = value.substring(at, quote < 0 ? value.length : quote);
    out.write(plain.replaceAllMapped(_keyword, (m) => m[0]!.toUpperCase()));
    if (quote < 0) {
      break;
    }
    // To the closing quote; two of them inside are an escaped one.
    var end = quote + 1;
    while (end < value.length) {
      if (value[end] == value[quote]) {
        if (end + 1 < value.length && value[end + 1] == value[quote]) {
          end += 2;
          continue;
        }
        break;
      }
      end++;
    }
    out.write(value.substring(quote, end < value.length ? end + 1 : end));
    at = end + 1;
  }
  return '$out';
}

final RegExp _quote = RegExp('[\'"]');

final RegExp _keyword = RegExp(
  r'\b(?:current_timestamp|current_date|current_time|localtimestamp|'
  r'localtime|null|true|false)\b',
  caseSensitive: false,
);

/// The options of the compared database's connection for a temporary
/// scratch database on its server: without `init_commands`, whose `USE`
/// would take the scratch connection back to the database compared.
Map<String, Object?> _scratchOptions(Map<String, Object?> options) =>
    {...options}..remove('init_commands');

/// A new, empty database on the server of [target] (whose connection is
/// [config]), with the name of [config]'s database and a suffix of its
/// own, and what drops it again: where `schema:diff` runs the migrations
/// when it is given no scratch database. PostgreSQL, MySQL and MariaDB
/// only; the user of [config] needs the right to create a database.
///
/// For SQLite it is a file in a new temporary directory, removed with it.
/// Drop it once every connection to it is closed: PostgreSQL refuses to
/// drop a database in use.
Future<(ConnectionConfig, Future<void> Function())> temporaryDatabase(
  DatabaseManager target,
  ConnectionConfig config,
) async {
  if (config.driver == 'sqlite') {
    final dir = Directory.systemTemp.createTempSync('daravel_schema_diff');
    return (
      ConnectionConfig(
        driver: 'sqlite',
        database: p.join(dir.path, 'scratch.sqlite'),
        options: {
          ..._scratchOptions(config.options),
          // Nobody else migrates it, and a signal drops it while the
          // migrations still run: Windows deletes no file that is open.
          'migration_lock_timeout': 'off',
        },
      ),
      () async {
        if (dir.existsSync()) {
          dir.deleteSync(recursive: true);
        }
      },
    );
  }
  // Within the 63 characters PostgreSQL keeps of a name (MySQL 64), and
  // only letters, digits and _, whatever the database's own name has.
  var base = config.database.replaceAll(RegExp('[^A-Za-z0-9_]'), '_');
  if (base.length > 30) {
    base = base.substring(0, 30);
  }
  final suffix = Random.secure().nextInt(1 << 32).toRadixString(36);
  final name = '${base}_schema_diff_$pid$suffix'.toLowerCase();
  final executor = await target.executor();
  final quoted = SchemaBuilder(executor).grammar.wrap(name);
  await executor.execute('CREATE DATABASE $quoted');
  return (
    ConnectionConfig(
      driver: config.driver,
      database: name,
      host: config.host,
      port: config.port,
      username: config.username,
      password: config.password,
      options: {
        ..._scratchOptions(config.options),
        // Its own tables, not in a schema of the database compared
        // (`tenant,public`) that it does not have.
        if (config.driver == 'pgsql') 'search_path': 'public',
      },
    ),
    () async {
      final executor = await target.executor();
      if (config.driver == 'pgsql') {
        // PostgreSQL refuses to drop a database with a session open on it:
        // the scratch's own, left by a connection that did not close.
        // The name is ours, letters, digits and _ only.
        await executor.select(
          'SELECT pg_terminate_backend(pid) FROM pg_stat_activity '
          "WHERE datname = '$name' AND pid <> pg_backend_pid()",
        );
      }
      await executor.execute('DROP DATABASE IF EXISTS $quoted');
    },
  );
}

/// Builds the schema of [migrations] in [scratch] and compares it with
/// [target] (`dartisan schema:diff`).
final class SchemaDiff {
  /// A comparison of what [migrations] build in [scratch] with [target],
  /// limited to [tables] when given.
  SchemaDiff({
    required this.scratch,
    required this.target,
    required this.migrations,
    this.tables,
    this.migrate,
    this.report,
    this.cleanupTimeout = const Duration(seconds: 30),
  });

  /// How long emptying [scratch] afterwards may take: a lock a failed
  /// migration left (on PostgreSQL) must not hold the command for ever.
  /// Past it, what was left is reported.
  final Duration cleanupTimeout;

  /// Runs the migrations in [scratch], in place of [Migrator] on it in a
  /// scope where [scratch] is the container's [DatabaseManager]:
  /// `schema:diff` boots an application of its own on [scratch] instead.
  final Future<void> Function()? migrate;

  /// Receives what failed while cleaning up (emptying [scratch]), which
  /// does not fail the comparison.
  final void Function(String line)? report;

  /// The database the migrations run in: it must have no table, and has
  /// none again afterwards.
  final DatabaseManager scratch;

  /// The database compared, only read.
  final DatabaseManager target;

  /// The application's migrations.
  final List<Migration> migrations;

  /// Only these tables (all when null).
  final Set<String>? tables;

  /// The differences, none when [target] has the migrations' schema.
  ///
  /// Throws a [StateError], before it runs a migration, when [scratch]
  /// has a table or is another database than [target] (MariaDB against
  /// MySQL, say): their types would differ for that alone. The migrations
  /// run with [scratch] as the container's [DatabaseManager], so one that
  /// writes through `DB` writes there too, never into [target].
  Future<List<SchemaDifference>> run() async {
    // One executor for every check: asking [scratch] again would open a
    // connection while a signal's cleanup drops the database.
    final scratchExecutor = await scratch.executor();
    await _inOwnDatabase(scratch, scratchExecutor);
    final scratchSchema = SchemaBuilder(scratchExecutor);
    final targetExecutor = await target.executor();
    // Whatever host names reached them: what the servers say they are.
    final dialect = SchemaBuilder(targetExecutor).grammar.dialect;
    if (await _sameServer(
          (scratchSchema.grammar.dialect, scratchExecutor),
          (dialect, targetExecutor),
        )
        case final scratchIs?) {
      throw StateError(
        'The scratch database is the same database as the one compared '
        '($scratchIs): pass an empty one with --scratch, or leave it out '
        'for a temporary one.',
      );
    }
    final tables = await scratchSchema.getTables();
    if (tables.isNotEmpty) {
      throw StateError(
        'The scratch database has tables (${tables.join(', ')}): the '
        'migrations run in an empty database, which is emptied again '
        'after the comparison.',
      );
    }
    final (scratchServer, targetServer) = (
      await _server(scratchSchema.grammar.dialect, scratchExecutor),
      await _server(dialect, targetExecutor),
    );
    if (scratchServer != targetServer) {
      throw StateError(
        'The scratch database is $scratchServer and the database compared '
        '$targetServer: compare on the same database server.',
      );
    }
    try {
      await _inOwnDatabase(scratch, scratchExecutor);
      final run = migrate;
      if (run != null) {
        await run();
      } else {
        final container = Container.currentOrNull;
        Future<List<String>> migrate() => Migrator(scratch, migrations).run();
        await (container == null
            ? migrate()
            : container.runScoped('schema:diff', (scope) {
                scope.put<DatabaseManager>(scratch);
                return migrate();
              }));
      }
      final (expected, expectedKeys) = await _read(scratch, dialect);
      final (actual, actualKeys) = await _read(target, dialect);
      return [
        ...diffSchemas(
          expected,
          actual,
          ignoreTypeCase: dialect == SqlDialect.sqlite,
          exactLiteralDefaults: dialect.isMySqlFamily,
        ),
        ...diffKeys(expectedKeys, actualKeys),
      ];
    } finally {
      // What failed here is reported: the error of the migrations, or the
      // comparison, stays the one thrown.
      try {
        await _inOwnDatabase(scratch, scratchExecutor);
        await scratchSchema.dropAllTables().timeout(cleanupTimeout);
      } on Object catch (error) {
        report?.call(
          'schema:diff: could not empty the scratch database: $error',
        );
      }
    }
  }
}

extension on SchemaDiff {
  Future<(Map<String, List<ColumnInfo>>, Map<String, List<String>>)> _read(
    DatabaseManager db,
    SqlDialect dialect,
  ) async {
    Future<(Map<String, List<ColumnInfo>>, Map<String, List<String>>)>
    read() async {
      final columns = await readSchema(db, tables: tables);
      return (columns, await readKeys(db, columns.keys));
    }

    if (dialect != SqlDialect.postgres) {
      return read();
    }
    // A database or a role can have the setting on, which puts each name in
    // the server's text (a default, a key) in quotes on that side only.
    return db.transaction(() async {
      await db.statement('SET LOCAL quote_all_identifiers = off');
      return read();
    });
  }
}

/// Whether MySQL reached the configured scratch database.
@visibleForTesting
bool matchesMySqlDatabase(
  String actual,
  String expected,
  int lowerCaseTableNames,
) => lowerCaseTableNames == 1 || lowerCaseTableNames == 2
    ? actual.toLowerCase() == expected.toLowerCase()
    : actual == expected;

/// Throws a [StateError] when [executor], of the default connection of
/// [db], is in another database than the one that connection names: an
/// `init_commands` `USE live` of a MySQL connection, say. The migrations
/// would run, and the tables be dropped, there. SQLite has only its file.
Future<void> _inOwnDatabase(
  DatabaseManager db, [
  QueryExecutor? executor,
]) async {
  final config = db.config.connections[db.config.defaultConnection];
  if (config == null || config.driver == 'sqlite') {
    return;
  }
  executor ??= await db.executor();
  final dialect = SchemaBuilder(executor).grammar.dialect;
  final row = (await executor.select(
    dialect.isMySqlFamily
        ? 'SELECT DATABASE() AS name, @@lower_case_table_names AS case_mode'
        : 'SELECT current_database() AS name',
  )).single;
  final actual = row['name'];
  final same = dialect.isMySqlFamily
      ? matchesMySqlDatabase(
          '$actual',
          config.database,
          int.parse('${row['case_mode']}'),
        )
      : '$actual' == config.database;
  if (!same) {
    throw StateError(
      'The scratch database ${config.database} is reached in $actual '
      'instead (an init command of its connection?): refused, since the '
      'migrations would run there.',
    );
  }
}

/// What the servers behind [scratch] and [target] say they are, level by
/// level: the scratch database is the database compared when they agree at
/// any level both could read, whatever host names reached them. Null for
/// SQLite (a file, compared by its path) and for two kinds of server.
///
/// PostgreSQL: `pg_control_system()`'s `system_identifier` (which a server
/// may keep from a role), and the server's start time. MySQL:
/// `@@server_uuid` (MariaDB has none), and `@@hostname` with `@@port`, the
/// server's own port, not the connection's. Each with the database's name.
/// A level a server refuses for want of a right or a name is left out;
/// another error is thrown. Two sides that share no level throw: they
/// cannot be told apart.
Future<String?> _sameServer(
  (SqlDialect, QueryExecutor) scratch,
  (SqlDialect, QueryExecutor) target,
) async {
  final (dialect, _) = scratch;
  if (dialect == SqlDialect.sqlite ||
      target.$1 == SqlDialect.sqlite ||
      dialect.isMySqlFamily != target.$1.isMySqlFamily) {
    return null;
  }
  final levels = dialect.isMySqlFamily
      ? const {
          '@@server_uuid': 'SELECT @@server_uuid AS id',
          '@@hostname and @@port':
              "SELECT CONCAT(@@hostname, ':', @@port) AS id",
        }
      : const {
          'system_identifier':
              'SELECT system_identifier::text AS id FROM pg_control_system()',
          'the start time':
              'SELECT extract(epoch FROM pg_postmaster_start_time())::text '
              'AS id',
        };
  Future<Map<String, String>> read(QueryExecutor executor) async {
    final database = (await executor.select(
      dialect.isMySqlFamily
          ? 'SELECT DATABASE() AS name'
          : 'SELECT current_database() AS name',
    )).single['name'];
    final name = dialect.isMySqlFamily
        ? '$database'.toLowerCase()
        : '$database';
    return {
      for (final MapEntry(key: level, value: sql) in levels.entries)
        if (await _readIfAllowed(executor, sql) case final id?)
          level: '$level $id/$name',
    };
  }

  final scratchIs = await read(scratch.$2);
  final targetIs = await read(target.$2);
  final common = [
    for (final level in levels.keys)
      if (scratchIs.containsKey(level) && targetIs.containsKey(level)) level,
  ];
  if (common.isEmpty) {
    String missing(Map<String, String> read) => [
      for (final level in levels.keys)
        if (!read.containsKey(level)) level,
    ].join(', ');
    throw StateError(
      'The command could not tell whether the scratch database is the '
      'database compared: the scratch server did not give '
      '${missing(scratchIs).ifEmpty('-')}, and the server compared did not '
      'give ${missing(targetIs).ifEmpty('-')}. Grant the right to read them, '
      'or leave --scratch out for a temporary database.',
    );
  }
  for (final level in common) {
    if (scratchIs[level] == targetIs[level]) {
      return scratchIs[level];
    }
  }
  return null;
}

/// The `id` of [sql], or null when the server refused it for want of a
/// right or a name: PostgreSQL's `insufficient_privilege` (42501) and
/// `undefined_function` (42883), MySQL's unknown system variable (1193)
/// and its access denied errors (1142, 1227, 1370).
Future<Object?> _readIfAllowed(QueryExecutor executor, String sql) async {
  try {
    return (await executor.select(sql)).single['id'];
  } on QueryException catch (error) {
    final previous = error.previous;
    final refused = switch (previous) {
      MySQLServerException(:final errorCode) => const {
        1142,
        1193,
        1227,
        1370,
      }.contains(errorCode),
      // The postgres package's ServerException, not imported here: its
      // text starts with the severity and the SQLSTATE.
      _ => RegExp(r'^Severity\.\w+ (42501|42883):').hasMatch('$previous'),
    };
    if (!refused) {
      rethrow;
    }
    return null;
  }
}

extension on String {
  String ifEmpty(String other) => isEmpty ? other : this;
}

/// The kind of server behind [executor]: the server says whether it is
/// MySQL or MariaDB, whatever the scheme of the URL that reached it.
Future<String> _server(SqlDialect dialect, QueryExecutor executor) async {
  if (!dialect.isMySqlFamily) {
    return dialect.name;
  }
  final version = (await executor.select('SELECT VERSION() AS version'))
      .single['version'];
  return '$version'.toLowerCase().contains('mariadb') ? 'mariadb' : 'mysql';
}

/// The `dartisan schema:diff` command.
final class SchemaDiffCommand extends DaravelCommand {
  /// The `dartisan schema:diff` command.
  SchemaDiffCommand(
    super.createApp, {
    Future<void> Function() Function(
      void Function(ProcessSignal signal) onSignal,
    )?
    watchSignals,
    this.exitProcess = exit,
    this.createTemporary = temporaryDatabase,
    void Function(Directory dir)? removeSnapshot,
  }) : watchSignals = watchSignals ?? _watchSignals,
       removeSnapshot = removeSnapshot ?? _removeSnapshot {
    argParser
      ..addOption(
        'connection',
        help:
            'The database compared: a connection name or URL '
            '(the default connection when left out).',
      )
      ..addOption(
        'scratch',
        help:
            'Where the migrations run: an empty database on the same '
            'server (MySQL and MariaDB differ), as a connection name or '
            'URL (a temporary database when left out).',
      )
      ..addMultiOption('tables', help: 'Only these tables.');
    addForceFlag(argParser);
  }

  @override
  String get name => 'schema:diff';

  @override
  String get description =>
      "Compare the migrations' schema with a database (exit 1 on a "
      'difference, 2 when it could not run).';

  @override
  String get usageFooter => '\n$_notCompared $_onSqlite';

  /// What [run] does not look at, so that a match is not taken for more.
  static const String _notCompared =
      'Not compared: the names of keys and indexes, whether a unique key of '
      'PostgreSQL is a constraint or an index alone, collations and character '
      'sets, comments, views, triggers, functions, types and domains made '
      'with CREATE, sequences, rights, and the storage of a table (engine, '
      'partitions).';

  static const String _onSqlite =
      'On SQLite, checks, whether a foreign key is deferred and what a key '
      'does ON CONFLICT are not compared either, and an index with a '
      'condition or an expression is compared as it is written: WHERE and '
      'where are two.';

  /// Exit 2 also when the application cannot be made or booted (a
  /// provider that throws): CI reads 1 as a difference.
  @override
  Future<int> run() async {
    try {
      return await withApp(_compare);
    } on Object catch (error) {
      stderr.writeln('$name: the application could not boot: $error');
      return 2;
    }
  }

  Future<int> _compare(Application app) async {
    final r = argResults!;
    if (refuseInProduction(app, r, name)) {
      return 2;
    }
    final config = app.config.section<DatabaseConfig>();
    final ConnectionConfig to;
    final ConnectionConfig? given;
    try {
      to = connectionFromSpec(
        r['connection'] as String? ?? config.defaultConnection,
        config,
        basePath: app.basePath,
      );
      final scratchSpec = r['scratch'] as String?;
      given = scratchSpec == null
          ? null
          : connectionFromSpec(scratchSpec, config, basePath: app.basePath);
    } on Object catch (error) {
      stderr.writeln('$name: $error');
      return 2;
    }
    if (given != null && _inMemory(given)) {
      stderr.writeln(
        'The scratch database is SQLite in memory (${given.database}): each '
        'connection to :memory: is a database of its own, so the one the '
        'migrations run in would not be the one read. Pass a file.',
      );
      return 2;
    }
    if (to.driver == 'sqlite' &&
        (_inMemory(to) || !File(to.database).existsSync())) {
      stderr.writeln(
        'The database compared, ${to.database}, does not exist: '
        'schema:diff only reads it, and does not make one.',
      );
      return 2;
    }
    if (given != null && sameDatabase(given, to)) {
      stderr.writeln(
        'The scratch database is the same database as the one compared: '
        'pass an empty one with --scratch, or leave it out for a '
        'temporary one.',
      );
      return 2;
    }
    if (given != null && _family(given.driver) != _family(to.driver)) {
      stderr.writeln(
        'The scratch database is ${given.driver} and the database compared '
        '${to.driver}: compare on the same kind of server.',
      );
      return 2;
    }
    final db = app.container.make<DatabaseManager>();
    // SQLite opens the target read-only and never writes it. The driver
    // reads its snapshot (SQLite's online backup) in a private directory
    // (0700).
    Directory? snapshot;
    DatabaseManager? target;
    DatabaseManager? scratch;
    Application? scratchApp;
    Future<void>? scratchDown;
    // One shutdown of the scratch application, whoever asks first: the
    // migrations when they end, or a signal while they run.
    Future<void> shutDownScratch(Application booted) =>
        scratchDown ??= booted.shutdown().timeout(const Duration(seconds: 30));
    String? temporaryName;
    Future<void> Function()? drop;
    var dropped = true;
    var snapshotRemoved = true;
    Future<void> Function()? unwatch;
    Future<void>? cleaning;
    // Each step on its own: one that fails is reported, and the next still
    // runs, the drop above all.
    Future<void> cleanUp() => cleaning ??= () async {
      Future<bool> step(String what, Future<void> Function() body) async {
        try {
          await body().timeout(const Duration(seconds: 30));
          return true;
        } on Object catch (error) {
          stderr.writeln('$name: could not $what: $error');
          return false;
        }
      }

      if (scratchApp case final booted?) {
        await step(
          'shut the scratch application down',
          () => shutDownScratch(booted),
        );
      }
      if (scratch case final opened?) {
        await step('close the scratch database', opened.closeAll);
      }
      if (drop case final dropping?) {
        dropped = await step('drop the temporary database', dropping);
        if (!dropped) {
          // Here, also before the exit of a signal.
          stderr.writeln(
            '$name: the temporary database $temporaryName was left behind; '
            'drop it by hand.',
          );
        }
      }
      if (target case final opened?) {
        await step('close the database compared', opened.closeAll);
      }
      if (snapshot case final dir?) {
        snapshotRemoved = await step(
          'remove the snapshot directory ${dir.path}',
          () async => removeSnapshot(dir),
        );
      }
    }();
    var code = 2;
    // Watch while a snapshot or a temporary database needs cleanup.
    // A signal during creation waits until the cleanup is registered.
    final created = Completer<void>();
    // The code of a signal that arrived: the run stops before it opens the
    // scratch database, which the cleanup then removes (Windows cannot
    // remove an open file).
    int? signalled;
    if (given == null || to.driver == 'sqlite') {
      unwatch = watchSignals((signal) async {
        signalled ??= signal == ProcessSignal.sigterm ? 143 : 130;
        await created.future;
        await cleanUp();
        exitProcess(signal == ProcessSignal.sigterm ? 143 : 130);
      });
    }
    try {
      var read = to;
      if (to.driver == 'sqlite') {
        try {
          final dir = snapshot = Directory.systemTemp.createTempSync(
            'daravel_schema_diff_target',
          );
          read = ConnectionConfig(
            driver: to.driver,
            database: await _snapshot(
              to.database,
              dir,
              () => signalled != null,
            ),
            options: to.options,
          );
        } on Object catch (error) {
          stderr.writeln('$name: could not snapshot ${to.database}: $error');
          return 2;
        }
      }
      final compared = target = db.forConnection('target', read);
      final ConnectionConfig scratchConfig;
      if (given != null) {
        if (given.driver != 'sqlite') {
          scratchConfig = given;
        } else {
          try {
            final (path, remove) = _reserveScratch(given.database);
            drop = remove;
            temporaryName = path;
            // The file reserved, by its own path: a link on the way that
            // changes during the run leads neither the connection nor the
            // cleanup to another file.
            scratchConfig = ConnectionConfig(
              driver: given.driver,
              database: path,
              options: <String, Object?>{
                ...given.options,
                // Made by this run and for it alone: nobody to lock out,
                // and the lock would leave its file beside it.
                'migration_lock_timeout': 'off',
              },
            );
          } on FileSystemException catch (error) {
            stderr.writeln(
              'The scratch database ${given.database} already exists or '
              'could not be created: $error. Leave --scratch out for a '
              'temporary one.',
            );
            return 2;
          }
        }
        created.complete();
      } else {
        final creating = createTemporary(compared, to)
            .then((made) {
              temporaryName = made.$1.database;
              drop = made.$2;
              return made;
            })
            .whenComplete(() {
              if (!created.isCompleted) {
                created.complete();
              }
            });
        try {
          (scratchConfig, _) = await creating;
        } on Object catch (error) {
          stderr.writeln(
            'Could not create a temporary database on '
            '${describeConnection(to)} ($error): pass an empty database '
            'with --scratch.',
          );
          return 2;
        }
      }
      if (signalled case final exit?) {
        return exit;
      }
      final scratchDb = scratch = db.forConnection('scratch', scratchConfig);
      final only = (r['tables'] as List<String>).toSet();
      stdout.writeln(
        "Comparing the migrations' schema with ${describeConnection(to)}",
      );
      final all = await SchemaDiff(
        scratch: scratchDb,
        target: compared,
        migrations: app.container.make<Migrator>().migrations,
        tables: only.isEmpty ? null : only,
        report: stderr.writeln,
        migrate: () async {
          // An application of its own, whose only database is the scratch
          // one: what it builds at boot (the queue, notifications, feature
          // flags, batches) holds the scratch database, never the one
          // compared, and naming another connection fails.
          final booting = scratchApp = createApp();
          booting.container.extend<DatabaseManager>(
            (existing, _) => existing.forConnection('scratch', scratchConfig),
          );
          try {
            await booting.boot();
            await booting.run(() async {
              await _inOwnDatabase(booting.container.make<DatabaseManager>());
              await booting.container.make<Migrator>().run();
            });
          } finally {
            // Down before the scratch database is emptied, also after a
            // migration that failed: what it holds (a lock, an open
            // transaction) must not block that.
            try {
              await shutDownScratch(booting);
            } on Object catch (error) {
              stderr.writeln(
                '$name: could not shut the scratch application down: $error',
              );
            }
          }
        },
      ).run();
      final elsewhere = _elsewhere(app, to);
      // Only the default connection is right not to have a table that a
      // setting puts on another one. Another database may be a copy that
      // takes its place, or the place of that other one: its missing table
      // stays a difference.
      final compares = r['connection'] as String? ?? config.defaultConnection;
      final differences = <SchemaDifference>[];
      for (final d in all) {
        final own = d.kind == SchemaDifferenceKind.missingTable
            ? elsewhere[d.table]
            : null;
        final counts = own == null || compares != config.defaultConnection;
        if (counts) {
          differences.add(d);
        }
        if (own case (:final connection, :final setting)) {
          final where = counts
              ? 'missing here; $setting puts it on the connection '
                    '[$connection].'
              : 'on the connection [$connection] ($setting), not counted here.';
          stdout.writeln(
            '${d.table}: $where To compare it there: '
            '--connection=$connection --tables=${d.table}',
          );
        }
      }
      if (differences.isEmpty) {
        stdout.writeln("The database matches the migrations' schema.");
        code = 0;
      } else {
        stdout
          ..write(
            renderTable([
              ['Table', 'Column', 'Difference', 'Migrations', 'Database'],
              for (final d in differences)
                [d.table, d.column ?? '', d.kind.label, d.expected, d.actual],
            ]),
          )
          ..writeln('${differences.length} difference(s).');
        code = 1;
      }
      stdout.writeln(
        '$_notCompared${to.driver == 'sqlite' ? ' $_onSqlite' : ''}',
      );
    } on StateError catch (error) {
      stderr.writeln('$name: ${error.message}');
    } on Object catch (error) {
      stderr.writeln('$name: $error');
    } finally {
      if (!created.isCompleted) {
        created.complete();
      }
      await cleanUp();
      await unwatch?.call();
    }
    return dropped && snapshotRemoved ? code : 2;
  }

  /// The tables that the framework's migrations make on a connection of a
  /// setting, with that connection and setting. Left out: a setting that
  /// names the default connection, which is as none, and one whose
  /// connection is known to be the database [compared].
  static Map<String, ({String connection, String setting})> _elsewhere(
    Application app,
    ConnectionConfig compared,
  ) {
    final config = app.config.section<DatabaseConfig>();
    return {
      for (final migration in app.container.make<Migrator>().migrations)
        // ignore: invalid_use_of_internal_member (the framework's own)
        if (migration is ConnectionTables)
          // ignore: invalid_use_of_internal_member (the framework's own)
          if (migration.configuredConnection(app.config) case final name?
              when name != config.defaultConnection)
            if (config.connections[name] case final own?
                when !sameDatabase(own, compared))
              // ignore: invalid_use_of_internal_member (the framework's own)
              for (final table in migration.connectionTables)
                table: (
                  connection: name,
                  // ignore: invalid_use_of_internal_member (the framework's own)
                  setting: migration.connectionSetting,
                ),
    };
  }

  /// The files SQLite keeps beside a database.
  static const List<String> _sidecars = ['-wal', '-journal', '-shm'];

  /// Called with the path a SQLite scratch file is reserved at, once its
  /// directory is resolved and before the file is made: a test moves a
  /// link there.
  @visibleForTesting
  static void Function(String path)? debugScratchResolved;

  /// Reserves a new SQLite file at [path]. Returns its resolved path, which
  /// the scratch connection opens, and what removes it and its sidecars
  /// after use.
  static (String, Future<void> Function()) _reserveScratch(String path) {
    // The directory first: a link on the way that moves later (a release
    // switch) changes nothing, since every step after this one uses the
    // path it led to now.
    final resolved = p.join(
      Directory(p.dirname(path)).resolveSymbolicLinksSync(),
      p.basename(path),
    );
    debugScratchResolved?.call(resolved);
    // The path itself too: on Windows an exclusive creation follows a
    // dangling link and makes the file it points to.
    for (final suffix in ['', ..._sidecars]) {
      if (FileSystemEntity.typeSync('$resolved$suffix', followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw FileSystemException(
          suffix.isEmpty ? 'Existing file' : 'Existing SQLite sidecar',
          '$resolved$suffix',
        );
      }
    }
    // An existing file, or a link (one could lead back to the target), is
    // refused by the exclusive creation.
    File(resolved).createSync(exclusive: true);
    return (
      resolved,
      () async {
        // Each file on its own: one that cannot be removed leaves the
        // others removed, and all of them are named.
        final failures = <String>[];
        for (final file in [
          for (final suffix in _sidecars) File('$resolved$suffix'),
          File(resolved),
        ]) {
          try {
            file.deleteSync();
          } on PathNotFoundException {
            // SQLite normally removes its sidecars on close.
          } on FileSystemException catch (error) {
            failures.add('${file.path} (${error.message})');
          }
        }
        if (failures.isNotEmpty) {
          throw FileSystemException(
            'could not remove ${failures.join(', ')}',
            resolved,
          );
        }
      },
    );
  }

  /// Copies the SQLite database [path] into [dir] with SQLite's online
  /// backup and returns the copy's path. The pages are copied as they
  /// are, within one read transaction: a consistent snapshot under
  /// SQLite's own locks, which needs none of the collations or functions
  /// of the application (`VACUUM INTO` would rebuild the schema with
  /// them).
  static Future<String> _snapshot(
    String path,
    Directory dir,
    bool Function() stopped,
  ) async {
    final copy = p.join(dir.path, 'target.sqlite');
    // By the file a link leads to: SQLite looks for the -wal next to the
    // path it opens, and on Windows it does not follow the link itself.
    final source = sqlite3.open(
      File(path).resolveSymbolicLinksSync(),
      mode: OpenMode.readOnly,
    );
    try {
      source.execute('PRAGMA busy_timeout = 5000');
      // Reads the schema, so a file that is no database fails here, and
      // holds the snapshot the backup copies.
      source.execute('BEGIN');
      source.select('SELECT count(*) FROM sqlite_master');
      final target = sqlite3.open(copy);
      try {
        await copySqlite(source, target, stopped: stopped);
      } finally {
        target.close();
      }
      source.execute('COMMIT');
      return copy;
    } finally {
      source.close();
    }
  }

  /// SQLite in memory: `:memory:`, or a `file:` URI of an in-memory one.
  static bool _inMemory(ConnectionConfig config) =>
      config.driver == 'sqlite' &&
      (config.database == ':memory:' ||
          config.database.startsWith('file::memory:') ||
          (config.database.startsWith('file:') &&
              config.database.contains('mode=memory')));

  static String _family(String driver) =>
      driver == 'mariadb' ? 'mysql' : driver;

  /// Watches `SIGINT` and, outside Windows, `SIGTERM` while a temporary
  /// database exists, and returns what stops watching.
  final Future<void> Function() Function(
    void Function(ProcessSignal signal) onSignal,
  )
  watchSignals;

  /// Ends the process after a signal (`exit`).
  final void Function(int code) exitProcess;

  /// Removes the directory holding the SQLite snapshot.
  final void Function(Directory dir) removeSnapshot;

  static void _removeSnapshot(Directory dir) {
    dir.deleteSync(recursive: true);
  }

  /// Makes the temporary database ([temporaryDatabase]).
  final Future<(ConnectionConfig, Future<void> Function())> Function(
    DatabaseManager target,
    ConnectionConfig config,
  )
  createTemporary;
}

/// Copies [source] into [target], both open, with SQLite's online backup.
///
/// The backup tries a step that a lock refused again without end, and does
/// one step in one go. So it takes [pages] at a time (100 MB of the default
/// 4 KB ones), and between two steps ends when [stopped] says so (a
/// [StateError]) or when nothing was copied for [standstill] (a
/// [TimeoutException]). Either finishes the backup, so that both databases
/// can be closed.
@visibleForTesting
Future<void> copySqlite(
  Database source,
  Database target, {
  Duration standstill = const Duration(seconds: 5),
  int pages = 25600,
  bool Function()? stopped,
}) async {
  void check() {
    if (stopped?.call() ?? false) {
      throw StateError('stopped by a signal');
    }
  }

  check();
  final still = Stopwatch()..start();
  double? before;
  var moved = true;
  await runZoned(
    () async {
      await for (final copied in source.backup(target, nPage: pages)) {
        check();
        moved = copied != before;
        if (moved) {
          before = copied;
          still.reset();
        } else if (still.elapsed >= standstill) {
          throw TimeoutException('a lock let nothing be copied', standstill);
        }
      }
    },
    // The package waits 250 ms after every step, 4 minutes for 100 GB. That
    // is for a lock: after a step that copied something a turn of the event
    // loop, in which a signal arrives, is enough.
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) =>
          parent.createTimer(zone, moved ? Duration.zero : duration, callback),
    ),
  );
}

Future<void> Function() _watchSignals(
  void Function(ProcessSignal signal) onSignal,
) {
  final subscriptions = [
    ProcessSignal.sigint.watch().listen(onSignal),
    if (!Platform.isWindows) ProcessSignal.sigterm.watch().listen(onSignal),
  ];
  return () => Future.wait([for (final s in subscriptions) s.cancel()]);
}

/// Whether [a] and [b] name the same database, for `schema:diff` to refuse
/// a scratch database that is the one compared: the same SQLite file, or
/// the same server and database name.
///
/// `localhost`, `127.0.0.1` and `::1` are one host, a port left out is the
/// driver's default, and MySQL and MariaDB database names compare without
/// case, as those servers name a database by its directory.
bool sameDatabase(ConnectionConfig a, ConnectionConfig b) {
  if (a.driver == 'sqlite' || b.driver == 'sqlite') {
    return a.driver == b.driver &&
        p.canonicalize(a.database) == p.canonicalize(b.database);
  }
  String family(String driver) => driver == 'mariadb' ? 'mysql' : driver;
  String host(String? host) => switch ((host ?? '').toLowerCase()) {
    '' || 'localhost' || '127.0.0.1' || '::1' || '[::1]' => 'loopback',
    final other => other,
  };
  int? port(ConnectionConfig c) =>
      c.port ?? const {'pgsql': 5432, 'mysql': 3306, 'mariadb': 3306}[c.driver];
  String name(ConnectionConfig c) =>
      family(c.driver) == 'mysql' ? c.database.toLowerCase() : c.database;
  return family(a.driver) == family(b.driver) &&
      host(a.host) == host(b.host) &&
      port(a) == port(b) &&
      name(a) == name(b);
}
