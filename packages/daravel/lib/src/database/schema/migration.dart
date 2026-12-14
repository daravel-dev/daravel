import '../database_manager.dart';
import '../query/query_builder.dart';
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

/// Runs migrations in batches (`migrate`, `migrate:rollback`,
/// `migrate:status`, `migrate:reset`).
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

  /// Runs all pending migrations in one new batch; returns their names.
  Future<List<String>> run() async {
    await install();
    final ran = await _ranNames();
    final pending = migrations.where((m) => !ran.contains(m.name)).toList();
    if (pending.isEmpty) {
      return const <String>[];
    }
    final batch = await _lastBatch() + 1;
    final migrated = <String>[];
    for (final migration in pending) {
      await _inTransactionIf(migration.withinTransaction, () async {
        await migration.up(SchemaBuilder(await _db.executor()));
        await _ledger().insert({'migration': migration.name, 'batch': batch});
      });
      migrated.add(migration.name);
    }
    return migrated;
  }

  /// Rolls back the last [steps] batches; returns the migration names.
  Future<List<String>> rollback({int steps = 1}) async {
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
    final targets = <String>[];
    for (final row in rows) {
      final batch = (row['batch'] as num).toInt();
      if (!batches.contains(batch) && batches.length >= steps) {
        break;
      }
      batches.add(batch);
      targets.add(row['migration'] as String);
    }
    return _rollbackNames(targets);
  }

  /// Drops every table and re-runs all migrations (`migrate:fresh`).
  Future<List<String>> fresh() async {
    final schema = SchemaBuilder(await _db.executor());
    await schema.dropAllTables();
    return run();
  }

  /// Rolls back every migration.
  Future<List<String>> reset() async {
    await install();
    final rows = await _ledger()
        .select(['migration'])
        .orderByDesc('batch')
        .orderByDesc('id')
        .get();
    return _rollbackNames(<String>[
      for (final row in rows) row['migration'] as String,
    ]);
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

  Future<List<String>> _rollbackNames(List<String> names) async {
    final byName = <String, Migration>{for (final m in migrations) m.name: m};
    final rolledBack = <String>[];
    for (final name in names) {
      final migration = byName[name];
      if (migration == null) {
        throw StateError(
          'Migration [$name] was recorded in the database but is not registered '
          'in withMigrations(); cannot roll it back.',
        );
      }
      await _inTransactionIf(migration.withinTransaction, () async {
        await migration.down(SchemaBuilder(await _db.executor()));
        await _ledger().where('migration', name).delete();
      });
      rolledBack.add(name);
    }
    return rolledBack;
  }

  /// Runs [body] in a transaction, or on its own for a migration that is
  /// not [Migration.withinTransaction] (as Laravel's Migrator does).
  Future<void> _inTransactionIf(
    bool transaction,
    Future<void> Function() body,
  ) => transaction ? _db.transaction(body) : body();

  /// The `migrations` table, quoted by the connection's grammar.
  QueryBuilder _ledger() => _db.table(table);

  Future<Set<String>> _ranNames() async {
    final rows = await _ledger().select(['migration']).get();
    return <String>{for (final row in rows) row['migration'] as String};
  }

  Future<int> _lastBatch() async {
    final value = await _ledger().max('batch');
    return value is num ? value.toInt() : 0;
  }
}
