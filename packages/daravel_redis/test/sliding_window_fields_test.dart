@Tags(['integration'])
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// The windows that a sliding rate limit keeps when its caller skips some.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test(
      'sliding windows (skipped: DARAVEL_TEST_REDIS not set)',
      () {},
      skip: true,
    );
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

  test('a sliding window keeps two windows, whichever hits are '
      'skipped', () async {
    final store = RedisStore(client, prefix: prefix);
    const window = Duration(milliseconds: 400);
    var most = 0;
    for (var i = 0; i < 12; i++) {
      final hit = await store.hitSlidingWindow('api', 1000, window);
      expect(hit.allowed, isTrue);
      final fields = (await client.command(['HLEN', '${prefix}api']))! as int;
      most = max(most, fields);
      await Future<void>.delayed(const Duration(milliseconds: 600));
    }
    expect(most, lessThanOrEqualTo(2));
  });

  test('a limit whose window becomes longer keeps two as well', () async {
    final store = RedisStore(client, prefix: prefix);
    for (final (ms, times) in [(200, 2), (3000, 1), (60000, 1)]) {
      for (var i = 0; i < times; i++) {
        await store.hitSlidingWindow('api', 1000, Duration(milliseconds: ms));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    final fields =
        (await client.command(['HKEYS', '${prefix}api']))! as List<Object?>;
    expect(fields.length, lessThanOrEqualTo(2));
    expect([
      for (final field in fields) int.parse('$field'),
    ], contains(closeTo(DateTime.now().millisecondsSinceEpoch / 60000, 3)));
  });
}
