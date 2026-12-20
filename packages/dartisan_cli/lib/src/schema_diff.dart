import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;

import '../dartisan_cli.dart';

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
  autoIncrement('auto increment');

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

  /// The column, or null for a missing or extra table.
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
/// `migrations` ledger and SQLite's own, or only [tables].
Future<Map<String, List<ColumnInfo>>> readSchema(
  DatabaseManager db, {
  Set<String>? tables,
}) async {
  final schema = SchemaBuilder(await db.executor());
  final names = [
    for (final table in await schema.getTables())
      if (table != Migrator.table &&
          !table.startsWith('sqlite_') &&
          (tables == null || tables.contains(table)))
        table,
  ]..sort();
  return {for (final table in names) table: await schema.getColumns(table)};
}

/// What differs between [expected] (the tables the migrations build) and
/// [actual] (a database's), table by table and column by column.
///
/// Tables and columns come in [expected]'s order, each table's missing
/// columns where the migrations have them and its extra columns after;
/// the tables only [actual] has come last.
List<SchemaDifference> diffSchemas(
  Map<String, List<ColumnInfo>> expected,
  Map<String, List<ColumnInfo>> actual,
) {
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
      for (final (kind, describe) in _compared) {
        final (want, have) = (describe(column), describe(other));
        if (want != have) {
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

/// What [diffSchemas] compares of a column found on both sides, as text.
final List<(SchemaDifferenceKind, String Function(ColumnInfo))> _compared = [
  (SchemaDifferenceKind.type, (c) => c.type),
  (SchemaDifferenceKind.nullable, (c) => c.nullable ? 'yes' : 'no'),
  (
    SchemaDifferenceKind.defaultValue,
    (c) => switch (c.defaultValue) {
      null => 'none',
      final value when c.defaultIsExpression => '$value (expression)',
      final value => value,
    },
  ),
  (
    SchemaDifferenceKind.generation,
    (c) => switch (c.generation) {
      null => 'none',
      final g => '${g.type.name} ${g.expression ?? ''}'.trimRight(),
    },
  ),
  (SchemaDifferenceKind.autoIncrement, (c) => c.autoIncrement ? 'yes' : 'no'),
];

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
        options: config.options,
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
      options: config.options,
    ),
    () async {
      await (await target.executor()).execute(
        'DROP DATABASE IF EXISTS $quoted',
      );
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
  });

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
    final scratchSchema = SchemaBuilder(await scratch.executor());
    final tables = [
      for (final table in await scratchSchema.getTables())
        if (!table.startsWith('sqlite_')) table,
    ];
    if (tables.isNotEmpty) {
      throw StateError(
        'The scratch database has tables (${tables.join(', ')}): the '
        'migrations run in an empty database, which is emptied again '
        'after the comparison.',
      );
    }
    final dialect = SchemaBuilder(await target.executor()).grammar.dialect;
    if (scratchSchema.grammar.dialect != dialect) {
      throw StateError(
        'The scratch database is ${scratchSchema.grammar.dialect.name} and '
        'the database compared ${dialect.name}: compare on the same '
        'database server.',
      );
    }
    try {
      final container = Container.currentOrNull;
      Future<List<String>> migrate() => Migrator(scratch, migrations).run();
      await (container == null
          ? migrate()
          : container.runScoped('schema:diff', (scope) {
              scope.put<DatabaseManager>(scratch);
              return migrate();
            }));
      return diffSchemas(
        await readSchema(scratch, tables: this.tables),
        await readSchema(target, tables: this.tables),
      );
    } finally {
      await scratchSchema.dropAllTables();
    }
  }
}

/// The `dartisan schema:diff` command.
final class SchemaDiffCommand extends DaravelCommand {
  /// The `dartisan schema:diff` command.
  SchemaDiffCommand(super.createApp) {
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
            'Where the migrations run: an empty connection name or URL '
            '(a temporary database when left out).',
      )
      ..addMultiOption('tables', help: 'Only these tables.');
  }

  @override
  String get name => 'schema:diff';

  @override
  String get description =>
      "Compare the migrations' schema with a database (exit 1 on a "
      'difference).';

  @override
  Future<int> run() => withApp((app) async {
    final r = argResults!;
    final config = app.config.section<DatabaseConfig>();
    final to = connectionFromSpec(
      r['connection'] as String? ?? config.defaultConnection,
      config,
      basePath: app.basePath,
    );
    final scratchSpec = r['scratch'] as String?;
    final ConnectionConfig? given = scratchSpec == null
        ? null
        : connectionFromSpec(scratchSpec, config, basePath: app.basePath);
    if (given != null && _sameDatabase(given, to)) {
      stderr.writeln(
        'The scratch database is the same database as the one compared: '
        'pass an empty one with --scratch, or leave it out for a '
        'temporary one.',
      );
      return 64;
    }
    final db = app.container.make<DatabaseManager>();
    final target = db.forConnection('target', to);
    DatabaseManager? scratch;
    Future<void> Function()? drop;
    try {
      final ConnectionConfig scratchConfig;
      if (given != null) {
        scratchConfig = given;
      } else {
        try {
          (scratchConfig, drop) = await temporaryDatabase(target, to);
        } on Object catch (error) {
          stderr.writeln(
            'Could not create a temporary database on '
            '${describeConnection(to)} ($error): pass an empty database '
            'with --scratch.',
          );
          return 1;
        }
      }
      scratch = db.forConnection('scratch', scratchConfig);
      final only = (r['tables'] as List<String>).toSet();
      stdout.writeln(
        "Comparing the migrations' schema with ${describeConnection(to)}",
      );
      final differences = await SchemaDiff(
        scratch: scratch,
        target: target,
        migrations: app.container.make<Migrator>().migrations,
        tables: only.isEmpty ? null : only,
      ).run();
      if (differences.isEmpty) {
        stdout.writeln("The database matches the migrations' schema.");
        return 0;
      }
      stdout
        ..write(
          renderTable([
            ['Table', 'Column', 'Difference', 'Migrations', 'Database'],
            for (final d in differences)
              [d.table, d.column ?? '', d.kind.label, d.expected, d.actual],
          ]),
        )
        ..writeln('${differences.length} difference(s).');
      return 1;
    } on StateError catch (error) {
      stderr.writeln(error.message);
      return 1;
    } finally {
      await scratch?.closeAll();
      await drop?.call();
      await target.closeAll();
    }
  });

  static bool _sameDatabase(ConnectionConfig a, ConnectionConfig b) =>
      a.driver == 'sqlite' && b.driver == 'sqlite'
      ? p.canonicalize(a.database) == p.canonicalize(b.database)
      : describeConnection(a) == describeConnection(b);
}
