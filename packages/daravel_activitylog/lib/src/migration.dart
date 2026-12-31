// The framework's own mixin and interface for such tables.
// ignore_for_file: invalid_use_of_internal_member
import 'package:daravel/daravel.dart';
import 'package:meta/meta.dart';

import 'activity_log.dart';

/// spatie/laravel-activitylog v4's `activity_log` table: its three
/// migrations (`create_activity_log_table`, `add_event_column`,
/// `add_batch_uuid_column`) in one, with Spatie's column order and index
/// names, in the table of `ACTIVITY_LOGGER_TABLE_NAME`.
///
/// It creates nothing when the table exists: a Laravel application that
/// ran Spatie's migrations owns it. When that one lacks a column (`event` and
/// `batch_uuid` came with 4.x, and 5.x has no `batch_uuid`), `migrate` prints
/// the statement that adds it.
///
/// The table is made on `ACTIVITY_LOGGER_DB_CONNECTION`, where activities
/// are written, else on the connection of the migrations.
final class CreateActivityLogTable extends Migration
    with ConnectionTables
    implements KeepsTables {
  /// The migration creating `activity_log`, as Spatie's.
  const CreateActivityLogTable();

  @override
  String get name => '2026_10_28_000000_create_activity_log_table';

  @internal
  @override
  String get connectionSetting => 'ACTIVITY_LOGGER_DB_CONNECTION';

  @internal
  @override
  String? configuredConnection(ConfigRepository config) =>
      ActivityLog.config.connection;

  @internal
  @override
  List<String> get connectionTables => [ActivityLog.config.tableName];

  @internal
  @override
  bool get laravelTables => true;

  @internal
  @override
  Future<void> createTables(SchemaBuilder schema) =>
      schema.createIfNotExists(ActivityLog.config.tableName, _define);

  @internal
  @override
  Future<List<String>> lacking(SchemaBuilder schema) async =>
      (await schemaOn(schema)).lacking(ActivityLog.config.tableName, _define);

  static void _define(Blueprint table) {
    table.id();
    table.string('log_name').nullable();
    table.text('description');
    // nullableMorphs('subject', 'subject'), with `event` after
    // subject_type as Spatie's add_event_column puts it.
    table.string('subject_type').nullable();
    table.string('event').nullable();
    table.unsignedBigInteger('subject_id').nullable();
    table.index(['subject_type', 'subject_id'], name: 'subject');
    table.string('causer_type').nullable();
    table.unsignedBigInteger('causer_id').nullable();
    table.index(['causer_type', 'causer_id'], name: 'causer');
    table.json('properties').nullable();
    table.uuid('batch_uuid').nullable();
    table.timestamps();
    table.index(['log_name']);
  }
}
