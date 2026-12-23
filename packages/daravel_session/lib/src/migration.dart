import 'package:daravel/daravel.dart';

import 'config.dart';

/// Laravel's `sessions` table (laravel/laravel
/// `0001_01_01_000000_create_users_table`, which creates it next to
/// `users`): `id`, `user_id`, `ip_address`, `user_agent`, `payload`,
/// `last_activity`. It creates nothing when the table exists already,
/// since a Laravel application's own migration then owns it.
///
/// With the `database` driver the table is made on `SESSION_CONNECTION`,
/// where the sessions are, else on the connection of the migrations.
final class CreateSessionsTable extends Migration {
  /// The migration creating `sessions`, as Laravel's.
  const CreateSessionsTable();

  @override
  String get name => '2026_10_29_000000_create_sessions_table';

  /// A table on another connection than the migrations' is not in their
  /// transaction.
  @override
  bool get withinTransaction => _connection == null;

  /// The connection of the table when it is not the migrations'. That of
  /// another driver is no database connection.
  static String? get _connection {
    // Without an application (a tool, a test), on the schema it is given.
    final container = Container.currentOrNull;
    final config = container?.tryMake<ConfigRepository>();
    if (config == null || !config.hasSection<SessionConfig>()) {
      return null;
    }
    final session = config.section<SessionConfig>();
    final name = session.driver == 'database' ? session.connection : null;
    final db = container?.tryMake<DatabaseManager>();
    return name == db?.config.defaultConnection ? null : name;
  }

  static Future<SchemaBuilder> _schema(SchemaBuilder given) async {
    final name = _connection;
    return name == null
        ? given
        : SchemaBuilder(
            await Container.current.make<DatabaseManager>().executor(name),
          );
  }

  @override
  Future<void> up(SchemaBuilder given) async {
    final schema = await _schema(given);
    if (await schema.hasTable('sessions')) {
      return;
    }
    await schema.create('sessions', (table) {
      table.string('id').primary();
      table.unsignedBigInteger('user_id').nullable().index();
      table.string('ip_address', length: 45).nullable();
      table.text('user_agent').nullable();
      table.longText('payload');
      table.integer('last_activity').index();
    });
  }

  @override
  Future<void> down(SchemaBuilder given) async =>
      (await _schema(given)).dropIfExists('sessions');
}
