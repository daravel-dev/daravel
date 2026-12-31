@Tags(['integration'])
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// Periods that are no whole seconds.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test('periods (skipped: DARAVEL_TEST_REDIS not set)', () {}, skip: true);
    return;
  }
  late String prefix;
  late RedisClient client;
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

  for (final (us, seconds) in [
    (500000, 1),
    (1000000, 1),
    (1000001, 2),
    (1500000, 2),
    (2001000, 3),
  ]) {
    test('a throttle per $us us holds, for $seconds s', () async {
      // A window ends with a whole second, which may be over at once.
      Clock.travelTo(DateTime.utc(2026, 12, 30, 9));
      addTearDown(Clock.restore);
      final limiter = RedisDurationLimiter(
        client,
        '${prefix}api',
        maxLocks: 1,
        decay: Duration(microseconds: us),
      );
      expect(await limiter.acquire(), isTrue);
      expect(await limiter.acquire(), isFalse);
      final [start, end] =
          (await client.command(['HMGET', '${prefix}api', 'start', 'end']))!
              as List;
      expect(int.parse('$end') - int.parse('$start'), seconds);
    });
  }

  test('a funnel holds a slot for no less than it was told', () async {
    final limiter = RedisConcurrencyLimiter(
      client,
      '${prefix}imports',
      maxLocks: 1,
      releaseAfter: const Duration(milliseconds: 1900),
    );
    final slot = await limiter.acquire('me');
    final left = (await client.command(['PTTL', slot]))! as int;
    expect(left, inInclusiveRange(1800, 2000));
  });
}
