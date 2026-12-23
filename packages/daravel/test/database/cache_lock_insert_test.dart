import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// LK-1: the database cache store's "insert, else take over" (`acquireLock`
/// and `add`) reads only a unique violation as "taken", runs the insert in a
/// savepoint inside a transaction (PostgreSQL aborts the whole transaction
/// on a failed statement), refuses keys longer than the column instead of
/// reporting them as taken or cutting them (MySQL's `INSERT IGNORE` in
/// `increment`), and deletes an expired row only while it is still expired.
void cacheLockInsertTests(DatabaseOpener open) {
  late DatabaseManager db;
  late DatabaseStore store;

  // Tables of its own: other test files use `cache` on the same server
  // database at the same time. The columns are CreateCacheTable's.
  const cache = 'lk1_cache';
  const locks = 'lk1_cache_locks';
  setUp(() async {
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
    store = DatabaseStore(
      db,
      table: cache,
      lockTable: locks,
      pruneLottery: (0, 1),
    );
  });
  tearDown(() => db.closeAll());

  test('a held lock taken again inside a transaction answers false and '
      'leaves the transaction usable', () async {
    expect(
      await store.acquireLock('job', 'a', const Duration(minutes: 1)),
      isTrue,
    );
    await db.transaction(() async {
      expect(
        await store.acquireLock('job', 'b', const Duration(minutes: 1)),
        isFalse,
      );
      expect(
        await store.add('key', 1, ttl: const Duration(minutes: 1)),
        isTrue,
      );
      expect(
        await store.add('key', 2, ttl: const Duration(minutes: 1)),
        isFalse,
      );
      // The transaction still runs statements (PostgreSQL: not 25P02).
      expect(await db.table(cache).count(), 1);
    });
    expect(await store.lockOwner('job'), 'a');
    expect(await store.get('key'), 1, reason: 'committed');
  });

  test('an add left behind that fails rolls the transaction back, and one '
      'whose key is taken does not', () async {
    const minute = Duration(minutes: 1);
    await store.add('taken', 1, ttl: minute);
    await db.transaction(() async {
      await db.table(locks).insert({'key': 'a', 'owner': 'o', 'expiration': 1});
      store.add('taken', 2, ttl: minute).ignore();
    });
    expect(await db.table(locks).count(), 1);
    expect(await store.get('taken'), 1);

    final broken = DatabaseStore(
      db,
      table: 'lk1_no_such_table',
      lockTable: locks,
      pruneLottery: (0, 1),
    );
    await expectLater(
      db.transaction(() async {
        await db.table(locks).insert({
          'key': 'b',
          'owner': 'o',
          'expiration': 1,
        });
        broken.add('key', 1, ttl: minute).ignore();
      }),
      throwsA(isA<QueryException>()),
    );
    expect(await db.table(locks).count(), 1);
  });

  test('the owner takes its lock again within the same second (#881): '
      'MySQL and MariaDB count the rows an UPDATE changed, and this one '
      'writes the values the row has', () async {
    Clock.fake(DateTime.utc(2026, 1, 1, 12));
    addTearDown(Clock.restore);
    const ten = Duration(seconds: 10);
    expect(await store.acquireLock('job', 'a', ten), isTrue);
    expect(await store.acquireLock('job', 'a', ten), isTrue);
    expect(await store.lockOwner('job'), 'a');
    // Another owner still does not get it, then does once it expired.
    expect(await store.acquireLock('job', 'b', ten), isFalse);
    expect(await store.lockOwner('job'), 'a');
    Clock.travel(const Duration(seconds: 10));
    expect(await store.acquireLock('job', 'b', ten), isTrue);
    expect(await store.lockOwner('job'), 'b');
    // An expired lock of its own, taken back in the second it ended with
    // a time of zero: the same values again.
    Clock.travel(const Duration(seconds: 10));
    expect(await store.acquireLock('job', 'b', Duration.zero), isTrue);
    expect(await store.acquireLock('job', 'b', Duration.zero), isTrue);
  });

  test('a key longer than the column is refused, not reported as taken '
      'or cut', () async {
    final long = 'k' * 300;
    await expectLater(
      store.acquireLock(long, 'a', const Duration(minutes: 1)),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      store.add(long, 1, ttl: const Duration(minutes: 1)),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(store.increment(long), throwsA(isA<ArgumentError>()));
    await expectLater(store.put(long, 1), throwsA(isA<ArgumentError>()));
    await expectLater(store.forever(long, 1), throwsA(isA<ArgumentError>()));
    await expectLater(
      store.putMany({'short': 1, long: 2}),
      throwsA(isA<ArgumentError>()),
    );
    expect(await db.table(cache).count(), 0, reason: 'nothing cut and kept');
    expect(await db.table(locks).count(), 0);
    final fits = 'k' * 255;
    expect(
      await store.acquireLock(fits, 'a', const Duration(minutes: 1)),
      isTrue,
    );
    expect(await store.increment(fits), 1);
    await store.put(fits, 7);
    expect(await store.get(fits), 7);
  });

  test('an error other than a unique violation is thrown, not read as '
      'taken', () async {
    final missing = DatabaseStore(
      db,
      table: 'no_such_cache',
      lockTable: 'no_such_locks',
      pruneLottery: (0, 1),
    );
    await expectLater(
      missing.acquireLock('job', 'a', const Duration(minutes: 1)),
      throwsA(isA<QueryException>()),
    );
    await expectLater(
      missing.add('key', 1, ttl: const Duration(minutes: 1)),
      throwsA(isA<QueryException>()),
    );
  });

  test('an expired row is deleted only while it is still expired', () async {
    await db.table(cache).insert({
      'key': 'old',
      'value': '{"v":1}',
      'expiration': 1,
    });
    final (value, queries) = await db.captureQueries(() => store.get('old'));
    expect(value, isNull);
    final deletes = [
      for (final query in queries)
        if (query.sql.toUpperCase().startsWith('DELETE')) query,
    ];
    expect(deletes, hasLength(1));
    expect(
      deletes.single.sql,
      contains('expiration'),
      reason: 'a value written meanwhile under the key is kept',
    );
    expect(await db.table(cache).count(), 0);
  });
}

void main() {
  forEachDatabase(cacheLockInsertTests);
}
