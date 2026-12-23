import 'dart:io';
import 'dart:math';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// A script is sent again, as its source, only when Redis says that it does
/// not know it. An error of the script's own that begins with the same word
/// comes from a script that has run.
void main() {
  for (final mode in [RedisMode.standalone, RedisMode.cluster]) {
    group('A ${mode.name} client', () {
      late FakeRedis redis;
      late RedisClient client;

      setUp(() async {
        redis = await FakeRedis.listen();
        client = RedisClient(
          RedisConnectionConfig(
            port: redis.port,
            mode: mode,
            nodes: [(host: '127.0.0.1', port: redis.port)],
          ),
        );
      });
      tearDown(() async {
        await client.close();
        await redis.stop();
      });

      void answer(Map<String, String> replies) => redis.answer = (args, _) =>
          args.first == 'CLUSTER'
          ? '*1\r\n*3\r\n:0\r\n:16383\r\n*2\r\n\$9\r\n127.0.0.1\r\n'
                ':${redis.port}'
          : replies[args.first];

      List<String> scripts() => [
        for (final name in redis.commands)
          if (name.startsWith('EVAL')) name,
      ];

      for (final unknown in [
        // Redis and Valkey, and servers that say the same in fewer words.
        'NOSCRIPT No matching script. Please use EVAL.',
        'NOSCRIPT No matching script.',
      ]) {
        test('sends the source on "$unknown"', () async {
          answer({'EVALSHA': '-$unknown', 'EVAL': ':7'});
          expect(await client.eval(RedisScript('return 7')), 7);
          expect(scripts(), ['EVALSHA', 'EVAL']);
        });
      }

      test('does not on an error of the script itself', () async {
        answer({'EVALSHA': '-NOSCRIPT application error', 'EVAL': ':7'});
        await expectLater(
          client.eval(
            RedisScript('return redis.error_reply(ARGV[1])'),
            args: ['NOSCRIPT application error'],
          ),
          throwsA(
            isA<RedisCommandException>().having(
              (error) => error.message,
              'message',
              'NOSCRIPT application error',
            ),
          ),
        );
        expect(scripts(), ['EVALSHA']);
      });

      test('sends the source of a script that says NOSCRIPT itself at '
          'once', () async {
        answer({
          'EVALSHA': '-NOSCRIPT No matching script. Please use EVAL.',
          'EVAL': '-NOSCRIPT No matching script. Please use EVAL.',
        });
        await expectLater(
          client.eval(
            RedisScript(
              "return redis.error_reply('NOSCRIPT No matching script. "
              "Please use EVAL.')",
            ),
          ),
          throwsA(isA<RedisCommandException>()),
        );
        expect(scripts(), ['EVAL']);
      });
    });
  }

  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  test(
    'against Redis: a cached script that wrote and then says NOSCRIPT has '
    'written once',
    () async {
      final client = RedisClient(RedisConnectionConfig.fromUrl(url!));
      addTearDown(client.close);
      final key = 'test_${Random().nextInt(1 << 32)}_hits';
      addTearDown(() => client.del([key]));
      for (final (script, args) in [
        (
          "redis.call('INCR', KEYS[1]) "
              "return redis.error_reply('NOSCRIPT application error')",
          const <Object?>[],
        ),
        (
          "redis.call('INCR', KEYS[1]) return redis.error_reply(ARGV[1])",
          ['NOSCRIPT application error'],
        ),
      ]) {
        await client.del([key]);
        await client.command(['SCRIPT', 'LOAD', script]);
        await expectLater(
          client.eval(RedisScript(script), keys: [key], args: args),
          throwsA(isA<RedisCommandException>()),
        );
        expect(await client.get(key), '1');
      }
    },
    tags: ['integration'],
    skip: url == null || url.isEmpty,
  );
}
