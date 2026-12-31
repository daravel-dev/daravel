@Tags(['integration'])
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// What the server itself answers for a script that fails after a write.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test(
      'script errors (skipped: DARAVEL_TEST_REDIS not set)',
      () {},
      skip: true,
    );
    return;
  }
  late String prefix;
  late RedisClient client;
  setUp(() {
    prefix = 'test_${Random().nextInt(1 << 32)}_{q}';
    client = RedisClient(RedisConnectionConfig.fromUrl(url));
  });
  tearDown(() async {
    await client.del(['${prefix}orders', '${prefix}list']);
    await client.close();
  });

  for (final (what, end, message) in [
    (
      'an error of a command in it',
      "return redis.call('INCR', KEYS[2])",
      // Redis 7 names the place behind the error, those before it in front.
      matches(
        r'^(WRONGTYPE Operation against a key holding the wrong kind of value '
        r'script: [0-9a-f]{40}, on @user_script:3\.|'
        r'ERR Error running script .*WRONGTYPE.*)$',
      ),
    ),
    (
      'words of its own',
      "return redis.error_reply('READONLY You can\\'t write to the order')",
      equals("READONLY You can't write to the order"),
    ),
  ]) {
    test('a script that ends with $what has written, once', () async {
      await client.command(['RPUSH', '${prefix}list', 'x']);
      await expectLater(
        client.eval(
          RedisScript("redis.call('INCR', KEYS[1])\n\n$end"),
          keys: ['${prefix}orders', '${prefix}list'],
        ),
        throwsA(
          isA<RedisCommandException>().having(
            (e) => e.message,
            'message',
            message,
          ),
        ),
      );
      expect(await client.get('${prefix}orders'), '1');
    });
  }
}
