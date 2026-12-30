@Tags(['integration'])
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// A worker that waits is told of a job with a delay, or it would sleep on
/// past the time that the job is due.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test(
      'delayed jobs (skipped: DARAVEL_TEST_REDIS not set)',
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

  JobPayload payload(String id) => JobPayload.forJob(const _Noop(), uuid: id);

  for (final engine in RedisQueueEngine.values) {
    RedisQueue queue({Duration retryAfter = const Duration(seconds: 90)}) {
      final queue = RedisQueue(
        client,
        prefix: prefix,
        engine: engine,
        retryAfter: retryAfter,
      );
      addTearDown(queue.stopWaiting);
      return queue;
    }

    group(engine.name, () {
      test('a delayed job wakes a worker that waits for longer', () async {
        final jobs = queue();
        final watch = Stopwatch()..start();
        final waiting = jobs.waitForWork([
          'default',
        ], const Duration(seconds: 8));
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await jobs.push(
          payload('J'),
          queue: 'default',
          delay: const Duration(seconds: 1),
        );
        await waiting;
        expect(await jobs.pop('default'), isNull, reason: 'not due yet');
        await jobs.waitForWork(['default'], const Duration(seconds: 8));
        expect((await jobs.pop('default'))?.id, 'J');
        expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
      });

      test('so does one that is put back with a delay', () async {
        final jobs = queue();
        await jobs.push(payload('J'), queue: 'default');
        final job = (await jobs.pop('default'))!;
        await client.del([
          for (final key
              in await client.scan(match: '$prefix*:notify').toList())
            key,
        ]);
        final watch = Stopwatch()..start();
        final waiting = jobs.waitForWork([
          'default',
        ], const Duration(seconds: 8));
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await jobs.release(job, const Duration(seconds: 1));
        await waiting;
        await jobs.waitForWork(['default'], const Duration(seconds: 8));
        expect((await jobs.pop('default'))?.id, 'J');
        expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
      });

      test('one due after another that waits wakes nobody', () async {
        final jobs = queue();
        await jobs.push(
          payload('first'),
          queue: 'default',
          delay: const Duration(seconds: 60),
        );
        await client.del([
          for (final key
              in await client.scan(match: '$prefix*:notify').toList())
            key,
        ]);
        await jobs.push(
          payload('second'),
          queue: 'default',
          delay: const Duration(seconds: 90),
        );
        expect(await client.scan(match: '$prefix*:notify').toList(), isEmpty);
      });
    });
  }
}

final class _Noop extends Job {
  const _Noop();

  @override
  String get jobName => 'noop';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {}
}
