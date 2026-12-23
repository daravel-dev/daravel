import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// A command that blocks holds up what is sent behind it on its connection:
/// a pipeline with one runs on a connection of its own, as the command alone
/// does, and so does one that a cluster sends elsewhere (`ASK`).
void main() {
  group('A cluster node that answers a blocking command with ASK', () {
    late FakeRedis from;
    late FakeRedis to;
    late RedisClient client;
    late List<(int, String)> heard;

    setUp(() async {
      heard = [];
      from = await FakeRedis.listen();
      to = await FakeRedis.listen();
      final slots =
          '*2\r\n*3\r\n:0\r\n:16382\r\n*2\r\n\$9\r\n127.0.0.1\r\n:${from.port}'
          '\r\n*3\r\n:16383\r\n:16383\r\n*2\r\n\$9\r\n127.0.0.1\r\n:${to.port}';
      from.answer = (args, _) => switch (args.first) {
        'CLUSTER' => slots,
        _ => '-ASK 1 127.0.0.1:${to.port}',
      };
      to.answer = (args, connection) {
        heard.add((connection, args.first));
        return switch (args.first) {
          'CLUSTER' => slots,
          'ASKING' => '+OK',
          'BLPOP' => FakeRedis.later,
          _ => null,
        };
      };
      client = RedisClient(
        RedisConnectionConfig(
          mode: RedisMode.cluster,
          nodes: [(host: '127.0.0.1', port: from.port)],
          commandTimeout: const Duration(milliseconds: 300),
        ),
      );
    });
    tearDown(() async {
      await client.close();
      await from.stop();
      await to.stop();
    });

    int blocked() => heard.firstWhere((h) => h.$2 == 'BLPOP').$1;
    Future<void> asked() => _until(() => heard.any((h) => h.$2 == 'BLPOP'));

    test('has it asked for on a connection of its own there', () async {
      final popped = client.command(['BLPOP', 'k', '5']);
      await asked();
      expect(await client.get('k').timeout(_bound), isNull);
      expect(heard.map((h) => h.$2), ['ASKING', 'BLPOP', 'ASKING', 'GET']);
      expect(heard[0].$1, blocked());
      expect(heard[3].$1, isNot(blocked()));
      to.say(blocked(), ['+popped']);
      expect(await popped, 'popped');
    });

    test('gives it the time it blocks, not the command timeout', () async {
      final popped = client.command(['BLPOP', 'k', '5']);
      await asked();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      to.say(blocked(), ['+popped']);
      expect(await popped, 'popped');
    });

    test('gives it the timeout of the caller', () async {
      await expectLater(
        client
            .command([
              'BLPOP',
              'k',
              '0',
            ], timeout: const Duration(milliseconds: 200))
            .timeout(_bound),
        throwsA(
          isA<RedisConnectionException>().having(
            (error) => error.message,
            'message',
            contains('BLPOP timed out after 200ms'),
          ),
        ),
      );
    });
  });

  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  group(
    'Against Redis, a pipeline with a blocking command',
    () {
      late String prefix;
      late RedisClient client;

      RedisClient connect(Duration commandTimeout) {
        final client = RedisClient(
          RedisConnectionConfig.fromUrl(url!)
              .copyWith(commandTimeout: commandTimeout),
        );
        addTearDown(() async {
          await client.del(['${prefix}list', '${prefix}n']);
          await client.close();
        });
        return client;
      }

      setUp(() {
        prefix = 'test_${Random().nextInt(1 << 32)}_';
        client = connect(const Duration(milliseconds: 300));
      });

      for (final limit in [Duration.zero, const Duration(milliseconds: 300)]) {
        test('lets another caller push what it waits for (command timeout '
            '$limit)', () async {
          client = connect(limit);
          final replies = client.pipeline([
            ['INCR', '${prefix}n'],
            ['BLPOP', '${prefix}list', '0'],
          ]);
          await Future<void>.delayed(const Duration(milliseconds: 500));
          expect(
            await client
                .command(['RPUSH', '${prefix}list', 'item'])
                .timeout(_bound),
            1,
          );
          expect(await replies.timeout(_bound), [
            1,
            ['${prefix}list', 'item'],
          ]);
        });
      }

      test('keeps the order of its commands', () async {
        expect(
          await client.pipeline([
            ['RPUSH', '${prefix}list', 'a', 'b'],
            ['BLPOP', '${prefix}list', '1'],
            ['LLEN', '${prefix}list'],
            ['NONSENSE'],
          ]),
          [
            2,
            ['${prefix}list', 'a'],
            1,
            isA<RedisCommandException>(),
          ],
        );
      });

      test('waits as long as all of them block', () async {
        expect(
          await client.pipeline([
            ['BLPOP', '${prefix}list', '0.4'],
            ['INCR', '${prefix}n'],
            ['BLPOP', '${prefix}list', '0.4'],
            ['INCR', '${prefix}n'],
          ]),
          [null, 1, null, 2],
        );
        // The connection serves the next one.
        await client.pipeline([
          ['BLPOP', '${prefix}list', '0.1'],
        ]);
        expect(client.stats['dedicated'], 1);
      });

      test('has no limit when commands have none', () async {
        client = connect(Duration.zero);
        // The server looks at the time ten times a second only.
        for (var i = 0; i < 3; i++) {
          expect(
            await client
                .command(['BLPOP', '${prefix}list', '0.05'])
                .timeout(_bound),
            isNull,
          );
        }
      });
    },
    tags: ['integration'],
    skip: url == null || url.isEmpty,
  );
}

const Duration _bound = Duration(seconds: 3);

Future<void> _until(bool Function() met) async {
  final watch = Stopwatch()..start();
  while (!met()) {
    if (watch.elapsed > _bound) {
      fail('It did not happen within three seconds.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}
