import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// `remember`, `rememberForever` and `flexible` while Redis is gone: a
/// miss, computed once per isolate, without the lock and without a write.
/// `Cache.lock` itself stays closed.
void main() {
  late FakeRedis redis;
  late RedisClient client;
  // Long enough that a machine that halts for a moment is not taken for a
  // second command that timed out.
  const timeout = Duration(seconds: 1);
  final lost = throwsA(isA<RedisConnectionException>());

  setUp(() async {
    redis = await FakeRedis.listen();
    client = RedisClient(
      RedisConnectionConfig(
        port: redis.port,
        commandTimeout: timeout,
        // Windows takes two seconds to refuse a connection.
        connectTimeout: const Duration(milliseconds: 300),
      ),
    );
  });

  tearDown(() async {
    await client.close();
    await redis.stop();
  });

  final caches = <String, CacheRepository Function()>{
    'redis': () => CacheRepository(RedisStore(client), prefix: 'p_'),
    'redis tags': () =>
        CacheRepository(RedisStore(client), prefix: 'p_').tags(['a', 'b']),
    'tiered': () => CacheRepository(
      TieredStore(
        RedisStore(client, prefix: 'tiered:'),
        shared: RedisStore(client),
      ),
      prefix: 'p_',
    ),
    'tiered tags': () => CacheRepository(
      TieredStore(
        RedisStore(client, prefix: 'tiered:'),
        shared: RedisStore(client),
      ),
      prefix: 'p_',
    ).tags(['a']),
  };

  final outages = <String, Future<void> Function()>{
    'refuses the port': () => redis.stop(),
    'accepts and drops connections': () async =>
        redis.mode = FakeRedisMode.dropping,
    'accepts connections and never answers': () async =>
        redis.mode = FakeRedisMode.silent,
  };

  /// Each on a key of its own: a lock whose release was lost holds its key
  /// for a moment after Redis is back.
  Map<String, Future<String> Function()> reads(
    CacheRepository cache,
    FutureOr<String> Function() compute,
  ) => {
    'remember': () =>
        cache.remember('remember', const Duration(minutes: 1), compute),
    'rememberForever': () => cache.rememberForever('rememberForever', compute),
    'flexible': () => cache.flexible('flexible', (
      const Duration(minutes: 1),
      const Duration(minutes: 2),
    ), compute),
  };

  for (final MapEntry(key: store, value: open) in caches.entries) {
    for (final MapEntry(key: outage, value: takeAway) in outages.entries) {
      test('$store, Redis $outage: computed once for concurrent callers, '
          'nothing thrown', () async {
        final cache = open();
        await cache.put('warm', 1);
        await takeAway();
        var runs = 0;
        Future<String> compute() async {
          runs++;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return 'fresh';
        }

        for (final MapEntry(key: name, value: read) in reads(
          cache,
          compute,
        ).entries) {
          runs = 0;
          final waited = Stopwatch()..start();
          expect(
            await Future.wait([for (var i = 0; i < 5; i++) read()]),
            List.filled(5, 'fresh'),
            reason: name,
          );
          expect(runs, 1, reason: name);
          // One command times out, not one for the read, the lock, the
          // write and the release each.
          expect(waited.elapsed, lessThan(timeout * 2), reason: name);
        }
        await expectLater(cache.lock('l').get(), lost);
      });
    }

    test('$store: one computation for callers that each ask for the cache, '
        'as requests do', () async {
      final plain = RedisStore(client);
      final tiered = TieredStore(
        RedisStore(client, prefix: 'tiered:'),
        shared: plain,
      );
      // `Cache.tags([...])` makes a repository at every call.
      final base = CacheRepository(
        store.startsWith('tiered') ? tiered : plain,
        prefix: 'p_',
      );
      CacheRepository ask([List<String> tags = const ['a', 'b']]) =>
          store.endsWith('tags') ? base.tags(tags) : base;
      await redis.stop();
      for (final name in ['remember', 'rememberForever', 'flexible']) {
        var runs = 0;
        Future<String> compute() async {
          runs++;
          await Future<void>.delayed(const Duration(milliseconds: 100));
          return 'fresh';
        }

        expect(
          await Future.wait([
            for (var i = 0; i < 5; i++) reads(ask(), compute)[name]!(),
          ]),
          List.filled(5, 'fresh'),
        );
        expect(runs, 1, reason: name);
      }
      if (store.endsWith('tags')) {
        // Other tags, and another prefix, hold another value.
        expect(
          await Future.wait([
            for (final (i, cache) in [
              ask(),
              ask(['a']),
              CacheRepository(base.store, prefix: 'q_').tags(['a', 'b']),
            ].indexed)
              cache.remember('k', null, () async {
                await Future<void>.delayed(const Duration(milliseconds: 50));
                return i;
              }),
          ]),
          [0, 1, 2],
        );
      }
    });

    test('$store: Redis lost while computing: the value is returned', () async {
      for (final name in ['remember', 'rememberForever', 'flexible']) {
        final cache = open();
        final read = reads(cache, () async {
          await redis.stop();
          return 'fresh';
        })[name]!;
        expect(await read(), 'fresh', reason: name);
        await redis.start();
        expect(await cache.get<Object>(name), isNull, reason: name);
      }
    });

    test('$store: Redis lost while computing does not hold the key once it '
        'is back', () async {
      for (final name in ['remember', 'flexible']) {
        final cache = open();
        await reads(cache, () async {
          redis.mode = FakeRedisMode.dropping;
          return 'fresh';
        })[name]!();
        redis.mode = FakeRedisMode.up;
        final waited = Stopwatch()..start();
        expect(await reads(cache, () => 'again')[name]!(), 'again');
        // Not the ten seconds the lock lasts.
        expect(waited.elapsed, lessThan(const Duration(seconds: 3)));
      }
    });

    test('$store: cached again once Redis is back', () async {
      final cache = open();
      await redis.stop();
      expect(await cache.remember('k', null, () => 'down'), 'down');
      await redis.start();
      expect(await cache.remember('k', null, () => 'up'), 'up');
      expect(await cache.remember('k', null, () => 'later'), 'up');
      expect(redis.keys.where((k) => k.contains('remember:')), isEmpty);
    });
  }

  test('a typed collection that JSON brings back without its types, and Redis '
      'lost while computing: the value is returned', () async {
    final cache = caches['redis']!();
    const window = (Duration(minutes: 1), Duration(minutes: 2));
    Future<List<Map<String, Object?>>> read(
      FutureOr<List<Map<String, Object?>>> Function() compute,
    ) => cache.flexible('typed', window, compute);
    await read(
      () => [
        {'id': 1},
      ],
    );
    expect(
      await read(() async {
        await redis.stop();
        return [
          {'id': 2},
        ];
      }),
      [
        {'id': 2},
      ],
    );
  });

  test('an error of the computation is its own, also when it is that Redis '
      'is gone', () async {
    final cache = caches['redis']!();
    var runs = 0;
    for (final read in reads(cache, () {
      runs++;
      throw const RedisConnectionException('of the loader');
    }).values) {
      runs = 0;
      await expectLater(
        read(),
        throwsA(
          isA<RedisConnectionException>().having(
            (e) => e.message,
            'message',
            'of the loader',
          ),
        ),
      );
      expect(runs, 1);
    }
  });

  test('locks on a server of their own that is gone: computed without the '
      'lock, and stored', () async {
    final locks = await FakeRedis.listen();
    final lockClient = RedisClient(RedisConnectionConfig(port: locks.port));
    addTearDown(lockClient.close);
    await locks.stop();
    final cache = CacheRepository(RedisStore(client, lockClient: lockClient));
    expect(await cache.remember('k', null, () => 'fresh'), 'fresh');
    expect(await cache.get<String>('k'), 'fresh');
  });

  test('a tag whose id cannot be read is not given a new one', () async {
    final cache = caches['tiered tags']!();
    await cache.put('k', 'v');
    final ids = {for (final key in redis.keys) key: redis[key]};
    await redis.stop();
    expect(await cache.get<String>('k'), isNull);
    expect(await cache.many(['k']), {'k': null});
    await redis.start();
    expect({for (final key in redis.keys) key: redis[key]}, ids);
    expect(await cache.get<String>('k'), 'v');
  });
}
