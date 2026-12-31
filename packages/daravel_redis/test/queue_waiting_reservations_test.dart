@Tags(['integration'])
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// A job whose worker died is handed to another, whatever else runs.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test('waiting (skipped: DARAVEL_TEST_REDIS not set)', () {}, skip: true);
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
      test(
        'a job whose worker died is found behind any number that run',
        () async {
          final jobs = queue(retryAfter: const Duration(milliseconds: 1500));
          final running = <QueuedJob>[];
          for (var i = 0; i < 45; i++) {
            await jobs.push(payload('job-$i'), queue: 'default');
            running.add((await jobs.pop('default'))!);
          }
          final died = running.removeLast();
          final until = Stopwatch()..start();
          while (until.elapsed < const Duration(milliseconds: 1700)) {
            for (final job in running) {
              await jobs.extend(job);
            }
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          final again = await jobs.pop('default');
          expect(again?.id, died.id);
          expect(again?.attempts, 2);
          expect(await jobs.pop('default'), isNull, reason: 'the others run');
        },
      );

      test('also when hundreds run, with a few looks', () async {
        final jobs = queue(retryAfter: const Duration(milliseconds: 2500));
        final running = <QueuedJob>[];
        for (var i = 0; i < 530; i++) {
          await jobs.push(payload('job-$i'), queue: 'default');
          running.add((await jobs.pop('default'))!);
        }
        for (final died in ['job-500', 'job-90']) {
          running.removeWhere((job) => job.id == died);
          final until = Stopwatch()..start();
          while (until.elapsed < const Duration(milliseconds: 2700)) {
            await Future.wait(running.map(jobs.extend));
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          // A pop looks at 40 of a stream, and the next goes on from there.
          final found = <Object>[];
          for (var i = 0; i < 16; i++) {
            if (await jobs.pop('default') case final job?) {
              found.add(job.id);
              running.add(job);
            }
          }
          expect(found, [died]);
        }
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
