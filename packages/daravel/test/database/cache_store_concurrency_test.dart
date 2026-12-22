import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

void main() {
  forEachDatabase(cacheStoreConcurrencyTests);
  test('many preserves aliases on a SQLite NOCASE cache table', () async {
    final db = sqliteInMemory();
    addTearDown(db.closeAll);
    await db.statement(
      'CREATE TABLE aliases ("key" TEXT COLLATE NOCASE PRIMARY KEY, '
      'value TEXT NOT NULL, expiration INTEGER NOT NULL)',
    );
    final store = DatabaseStore(db, table: 'aliases', pruneLottery: (0, 1));
    await store.put('User', 42);
    expect(await store.many(['USER', 'user', 'missing']), {
      'USER': 42,
      'user': 42,
      'missing': null,
    });
    expect(await store.many(['User', 'user']), {'User': 42, 'user': 42});
  });

  // A database file shared by two pools, as worker isolates share it.
  group('sqlite file', () {
    late Directory dir;
    setUpAll(() => dir = Directory.systemTemp.createTempSync('daravel_cas'));
    tearDownAll(() => dir.deleteSync(recursive: true));
    cacheStoreConcurrencyTests(
      () => DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'sqlite',
          connections: {
            'sqlite': ConnectionConfig(
              driver: 'sqlite',
              database: '${dir.path}/cache.sqlite',
            ),
          },
        ),
      ),
    );
  });
}

/// The database cache store shared by several machines (two pools here):
/// counters and the rate limits built on them must not lose updates. Also
/// run on MySQL and MariaDB by daravel_mysql/test/orm_matrix_test.dart.
void cacheStoreConcurrencyTests(DatabaseOpener open) {
  late DatabaseManager first;
  late DatabaseManager second;

  setUp(() async {
    first = open();
    second = open();
    final schema = await freshSchema(first, ['cache', 'cache_locks']);
    await const CreateCacheTable().up(schema);
  });
  tearDown(() async {
    await first.closeAll();
    await second.closeAll();
  });

  test('many keeps request order across batches and includes misses', () async {
    final store = DatabaseStore(first, pruneLottery: (0, 1));
    final keys = [for (var i = 0; i < 52; i++) 'item-$i'];
    await store.putMany({
      for (final key in keys) key: [key],
    });
    final requested = [...keys.reversed, keys.first, 'missing', keys.last];
    final (values, queries) = await first.captureQueries(
      () => store.many(requested),
    );
    expect(values.keys, [...keys.reversed, 'missing']);
    expect(values, {
      for (final key in keys) key: [key],
      'missing': null,
    });
    expect(queries.length, lessThanOrEqualTo(3));
    final (empty, none) = await first.captureQueries(() => store.many([]));
    expect(empty, isEmpty);
    expect(none, isEmpty);
  });

  test('many resolves key spellings the same way as get', () async {
    final store = DatabaseStore(first);
    await store.put('User', 'Alice');
    final keys = ['User', 'user', 'USER', 'missing'];
    expect(await store.many(keys), {
      for (final key in keys) key: await store.get(key),
    });
  });

  test('many only deletes requested rows that are still expired', () async {
    final store = DatabaseStore(first, pruneLottery: (0, 1));
    await store.put('live', 7);
    for (final key in ['old', 'stale', 'unrequested']) {
      await store.put(key, 1, ttl: const Duration(seconds: -60));
    }
    await first.table('cache').insert({
      'key': 'foreign',
      'value': 'i:5;',
      'expiration': DatabaseStore.foreverExpiration,
    });
    final (values, queries) = await first.captureQueries(
      () => store.many(['old', 'live', 'stale', 'foreign']),
    );
    expect(values, {'old': null, 'live': 7, 'stale': null, 'foreign': null});
    final deletes = queries.where(
      (q) => q.sql.toUpperCase().startsWith('DELETE'),
    );
    expect(deletes.single.sql, contains('expiration'));
    expect(
      await first.table('cache').pluck('key'),
      unorderedEquals(['live', 'unrequested', 'foreign']),
    );
  });

  test('touch changes the expiration, not the value', () async {
    // A frozen clock: expirations are whole seconds, so a real one could
    // tick past a short TTL between put and touch.
    Clock.freeze();
    addTearDown(Clock.restore);
    final store = DatabaseStore(first);
    await store.put('hits', 4, ttl: const Duration(minutes: 1));
    expect(await store.touch('hits', const Duration(hours: 1)), isTrue);
    // Past the original TTL: only the touched expiration keeps it.
    Clock.travel(const Duration(minutes: 2));
    expect(await store.get('hits'), 4);
    expect(await store.touch('missing', const Duration(hours: 1)), isFalse);
  });

  test('concurrent increments from two machines are all counted', () async {
    if (first.dialectOf() == SqlDialect.sqlite &&
        first.config.connections.values.first.database == ':memory:') {
      markTestSkipped('Two pools cannot share one in-memory SQLite database.');
      return;
    }
    final a = DatabaseStore(first);
    final b = DatabaseStore(second);
    await a.put('hits', 0, ttl: const Duration(minutes: 1));
    await Future.wait([
      for (var i = 0; i < 20; i++) ...[
        a.increment('hits'),
        b.increment('hits'),
      ],
    ]);
    expect(await a.get('hits'), 40);
  });

  test('a shared rate limit never lets more through than its limit', () async {
    if (first.dialectOf() == SqlDialect.sqlite &&
        first.config.connections.values.first.database == ':memory:') {
      markTestSkipped('Two pools cannot share one in-memory SQLite database.');
      return;
    }
    final a = CacheRateLimitStore(() => DatabaseStore(first));
    final b = CacheRateLimitStore(() => DatabaseStore(second));
    const window = Duration(minutes: 1);
    final results = await Future.wait([
      for (var i = 0; i < 15; i++) ...[
        a.attempt('login', 10, window),
        b.attempt('login', 10, window),
      ],
    ]);
    expect(results.where((r) => r.allowed), hasLength(10));
    expect(await a.attempts('login', window), 10);
  });

  test('one upsert per attempt: blocked hits are not counted, the window '
      'resets when it ends', () async {
    final limiter = CacheRateLimitStore(() => DatabaseStore(first));
    const window = Duration(minutes: 1);
    final start = DateTime.now().toUtc();
    Clock.fake(start);
    addTearDown(Clock.restore);

    final allowed = [
      for (var i = 0; i < 3; i++)
        (await limiter.attempt('api', 2, window)).allowed,
    ];
    expect(allowed, [true, true, false]);
    final blocked = await limiter.attempt('api', 2, window);
    expect(blocked.allowed, isFalse);
    expect(blocked.retryAfter, greaterThan(const Duration(seconds: 55)));
    expect(await limiter.attempts('api', window), 2);
    expect(
      await limiter.availableIn('api', 2, window),
      greaterThan(const Duration(seconds: 55)),
    );

    Clock.travelTo(start.add(const Duration(minutes: 1, seconds: 1)));
    final fresh = await limiter.attempt('api', 2, window);
    expect(fresh.allowed, isTrue);
    expect(fresh.remaining, 1);

    await limiter.clear('api');
    expect(await limiter.attempts('api', window), 0);
    expect(await limiter.availableIn('api', 2, window), Duration.zero);
  });
}
