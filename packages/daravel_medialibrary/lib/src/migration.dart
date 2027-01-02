import 'package:daravel/daravel.dart';
import 'package:meta/meta.dart';

/// spatie/laravel-medialibrary v11's `create_media_table` migration, with
/// its column order and index names.
///
/// It creates nothing when the table exists: a Laravel application that
/// ran Spatie's migration owns it. So its rollback drops the table only when
/// it has no rows. When that table is of an older release and lacks a column
/// (`generated_conversions` came with v9, `uuid` and `conversions_disk` with
/// v8), `migrate` prints the statement that adds it.
// ignore: invalid_use_of_internal_member (the framework's own)
final class CreateMediaTable extends Migration implements KeepsTables {
  /// The migration creating `media`, as Spatie's.
  const CreateMediaTable();

  @override
  String get name => '2026_10_28_000001_create_media_table';

  @override
  Future<void> up(SchemaBuilder schema) =>
      schema.createIfNotExists('media', _define);

  @internal
  @override
  Future<List<String>> lacking(SchemaBuilder schema) =>
      // ignore: invalid_use_of_internal_member (the framework's own)
      schema.lacking('media', _define);

  static void _define(Blueprint table) {
    table.id();
    // morphs('model')
    table.string('model_type');
    table.unsignedBigInteger('model_id');
    table.index(['model_type', 'model_id']);
    table.uuid('uuid').nullable().unique();
    table.string('collection_name');
    table.string('name');
    table.string('file_name');
    table.string('mime_type').nullable();
    table.string('disk');
    table.string('conversions_disk').nullable();
    table.unsignedBigInteger('size');
    table.json('manipulations');
    table.json('custom_properties');
    table.json('generated_conversions');
    table.json('responsive_images');
    table.unsignedInteger('order_column').nullable().index();
    table.timestamp('created_at').nullable();
    table.timestamp('updated_at').nullable();
  }

  @override
  Future<void> down(SchemaBuilder schema) =>
      // ignore: invalid_use_of_internal_member (the framework's own)
      schema.dropUnlessFilled('media', by: name);
}
