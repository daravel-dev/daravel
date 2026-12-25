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

  group(
    'a lock is held for all of its time, whatever the second it began in,',
    () {
      late DatabaseStore store;
      late DateTime now;
      setUp(() async {
        db = open();
        final schema = await freshSchema(db, [locks]);
        await schema.create(locks, (table) {
          table.string('key').primary();
          table.string('owner');
          table.integer('expiration').index();
        });
        store = DatabaseStore(db, lockTable: locks, pruneLottery: (0, 1));
        now = DateTime.utc(2027, 1, 1, 0, 0, 0, 900);
        Clock.travelTo(now);
        addTearDown(Clock.restore);
      });
      void pass(int milliseconds) =>
          Clock.travelTo(now = now.add(Duration(milliseconds: milliseconds)));

      test('when it is taken', () async {
        expect(await store.acquireLock('a', 'one', 1.seconds), isTrue);
        pass(990);
        expect(await store.lockOwner('a'), 'one');
        expect(await store.acquireLock('a', 'two', 1.seconds), isFalse);
        // The table holds whole seconds: less than one too many.
        pass(110);
        expect(await store.acquireLock('a', 'two', 1.seconds), isTrue);
      });

      test('and when it is refreshed', () async {
        expect(await store.acquireLock('a', 'one', 1.seconds), isTrue);
        pass(500);
        expect(await store.refreshLock('a', 'one', 2.seconds), isTrue);
        pass(1990);
        expect(await store.acquireLock('a', 'two', 1.seconds), isFalse);
      });

      test('to the last microsecond', () async {
        Clock.travelTo(now = DateTime.utc(2027, 1, 1, 0, 0, 0, 0, 700));
        expect(await store.acquireLock('a', 'one', 1.seconds), isTrue);
        pass(999);
        Clock.travelTo(now.add(const Duration(microseconds: 900)));
        expect(await store.acquireLock('a', 'two', 1.seconds), isFalse);
      });

      test('and not longer when it began with a second', () async {
        Clock.travelTo(now = DateTime.utc(2027));
        expect(await store.acquireLock('a', 'one', 1.seconds), isTrue);
        expect(
          (await db.table(locks).first())!['expiration'],
          now.millisecondsSinceEpoch ~/ 1000 + 1,
        );
        pass(1000);
        expect(await store.acquireLock('a', 'two', 1.seconds), isTrue);
      });
    },
  );
}

void main() {
  forEachDatabase(cacheLockRefreshTests);
}
