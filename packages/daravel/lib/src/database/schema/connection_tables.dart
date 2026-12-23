import 'package:meta/meta.dart';

import '../../foundation/config.dart';
import '../../foundation/container.dart';
import '../../logging/logger.dart';
import '../database_config.dart';
import '../database_manager.dart';
import '../query_executor.dart';
import 'migration.dart';
import 'schema_builder.dart';

/// A migration of the framework whose tables are read and written on the
/// connection a setting names (`HORIZON_STORE_CONNECTION`), so they are made
/// there and not on the default connection.
///
/// That holds for the application's own migrations. A [Migrator] of another
/// database (`dartisan db:transfer`), or a schema of one, is given the tables
/// itself: the setting names a connection of the application, which such a
/// run has no business with. So is an application whose only database is a
/// scratch one (`dartisan schema:diff`).
@internal
mixin ConnectionTables on Migration {
  /// The setting that names the connection.
  String get connectionSetting;

  /// The connection the setting names in [config]; null when it names none,
  /// or none of a database.
  String? configuredConnection(ConfigRepository config);

  /// The tables, those that refer to others last.
  List<String> get tables;

  /// Makes [tables] on [schema], only those not there yet: on a connection of
  /// their own, `migrate:fresh` (which empties the default connection) leaves
  /// them, and runs this again.
  Future<void> createTables(SchemaBuilder schema);

  /// Tables on another connection than the migrations' are not in their
  /// transaction.
  @override
  bool get withinTransaction {
    final migrating = Migrator.migrating;
    return _elsewhere == null ||
        (migrating != null &&
            !identical(
              migrating,
              Container.currentOrNull?.tryMake<DatabaseManager>(),
            ));
  }

  @override
  Future<void> up(SchemaBuilder schema) async =>
      createTables(await _schema(schema));

  /// Drops [tables]. On a connection of their own only those that are empty:
  /// that database may be another application's too (Laravel's audit log),
  /// and `up` keeps a table it finds, so the rows need not be this one's.
  @override
  Future<void> down(SchemaBuilder schema) async {
    final on = await _schema(schema);
    for (final table in tables.reversed) {
      if (identical(on, schema) || await _isEmpty(on, table)) {
        await on.dropIfExists(table);
      }
    }
  }

  /// Whether [table] on the connection of [on] has no rows, or is not there;
  /// one that has some is logged, with the statement that drops it.
  Future<bool> _isEmpty(SchemaBuilder on, String table) async {
    final connection = _elsewhere;
    final container = Container.current;
    try {
      final db = container.make<DatabaseManager>();
      if (!await db.table(table, connection: connection).exists()) {
        return true;
      }
    } on QueryException {
      if (await on.hasTable(table)) {
        rethrow;
      }
      return true;
    }
    container.tryMake<Logger>()?.warning(
      'The rollback of $name left the table [$table] on the connection '
      '[$connection] ($connectionSetting), because it has rows. To drop it '
      'with them, run there: ${on.grammar.compileDrop(table)}',
    );
    return false;
  }

  /// What to do when [error], of a query of [db] on [connection], is one of
  /// [tables] missing there; null when it is anything else, or when that is
  /// the default connection. `migrate` leaves out a migration it has
  /// recorded, also one that made the tables on the default connection, as
  /// these once did.
  @internal
  String? whenMissing(Object? error, DatabaseManager db, String? connection) {
    if (connection == null || connection == db.config.defaultConnection) {
      return null;
    }
    final table = db.missingTable(error, tables);
    return table == null
        ? null
        : 'The table [$table] is missing on the connection [$connection] '
              '($connectionSetting): list $runtimeType in the migrations and '
              'run `dartisan migrate`. If it says there is nothing to '
              'migrate, an earlier release made the table on the default '
              'connection: run `delete from migrations where migration = '
              "'$name'` there, then `dartisan migrate`. The old table stays "
              'until you drop it.';
  }

  /// The configured connection when it is not the default one of the
  /// application's [DatabaseManager]. Null without an application (a tool, a
  /// test), and where a manager of other connections stands in for the
  /// application's own and does not have this one; the application's own
  /// refuses a name it does not know.
  String? get _elsewhere {
    final container = Container.currentOrNull;
    final config = container?.tryMake<ConfigRepository>();
    final db = container?.tryMake<DatabaseManager>();
    if (config == null || db == null) {
      return null;
    }
    final name = configuredConnection(config);
    final known =
        db.config.connections.containsKey(name) ||
        !config.hasSection<DatabaseConfig>() ||
        identical(db.config, config.section<DatabaseConfig>());
    return !known || name == db.config.defaultConnection ? null : name;
  }

  Future<SchemaBuilder> _schema(SchemaBuilder given) async {
    final name = _elsewhere;
    if (name == null) {
      return given;
    }
    final db = Container.current.make<DatabaseManager>();
    return given.isOn(db, db.config.defaultConnection)
        ? SchemaBuilder(await db.executor(name))
        : given;
  }
}
