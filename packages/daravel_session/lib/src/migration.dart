import 'package:daravel/daravel.dart';
import 'package:meta/meta.dart';

import 'config.dart';

/// Laravel's `sessions` table (laravel/laravel
/// `0001_01_01_000000_create_users_table`, which creates it next to
/// `users`): `id`, `user_id`, `ip_address`, `user_agent`, `payload`,
/// `last_activity`. It creates nothing when the table exists already,
/// since a Laravel application's own migration then owns it.
///
/// With the `database` driver the table is made on `SESSION_CONNECTION`,
/// where the sessions are, else on the connection of the migrations.
// ignore: invalid_use_of_internal_member (the framework's own)
final class CreateSessionsTable extends Migration with ConnectionTables {
  /// The migration creating `sessions`, as Laravel's.
  const CreateSessionsTable();

  @override
  String get name => '2026_10_29_000000_create_sessions_table';

  @internal
  @override
  String get connectionSetting => 'SESSION_CONNECTION';

  /// That of another driver is no database connection.
  @internal
  @override
  String? configuredConnection(ConfigRepository config) {
    if (!config.hasSection<SessionConfig>()) {
      return null;
    }
    final session = config.section<SessionConfig>();
    return session.driver == 'database' ? session.connection : null;
  }

  @internal
  @override
  List<String> get connectionTables => const ['sessions'];

  @internal
  @override
  bool get laravelTables => true;

  /// Since Laravel 11. `dartisan new` has a migration of that name too, so an
  /// empty table is left there.
  @internal
  @override
  String? get laravelTablesMadeWith => 'users';

  @internal
  @override
  bool get laravelTablesSignIn => true;

  @internal
  @override
  Future<void> createTables(SchemaBuilder schema) async {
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
}
