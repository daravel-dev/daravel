import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

final class _Job extends Job {
  const _Job();

  @override
  String get jobName => 'job';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {}
}

/// `clear` deletes a thousand jobs with each script. One script for all of a
/// long queue held up the server for everybody, and with a million jobs it
/// took longer than the client waits for an answer.
void main() {
  test('a long queue is cleared in rounds', () async {
    final server = await FakeRedis.listen();
    addTearDown(server.stop);
    final client = RedisClient(RedisConnectionConfig.fromUrl(server.url));
    addTearDown(client.close);
    // How many, and whether there may be more.
    final answers = [
      '*2\r\n:1000\r\n:1',
      '*2\r\n:1000\r\n:1',
      '*2\r\n:3\r\n:0',
    ];
    server.answer = (args, _) => switch (args.first.toUpperCase()) {
      'EVALSHA' => answers.removeAt(0),
      'LLEN' => ':2003',
      'ZCARD' => ':0',
      _ => null,
    };

    expect(await RedisQueue(client).clear('default'), 2003);
    expect(answers, isEmpty);
  });

  test('a producer that is faster does not keep it going for ever', () async {
    final server = await FakeRedis.listen();
    addTearDown(server.stop);
    final client = RedisClient(RedisConnectionConfig.fromUrl(server.url));
    addTearDown(client.close);
    var rounds = 0;
    server.answer = (args, _) => switch (args.first.toUpperCase()) {
      // 2,000 wait when it begins, 300 are delayed and 50 reserved.
      'LLEN' => ':2000',
      'ZCARD' => args[1].endsWith(':delayed') ? ':300' : ':50',
      // As many as it deletes have come since the round before; for fifty
      // rounds, so that the test ends.
      'EVALSHA' => ++rounds > 50 ? '*2\r\n:0\r\n:0' : '*2\r\n:1000\r\n:1',
      _ => null,
    };

    expect(await RedisQueue(client).clear('default'), 3000);
    expect(rounds, 3);
  });

  test('a producer that is slower does not end it before the queue is '
      'empty', () async {
    final server = await FakeRedis.listen();
    addTearDown(server.stop);
    final client = RedisClient(RedisConnectionConfig.fromUrl(server.url));
    addTearDown(client.close);
    var waiting = 50000;
    server.answer = (args, _) {
      switch (args.first.toUpperCase()) {
        case 'LLEN':
          return ':$waiting';
        case 'ZCARD':
          return ':0';
        case 'EVALSHA':
          final round = min(waiting, 1000);
          // A hundred are pushed while a thousand go.
          waiting += (round == 1000 ? 100 : 0) - round;
          return '*2\r\n:$round\r\n:${round == 1000 ? 1 : 0}';
      }
      return null;
    };

    await RedisQueue(client).clear('default');
    expect(waiting, 0);
  });

  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  for (final engine in RedisQueueEngine.values) {
    test(
      '${engine.name}: every job goes, waiting, delayed or reserved',
      () async {
        final prefix = 'test_${Random().nextInt(1 << 32)}_';
        final client = RedisClient(RedisConnectionConfig.fromUrl(url!));
        addTearDown(client.close);
        final queue = RedisQueue(client, prefix: prefix, engine: engine);
        addTearDown(queue.stopWaiting);
        Future<void> push(int count, String name, [Duration? delay]) =>
            Future.wait([
              for (var i = 0; i < count; i++)
                queue.push(
                  JobPayload.forJob(const _Job()),
                  queue: name,
                  delay: delay,
                ),
            ]);
        await push(700, 'default');
        await push(700, 'default');
        await push(900, 'default', const Duration(minutes: 5));
        for (var i = 0; i < 50; i++) {
          expect(await queue.pop('default'), isNotNull);
        }
        await push(2, 'other');

        expect(await queue.clear('default'), 2300);
        expect(await queue.size('default'), 0);
        expect(await queue.size('other'), 2);
        expect(await queue.clear('other'), 2);
        expect(await client.scan(match: '$prefix*').toList(), isEmpty);
      },
      skip: url == null || url.isEmpty ? 'needs DARAVEL_TEST_REDIS' : false,
    );
  }
}
