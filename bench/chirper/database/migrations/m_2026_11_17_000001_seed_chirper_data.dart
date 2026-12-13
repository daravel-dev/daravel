import 'package:daravel/daravel.dart';

/// The benchmark's data, as Laravel's Chirper seeds it in a migration:
/// 10 authors and 200 chirps, chirp N written by author ((N - 1) % 10) + 1.
final class SeedChirperData extends Migration {
  const SeedChirperData();

  @override
  String get name => '2026_11_17_000001_seed_chirper_data';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await DB.transaction(() async {
      const timestamp = '2026-01-01 00:00:00';
      for (var id = 1; id <= 10; id++) {
        await DB.table('authors').insert({
          'id': id,
          'username': 'author$id',
          'created_at': timestamp,
          'updated_at': timestamp,
        });
      }
      for (var id = 1; id <= 200; id++) {
        await DB.table('chirps').insert({
          'id': id,
          'text': 'Chirp $id',
          'author_id': ((id - 1) % 10) + 1,
          'created_at': timestamp,
          'updated_at': timestamp,
        });
      }
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await DB.transaction(() async {
      await DB.table('chirps').whereBetween('id', 1, 200).delete();
      await DB.table('authors').whereBetween('id', 1, 10).delete();
    });
  }
}
