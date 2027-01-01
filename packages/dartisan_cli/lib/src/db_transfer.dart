import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import '../dartisan_cli.dart';

/// The connection [spec] names: a configured connection (`sqlite`, `pgsql`,
/// ...) or a URL: `sqlite:database/old.sqlite`, `sqlite::memory:`,
/// `pgsql://user:secret@host:5432/app?sslmode=require`,
/// `mysql://user@host/app`. Relative SQLite paths resolve against
/// [basePath].
ConnectionConfig connectionFromSpec(
  String spec,
  DatabaseConfig config, {
  required String basePath,
}) {
  final configured = config.connections[spec];
  if (configured != null) {
    return configured;
  }
  try {
    return ConnectionConfig.fromUrl(spec, basePath: basePath);
  } on FormatException catch (error) {
    throw FormatException(
      '${error.message} Use a configured connection '
      '(${config.connections.keys.join(', ')}) or a URL such as '
      'pgsql://user:pass@host:5432/app or sqlite:database/old.sqlite.',
    );
  }
}

/// A connection for messages: the driver and database, never a password.
String describeConnection(ConnectionConfig c) => c.driver == 'sqlite'
    ? 'sqlite:${c.database}'
    : '${c.driver}://${c.unixSocket ?? '${c.host}:${c.port}'}/${c.database}';

/// Whether [a] and [b] are one database, as far as their settings tell: the
/// same server and tables ([ConnectionConfig.readsTablesOf]), or the same
/// SQLite file, by whatever path or link. One server by two host names, or by
/// a socket and a port, is not known as one.
bool isOneDatabase(ConnectionConfig a, ConnectionConfig b) {
  if (describeConnection(a) == describeConnection(b) ||
      // ignore: invalid_use_of_internal_member (the same question)
      a.readsTablesOf(b)) {
    return true;
  }
  if (a.driver != 'sqlite' || b.driver != 'sqlite') {
    return false;
  }
  final files = [File(a.database), File(b.database)];
  return files.every((file) => file.existsSync()) &&
      FileSystemEntity.identicalSync(
        files.first.resolveSymbolicLinksSync(),
        files.last.resolveSymbolicLinksSync(),
      );
}

/// [config] for a transfer. The transaction on the source reads all tables as
/// they were at one moment with it, and on the target nobody writes a row
/// between those that it has counted: MySQL takes the isolation of a
/// transaction from its session, and `DB_ISOLATION_LEVEL` or the server may have
/// another.
ConnectionConfig _atRepeatableRead(ConnectionConfig config) =>
    config.driver != 'mysql' && config.driver != 'mariadb'
    ? config
    : ConnectionConfig(
        driver: config.driver,
        database: config.database,
        host: config.host,
        port: config.port,
        username: config.username,
        password: config.password,
        options: {...config.options, 'isolation_level': 'REPEATABLE READ'},
      );

/// What [DatabaseTransfer.run] did (or would do, for a dry run).
final class TransferReport {
  /// An empty report.
  TransferReport();

  /// Rows copied per table, in copy order.
  final Map<String, int> rows = <String, int>{};

  /// Migrations run on the target.
  final List<String> migrated = <String>[];

  /// Remarks about what was copied or skipped.
  final List<String> notes = <String>[];
}

/// Copies the rows of [source] into [target] (`dartisan db:transfer`).
///
/// The target's schema comes from the application's [migrations] (run on
/// it unless [migrate] is false), so each database gets its own dialect's
/// column types instead of a translation of the source's. Tables are copied
/// parents first (from the target's foreign keys), all in one target
/// transaction: a failure leaves the target as it was. Values are adapted
/// to the target's column types, and PostgreSQL sequences continue after
/// the copied ids.
///
/// The source is read in one transaction, as it was at one moment, while the
/// application goes on writing to it: an order never comes without its
/// customer. On PostgreSQL what would empty a table for that transaction (a
/// `TRUNCATE`, a migration that writes it anew) waits until the copy has ended.
/// On MySQL and MariaDB that takes tables of InnoDB and a connection at
/// `REPEATABLE READ`, which is the servers' default (`isolation_level` of its
/// options; `db:transfer` sees to it). The target is written at that level
/// whatever its options say, but for a transaction of the caller there, which
/// keeps its own.
final class DatabaseTransfer {
  /// Copies every table of [source] into [target], [chunk] rows at a time,
  /// running [migrations] on the target first when [migrate].
  DatabaseTransfer({
    required this.source,
    required this.target,
    required this.migrations,
    this.migrate = true,
    this.truncate = false,
    this.tables,
    this.chunk = 500,
    this.log,
  });

  /// The database read.
  final DatabaseManager source;

  /// The database written.
  final DatabaseManager target;

  /// The migrations creating the target's tables.
  final List<Migration> migrations;

  /// Whether the target is migrated first.
  final bool migrate;

  /// Empty the target tables first (otherwise they must be empty).
  final bool truncate;

  /// Only these tables (all shared tables when null).
  final Set<String>? tables;

  /// Rows copied per batch.
  final int chunk;

  /// Receives progress lines.
  final void Function(String line)? log;

  /// The ledger of each database: never copied.
  static const String ledger = 'migrations';

  /// Copies the data, or only reports what it would copy when [dryRun].
  ///
  /// Called inside a transaction of the caller on [source], it reads as that
  /// transaction does: with PostgreSQL's default, `READ COMMITTED`, each query
  /// sees what was written before it, and the tables are not of one moment. Nor
  /// are they kept from a `TRUNCATE` there: `LOCK TABLE ... IN ACCESS SHARE
  /// MODE` does that, before the first query of the transaction.
  Future<TransferReport> run({bool dryRun = false}) async {
    final writer = dryRun ? target : _writer();
    try {
      // Another for each run: what it reads with is its own.
      return await DatabaseTransfer(
        source: source,
        target: writer,
        migrations: migrations,
        migrate: migrate,
        truncate: truncate,
        tables: tables,
        chunk: chunk,
        log: log,
      )._run(dryRun: dryRun);
    } finally {
      if (!identical(writer, target)) {
        try {
          await writer.closeAll();
        } on Object {
          // What the run says counts.
        }
      }
    }
  }

  /// [target], or a connection beside it where its transactions may not be at
  /// `REPEATABLE READ`: on MySQL a row could be written then behind the last
  /// look at its table.
  DatabaseManager _writer() {
    final config = target.config.connections[target.config.defaultConnection]!;
    return !target.dialectOf().isMySqlFamily ||
            target.inTransaction ||
            config.options['isolation_level'] == 'REPEATABLE READ'
        ? target
        // ignore: invalid_use_of_internal_member
        : target.beside(_atRepeatableRead(config));
  }

  Future<TransferReport> _run({required bool dryRun}) async {
    // What the callback writes is no part of a transaction of the copy.
    final log = this.log;
    _tell = log == null ? null : Zone.current.bindUnaryCallback(log);
    final report = TransferReport();
    if (migrate && !dryRun) {
      report.migrated.addAll(await Migrator(target, migrations).run());
    }
    return _atOneMoment(
      () => _transfer(report, dryRun: dryRun),
      reads: dryRun ? null : _shared,
    );
  }

  /// The tables to be copied, of those that both databases have.
  Future<Set<String>> _shared() async {
    final inTarget = (await SchemaBuilder(
      await target.executor(),
    ).getTables()).toSet();
    final inSource = await SchemaBuilder(await source.executor()).getTables();
    return {
      for (final table in inSource)
        if (table != ledger &&
            inTarget.contains(table) &&
            (tables?.contains(table) ?? true))
          table,
    };
  }

  /// Runs [body], for which all tables of the source stay as they are when it
  /// reads the first one. A caller's own transaction on the source is used as
  /// it is. Once [body] is done, nothing that befalls the source undoes it.
  ///
  /// For PostgreSQL [reads] tells the tables whose rows it reads: one that a
  /// `TRUNCATE` or some `ALTER TABLE` makes anew is empty for a transaction
  /// that began to read before, so they are kept from it, as `pg_dump` does.
  Future<T> _atOneMoment<T>(
    Future<T> Function() body, {
    Future<Set<String>> Function()? reads,
  }) async {
    if (source.inTransaction) {
      return _keepingSettings(source, body, isOver: true);
    }
    final dialect = source.dialectOf();
    final journal = dialect == SqlDialect.sqlite
        ? (await source.select('PRAGMA journal_mode')).first.values.first
        : null;
    if (journal == 'wal') {
      return _besideWriters(body);
    }
    if (const {'delete', 'truncate', 'persist'}.contains(journal)) {
      _tell?.call(
        'The source file is not in WAL mode: whoever writes to it waits until '
        'the copy has ended, or fails with "database is locked".',
      );
    }
    final tables = dialect == SqlDialect.postgres
        ? await reads?.call() ?? const <String>{}
        : const <String>{};
    (T,)? done;
    try {
      return await source.transaction(() async {
        if (dialect == SqlDialect.postgres) {
          final executor = await source.executor();
          await executor.execute(
            'SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY',
          );
          if (tables.isNotEmpty) {
            // Before the first query, with which it begins to read.
            await executor.execute(
              'LOCK TABLE ${tables.map(_pgQuote).join(', ')} '
              'IN ACCESS SHARE MODE',
            );
          }
        }
        final result = await body();
        done = (result,);
        return result;
      });
    } on Object {
      // It has only read: how it ends changes nothing.
      if (done case (final result,)) {
        return result;
      }
      rethrow;
    }
  }

  /// [body] in a transaction on a connection of its own to the SQLite file of
  /// [source]. `source.transaction` takes the lock of the one writer, and would
  /// keep the application from writing until the copy has ended; after a plain
  /// `BEGIN` on that connection, what the program writes there meanwhile would
  /// be part of the transaction, and gone with it.
  Future<T> _besideWriters<T>(Future<T> Function() body) async {
    // ignore: invalid_use_of_internal_member
    final reader = _reader = source.beside();
    try {
      await reader.statement('BEGIN');
      return await body();
    } finally {
      _reader = source;
      try {
        await reader.closeAll();
      } on Object {
        // The transaction has only read: what [body] says counts.
      }
    }
  }

  /// [log], as the caller of [run] would call it.
  void Function(String line)? _tell;

  /// The connection that the rows are read on: that of [source], but for a file
  /// of SQLite in WAL mode.
  late DatabaseManager _reader = source;

  Future<TransferReport> _transfer(
    TransferReport report, {
    required bool dryRun,
  }) async {
    final sourceSchema = SchemaBuilder(await _reader.executor());
    final targetSchema = SchemaBuilder(await target.executor());
    final sourceTables = (await sourceSchema.getTables())
        .where((t) => t != ledger && !t.startsWith('sqlite_'))
        .toSet();
    final wanted = tables;
    if (dryRun) {
      // The target may not be migrated yet: report what the source has.
      for (final table in (wanted ?? sourceTables).toList()..sort()) {
        report.rows[table] = await _reader.table(table).count();
      }
      if (migrate) {
        report.notes.add('the target would be migrated first');
      }
      return report;
    }
    final targetTables = (await targetSchema.getTables()).toSet();
    var names = sourceTables.intersection(targetTables);
    if (wanted != null) {
      final unknown = wanted.difference(names);
      if (unknown.isNotEmpty) {
        throw StateError('Not in both databases: ${unknown.join(', ')}.');
      }
      names = wanted;
    }
    for (final missing in sourceTables.difference(targetTables)) {
      report.notes.add(
        '$missing: not in the target (no migration creates it); skipped',
      );
    }
    final order = await _parentsFirst(names);
    final columns = <String, List<ColumnInfo>>{};
    final sourceColumns = <String, List<ColumnInfo>>{};
    final counters = <String, Map<String, _LastGiven>>{};
    for (final table in order) {
      columns[table] = await targetSchema.getColumns(table);
      sourceColumns[table] = await sourceSchema.getColumns(table);
      // Before the rows: once these are copied, the source may be lost.
      counters[table] = {
        for (final c in sourceColumns[table]!)
          if (c.autoIncrement) c.name: ?await _lastGiven(table, c.name),
      };
      final dropped = sourceColumns[table]!
          .map((c) => c.name)
          .toSet()
          .difference(columns[table]!.map((c) => c.name).toSet());
      if (dropped.isNotEmpty) {
        report.notes.add(
          '$table: ${dropped.join(', ')} not in the target; not copied',
        );
      }
      // A plain source column whose target column is generated: the
      // target computes it, and the source's values are not copied.
      final generated = {
        for (final c in columns[table]!)
          if (c.generation != null) c.name,
      };
      final computed = [
        for (final c in sourceColumns[table]!)
          if (c.generation == null && generated.contains(c.name)) c.name,
      ];
      if (computed.isNotEmpty) {
        report.notes.add(
          '$table: ${computed.join(', ')} generated in the target; not copied',
        );
      }
    }

    if (_reader.dialectOf() == SqlDialect.postgres) {
      await _usePlainTexts(await _reader.executor());
    }
    final dialect = target.dialectOf();
    var deferred = const <(String, String)>[];
    Object? mode;
    final given = <String, BigInt>{};
    final ofCaller = target.inTransaction;
    if (dialect.isMySqlFamily && !ofCaller) {
      await _refuseUnlessFree(order);
      await _countBefore(order, counters, columns, report.notes);
    }
    await _keepingSettings(
      target,
      () => target.transaction(() async {
        final executor = await target.executor();
        // Only now nobody can add a row that would be between the copied ones, or
        // before the tables are emptied: SQLite has one writer, and on PostgreSQL
        // a new foreign key value needs a lock on its parent.
        if (dialect == SqlDialect.postgres && order.isNotEmpty) {
          await executor.execute(
            'LOCK TABLE ${order.map(_pgQuote).join(', ')} IN EXCLUSIVE MODE',
          );
        }
        await _refuseUnlessFree(order);
        // Order already respects foreign keys; on SQLite and MySQL checks
        // are also relaxed for cycles and self-references.
        switch (dialect) {
          case SqlDialect.sqlite:
            await executor.execute('PRAGMA defer_foreign_keys = ON');
          case SqlDialect.mysql || SqlDialect.mariadb:
            // An id of 0 would be a new number otherwise, and a connection that is
            // not strict cuts a text that is too long and says nothing.
            mode = (await executor.select('SELECT @@SESSION.sql_mode AS mode'))
                .single['mode'];
            await executor.execute(
              'SET FOREIGN_KEY_CHECKS = 0, SESSION sql_mode = '
              "CONCAT_WS(',', NULLIF(@@SESSION.sql_mode, ''), "
              "'STRICT_ALL_TABLES', 'NO_AUTO_VALUE_ON_ZERO')",
            );
          case SqlDialect.postgres:
            if (_reader.dialectOf() == SqlDialect.postgres) {
              await _usePlainTexts(executor);
            }
            // Checked per statement otherwise: a self-reference to a later
            // row (or a cycle) would fail between chunks.
            deferred = await _deferForeignKeys(executor, order.toSet());
        }
        Future<void> copy() async {
          if (truncate) {
            for (final table in order.reversed) {
              await target.table(table).delete();
            }
          }
          for (final table in order) {
            report.rows[table] = await _copy(
              await _rowsOf(table, order.toSet()),
              table,
              sourceColumns[table]!,
              columns[table]!,
              dialect,
              report.notes,
            );
            _tell?.call('$table: ${report.rows[table]} row(s)');
          }
          if (dialect.isMySqlFamily) {
            // It has no lock for a table inside a transaction: whoever wrote to
            // one meanwhile is found now, and nobody does before the end.
            for (final table in order) {
              final rows = await target.table(table).sharedLock().count();
              if (rows != report.rows[table]) {
                throw StateError(
                  '$table of the target has $rows row(s) after '
                  '${report.rows[table]} were copied: somebody else writes to '
                  'it. Nothing was copied.',
                );
              }
            }
          }
          if (dialect != SqlDialect.postgres) {
            for (final table in order) {
              final last = await _beyondCopied(
                table,
                counters[table]!,
                columns[table]!,
              );
              // MySQL may count from there already: see [_countBefore].
              if (last != null &&
                  (!dialect.isMySqlFamily ||
                      await _nextOfMySql(target, table) != last + BigInt.one)) {
                given[table] = last;
              }
            }
          }
          if (dialect == SqlDialect.sqlite) {
            for (final MapEntry(key: table, value: last) in given.entries) {
              await executor.execute(
                'DELETE FROM sqlite_sequence WHERE name = ?',
                [table],
              );
              await executor.execute(
                'INSERT INTO sqlite_sequence (name, seq) VALUES (?, ?)',
                [table, last.toInt()],
              );
            }
          }
        }

        if (dialect.isMySqlFamily) {
          final before =
              "SET FOREIGN_KEY_CHECKS = 1, SESSION sql_mode = '$mode'";
          // Also after an error: inside a transaction of the caller, which may
          // go on, the checks would stay off for its next writes. Outside one
          // the driver closes the connection with the transaction.
          try {
            await copy();
          } catch (_) {
            try {
              await CancellationToken.uncancellable(
                () => executor.execute(before),
              );
            } on Object {
              // The transaction has ended, or the connection is lost: the
              // first error says why.
            }
            rethrow;
          }
          await executor.execute(before);
        } else {
          await copy();
        }
        if (dialect == SqlDialect.postgres) {
          // In a transaction of the caller only those of the copied tables are
          // its business: a row of another one may still wait for its parent.
          final waiting = ofCaller
              ? await _deferrable(executor, order)
              : const <_Constraint>[];
          // Check every deferred key now, then restore the definitions.
          if (!ofCaller) {
            await executor.execute('SET CONSTRAINTS ALL IMMEDIATE');
          } else if (waiting.isNotEmpty) {
            await executor.execute(
              'SET CONSTRAINTS ${waiting.map((c) => c.name).join(', ')} '
              'IMMEDIATE',
            );
          }
          for (final (table, constraint) in deferred) {
            await executor.execute(
              'ALTER TABLE ${_pgQuote(table)} ALTER CONSTRAINT '
              '${_pgQuote(constraint)} NOT DEFERRABLE',
            );
          }
          await _deferAgain([
            for (final c in waiting)
              if (c.deferred && !deferred.contains((c.table, c.key))) c.name,
          ], report.notes);
          for (final table in order) {
            await _resetSequences(
              executor,
              table,
              columns[table]!,
              counters[table]!,
            );
          }
        }
      }),
    );
    if (dialect.isMySqlFamily) {
      await _countOn(given, report);
    }
    return report;
  }

  /// An error where the [tables] of the target may not be written: they have
  /// rows, or to empty them would change those of others.
  Future<void> _refuseUnlessFree(List<String> tables) async {
    if (!truncate) {
      final filled = [
        for (final table in tables)
          if (await target.table(table).count() > 0) table,
      ];
      if (filled.isNotEmpty) {
        throw StateError(
          'The target already has rows in ${filled.join(', ')}; pass '
          '--truncate to replace them.',
        );
      }
      return;
    }
    final others = await _changedByDelete(tables.toSet());
    if (others.isNotEmpty) {
      throw StateError(
        'Emptying the target tables would also delete or change rows of '
        '${others.join(', ')}, which would not be copied (ON DELETE '
        'CASCADE, SET NULL or SET DEFAULT). Copy these tables too, or '
        'empty them yourself. No row was changed.',
      );
    }
  }

  /// Has MySQL go on after the last ids of the source ([counters]) before a row
  /// is copied, where the last row is gone there. It takes the id of an insert
  /// before that waits for the copy: a row that comes as it ends had the id of a
  /// deleted one otherwise. Everywhere else the rows do it, and nobody waits for
  /// the lock of an `ALTER TABLE`, as long as somebody reads the table.
  Future<void> _countBefore(
    List<String> tables,
    Map<String, Map<String, _LastGiven>> counters,
    Map<String, List<ColumnInfo>> columns,
    List<String> notes,
  ) async {
    for (final table in tables) {
      for (final column in columns[table]!.where((c) => c.autoIncrement)) {
        final last = counters[table]![column.name];
        if (last == null ||
            last.down ||
            last.id < await _nextOfMySql(target, table)) {
          continue;
        }
        final rows = await _rowsOf(table, tables.toSet());
        final highest = await rows().max(column.name);
        if (highest != null && last.id <= _bigint(highest)) {
          continue;
        }
        try {
          await target.statement(_countFrom(table, last.id + BigInt.one));
        } on QueryException catch (refused) {
          // It is tried once more after the copy: too late for such a row.
          notes.add(
            '$table: the next id could not be set to ${last.id + BigInt.one} '
            'before the copy (${refused.previous}); a row that somebody else '
            'wrote meanwhile may have the id of one that is deleted in the '
            'source',
          );
        }
      }
    }
  }

  String _countFrom(String table, BigInt next) =>
      'ALTER TABLE ${target.grammarFor(null).wrap(table)} '
      'AUTO_INCREMENT = $next';

  /// The id that the next row of [table] gets in the MySQL of [db]; 1 without a
  /// column for it.
  static Future<BigInt> _nextOfMySql(DatabaseManager db, String table) async {
    // Not from information_schema, which MySQL 8 remembers for a day.
    final made = await db.select(
      'SHOW CREATE TABLE ${db.grammarFor(null).wrap(table)}',
    );
    final next = RegExp(
      r'^\).*?\bAUTO_INCREMENT=(\d+)',
      multiLine: true,
    ).firstMatch('${made.first.values.last}');
    return next == null ? BigInt.one : BigInt.parse(next[1]!);
  }

  /// Has MySQL go on after the ids [given] in the source where it does not yet:
  /// it counts from further, as with the rows that were deleted for the copy,
  /// or [_countBefore] could not. It ends a transaction for that, so it comes
  /// last, and is left to a caller who has one open.
  Future<void> _countOn(
    Map<String, BigInt> given,
    TransferReport report,
  ) async {
    for (final MapEntry(key: table, value: last) in given.entries) {
      final sql = _countFrom(table, last + BigInt.one);
      Object? error;
      if (!target.inTransaction) {
        try {
          await target.statement(sql);
          continue;
        } on QueryException catch (refused) {
          error = refused.previous;
        }
      }
      report.notes.add(
        '$table: the next id was ${last + BigInt.one} in the source, and is '
        'lower here; run $sql${error == null ? '' : ' ($error)'}',
      );
    }
  }

  /// The last id that the source gave to a row of [table], where it is beyond
  /// those that were copied: its row is gone, and no other one may have it.
  /// [given] has the last ids of the source by column, and [to] are the columns
  /// of the target.
  Future<BigInt?> _beyondCopied(
    String table,
    Map<String, _LastGiven> given,
    List<ColumnInfo> to,
  ) async {
    for (final column in to.where((c) => c.autoIncrement)) {
      final last = given[column.name];
      if (last == null || last.down) {
        continue;
      }
      final copied = await target.table(table).max(column.name);
      if (copied == null || last.id > _bigint(copied)) {
        return last.id;
      }
    }
    return null;
  }

  /// The last id that the source gave to [column] of [table], as its counter
  /// has it; null where it has none, or has given none.
  Future<_LastGiven?> _lastGiven(String table, String column) async {
    final BigInt? id;
    var down = false;
    switch (_reader.dialectOf()) {
      case SqlDialect.sqlite:
        final rows = await _reader.select(
          'SELECT seq FROM sqlite_sequence WHERE name = ?',
          [table],
        );
        id = rows.isEmpty ? null : BigInt.tryParse('${rows.first['seq']}');
      case SqlDialect.postgres:
        // NULL for a role that may not read the sequence. The names of others
        // are only compared: one in a schema that is closed to the role is an
        // error as a `regclass`.
        final rows = await _reader.select(
          'SELECT s.last_value::text AS seq, s.increment_by < 0 AS down '
          'FROM pg_sequences s WHERE (s.schemaname, s.sequencename) = '
          '(SELECT n.nspname, c.relname FROM pg_class c '
          'JOIN pg_namespace n ON n.oid = c.relnamespace '
          'WHERE c.oid = pg_get_serial_sequence(?, ?)::regclass)',
          [_pgQuote(table), column],
        );
        id = rows.isEmpty ? null : BigInt.tryParse('${rows.first['seq']}');
        down = rows.isNotEmpty && rows.first['down'] == true;
      case SqlDialect.mysql || SqlDialect.mariadb:
        final next = await _nextOfMySql(_reader, table);
        id = next == BigInt.one ? null : next - BigInt.one;
    }
    return id == null ? null : (id: id, down: down);
  }

  /// Has PostgreSQL write a value as a text, or read one, in the same form on
  /// both sides until the transaction ends. A role, a database or a server may
  /// have settings of its own: a day is a month then on the other side, a
  /// number ends early, and an amount has other signs.
  static Future<void> _usePlainTexts(QueryExecutor executor) => executor.select(
    "SELECT set_config('DateStyle', 'ISO, YMD', true) AS dates, "
    "set_config('IntervalStyle', 'postgres', true) AS intervals, "
    "set_config('extra_float_digits', '3', true) AS digits, "
    "set_config('lc_monetary', 'C', true) AS amounts",
  );

  /// Runs [body], after which a transaction of the caller on [db] has the
  /// settings again that [_usePlainTexts] changes in it. Where that fails after
  /// [body] has ended well, the transaction of [db] is lost: an error, unless
  /// what [body] did [isOver] and stays. Then the caller hears of it with the
  /// next statement there.
  static Future<T> _keepingSettings<T>(
    DatabaseManager db,
    Future<T> Function() body, {
    bool isOver = false,
  }) async {
    if (!db.inTransaction || db.dialectOf() != SqlDialect.postgres) {
      return body();
    }
    const names = [
      'DateStyle',
      'IntervalStyle',
      'extra_float_digits',
      'lc_monetary',
    ];
    final executor = await db.executor();
    final before = (await executor.select(
      "SELECT ${names.map((name) => "current_setting('$name') AS \"$name\"").join(', ')}",
    )).single;
    Future<void> putBack() => executor.select(
      "SELECT ${[for (final (i, name) in names.indexed) "set_config('$name', \$${i + 1}, true) AS \"$name\""].join(', ')}",
      [for (final name in names) before[name]],
    );
    final T result;
    try {
      result = await body();
    } on Object {
      try {
        await CancellationToken.uncancellable(putBack);
      } on Object {
        // The transaction has failed, or the connection is lost: the first
        // error says why.
      }
      rethrow;
    }
    try {
      await putBack();
    } on Object {
      if (!isOver) {
        rethrow;
      }
    }
    return result;
  }

  /// The constraints of [tables] in PostgreSQL that can wait for the end of a
  /// transaction, and with [truncate] the foreign keys of others to them: a
  /// deleted row is looked for there.
  Future<List<_Constraint>> _deferrable(
    QueryExecutor executor,
    List<String> tables,
  ) async {
    if (tables.isEmpty) {
      return const [];
    }
    final of = [for (var i = 1; i <= tables.length; i++) 'to_regclass(\$$i)']
        .join(', ');
    return [
      for (final row in await executor.select(
        "SELECT format('%I.%I', n.nspname, c.conname) AS name, "
        'c.conname::text AS key, t.relname::text AS of, '
        'c.condeferred AS deferred FROM pg_constraint c '
        'JOIN pg_namespace n ON n.oid = c.connamespace '
        'JOIN pg_class t ON t.oid = c.conrelid '
        'WHERE c.condeferrable AND (c.conrelid IN ($of)'
        '${truncate ? ' OR c.confrelid IN ($of)' : ''})',
        [for (final table in tables) _pgQuote(table)],
      ))
        (
          name: row['name']! as String,
          table: row['of']! as String,
          key: row['key']! as String,
          deferred: row['deferred']! as bool,
        ),
    ];
  }

  /// Has PostgreSQL check the constraints [names] at the end of the caller's
  /// transaction again, as they are defined. A name may stand for one of another
  /// table too, which cannot wait: that is one of the [notes], and no reason to
  /// undo the copy.
  Future<void> _deferAgain(List<String> names, List<String> notes) async {
    Future<Object?> defer(List<String> names) async {
      try {
        // A savepoint, or the transaction would be lost with an error.
        await target.transaction(
          () =>
              target.statement('SET CONSTRAINTS ${names.join(', ')} DEFERRED'),
        );
        return null;
      } on QueryException catch (error) {
        return error.previous;
      }
    }

    if (names.isEmpty || await defer(names) == null) {
      return;
    }
    for (final name in names) {
      if (await defer([name]) case final error?) {
        notes.add(
          '$name is checked with each statement until the transaction ends, '
          'and no longer at its end ($error)',
        );
      }
    }
  }

  /// The rows of [table] of the source, without those of the tables of
  /// [copied] that inherit from it or are its partitions: PostgreSQL gives
  /// these with it, and they are copied with their own table.
  Future<QueryBuilder Function()> _rowsOf(
    String table,
    Set<String> copied,
  ) async {
    if (_reader.dialectOf() != SqlDialect.postgres) {
      return () => _reader.table(table);
    }
    final heirs = await _reader.select(
      'WITH RECURSIVE heir(id) AS (SELECT inhrelid FROM pg_inherits '
      'WHERE inhparent = to_regclass(?) UNION SELECT i.inhrelid '
      'FROM pg_inherits i JOIN heir ON i.inhparent = heir.id) '
      'SELECT c.oid::bigint AS id, c.relname::text AS name FROM heir '
      'JOIN pg_class c ON c.oid = heir.id '
      'JOIN pg_namespace n ON n.oid = c.relnamespace '
      'WHERE n.nspname = current_schema()',
      [_pgQuote(table)],
    );
    final apart = [
      for (final heir in heirs)
        if (copied.contains(heir['name'])) heir['id'],
    ];
    return apart.isEmpty
        ? () => _reader.table(table)
        : () => _reader
              .table(table)
              .whereRaw('tableoid NOT IN (${apart.join(', ')})');
  }

  Future<int> _copy(
    QueryBuilder Function() rowsOf,
    String table,
    List<ColumnInfo> from,
    List<ColumnInfo> to,
    SqlDialect dialect,
    List<String> notes,
  ) async {
    // The target computes its generated columns and refuses a value for
    // them; a generated source column is read like any other.
    final types = {
      for (final c in to)
        if (c.generation == null) c.name: c.type,
    };
    final shared = [
      for (final c in from)
        if (types.containsKey(c.name)) c,
    ];
    if (shared.isEmpty) {
      return 0;
    }
    final names = [for (final c in shared) c.name];
    final written = {
      if (_reader.dialectOf() == SqlDialect.postgres)
        for (final c in shared)
          if (!_isRead(c.type, types[c.name]!)) c.name,
    };
    // SQLite has none: a column that is called `BIT` there holds any value.
    final hasBits = _reader.dialectOf() != SqlDialect.sqlite;
    final keys = [
      for (final c in from)
        if (c.primary) c,
    ];
    // A page begins behind the last key of the one before it. With an offset
    // the server reads all that comes before once more for each page.
    final key = await _pageKey(table, keys);
    final grammar = _reader.grammarFor(null);
    final texts = {
      for (final c in from)
        if (written.contains(c.name))
          c.name: _whole('${_pgQuote(c.name)}::text', c.type)
        else if (_mayBeText(c.type)
            ? types.containsKey(c.name) || key.contains(c.name)
            // SQLite keeps a text in a column of numbers too, but not in the
            // one that is the rowid.
            : _reader.dialectOf() == SqlDialect.sqlite &&
                  key.contains(c.name) &&
                  (key.length > 1 || c.type.toLowerCase() != 'integer'))
          // Behind a key that was read as another kind of value there would be
          // other rows.
          c.name: key.contains(c.name)
              ? _whole(grammar.wrap(c.name), c.type)
              : _kindFor(types[c.name]!, grammar.wrap(c.name), c.type),
    };
    // The column itself: what is selected under its name has no index.
    String ofTable(String column) => '$table.$column';
    final batch = (30000 ~/ names.length).clamp(1, chunk);
    // Those with numbers, which the target may change.
    final looked = [
      for (final c in shared)
        if (switch (dialect) {
          SqlDialect.postgres => false,
          SqlDialect.sqlite =>
            !_isOfTexts(types[c.name]!) || _numberType.hasMatch(c.type),
          _ =>
            _numberType.hasMatch(types[c.name]!) ||
                _wholeType.hasMatch(types[c.name]!),
        })
          c.name,
    ];
    final rounded = <String, int>{}, noNumbers = <String, int>{};
    void look(String column, Object? value) {
      final type = types[column]!;
      if (dialect == SqlDialect.sqlite) {
        if (value is double && value.isNaN) {
          noNumbers[column] = (noNumbers[column] ?? 0) + 1;
        } else if (value is String && _isRounded(value, type)) {
          rounded[column] = (rounded[column] ?? 0) + 1;
        }
      } else if (_isOtherNumber(value, type)) {
        throw StateError(
          '$table: "$column" has the value $value in the source, and MySQL '
          'would write another number into its column of $type. Nothing was '
          'copied.',
        );
      }
    }

    int done(int copied) {
      for (final MapEntry(:key, :value) in rounded.entries) {
        notes.add(
          '$table: $value number(s) in $key have more digits than SQLite keeps '
          'in a column of ${types[key]}; the nearest ones were written',
        );
      }
      for (final MapEntry(:key, :value) in noNumbers.entries) {
        notes.add('$table: $value NaN in $key, which SQLite holds as NULL');
      }
      return copied;
    }

    // Those of a key are read as SQLite holds them, and get their kind here.
    final ofKey = !hasBits && dialect != SqlDialect.sqlite
        ? key.toSet()
        : const <String>{};
    Object? adapted(ColumnInfo column, Object? value) {
      final into = types[column.name]!;
      if (ofKey.contains(column.name)) {
        value = _ofKind(into, value, '$table: "${column.name}"');
      }
      Object? sent;
      try {
        sent = adaptValue(
          value,
          into,
          dialect,
          from: hasBits ? column.type : null,
        );
      } on JsonUnsupportedObjectError {
        sent = value;
      }
      return switch (sent) {
        null ||
        bool() ||
        num() ||
        BigInt() ||
        String() ||
        DateTime() ||
        Uint8List() => sent,
        // A list of dates, of times or of a type that the driver does not read.
        _ => throw StateError(
          '$table: "${column.name}" is a list of values that db:transfer cannot '
          'write into a column of $into. Nothing was copied.',
        ),
      };
    }

    // Before the rows: once these are copied, the source may be lost.
    await _tellZeroDates(table, shared, notes);
    var copied = 0;
    List<Object?>? last;
    var offset = 0;
    // The key of a page is beyond that of each one before it. It is compared
    // with the key of page 1, then 2, 4, 8 and so on: pages that go round meet
    // it again, however many they are.
    List<Object?>? seen;
    var page = 0;
    while (true) {
      var query = rowsOf().select([
        for (final name in {...names, ...key})
          if (!texts.containsKey(name)) name,
      ]);
      for (final MapEntry(key: name, value: sql) in texts.entries) {
        query = query.selectRaw('$sql AS ${grammar.wrap(name)}');
      }
      if (key.isNotEmpty) {
        for (final column in key) {
          query = query.orderBy(ofTable(column));
        }
        if (last != null) {
          query = _behind(query, key, last);
        }
      } else {
        for (final column in keys) {
          query = query.orderBy(ofTable(column.name));
        }
        // Rows of tables that inherit from this one may share a key with it.
        if (keys.isEmpty || _reader.dialectOf() == SqlDialect.postgres) {
          query = query.orderByRaw(_anyOrder(from));
        }
        query = query.offset(offset);
      }
      final rows = await query.limit(chunk).get();
      if (rows.isEmpty) {
        return done(copied);
      }
      final converted = [
        for (final row in rows)
          {
            for (final column in shared)
              column.name: adapted(column, row[column.name]),
          },
      ];
      if (looked.isNotEmpty) {
        for (final row in converted) {
          for (final name in looked) {
            look(name, row[name]);
          }
        }
      }
      for (var i = 0; i < converted.length; i += batch) {
        final end = i + batch > converted.length ? converted.length : i + batch;
        await target.table(table).insert(converted.sublist(i, end));
      }
      copied += rows.length;
      offset += rows.length;
      last = [for (final column in key) rows.last[column]];
      if (rows.length < chunk) {
        return done(copied);
      }
      if (key.isNotEmpty) {
        if (seen != null && _isSameKey(seen, last)) {
          throw StateError(
            '$table: the source gives the rows up to the key '
            '${last.join(', ')} again and again. Nothing was copied.',
          );
        }
        page++;
        if (page & (page - 1) == 0) {
          seen = last;
        }
      }
    }
  }

  static bool _isSameKey(List<Object?> one, List<Object?> other) {
    for (final (i, value) in one.indexed) {
      final beside = other[i];
      if (value is Uint8List && beside is Uint8List
          ? base64.encode(value) != base64.encode(beside)
          : value != beside) {
        return false;
      }
    }
    return true;
  }

  /// Notes the dates of MySQL in [columns] of [table] that are none, such as
  /// `0000-00-00`: they are read as NULL, here and by the application.
  Future<void> _tellZeroDates(
    String table,
    List<ColumnInfo> columns,
    List<String> notes,
  ) async {
    final dates = [
      for (final c in columns)
        if (RegExp('^(date|timestamp)').hasMatch(c.type)) c.name,
    ];
    if (!_reader.dialectOf().isMySqlFamily || dates.isEmpty) {
      return;
    }
    final wrap = _reader.grammarFor(null).wrap;
    final counts = (await _reader.select(
      'SELECT ${[for (final (i, name) in dates.indexed) 'SUM(MONTH(${wrap(name)}) = 0 OR DAYOFMONTH(${wrap(name)}) = 0) AS n$i'].join(', ')} '
      'FROM ${wrap(table)}',
    )).single;
    for (final (i, name) in dates.indexed) {
      final count = num.parse('${counts['n$i'] ?? 0}').toInt();
      if (count > 0) {
        notes.add(
          '$table: $count date(s) in $name without a month or a day '
          '(0000-00-00) were copied as NULL',
        );
      }
    }
  }

  /// Whether a column of the source of [type] may hold a text.
  bool _mayBeText(String type) => _reader.dialectOf() == SqlDialect.sqlite
      ? !_isPlain(type)
      : _textTypes.hasMatch(type);

  static final RegExp _textTypes = RegExp(
    r'^((var)?char|(tiny|medium|long)?text|enum|set\b|name)',
    caseSensitive: false,
  );

  /// The SQL [value] of a column of the source, as a column of [into] needs it.
  /// SQLite holds a text in a column of bytes, as PHP writes them, and bytes in
  /// one of text. PostgreSQL reads the first as an escape, `\x41` as one byte,
  /// and makes `\x6162` of the second; nor need the first be UTF-8.
  String _kindFor(String into, String value, String from) {
    final type = into.toLowerCase();
    if (_reader.dialectOf() != SqlDialect.sqlite ||
        target.dialectOf() == SqlDialect.sqlite) {
      return _whole(value, from);
    }
    if (_byteType.hasMatch(type)) {
      return "CASE typeof($value) WHEN 'text' THEN CAST($value AS BLOB) "
          'ELSE $value END';
    }
    return _whole(
      value,
      from,
      _textTypes.hasMatch(type)
          ? "CASE typeof($value) WHEN 'blob' THEN CAST($value AS TEXT) "
                'ELSE $value END'
          : value,
    );
  }

  /// [value] of SQLite as [_kindFor] would read it for a column of [into]; an
  /// error that names [where] for bytes that are no text.
  static Object? _ofKind(String into, Object? value, String where) {
    final type = into.toLowerCase();
    if (value is String && _byteType.hasMatch(type)) {
      return utf8.encode(value);
    }
    if (value is Uint8List && _textTypes.hasMatch(type)) {
      try {
        // It drops one byte order mark: not that of the value.
        return utf8.decode([0xEF, 0xBB, 0xBF, ...value]);
      } on FormatException {
        throw StateError(
          '$where has bytes in the source that are no text, and the target has '
          'a column of $into. Nothing was copied.',
        );
      }
    }
    return value;
  }

  /// The SQL [text] of a column of the source of [type], so that the driver
  /// gives all of it. Of a text that begins with a byte order mark (U+FEFF) it
  /// drops that one, and behind a key without it the next page has rows that
  /// were read before: such a text is read with one more.
  ///
  /// SQLite reads [as] then, if it is not [text]. What sorts before such a text,
  /// as all numbers and nearly all texts do, is read as it is: that is one
  /// comparison for a row.
  String _whole(String text, String type, [String? as]) =>
      switch (_reader.dialectOf()) {
        SqlDialect.sqlite =>
          'CASE WHEN $text < char(65279) COLLATE BINARY THEN $text '
              "WHEN typeof(${as ?? text}) = 'text' "
              'AND unicode(${as ?? text}) = 65279 '
              'THEN substr(${as ?? text}, 1, 1) || ${as ?? text} '
              'ELSE ${as ?? text} END',
        SqlDialect.postgres =>
          // A `char(n)` stays one, or it loses its blanks.
          'CASE WHEN ascii($text::text) = 65279 '
              'THEN (left($text::text, 1) || $text)::'
              '${type == 'character' ? 'bpchar' : 'text'} ELSE $text END',
        SqlDialect.mysql || SqlDialect.mariadb =>
          "IF(HEX(LEFT(CONVERT($text USING utf8mb4), 1)) = 'EFBBBF', "
              'CONCAT(LEFT($text, 1), $text), $text)',
      };

  /// The columns of the primary key of [table], as its index has them, where
  /// `>` and `ORDER BY` agree on what follows a key that was read; empty where
  /// they may not, or without a key ([keys] are its columns in the order of
  /// the table).
  Future<List<String>> _pageKey(String table, List<ColumnInfo> keys) async {
    final dialect = _reader.dialectOf();
    final sqlite = dialect == SqlDialect.sqlite;
    // The rowid itself, which is never NULL. An `INT PRIMARY KEY` may be.
    if (sqlite &&
        keys.length == 1 &&
        keys.single.type.toLowerCase() == 'integer') {
      return [keys.single.name];
    }
    // SQLite takes a NULL in a key, and `>` finds no row beside one. It
    // compares every other value as it gave it. MySQL sorts an ENUM by its
    // number and compares it as text, and a DECIMAL with a text as a double: a
    // row would be missing.
    if (keys.any((c) => sqlite ? c.nullable : !_isIntegerOrText(c.type))) {
      return const [];
    }
    // Nor where the key has another collation than its column, which is the one
    // that `>` goes by: in a column without case 'a' and 'A' are one then.
    if (sqlite) {
      final made = await _reader.select(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?",
        [table],
      );
      if (made.any((row) => _collatedKey.hasMatch('${row['sql']}'))) {
        return const [];
      }
    }
    // PostgreSQL is asked for one column too: see below.
    if (keys.length < 2 && dialect != SqlDialect.postgres) {
      return [for (final c in keys) c.name];
    }
    final rows = switch (dialect) {
      SqlDialect.sqlite => await _reader.select(
        'SELECT name FROM pragma_table_info(?) WHERE pk > 0 ORDER BY pk',
        [table],
      ),
      SqlDialect.postgres => await _reader.select(
        // Not of a table that others inherit from: the key does not hold in
        // those, whose rows are read with it.
        'SELECT a.attname::text AS name FROM pg_index i '
        'JOIN pg_class t ON t.oid = i.indrelid '
        'CROSS JOIN LATERAL unnest(i.indkey::int2[]) '
        'WITH ORDINALITY AS k(attnum, n) '
        'JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum = k.attnum '
        'WHERE i.indrelid = to_regclass(?) AND i.indisprimary '
        "AND k.n <= i.indnkeyatts AND (t.relkind = 'p' "
        'OR NOT t.relhassubclass) ORDER BY k.n',
        [_pgQuote(table)],
      ),
      SqlDialect.mysql || SqlDialect.mariadb => await _reader.select(
        'SELECT column_name AS name FROM information_schema.statistics '
        'WHERE table_schema = DATABASE() AND table_name = ? '
        "AND index_name = 'PRIMARY' ORDER BY seq_in_index",
        [table],
      ),
    };
    final key = [for (final row in rows) '${row['name']}'];
    return key.length == keys.length ? key : const [];
  }

  static final RegExp _collatedKey = RegExp(
    r'primary\s+key\s*\([^)]*\bcollate\b',
    caseSensitive: false,
  );

  /// The rows of [query] whose [key] comes after [last].
  QueryBuilder _behind(
    QueryBuilder query,
    List<String> key,
    List<Object?> last,
  ) {
    if (key.length == 1) {
      return query.where(key.single, '>', last.single);
    }
    final grammar = _reader.grammarFor(null);
    final columns = [for (final column in key) grammar.wrap(column)];
    if (!_reader.dialectOf().isMySqlFamily) {
      return query.whereRaw(
        '(${columns.join(', ')}) > (${columns.map((_) => '?').join(', ')})',
        last,
      );
    }
    // The same, written out: MySQL looks up no range of an index for a row of
    // columns.
    return query.whereRaw(
      [
        for (var i = 0; i < columns.length; i++)
          '(${[for (final before in columns.take(i)) '$before = ?', '${columns[i]} > ?'].join(' AND ')})',
      ].join(' OR '),
      [for (var i = 0; i < last.length; i++) ...last.take(i + 1)],
    );
  }

  /// An order for the pages of a table of the source without a primary key,
  /// whose columns are [from]. It leaves no two rows equal that differ: a
  /// server may turn such rows round between two pages, and then one is
  /// copied twice and the other never.
  String _anyOrder(List<ColumnInfo> from) {
    final names = {for (final column in from) column.name.toLowerCase()};
    switch (_reader.dialectOf()) {
      case SqlDialect.postgres:
        return 'tableoid, ctid'; // Each partition counts its own.
      case SqlDialect.sqlite:
        for (final address in const ['_rowid_', 'rowid', 'oid']) {
          if (!names.contains(address)) {
            return address;
          }
        }
      case SqlDialect.mysql || SqlDialect.mariadb:
        break;
    }
    final grammar = _reader.grammarFor(null);
    return [
      for (final column in from)
        // MySQL compares texts by their collation, and only the beginning of
        // a long one.
        _isPlain(column.type) || !_reader.dialectOf().isMySqlFamily
            ? grammar.wrap(column.name)
            : 'MD5(${grammar.wrap(column.name)})',
    ].join(', ');
  }

  /// Whether a value of PostgreSQL's [type] is one that a column of [into]
  /// takes as the driver reads it: a number, a text, a date, bytes. The others
  /// are read as PostgreSQL writes them. A `time`, an `interval` or a range is
  /// an object no other driver knows, and a document has lost what tells a
  /// text from JSON, its `null` from `NULL` and the last digits of a long
  /// number.
  static bool _isRead(String type, String into) =>
      _readTypes.hasMatch(type) ||
      // A list becomes a JSON document where it does not stay a list.
      type == 'ARRAY' && into != 'ARRAY';

  // `inet::text` would add the mask that the value is shown without.
  static final RegExp _readTypes = RegExp(
    r'^(smallint|integer|bigint|boolean|real|double precision|numeric|text|'
    r'character|name|uuid|bytea|date$|timestamp|inet|cidr|macaddr)',
  );

  /// Whether MySQL compares all of a value of [type], and as it is: a number
  /// or a date.
  static bool _isPlain(String type) => RegExp(
    r'^((tiny|small|medium|big)?int|decimal|numeric|float|double|real|bit|'
    'date|time|year)',
    caseSensitive: false,
  ).hasMatch(type);

  /// Whether [type] is that of a whole number, a text or a UUID, which come
  /// back to the server as they were read.
  static bool _isIntegerOrText(String type) => RegExp(
    r'^((tiny|small|medium|big)?int(eger)?\d?\b|(big|small)?serial|'
    r'(var)?char\b|character\b|bpchar|(tiny|medium|long)?text\b|uuid)',
    caseSensitive: false,
  ).hasMatch(type);

  /// Continues each PostgreSQL sequence (of a serial or an identity column)
  /// after the copied ids, and after those that the source gave to rows that
  /// are gone. Without either, or with ids entirely before the sequence's
  /// range, the next insert is at its configured start. [counters] has the last
  /// ids of the source by column.
  ///
  /// `ALTER SEQUENCE ... RESTART` and not `setval`: it is rolled back with
  /// the transaction, so a transfer that fails on a later table leaves
  /// every sequence as it was.
  Future<void> _resetSequences(
    QueryExecutor executor,
    String table,
    List<ColumnInfo> columns,
    Map<String, _LastGiven> counters,
  ) async {
    for (final column in columns.where((c) => c.autoIncrement)) {
      final rows = await executor.select(
        'SELECT seqrelid::regclass::text AS seq, seqstart, seqincrement, '
        'seqmin, seqmax, seqcycle FROM pg_sequence '
        'WHERE seqrelid = pg_get_serial_sequence(\$1, \$2)::regclass',
        [_pgQuote(table), column.name],
      );
      if (rows.isEmpty) {
        continue;
      }
      final own = rows.single;
      final sequence = own['seq']! as String;
      final step = _bigint(own['seqincrement']);
      final min = _bigint(own['seqmin']);
      final max = _bigint(own['seqmax']);
      final descending = step < BigInt.zero;
      final id = _pgQuote(column.name);
      // Ids before the range are left out: they cannot collide with what
      // the sequence gives.
      final copied = (await executor.select(
        'SELECT ${descending ? 'MIN' : 'MAX'}($id)::text AS last_id '
        'FROM ${_pgQuote(table)} '
        'WHERE $id ${descending ? '<=' : '>='} \$1::bigint',
        [descending ? own['seqmax'] : own['seqmin']],
      )).single['last_id'];
      var last = copied == null ? null : _bigint(copied);
      final counter = counters[column.name];
      final given = counter?.down == descending ? counter?.id : null;
      if (given != null &&
          given >= min &&
          given <= max &&
          // At its end it stays used up, unless it begins again there.
          (own['seqcycle'] != true ||
              (given + step >= min && given + step <= max)) &&
          (last == null || (descending ? given < last : given > last))) {
        last = given;
      }
      final next = last == null ? _bigint(own['seqstart']) : last + step;
      if (next < min || next > max) {
        throw StateError(
          'The ids given in $table reach the end of its sequence '
          '$sequence (${descending ? 'MINVALUE $min' : 'MAXVALUE $max'}): '
          'no next id is left. Nothing was changed.',
        );
      }
      // A sequence name and a number, both from the database: the name as
      // regclass writes it, quoted where it needs to be.
      await executor.execute('ALTER SEQUENCE $sequence RESTART WITH $next');
    }
  }

  static BigInt _bigint(Object? value) => BigInt.parse('$value');

  /// Makes the non-deferrable foreign keys of [tables] deferred for this
  /// transaction; returns them (table, constraint) to restore.
  Future<List<(String, String)>> _deferForeignKeys(
    QueryExecutor executor,
    Set<String> tables,
  ) async {
    final rows = await executor.select(
      'SELECT table_name, constraint_name '
      'FROM information_schema.table_constraints '
      "WHERE constraint_type = 'FOREIGN KEY' "
      "AND table_schema = current_schema() AND is_deferrable = 'NO'",
    );
    final keys = [
      for (final row in rows)
        if (tables.contains(row['table_name']))
          ('${row['table_name']}', '${row['constraint_name']}'),
    ];
    for (final (table, constraint) in keys) {
      await executor.execute(
        'ALTER TABLE ${_pgQuote(table)} ALTER CONSTRAINT '
        '${_pgQuote(constraint)} DEFERRABLE INITIALLY DEFERRED',
      );
    }
    return keys;
  }

  /// The target's tables outside [emptied] with rows that a delete in
  /// [emptied] deletes or changes: their foreign key says so. MySQL has the
  /// checks off meanwhile, and does neither then.
  Future<List<String>> _changedByDelete(Set<String> emptied) async {
    final executor = await target.executor();
    // By table and foreign key, the columns that refer to an emptied table.
    final keys = <(String, String), List<String>>{};
    switch (executor.dialect) {
      case SqlDialect.sqlite:
        final on = await executor.select('PRAGMA foreign_keys');
        if (on.single['foreign_keys'] != 1) {
          return const [];
        }
        // SQLite knows a table in any case.
        final parents = {for (final table in emptied) table.toLowerCase()};
        for (final table in await SchemaBuilder(executor).getTables()) {
          if (parents.contains(table.toLowerCase())) {
            continue;
          }
          for (final row in await executor.select(
            'PRAGMA foreign_key_list(${_pgQuote(table)})',
          )) {
            if (parents.contains('${row['table']}'.toLowerCase()) &&
                const {
                  'CASCADE',
                  'SET NULL',
                  'SET DEFAULT',
                }.contains(row['on_delete'])) {
              (keys[(_pgQuote(table), '${row['id']}')] ??= []).add(
                _pgQuote('${row['from']}'),
              );
            }
          }
        }
      case SqlDialect.postgres:
        // A delete also empties the partitions and heirs of a table, and a
        // foreign key may refer to one of them alone. A partition that refers
        // has the foreign key of its table once more (`up`), whose rows are
        // asked for through the table.
        final names = emptied.toList();
        for (final row
            in names.isEmpty
                ? const <Map<String, Object?>>[]
                : await executor.select(
                    'WITH RECURSIVE emptied (id) AS ('
                    'SELECT t.oid FROM pg_class t '
                    'JOIN pg_namespace n ON n.oid = t.relnamespace '
                    'WHERE n.nspname = current_schema() AND t.relname::text IN '
                    "(${[for (var i = 1; i <= names.length; i++) '\$$i'].join(', ')}) "
                    'UNION SELECT i.inhrelid FROM pg_inherits i '
                    'JOIN emptied ON emptied.id = i.inhparent) '
                    'SELECT c.conrelid::regclass::text AS child, '
                    'c.conname::text AS key, quote_ident(a.attname) AS name '
                    'FROM pg_constraint c '
                    'JOIN pg_attribute a ON a.attrelid = c.conrelid '
                    'AND a.attnum = ANY (c.conkey) '
                    'LEFT JOIN pg_constraint up ON up.oid = c.conparentid '
                    "WHERE c.contype = 'f' AND c.confdeltype IN ('c', 'n', 'd') "
                    'AND c.confrelid IN (SELECT id FROM emptied) '
                    'AND c.conrelid NOT IN (SELECT id FROM emptied) '
                    'AND (up.oid IS NULL OR up.conrelid = c.conrelid)',
                    names,
                  )) {
          (keys[('${row['child']}', '${row['key']}')] ??= []).add(
            '${row['name']}',
          );
        }
      case SqlDialect.mysql || SqlDialect.mariadb:
        return const [];
    }
    final changed = <String>{};
    for (final MapEntry(key: (table, _), value: columns) in keys.entries) {
      final referring = await executor.select(
        'SELECT 1 AS one FROM $table WHERE '
        '${columns.map((c) => '$c IS NOT NULL').join(' AND ')} LIMIT 1',
      );
      if (referring.isNotEmpty) {
        changed.add(table.replaceAll('"', ''));
      }
    }
    return changed.toList()..sort();
  }

  static String _pgQuote(String name) => '"${name.replaceAll('"', '""')}"';

  /// [names] with referenced tables before the tables referencing them
  /// (the target's foreign keys); cycles keep alphabetical order.
  Future<List<String>> _parentsFirst(Set<String> names) async {
    final parents = <String, Set<String>>{
      for (final name in names) name: <String>{},
    };
    for (final (child, parent) in await _foreignKeys(names)) {
      if (child != parent && names.contains(child) && names.contains(parent)) {
        parents[child]!.add(parent);
      }
    }
    final order = <String>[];
    final done = <String>{};
    final remaining = names.toList()..sort();
    while (remaining.isNotEmpty) {
      final ready = remaining
          .where((t) => parents[t]!.every(done.contains))
          .toList();
      final next = ready.isEmpty ? [remaining.first] : ready;
      for (final table in next) {
        order.add(table);
        done.add(table);
        remaining.remove(table);
      }
    }
    return order;
  }

  /// (table, referenced table) pairs of the target.
  Future<List<(String, String)>> _foreignKeys(Set<String> names) async {
    final executor = await target.executor();
    switch (executor.dialect) {
      case SqlDialect.sqlite:
        return [
          for (final table in names)
            for (final row in await executor.select(
              'PRAGMA foreign_key_list(${_pgQuote(table)})',
            ))
              (table, '${row['table']}'),
        ];
      case SqlDialect.postgres:
        final rows = await executor.select(
          'SELECT tc.table_name AS child, ccu.table_name AS parent '
          'FROM information_schema.table_constraints tc '
          'JOIN information_schema.constraint_column_usage ccu '
          'ON tc.constraint_name = ccu.constraint_name '
          'AND tc.table_schema = ccu.table_schema '
          "WHERE tc.constraint_type = 'FOREIGN KEY' "
          'AND tc.table_schema = current_schema()',
        );
        return [for (final r in rows) ('${r['child']}', '${r['parent']}')];
      case SqlDialect.mysql || SqlDialect.mariadb:
        final rows = await executor.select(
          'SELECT TABLE_NAME AS child, REFERENCED_TABLE_NAME AS parent '
          'FROM information_schema.KEY_COLUMN_USAGE '
          'WHERE TABLE_SCHEMA = DATABASE() AND REFERENCED_TABLE_NAME IS NOT NULL',
        );
        return [for (final r in rows) ('${r['child']}', '${r['parent']}')];
    }
  }
}

/// A constraint of PostgreSQL that can be [deferred], and is by its definition:
/// its quoted [name] with the schema, its [table], and its [key] alone.
typedef _Constraint = ({String name, String table, String key, bool deferred});

/// The last id that a counter gave, and whether it counts downwards.
typedef _LastGiven = ({BigInt id, bool down});

/// [value] read from another database, as [dialect] stores a column of
/// [type]: bytes as they are, JSON documents as text, 0/1 as booleans on
/// PostgreSQL, dates as Laravel's `Y-m-d H:i:s` text on SQLite and MySQL, with
/// the fraction of the second that the column keeps. The bits of a column of
/// the type [from] are a number, digits or bytes, as [type] has it.
Object? adaptValue(
  Object? value,
  String type,
  SqlDialect dialect, {
  String? from,
}) {
  if (value == null) {
    return null;
  }
  // A BLOB, BYTEA, BINARY or VARBINARY column reads as a Uint8List, which
  // is a List too: it is bytes, not a JSON document (#522).
  if (value is Uint8List) {
    return value;
  }
  if (value is Map || value is List) {
    return jsonEncode(value);
  }
  final t = type.toLowerCase();
  if (from != null && from.toLowerCase().startsWith('bit')) {
    return adaptValue(_bitsFor(value, from, t, dialect), type, dialect);
  }
  if (dialect == SqlDialect.postgres) {
    if (t.startsWith('bool')) {
      return switch (value) {
        bool() => value,
        num() => value != 0,
        BigInt() => value != BigInt.zero,
        String() => switch (value.toLowerCase()) {
          '1' || 't' || 'true' || 'y' || 'yes' || 'on' => true,
          '0' || 'f' || 'false' || 'n' || 'no' || 'off' || '' => false,
          _ => value, // PostgreSQL refuses it.
        },
        _ => value,
      };
    }
    return switch (value) {
      // Above 2^63, which no whole number of PostgreSQL holds, a `numeric` does.
      BigInt() => '$value',
      String() => switch (_momentOf(value, t)) {
        null => _cutSecond(value, t, dialect),
        final moment => adaptValue(moment, type, dialect),
      },
      DateTime() => switch (_microsBeyond(value, t, dialect)) {
        0 => value,
        final beyond => value.subtract(Duration(microseconds: beyond)),
      },
      _ => value,
    };
  }
  if (value is DateTime) {
    final d = value.toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    final date =
        '${d.year < 0 ? '-' : ''}${d.year.abs().toString().padLeft(4, '0')}'
        '-${two(d.month)}-${two(d.day)}';
    return t == 'date'
        ? date
        : '$date ${two(d.hour)}:${two(d.minute)}:${two(d.second)}'
              '${_fraction(d.millisecond * 1000 + d.microsecond, t, dialect)}';
  }
  return value is String && dialect.isMySqlFamily
      ? _cutSecond(value, t, dialect)
      : value;
}

/// Whether MySQL writes another number than [value] into a column of [type],
/// also in strict mode: it rounds `1.5` for a whole number, and makes 0 of an
/// infinity.
bool _isOtherNumber(Object? value, String type) {
  final number = switch (value) {
    double() => value,
    String() => double.tryParse(value),
    _ => null,
  };
  if (number == null || !number.isFinite) {
    return number != null && _numberType.hasMatch(type);
  }
  // Of a text its digits tell it: as a double `1.00000000000000001` is 1.
  final whole = value is String
      ? (_digitsOf(value)?.$2 ?? 0) >= 0
      : number == number.truncateToDouble();
  return !whole && _wholeType.hasMatch(type);
}

final RegExp _wholeType = RegExp('^((tiny|small|medium|big)?int|bit|year)');

/// Whether SQLite writes another number than the text [value] into a column of
/// [type]: one that is not of text or bytes makes a double of it, which keeps
/// about 15 digits.
bool _isRounded(String value, String type) {
  final number = int.tryParse(value) == null ? double.tryParse(value) : null;
  return number != null &&
      !number.isNaN &&
      !_isOfTexts(type) &&
      _digitsOf(value) != _digitsOf('$number');
}

/// Whether SQLite leaves a text in a column of [type] as it is.
bool _isOfTexts(String type) {
  final t = type.toLowerCase();
  return !t.contains('int') &&
      (t.isEmpty || RegExp('char|clob|text|blob').hasMatch(t));
}

/// The digits of the decimal [number] without zeros around them, and the power
/// of ten that they count; null where it has none.
(String, int)? _digitsOf(String number) {
  final parts = RegExp(
    r'^\s*[+-]?(\d*)\.?(\d*)(?:e([+-]?\d+))?\s*$',
    caseSensitive: false,
  ).firstMatch(number);
  if (parts == null) {
    return null;
  }
  final all = '${parts[1]}${parts[2]}'.replaceFirst(RegExp('^0+'), '');
  final digits = all.replaceFirst(RegExp(r'0+$'), '');
  return digits.isEmpty
      ? ('', 0)
      : (
          digits,
          // As a double: one with twenty digits is no `int`.
          double.parse(parts[3] ?? '0').clamp(-1e9, 1e9).toInt() -
              parts[2]!.length +
              all.length -
              digits.length,
        );
}

/// The moment that [value] tells with its offset (`+07:00`), for a column of
/// [type] without a zone, where PostgreSQL leaves the offset out; null without
/// one, and for a day or a time that does not exist, which it refuses.
DateTime? _momentOf(String value, String type) =>
    type.startsWith('timestamp') &&
        type.endsWith('without time zone') &&
        // Most have none, which is seen sooner than an expression finds it.
        (value.contains('+') || value.lastIndexOf('-') > 9) &&
        _offset.hasMatch(value) &&
        _exists(value)
    ? DateTime.tryParse(value)?.toUtc()
    : null;

final RegExp _offset = RegExp(r':\d\d(\.\d+)?[+-]\d\d(:?\d\d)?$');

/// Whether the clock shows the moment [value]: `DateTime.parse` makes March 2
/// of February 30. As for PostgreSQL, a day may end at 24:00:00 and a minute
/// with a second 60.
bool _exists(String value) {
  final parts = _dateAndTime.firstMatch(value);
  if (parts == null) {
    return false;
  }
  final [year, month, day, hour, minute, second] = [
    for (var i = 1; i <= 6; i++) int.parse(parts[i] ?? '0'),
  ];
  // The same days as in that year, which `DateTime` may not reach.
  final date = DateTime.utc(2000 + year % 400, month, day);
  return date.month == month &&
      date.day == day &&
      (hour < 24 || (hour == 24 && minute == 0 && second == 0)) &&
      minute < 60 &&
      second <= 60;
}

final RegExp _dateAndTime = RegExp(
  r'^([+-]?\d{4,6})-?(\d\d)-?(\d\d)[ T](\d\d):?(\d\d)(?::?(\d\d))?',
);

/// [value] with no more digits behind a second than a column of [type] keeps:
/// the server would round more of them, up to the next year.
String _cutSecond(String value, String type, SqlDialect dialect) {
  // Every text comes here: a time with a fraction is told at a glance.
  final digits =
      (type.startsWith('time') || type.startsWith('date')) &&
          value.contains('.')
      ? _digitsOfSecond(type, dialect)
      : null;
  return digits == null
      ? value
      : value.replaceFirstMapped(
          _secondFraction,
          (m) => digits == 0
              ? ''
              : m[0]!.substring(0, min(m[0]!.length, digits + 1)),
        );
}

/// The microseconds of [value] that a column of [type] has no digits for.
int _microsBeyond(DateTime value, String type, SqlDialect dialect) {
  final micros = value.millisecond * 1000 + value.microsecond;
  return micros == 0
      ? 0
      : micros % pow(10, 6 - (_digitsOfSecond(type, dialect) ?? 6)).toInt();
}

/// [micros] as the digits behind a second, cut to those that a column of
/// [type] keeps.
String _fraction(int micros, String type, SqlDialect dialect) {
  final digits = dialect.isMySqlFamily
      ? _digitsOfSecond(type, dialect) ?? 6
      : 6;
  return micros == 0 || digits == 0
      ? ''
      : '.${'$micros'.padLeft(6, '0').substring(0, digits)}';
}

/// How many digits behind a second a column of [type] of MySQL or PostgreSQL
/// keeps; null for one that holds no time.
int? _digitsOfSecond(String type, SqlDialect dialect) => switch (_timeType
    .firstMatch(type)) {
  null => null,
  final column => int.parse(column[1] ?? (dialect.isMySqlFamily ? '0' : '6')),
};

final RegExp _timeType = RegExp(
  r'^(?:datetime|timestamp|date|time)(?:\((\d)\))?',
);
final RegExp _secondFraction = RegExp(r'(?<=:\d\d)\.\d+');

/// The bits of [value], a PostgreSQL `bit` as its digits or a MySQL `BIT` as
/// its number, for a column of [type]: the number that they make in a column
/// of numbers or of MySQL's bits, digits in one of PostgreSQL's bits, and
/// their bytes in one of bytes. [from] says how many there are.
Object _bitsFor(Object value, String from, String type, SqlDialect dialect) {
  final (bits, width) = value is String
      ? (BigInt.parse('0$value', radix: 2), value.length)
      : (
          BigInt.parse('$value'),
          int.parse(RegExp(r'\d+').firstMatch(from)?[0] ?? '1'),
        );
  if (type.startsWith('bit') && dialect == SqlDialect.postgres) {
    return value is String ? value : bits.toRadixString(2).padLeft(width, '0');
  }
  if (_byteType.hasMatch(type)) {
    final bytes = Uint8List((width + 7) >> 3);
    for (var i = 1; i <= bytes.length; i++) {
      bytes[bytes.length - i] = (bits >> 8 * (i - 1)).toUnsigned(8).toInt();
    }
    return bytes;
  }
  if (dialect == SqlDialect.sqlite
      ? !_textType.hasMatch(type)
      : _numberType.hasMatch(type)) {
    return bits.isValidInt ? bits.toInt() : bits;
  }
  // Its digits would be another number to a document.
  return value is String && type.startsWith('json') ? jsonEncode(value) : value;
}

final RegExp _byteType = RegExp(
  '^(bytea|(var)?binary|(tiny|medium|long)?blob)',
);
final RegExp _numberType = RegExp(
  r'^((tiny|small|medium|big)?int(eger|\d)?|bool(ean)?|bit|dec(imal)?|numeric|'
  r'real|float|double)\b',
);
// In a column of any other type SQLite makes a number of a text of digits.
final RegExp _textType = RegExp(r'^$|char|clob|text|json');

/// `db:transfer --from=<connection> --to=<connection>`: copies an
/// application's data to another database (SQLite to PostgreSQL, ...).
final class DbTransferCommand extends DaravelCommand {
  /// The `dartisan db:transfer` command.
  DbTransferCommand(super.createApp) {
    argParser
      ..addOption(
        'from',
        mandatory: true,
        help: 'Source: a connection name or URL (sqlite:path, pgsql://...).',
      )
      ..addOption(
        'to',
        mandatory: true,
        help: 'Target: a connection name or URL.',
      )
      ..addMultiOption('tables', help: 'Only these tables.')
      ..addOption('chunk', defaultsTo: '500', help: 'Rows read per query.')
      ..addFlag(
        'migrate',
        defaultsTo: true,
        help: 'Run the migrations on the target first.',
      )
      ..addFlag(
        'truncate',
        negatable: false,
        help: 'Delete the rows already in the target tables.',
      )
      ..addFlag(
        'dry-run',
        negatable: false,
        help: 'Show what would be copied, change nothing.',
      )
      ..addFlag(
        'force',
        negatable: false,
        help: 'Allow it with APP_ENV=production.',
      );
  }

  @override
  String get name => 'db:transfer';

  @override
  String get description =>
      'Copy the data to another database (the target is migrated first).';

  @override
  Future<int> run() => withApp((app) async {
    final r = argResults!;
    if (app.config.section<AppConfig>().env == 'production' &&
        r['force'] != true &&
        r['dry-run'] != true) {
      stderr.writeln(
        'APP_ENV=production: db:transfer writes into the target; pass '
        '--force to run it anyway.',
      );
      return 1;
    }
    final chunk = int.tryParse(r['chunk'] as String) ?? 0;
    if (chunk < 1) {
      usageException('--chunk is a number of rows, 1 or more.');
    }
    final config = app.config.section<DatabaseConfig>();
    final from = connectionFromSpec(
      r['from'] as String,
      config,
      basePath: app.basePath,
    );
    final to = connectionFromSpec(
      r['to'] as String,
      config,
      basePath: app.basePath,
    );
    if (isOneDatabase(from, to)) {
      stderr.writeln('Source and target are the same database.');
      return 64;
    }
    // SQLite makes an empty one of it, whose copy ends well.
    if (from.driver == 'sqlite' &&
        from.database != ':memory:' &&
        !from.database.startsWith('file:') &&
        !File(from.database).existsSync()) {
      stderr.writeln('The source file ${from.database} does not exist.');
      return 1;
    }
    final db = app.container.make<DatabaseManager>();
    final source = db.forConnection('source', _atRepeatableRead(from));
    final target = db.forConnection('target', _atRepeatableRead(to));
    final only = (r['tables'] as List<String>).toSet();
    try {
      stdout.writeln(
        '${r['dry-run'] == true ? 'Would copy' : 'Copying'} '
        '${describeConnection(from)} → ${describeConnection(to)}',
      );
      if (r['dry-run'] != true) {
        stdout.writeln(
          '  The source is read as it is at the start: what is written to it '
          'meanwhile is not copied.',
        );
      }
      final report = await DatabaseTransfer(
        source: source,
        target: target,
        migrations: app.container.make<Migrator>().migrations,
        migrate: r['migrate'] as bool,
        truncate: r['truncate'] as bool,
        tables: only.isEmpty ? null : only,
        chunk: chunk,
        log: (line) => stdout.writeln('  $line'),
      ).run(dryRun: r['dry-run'] as bool);
      for (final migration in report.migrated) {
        stdout.writeln('Migrated $migration');
      }
      if (r['dry-run'] == true) {
        for (final MapEntry(:key, :value) in report.rows.entries) {
          stdout.writeln('  $key: $value row(s)');
        }
      }
      for (final note in report.notes) {
        stdout.writeln('  note: $note');
      }
      final total = report.rows.values.fold(0, (a, b) => a + b);
      stdout.writeln(
        '${r['dry-run'] == true ? 'Would copy' : 'Copied'} $total row(s) in '
        '${report.rows.length} table(s).',
      );
      return 0;
    } on StateError catch (error) {
      stderr.writeln(error.message);
      return 1;
    } finally {
      await source.closeAll();
      await target.closeAll();
    }
  });
}
