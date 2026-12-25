import 'dart:io';

import 'package:daravel/daravel.dart'
    show CacheRateLimitStore, RateLimitAlgorithm, RateLimiter;
import 'package:daravel_redis/daravel_redis.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// `TestRedis` of daravel_test answers `RedisStore` as Redis does: the same
/// tests run on a real server when `DARAVEL_TEST_REDIS` names one.
void main() {
  final real = Platform.environment['DARAVEL_TEST_REDIS'];

  Future<RedisClient> connect(String url) async {
    final client = RedisClient(RedisConnectionConfig.fromUrl(url));
    addTearDown(client.close);
    return client;
  }

  void behaves(Future<String> Function() url, {bool server = false}) {
    late RedisStore store;

    setUp(() async {
      store = RedisStore(
        await connect(await url()),
        prefix: 'test_redis_${DateTime.now().microsecondsSinceEpoch}:',
      );
      addTearDown(store.flush);
    });

    test('values, with and without an expiry', () async {
      expect(await store.getStrict('a'), isNull);
      await store.put('a', {'name': 'Zoë', 'line': 'a\r\nb'});
      await store.put('b', 2, ttl: const Duration(milliseconds: 900));
      await store.put('d', 3, ttl: const Duration(milliseconds: 80));
      expect(await store.many(['a', 'b', 'c']), {
        'a': {'name': 'Zoë', 'line': 'a\r\nb'},
        'b': 2,
        'c': null,
      });
      expect(await store.add('a', 1), isFalse);
      expect(await store.touch('a', const Duration(minutes: 1)), isTrue);
      expect(await store.touch('c', const Duration(minutes: 1)), isFalse);
      expect(await store.increment('n', 3), 3);
      expect(await store.decrement('n'), 2);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(await store.get('d'), isNull);
      expect(await store.add('d', 1), isTrue);
      expect(await store.forget('a'), isTrue);
      expect(await store.forget('a'), isFalse);
    });

    test('locks belong to their owner', () async {
      const ttl = Duration(seconds: 5);
      expect(await store.acquireLock('l', 'me', ttl), isTrue);
      expect(await store.acquireLock('l', 'you', ttl), isFalse);
      expect(await store.lockOwner('l'), 'me');
      expect(await store.refreshLock('l', 'you', ttl), isFalse);
      expect(await store.refreshLock('l', 'me', ttl), isTrue);
      expect(await store.releaseLock('l', 'you'), isFalse);
      expect(await store.releaseLock('l', 'me'), isTrue);
      expect(await store.acquireLock('l', 'you', ttl), isTrue);
    });

    test('a window counts up to its limit', () async {
      const window = Duration(seconds: 30);
      for (var hit = 1; hit <= 2; hit++) {
        final result = await store.hitWindow('w', 2, window);
        expect((result.allowed, result.hits), (true, hit));
      }
      final refused = await store.hitWindow('w', 2, window);
      expect((refused.allowed, refused.hits), (false, 2));
      expect(
        refused.resetAt.difference(DateTime.now()).inSeconds,
        inInclusiveRange(25, 30),
      );
      expect((await store.currentWindow('w'))!.hits, 2);
    });

    test('a rate limit whose counter is no number is asked where it is '
        'counted', () async {
      const minute = Duration(minutes: 1);
      final limiter = CacheRateLimitStore(() => store);
      final key = '${store.prefix}rate_limiter:login:window';
      for (final damage in [
        ['SET', key, 'five'],
        ['SET', key, '100.0'],
        ['SET', key, '1e3'],
        if (server) ['RPUSH', key, '100'],
      ]) {
        await store.client.command(damage);
        expect(await limiter.attempts('login', minute), 0, reason: '$damage');
        for (var used = 1; used <= 3; used++) {
          final hit = await limiter.attempt('login', 3, minute);
          expect(hit.allowed, isTrue, reason: '$damage');
          expect(await limiter.attempts('login', minute), used);
        }
        expect((await limiter.attempt('login', 3, minute)).allowed, isFalse);
        expect(
          await limiter.availableIn('login', 3, minute),
          allOf(greaterThan(Duration.zero), lessThanOrEqualTo(minute)),
        );
        await limiter.clear('login');
        expect(await limiter.attempts('login', minute), 0);
      }
    });

    test('clear() of a rate limit reaches its count, on redis and tiered, and '
        'no other value', () async {
      const minute = Duration(minutes: 1);
      final tiered = TieredStore(
        RedisStore(store.client, prefix: '${store.prefix}tiered:'),
        shared: store,
      );
      for (final (name, counts) in [('redis', store), ('tiered', tiered)]) {
        final limiter = RateLimiter(store: CacheRateLimitStore(() => counts));
        for (final algorithm in [
          RateLimitAlgorithm.fixedWindow,
          if (server) ...[
            RateLimitAlgorithm.slidingWindow,
            RateLimitAlgorithm.gcra,
          ],
        ]) {
          Future<bool> attempt() async => (await limiter.attempt(
            'login',
            2,
            minute,
            algorithm: algorithm,
          )).allowed;
          final reason = '$name, ${algorithm.name}';
          expect(
            [await attempt(), await attempt(), await attempt()],
            [true, true, false],
            reason: reason,
          );
          await limiter.clear('login');
          expect(await limiter.attempts('login', minute), 0, reason: reason);
          expect(await attempt(), isTrue, reason: reason);
          await limiter.clear('login');
        }
      }
      // A value of the redis store under the key without its suffix.
      final beside = 'rate_limiter:${RateLimiter.storeKey('login')}';
      await store.put(beside, 1);
      await RateLimiter(store: CacheRateLimitStore(() => tiered))
          .clear('login');
      expect(await store.get(beside), 1);
    });

    test('flush takes the keys of its prefix only', () async {
      final other = RedisStore(store.client, prefix: 'x${store.prefix}');
      await other.put('kept', 1);
      await store.put('gone', 1);
      await store.flush();
      expect(await store.get('gone'), isNull);
      expect(await other.get('kept'), 1);
      await other.flush();
    });
  }

  group('TestRedis', () => behaves(() async => (await TestRedis.start()).url));

  group(
    'a real server',
    () => behaves(() async => real!, server: true),
    skip: real == null ? 'DARAVEL_TEST_REDIS is not set' : null,
    tags: 'integration',
  );

  test('what a silent one was sent runs when it is back, on the database it '
      'was sent to', () async {
    final redis = await TestRedis.start();
    final client = RedisClient(
      RedisConnectionConfig(
        port: redis.port,
        database: 1,
        commandTimeout: const Duration(milliseconds: 150),
      ),
    );
    addTearDown(client.close);
    await client.command(['PING']);
    final storm = await Storm.redisDown(redis, outage: RedisOutage.silent);
    await expectLater(
      client.set('late', 'written'),
      throwsA(isA<RedisConnectionException>()),
    );
    expect(redis['late'], isNull);
    await storm.end();
    expect(redis['late'], 'written');
    expect(await (await connect(redis.url)).get('late'), isNull);
  });

  test('a value that is no number is an error, and the next answer is the '
      'next command\'s', () async {
    final client = await connect((await TestRedis.start()).url);
    await client.set('text', 'abc');
    final (failed, text) = await (
      client
          .command(['INCRBY', 'text', 1])
          .then<Object?>((_) => null, onError: (Object error) => error),
      client.get('text'),
    ).wait;
    expect(failed, isA<RedisCommandException>());
    expect(text, 'abc');
  });

  test('names what it cannot do', () async {
    final redis = await TestRedis.start();
    final client = await connect(redis.url);
    await expectLater(
      client.command(['LPUSH', 'queue', 'job']),
      throwsA(
        isA<RedisCommandException>().having(
          (error) => '$error',
          'text',
          contains('TestRedis does not know the command LPUSH'),
        ),
      ),
    );
  });

  for (final outage in RedisOutage.values) {
    test('Storm.redisDown, ${outage.name}: unreachable, and back with its '
        'data', () async {
      final redis = await TestRedis.start();
      final client = RedisClient(
        RedisConnectionConfig(
          port: redis.port,
          commandTimeout: const Duration(milliseconds: 150),
        ),
      );
      addTearDown(client.close);
      final store = RedisStore(client);
      await store.put('a', 1);

      final storm = await Storm.redisDown(redis, outage: outage);
      final met = Stopwatch()..start();
      do {
        await expectLater(
          store.getStrict('a'),
          throwsA(isA<RedisConnectionException>()),
        );
        // The first command may end with the connection it had, and the next
        // wait its turn to reconnect.
        await Future<void>.delayed(const Duration(milliseconds: 20));
      } while (storm.hits == 0 && met.elapsed < const Duration(seconds: 5));
      expect(storm.hits, outage == RedisOutage.refused ? isNull : isPositive);
      await storm.end();
      await storm.end();
      expect(redis['a'], '1');

      final back = Stopwatch()..start();
      while (await store.get('a') == null) {
        expect(back.elapsed, lessThan(const Duration(seconds: 5)));
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
  }

  group('undone at the end of the test', () {
    late TestRedis redis;
    setUpAll(() async => redis = await TestRedis.start());

    test('a test leaves Redis down', () => Storm.redisDown(redis));

    test('and the next one finds it', () async {
      expect(await (await connect(redis.url)).command(['PING']), 'PONG');
    });
  });
}
