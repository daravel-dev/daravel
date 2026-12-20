import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart' show MySQLServerException;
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
/// `migrations` ledger (and SQLite's own, which `Schema.getTables` leaves
/// out), or only [tables].
Future<Map<String, List<ColumnInfo>>> readSchema(
  DatabaseManager db, {
  Set<String>? tables,
}) async {
  final schema = SchemaBuilder(await db.executor());
  final names = [
    for (final table in await schema.getTables())
      if (table != Migrator.table && (tables == null || tables.contains(table)))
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
///
/// With [ignoreTypeCase] (SQLite, whose types are the text of the `CREATE
/// TABLE`: `varchar` from Laravel, `VARCHAR` from Daravel) types that
/// differ only in case are the same.
List<SchemaDifference> diffSchemas(
  Map<String, List<ColumnInfo>> expected,
  Map<String, List<ColumnInfo>> actual, {
  bool ignoreTypeCase = false,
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
            ? want.toLowerCase() == have.toLowerCase()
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
      final value => value,
    },
    // The value and its kind, not their text: no default is not the
    // literal `none`.
    (c) => (
      switch (c.defaultValue) {
        null => null,
        final value => _normalizeDefault(value),
      },
      c.defaultIsExpression,
    ),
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
];

/// [value], a default as a database reports it, with the SQL keywords
/// that may come in any case (`current_timestamp`, `null`) in capitals,
/// what is in single quotes left as it is: SQLite reports a default as it
/// was written.
String _normalizeDefault(String value) {
  final out = StringBuffer();
  var at = 0;
  while (at < value.length) {
    final quote = value.indexOf("'", at);
    final plain = value.substring(at, quote < 0 ? value.length : quote);
    out.write(plain.replaceAllMapped(_keyword, (m) => m[0]!.toUpperCase()));
    if (quote < 0) {
      break;
    }
    // To the closing quote; '' inside is an escaped one.
    var end = quote + 1;
    while (end < value.length) {
      if (value[end] == "'") {
        if (end + 1 < value.length && value[end + 1] == "'") {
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
        options: _scratchOptions(config.options),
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
      return diffSchemas(
        await readSchema(scratch, tables: this.tables),
        await readSchema(target, tables: this.tables),
        ignoreTypeCase: dialect == SqlDialect.sqlite,
      );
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
  final actual = (await executor.select(
    dialect.isMySqlFamily
        ? 'SELECT DATABASE() AS name'
        : 'SELECT current_database() AS name',
  )).single['name'];
  final same = dialect.isMySqlFamily
      ? '$actual'.toLowerCase() == config.database.toLowerCase()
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
    void Function(String from, String to)? copyFile,
  }) : watchSignals = watchSignals ?? _watchSignals,
       copyFile = copyFile ?? _copyFile {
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
    if (given != null && given.driver == 'sqlite') {
      // Only a new file: one that exists may be the database compared
      // under another name (a link, a hard link).
      for (final path in [
        given.database,
        for (final suffix in _sidecars) '${given.database}$suffix',
      ]) {
        if (FileSystemEntity.typeSync(path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          stderr.writeln(
            'The scratch database ${given.database}: $path already exists. '
            'A SQLite scratch database is a new file, which schema:diff '
            'makes; leave --scratch out for a temporary one.',
          );
          return 2;
        }
      }
    }
    if (given != null && _family(given.driver) != _family(to.driver)) {
      stderr.writeln(
        'The scratch database is ${given.driver} and the database compared '
        '${to.driver}: compare on the same kind of server.',
      );
      return 2;
    }
    final db = app.container.make<DatabaseManager>();
    // A SQLite database compared is never opened: SQLite writes to a file
    // it only reads (it rolls a hot journal back, checkpoints a WAL on
    // close). Its copy, sidecars included, is read instead, in a directory
    // of its own (0700) that the cleanup removes.
    Directory? copies;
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
      if (copies case final dir?) {
        await step('remove the copy of the database compared', () async {
          if (dir.existsSync()) {
            dir.deleteSync(recursive: true);
          }
        });
      }
    }();
    var code = 2;
    // Watched while there is something to clean up: a copy of the
    // database compared, or a temporary database. Before the database is
    // created: a signal while it is being created waits for it, then drops
    // it ([drop] is set as it comes into being, before anyone else sees
    // it).
    final created = Completer<void>();
    if (given == null || to.driver == 'sqlite') {
      unwatch = watchSignals((signal) async {
        await created.future;
        await cleanUp();
        exitProcess(signal == ProcessSignal.sigterm ? 143 : 130);
      });
    }
    try {
      var read = to;
      if (to.driver == 'sqlite') {
        final dir = copies = Directory.systemTemp.createTempSync(
          'daravel_schema_diff_target',
        );
        try {
          read = ConnectionConfig(
            driver: to.driver,
            database: _snapshot(to.database, dir),
            options: to.options,
          );
        } on _Changing {
          stderr.writeln(
            '$name: the database changed while it was copied: compare '
            'against a database nothing writes to.',
          );
          return 2;
        } on Object catch (error) {
          stderr.writeln('$name: could not copy the database compared: $error');
          return 2;
        }
      }
      final compared = target = db.forConnection('target', read);
      final ConnectionConfig scratchConfig;
      if (given != null) {
        scratchConfig = given;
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
      final scratchDb = scratch = db.forConnection('scratch', scratchConfig);
      final only = (r['tables'] as List<String>).toSet();
      stdout.writeln(
        "Comparing the migrations' schema with ${describeConnection(to)}",
      );
      final differences = await SchemaDiff(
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
    if (!dropped) {
      // Whatever the comparison found: a CI step must not pass with a
      // database left behind on the server (named by the cleanup).
      return 2;
    }
    return code;
  }

  /// The files SQLite keeps beside a database: its rollback journal and
  /// its write-ahead log.
  static const List<String> _sidecars = ['-wal', '-journal'];

  /// Copies the SQLite database [path], with its sidecars, into [dir] and
  /// returns the copy's path. A file that changed while it was copied
  /// (its size or time, or one that came or went) makes it copy again,
  /// once; then it throws [_Changing].
  String _snapshot(String path, Directory dir) {
    final copy = p.join(dir.path, p.basename(path));
    String stamp() => [
      for (final suffix in ['', ..._sidecars])
        switch (File('$path$suffix')) {
          final file when file.existsSync() =>
            '${file.lengthSync()}@'
                '${file.lastModifiedSync().microsecondsSinceEpoch}',
          _ => '-',
        },
    ].join(' ');
    for (var attempt = 0; attempt < 2; attempt++) {
      final before = stamp();
      for (final suffix in ['', ..._sidecars]) {
        final copied = File('$copy$suffix');
        if (copied.existsSync()) {
          copied.deleteSync();
        }
      }
      var vanished = false;
      for (final suffix in ['', ..._sidecars]) {
        final file = File('$path$suffix');
        if (!file.existsSync()) {
          continue;
        }
        try {
          copyFile(file.path, '$copy$suffix');
        } on FileSystemException {
          if (file.existsSync()) {
            rethrow;
          }
          // Gone while it was copied (a checkpoint ended the WAL).
          vanished = true;
        }
      }
      if (!vanished && stamp() == before) {
        return copy;
      }
    }
    throw const _Changing();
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

  /// Copies a file of the SQLite database compared, its main file or a
  /// sidecar, to where it is read ([File.copySync]).
  final void Function(String from, String to) copyFile;

  static void _copyFile(String from, String to) => File(from).copySync(to);

  /// Makes the temporary database ([temporaryDatabase]).
  final Future<(ConnectionConfig, Future<void> Function())> Function(
    DatabaseManager target,
    ConnectionConfig config,
  )
  createTemporary;
}

/// The SQLite database compared changed while it was copied.
final class _Changing implements Exception {
  const _Changing();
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
