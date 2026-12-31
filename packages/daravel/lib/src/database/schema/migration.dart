import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';

import '../../foundation/cancellation.dart';
import '../../foundation/exceptions.dart';
import '../advisory_lock.dart';
import '../database_manager.dart';
import '../query/query_builder.dart';
import '../query_executor.dart';
import 'keeps_tables.dart';
import 'schema_builder.dart';

/// A schema migration. [name] must be unique and stable (it is recorded in
/// the `migrations` table, Laravel-compatible: `id`, `migration`, `batch`).
abstract class Migration {
  /// Migrations are usually const.
  const Migration();

  /// The migration's name, stored in the `migrations` table: the file name
  /// without `.dart` (`2026_01_01_000000_create_users_table`).
  String get name;

  /// Applies the migration.
  Future<void> up(SchemaBuilder schema);

  /// Reverts what [up] did.
  Future<void> down(SchemaBuilder schema);

  /// Whether [up] and [down] run in a transaction with the `migrations`
  /// row (Laravel's `$withinTransaction`, true by default). Override it
  /// with false for a migration that rebuilds a SQLite table other tables
  /// reference with an `ON DELETE` action: SQLite cannot turn foreign keys
  /// off inside a transaction, so such a rebuild refuses to run there.
  ///
  /// MySQL and MariaDB commit at each statement that changes the schema, and
  /// no transaction is open after it until the next nested one: what comes
  /// before that one stays when the migration fails, and what comes from it on
  /// is taken back. The transaction is kept all the same, unlike in Laravel: a
  /// migration of data alone is whole or not there, and the second lock of
  /// [AdvisoryLock.join] is held on its session.
  bool get withinTransaction => true;
}

/// Status row reported by `migrate:status`.
final class MigrationStatus {
  /// Whether the migration [name] [ran], and in which [batch].
  const MigrationStatus({required this.name, required this.ran, this.batch});

  /// The migration's name.
  final String name;

  /// Whether it has run.
  final bool ran;

  /// The batch it ran in, or null when it has not.
  final int? batch;
}

/// Another process migrates the database and did not finish in time, or this
/// one lost its lock: [Migrator.locked].
final class MigrationLockException extends DaravelException {
  /// Why the migrations stopped.
  const MigrationLockException(super.message);
}

/// Runs migrations in batches (`migrate`, `migrate:rollback`,
/// `migrate:status`, `migrate:reset`).
///
/// [run], [rollback], [reset] and [fresh] hold a lock of the database while
/// they work ([locked]), so of two releases that migrate at once the second
/// waits, and then finds nothing pending.
final class Migrator {
  /// A migrator for [migrations] (`bootstrap/migrations.dart`).
  Migrator(this._db, List<Migration> migrations)
    : migrations = List<Migration>.unmodifiable(migrations);

  /// The table recording the migrations that ran, shared with Laravel.
  static const String table = 'migrations';

  final DatabaseManager _db;

  /// The registered migrations, in order.
  final List<Migration> migrations;

  /// Creates the `migrations` table when missing.
  ///
  /// Same columns as Laravel's `DatabaseMigrationRepository`, compiled by the
  /// connection's grammar (`id`, `migration`, `batch`).
  Future<void> install() async {
    await SchemaBuilder(await _db.executor()).createIfNotExists(table, (t) {
      t.id();
      t.string('migration');
      t.integer('batch');
    });
  }

  /// How long [locked] waits unless `DB_MIGRATION_LOCK_TIMEOUT` says.
  static const Duration defaultLockWait = Duration(seconds: 60);

  /// Zone key of the lock [locked] holds, for the calls inside it.
  static const Symbol _lockKey = #daravel.migrationLock;

  /// Zone key of the database whose migration runs.
  static const Symbol _migratingKey = #daravel.migrating;

  /// The database of the migrator that runs a migration in this zone.
  @internal
  static DatabaseManager? get migrating =>
      Zone.current[_migratingKey] as DatabaseManager?;

  /// Runs [body] while this process alone migrates the database: a second
  /// process waits until [body] ends. [run], [rollback], [reset] and [fresh]
  /// do so by themselves; use it to keep the lock between several of them
  /// (a refresh: `reset()`, then `run()`), which join the lock around them.
  ///
  /// The wait is bounded: `DB_MIGRATION_LOCK_TIMEOUT` seconds (60; the
  /// connection's option `migration_lock_timeout`), after which a
  /// [MigrationLockException] is thrown and nothing ran. `0` does not wait,
  /// and `off` takes no lock. [onWait] is called once when it has to wait.
  ///
  /// The lock is the driver's ([AdvisoryLockingDriver]) and is held on a
  /// connection outside the pool; with a driver that has none, [body] runs
  /// without. It ends with that connection, so a killed process leaves none
  /// behind, and one whose connection broke stops with a
  /// [MigrationLockException] before its next migration. The migration it was
  /// in goes on to its end. A process that has the lock meanwhile waits for
  /// that end, when it is in a transaction ([Migration.withinTransaction]),
  /// and then leaves the migration out: [onSkipped] is called with its name.
  /// A rollback that finds a newer migration recorded after the wait stops
  /// with a [MigrationLockException] rather than take back an older one.
  Future<T> locked<T>(
    Future<T> Function() body, {
    void Function()? onWait,
    void Function(String migration)? onSkipped,
  }) async {
    if (_heldLock() != null) {
      return body();
    }
    final wait = _lockWait();
    final driver = await _db.connection();
    if (wait == null || driver is! AdvisoryLockingDriver) {
      return body();
    }
    // It may wait for the lock, and then for the migration of a process that
    // lost it.
    var said = false;
    void waits() {
      if (!said) {
        said = true;
        onWait?.call();
      }
    }

    final AdvisoryLock? lock;
    try {
      lock = await driver.advisoryLock('migrate', wait: wait, onWait: waits);
    } on Object catch (error, stack) {
      // A pooler in session mode with one connection: the pool has it.
      Error.throwWithStackTrace(_withoutConnection(error) ?? error, stack);
    }
    if (lock == null) {
      throw MigrationLockException(
        'Another process is migrating the database of connection '
        '[${_db.config.defaultConnection}] and has not finished within '
        '${wait.inSeconds} seconds; nothing was migrated here. Try again '
        'once it has, or wait longer with DB_MIGRATION_LOCK_TIMEOUT '
        '(seconds).',
      );
    }
    try {
      await _ensureSecondConnection();
      return await runZoned(
        body,
        zoneValues: <Object?, Object?>{
          _lockKey: _Held(
            _db,
            _db.config.defaultConnection,
            lock,
            wait: wait,
            onWait: waits,
            onSkipped: onSkipped,
          ),
        },
      );
    } finally {
      await lock.release();
    }
  }

  /// The lock keeps a connection of the server for itself. Behind a pooler
  /// that has a single one to give, every statement of the migrations would
  /// wait for the lock's end, which waits for them: say so before the first.
  ///
  /// Refused rather than run without the lock: a pooler whose connections
  /// are all taken for the moment looks the same, and there a second release
  /// may well be migrating.
  Future<void> _ensureSecondConnection() async {
    const limit = Duration(seconds: 10);
    try {
      // On the open connection of the pool, or of the transaction around.
      await (await _db.executor()).select('SELECT 1').timeout(limit);
    } on Object catch (error, stack) {
      Error.throwWithStackTrace(_withoutConnection(error) ?? error, stack);
    }
  }

  /// What to say when [error] is a wait for a connection of the server that
  /// ended without one, or null. Not the application's own pool, whose
  /// error names it.
  static MigrationLockException? _withoutConnection(Object error) {
    final cause = error is QueryException ? error.previous : error;
    if (error is PoolExhaustedException ||
        cause is! TimeoutException &&
            // PgBouncer's own limit, when that is the shorter one.
            !'$cause'.contains('query_wait_timeout')) {
      return null;
    }
    return MigrationLockException(
      'The migration lock needs a connection of the server beside the one the '
      'migrations use, and only one of them came in time; nothing was '
      'migrated here. The server may be slow to answer. If a pooler such as '
      'PgBouncer stands between, it needs two server connections to give '
      '(default_pool_size): raise it, or migrate past the pooler. '
      'DB_MIGRATION_LOCK_TIMEOUT=off migrates without the lock. The wait '
      'ended with: $cause',
    );
  }

  /// The lock a [locked] around this call holds on this database, if any.
  _Held? _heldLock() => switch (Zone.current[_lockKey]) {
    final _Held held
        when identical(held.db, _db) &&
            held.connection == _db.config.defaultConnection =>
      held,
    _ => null,
  };

  /// Before each migration: a lock lost meanwhile (its connection was
  /// closed) may already be another process's.
  Future<void> _ensureLocked([
    String stopped =
        'Stopped before the next migration; the ones before it are recorded.',
  ]) async {
    final lock = _heldLock()?.lock;
    if (lock != null && !await lock.isHeld()) {
      throw MigrationLockException(
        'The connection that held the migration lock was lost, so another '
        'process may be migrating by now. $stopped Run it again.',
      );
    }
  }

  /// `DB_MIGRATION_LOCK_TIMEOUT` ([defaultLockWait] unless set), or null for
  /// `off`.
  Duration? _lockWait() {
    final option = _db
        .config
        .connections[_db.config.defaultConnection]
        ?.options['migration_lock_timeout'];
    final text = '${option ?? ''}'.trim().toLowerCase();
    if (text.isEmpty) {
      return defaultLockWait;
    }
    if (text == 'off') {
      return null;
    }
    final seconds = int.tryParse(text);
    if (seconds == null || seconds < 0) {
      throw ConfigException(
        'DB_MIGRATION_LOCK_TIMEOUT must be a number of seconds, 0 to not '
        'wait, or `off` for no lock; got [$option].',
      );
    }
    return Duration(seconds: seconds);
  }

  /// Runs all pending migrations in one new batch; returns their names.
  Future<List<String>> run() => locked(_run);

  /// [migrations] by name. The `migrations` table cannot tell two of one name
  /// apart: the second would never run, and a rollback would undo what it
  /// makes in place of the first. Two of one class may differ as well; only the
  /// same object, a `const` one that is listed twice, is one migration.
  Map<String, Migration> _byName() {
    final byName = <String, Migration>{};
    for (final migration in migrations) {
      final other = byName[migration.name] ??= migration;
      if (!identical(other, migration)) {
        throw StateError(
          'Two migrations have the name [${migration.name}]: '
          '${other.runtimeType} and ${migration.runtimeType}. Give the one '
          'that has not run its own, that of its file, or list it once if '
          'they are the same. Nothing was done.',
        );
      }
    }
    return byName;
  }

  Future<List<String>> _run() async {
    final migrated = await _runPending();
    // After them: one of the application's own may add the column.
    await _tellLacking();
    return migrated;
  }

  /// Says on stderr what the tables lack that [KeepsTables] kept. It is no
  /// error: an application that does not use the column runs without it, and
  /// one that cannot be looked at is no reason to stop a deployment.
  Future<void> _tellLacking() async {
    for (final migration in _byName().values) {
      if (migration is! KeepsTables) {
        continue;
      }
      try {
        final lines = await migration.lacking(
          SchemaBuilder(await _db.executor()),
        );
        lines.forEach(stderr.writeln);
      } on Object catch (error) {
        stderr.writeln(
          'Could not look whether the tables of [${migration.name}] have '
          'every column: $error',
        );
      }
    }
  }

  Future<List<String>> _runPending() async {
    final all = _byName().values;
    await install();
    final ran = await _ranNames();
    final pending = all.where((m) => !ran.contains(m.name)).toList();
    if (pending.isEmpty) {
      return const <String>[];
    }
    final batch = await _lastBatch() + 1;
    final migrated = <String>[];
    for (final migration in pending) {
      await _ensureLocked();
      final applied = await _apply(migration, () async {
        await migration.up(SchemaBuilder(await _db.executor()));
        // It is done: unrecorded, the next run would do it again.
        await CancellationToken.uncancellable(
          () => _ledger().insert({'migration': migration.name, 'batch': batch}),
        );
      });
      if (applied) {
        migrated.add(migration.name);
      }
    }
    return migrated;
  }

  /// Rolls back the last [steps] batches, or the last [migrations] whatever
  /// their batch (`migrate:rollback --step`); returns the migration names.
  Future<List<String>> rollback({int steps = 1, int? migrations}) => locked(
    () async =>
        migrations == null ? _rollback(steps) : _rollbackLast(migrations),
  );

  Future<List<String>> _rollbackLast(int count) async {
    await install();
    return _rollbackNames(
      (await _recordedByName()).take(count).toList(),
      _recordedByName,
    );
  }

  Future<List<String>> _rollback(int steps) async {
    await install();
    final rows = await _ledger()
        .select(['migration', 'batch'])
        .orderByDesc('batch')
        .orderByDesc('id')
        .get();
    if (rows.isEmpty) {
      return const <String>[];
    }
    final batches = <int>{};
    final targets = <String>{};
    for (final row in rows) {
      final batch = (row['batch'] as num).toInt();
      if (!batches.contains(batch) && batches.length >= steps) {
        break;
      }
      batches.add(batch);
      targets.add(row['migration'] as String);
    }
    return _rollbackNames(targets.toList(), _recordedLastFirst);
  }

  /// Drops every table and re-runs all migrations (`migrate:fresh`).
  ///
  /// Inside [locked] it asks whether the lock is still held before the first
  /// drop. One that is lost while the tables are dropped is not noticed until
  /// the first migration: a process that has begun meanwhile may lose tables.
  Future<List<String>> fresh() => locked(() async {
    _byName();
    final schema = SchemaBuilder(await _db.executor());
    // A `locked` around this may have begun long ago.
    await _ensureLocked('No table was dropped.');
    await schema.dropAllTables();
    return _run();
  });

  /// Rolls back every migration.
  Future<List<String>> reset() => locked(_reset);

  Future<List<String>> _reset() async {
    await install();
    return _rollbackNames(await _recordedLastFirst(), _recordedLastFirst);
  }

  /// Reports every known migration with its ran/batch state.
  Future<List<MigrationStatus>> status() async {
    await install();
    final rows = await _ledger().select(['migration', 'batch']).get();
    final batches = <String, int>{
      for (final row in rows)
        row['migration'] as String: (row['batch'] as num).toInt(),
    };
    return <MigrationStatus>[
      for (final migration in migrations)
        MigrationStatus(
          name: migration.name,
          ran: batches.containsKey(migration.name),
          batch: batches[migration.name],
        ),
    ];
  }

  /// Rolls back [names], which stand in the order of [recorded]. One that is
  /// not registered, a Laravel application's say, is told on stderr and passed
  /// over, as Laravel does; it stays recorded.
  Future<List<String>> _rollbackNames(
    List<String> names,
    Future<List<String>> Function() recorded,
  ) async {
    final byName = _byName();
    final rolledBack = <String>[];
    final passed = <String>{};
    for (final name in names) {
      final migration = byName[name];
      if (migration == null) {
        stderr.writeln(
          'Migration not found: [$name]. It is recorded in the table [$table], '
          'but not listed in withMigrations(), and was not rolled back.',
        );
        passed.add(name);
        continue;
      }
      await _ensureLocked();
      final applied = await _apply(
        migration,
        recorded: () async => [
          for (final name in await recorded())
            if (!passed.contains(name)) name,
        ],
        () async {
          await migration.down(SchemaBuilder(await _db.executor()));
          await CancellationToken.uncancellable(() => _forget(name));
        },
      );
      if (applied) {
        rolledBack.add(name);
      }
    }
    return rolledBack;
  }

  /// Runs [body] in a transaction, or on its own for a [migration] that is
  /// not [Migration.withinTransaction] (as Laravel's Migrator does).
  ///
  /// Behind the lock, a transaction first waits for the one of a process that
  /// lost the lock in the middle of a migration ([AdvisoryLock.join]). False
  /// when that process did this [migration], and [body] did not run.
  ///
  /// A rollback gives what is [recorded] in the order it goes by.
  Future<bool> _apply(
    Migration migration,
    Future<void> Function() body, {
    Future<List<String>> Function()? recorded,
  }) => runZoned(
    () => _applyHere(migration, body, recorded: recorded),
    zoneValues: <Object?, Object?>{_migratingKey: _db},
  );

  Future<bool> _applyHere(
    Migration migration,
    Future<void> Function() body, {
    Future<List<String>> Function()? recorded,
  }) async {
    final held = _heldLock();
    if (!migration.withinTransaction) {
      await body();
      return true;
    }
    // `daravel_mysql` asks for it: a migration that ends the transaction, by
    // a dump with a COMMIT in it for one, goes on and is recorded, as after a
    // CREATE TABLE.
    Future<void> run() =>
        runZoned(body, zoneValues: const {#daravelMigration: true});
    if (held == null) {
      await _db.transaction(run);
      return true;
    }
    var skipped = false;
    // A transaction for each try: one at REPEATABLE READ would go on seeing
    // the `migrations` table as it was before the wait.
    final joined = await AdvisoryLock.poll(
      () => _db.transaction(() async {
        if (!await held.lock.join(await _db.executor())) {
          return false;
        }
        // Compared here, as what is pending: a collation of the database may
        // take two names for one.
        final names = await (recorded ?? _ranNames)();
        if (names.contains(migration.name) == (recorded != null)) {
          if (recorded != null && names.first != migration.name) {
            throw MigrationLockException(
              'Another process, which had lost the migration lock, recorded '
              '[${names.first}] meanwhile, and a rollback takes that back '
              'before [${migration.name}]. Stopped before '
              '[${migration.name}]; the ones rolled back before it are done. '
              'Run it again.',
            );
          }
          await run();
        } else {
          skipped = true;
        }
        return true;
      }),
      wait: held.wait,
      onWait: held.onWait,
    );
    if (!joined) {
      throw MigrationLockException(
        'Another process lost the migration lock while it runs a migration, '
        'and has not finished that one within ${held.wait.inSeconds} '
        'seconds. Stopped before [${migration.name}]; the ones before it are '
        'done. Try again once it has finished, or wait longer with '
        'DB_MIGRATION_LOCK_TIMEOUT (seconds).',
      );
    }
    if (skipped) {
      held.onSkipped?.call(migration.name);
    }
    return !skipped;
  }

  /// The `migrations` table, quoted by the connection's grammar.
  QueryBuilder _ledger() => _db.table(table);

  Future<Set<String>> _ranNames() async {
    final rows = await _ledger().select(['migration']).get();
    return <String>{for (final row in rows) row['migration'] as String};
  }

  /// The names, the one that ran last first: the order in which whole batches
  /// are rolled back. One that is recorded twice is here once, for [_forget]
  /// takes both rows.
  Future<List<String>> _recordedLastFirst() async => {
    for (final row
        in await _ledger()
            .select(['migration'])
            .orderByDesc('batch')
            .orderByDesc('id')
            .get())
      row['migration'] as String,
  }.toList();

  /// The names in the order of `migrate:rollback --step`, that of Laravel's
  /// `DatabaseMigrationRepository::getMigrations`, each once. The id
  /// decides where a collation of the database takes two names for one.
  Future<List<String>> _recordedByName() async => {
    for (final row
        in await _ledger()
            .select(['migration'])
            .orderByDesc('batch')
            .orderByDesc('migration')
            .orderByDesc('id')
            .get())
      row['migration'] as String,
  }.toList();

  /// Deletes what is recorded of [name], by id: a collation of the database
  /// may take the name of another migration for the same. A name that is there
  /// twice goes with both rows, as in Laravel: its tables are gone, and with a
  /// row left the next run would not make them.
  Future<void> _forget(String name) async {
    final rows = await _ledger()
        .select(['id', 'migration'])
        .where('migration', name)
        .get();
    await _ledger().whereIn('id', [
      for (final row in rows)
        if (row['migration'] == name) row['id'],
    ]).delete();
  }

  Future<int> _lastBatch() async {
    final value = await _ledger().max('batch');
    return value is num ? value.toInt() : 0;
  }
}

/// The lock [Migrator.locked] holds, on which database, and what its caller
/// asked for.
final class _Held {
  _Held(
    this.db,
    this.connection,
    this.lock, {
    required this.wait,
    required this.onWait,
    required this.onSkipped,
  });

  final DatabaseManager db;
  final String connection;
  final AdvisoryLock lock;
  final Duration wait;
  final void Function() onWait;
  final void Function(String migration)? onSkipped;
}
