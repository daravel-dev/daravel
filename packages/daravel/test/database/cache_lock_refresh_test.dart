import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../cache/lock_refresh_test.dart' show lockRefreshContract;
import 'support/test_databases.dart';

/// #565: the database cache store refreshes a lock with one `UPDATE` that
/// checks the owner and the expiration, on every database (MySQL and
/// MariaDB through `daravel_mysql/test/orm_matrix_test.dart`).
void cacheLockRefreshTests(DatabaseOpener open) {
  late DatabaseManager db;

  // Tables of its own: other test files use `cache` on the same server
  // database at the same time. The columns are CreateCacheTable's.
  const cache = 'lk565_cache';
  const locks = 'lk565_cache_locks';

  lockRefreshContract(() async {
    db = open();
    final schema = await freshSchema(db, [cache, locks]);
    await schema.create(cache, (table) {
      table.string('key').primary();
      table.mediumText('value');
      table.integer('expiration').index();
    });
    await schema.create(locks, (table) {
      table.string('key').primary();
      table.string('owner');
      table.integer('expiration').index();
    });
    return DatabaseStore(
      db,
      table: cache,
      lockTable: locks,
      pruneLottery: (0, 1),
    );
  });
  tearDown(() => db.closeAll());
}

void main() {
  forEachDatabase(cacheLockRefreshTests);
}
