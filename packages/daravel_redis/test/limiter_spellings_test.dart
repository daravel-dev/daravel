@Tags(['integration'])
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// Spellings of one key count together in Redis, with every algorithm, and
/// `clear` leaves counted what was written in another way than its key.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test('spellings (skipped: DARAVEL_TEST_REDIS not set)', () {}, skip: true);
    return;
  }
  const decay = Duration(minutes: 1);
  late RedisClient client;
  late String prefix;
  setUp(() {
    prefix = 'test_${Random().nextInt(1 << 32)}_';
    client = RedisClient(RedisConnectionConfig.fromUrl(url));
  });
  tearDown(() async {
    final keys = await client.scan(match: '$prefix*').toList();
    if (keys.isNotEmpty) {
      await client.del(keys);
    }
    await client.close();
  });

  for (final algorithm in RateLimitAlgorithm.values) {
    group(algorithm.name, () {
      late RateLimiter limiter;
      setUp(() {
        final store = RedisStore(client, prefix: prefix);
        limiter = RateLimiter(store: CacheRateLimitStore(() => store));
      });

      Future<bool> enters(String key) async {
        final result = await limiter.attempt(
          key,
          5,
          decay,
          algorithm: algorithm,
        );
        expect(result.degraded, isFalse);
        return result.allowed;
      }

      Future<int> allowed(String key) async {
        var count = 0;
        while (count < 50 && await enters(key)) {
          count++;
        }
        return count;
      }

      for (final (mine, other) in const [
        ('login:Ana@x.io', 'login:ana@x.io'),
        ('login:ana@x.io', 'login:Ana@x.io'),
        ('login:ANA@x.io', 'login:Ana@x.io'),
      ]) {
        test('clear of [$mine] leaves [$other] counted', () async {
          var others = 0;
          for (var round = 0; round < 6; round++) {
            for (var i = 0; i < 4; i++) {
              if (await enters(other)) {
                others++;
              }
            }
            await enters(mine);
            await limiter.clear(mine);
          }
          expect(others, inInclusiveRange(4, 5));
        });
      }

      for (final key in const ['import:5', 'Import:5']) {
        test('[$key], always written so, starts over when it is cleared, '
            'however often', () async {
          for (var round = 0; round < 3; round++) {
            expect(await allowed(key), 5, reason: 'round $round');
            await limiter.clear(key);
          }
        });
      }

      for (final (mine, other) in const [
        ('login:bo@x.io', 'login:Bo@x.io'),
        ('login:Bo@x.io', 'login:bo@x.io'),
      ]) {
        test('[$mine], cleared each time, is let in however often beside '
            '[$other]', () async {
          expect(await enters(other), isTrue);
          for (var i = 0; i < 12; i++) {
            expect(await enters(mine), isTrue, reason: 'sign-in $i');
            await limiter.clear(mine);
          }
        });
      }

      test('what is kept of a key ends by itself', () async {
        await enters('Import:5');
        await enters('import:5');
        await limiter.clear('Import:5');
        await enters('Import:5');
        final keys = await client.scan(match: '$prefix*').toList();
        // The count of all, that of the others, that this one is counted by
        // itself, and its count.
        expect(keys, hasLength(4), reason: '$keys');
        final longest = algorithm == RateLimitAlgorithm.fixedWindow
            ? decay
            : const Duration(days: 1);
        for (final key in keys) {
          final left = (await client.command(['PTTL', key]))! as int;
          expect(
            left,
            inInclusiveRange(1, longest.inMilliseconds),
            reason: key,
          );
        }
      });
    });
  }

  test('a limit by the hour stays counted beside a short one of another '
      'algorithm on the same key', () async {
    final store = RedisStore(client, prefix: prefix);
    final limiter = RateLimiter(store: CacheRateLimitStore(() => store));
    const short = Duration(milliseconds: 100);
    Future<bool> enters(String key) async =>
        (await limiter.attempt(key, 5, const Duration(hours: 1))).allowed &&
        (await limiter.attempt(
          key,
          3,
          short,
          algorithm: RateLimitAlgorithm.slidingWindow,
        )).allowed;

    var others = 0;
    for (var round = 0; round < 6; round++) {
      for (var i = 0; i < 2; i++) {
        others += await enters('login:Ana@x.io') ? 1 : 0;
      }
      await Future<void>.delayed(short * 3);
      await enters('login:ana@x.io');
      await limiter.clear('login:ana@x.io');
    }
    expect(others, inInclusiveRange(1, 5));
  });

  test('clients at once, one of which signs in again and again: the others '
      'have no attempt more', () async {
    for (var round = 0; round < 30; round++) {
      final limiters = [
        for (var i = 0; i < 2; i++)
          RateLimiter(
            store: CacheRateLimitStore(
              () => RedisStore(client, prefix: '$prefix$round:'),
            ),
          ),
      ];
      var others = 0;
      await Future.wait([
        for (final limiter in limiters) ...[
          for (var client = 0; client < 3; client++)
            Future(() async {
              for (var i = 0; i < 5; i++) {
                final tried = await limiter.attempt('login:Ana', 5, decay);
                others += tried.allowed ? 1 : 0;
              }
            }),
          Future(() async {
            for (var i = 0; i < 5; i++) {
              if ((await limiter.attempt('login:ana', 5, decay)).allowed) {
                await limiter.clear('login:ana');
              }
            }
          }),
        ],
      ]);
      expect(others, lessThanOrEqualTo(5), reason: 'round $round');
    }
  });
}
