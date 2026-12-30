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

  /// The next job of [jobs]. A timer may end a little before its time: the
  /// worker looks, and waits again.
  Future<Object?> next(RedisQueue jobs) async {
    for (var i = 0; i < 5; i++) {
      await jobs.waitForWork(['default'], const Duration(seconds: 8));
      if (await jobs.pop('default') case final job?) {
        return job.id;
      }
    }
    return null;
  }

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
      Future<void> forgetTokens() async => client.del([
        for (final key in await client.scan(match: '$prefix*:notify').toList())
          key,
      ]);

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
        expect(await next(jobs), 'J');
        expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
      });

      test('so does one that is put back with a delay', () async {
        final jobs = queue();
        await jobs.push(payload('J'), queue: 'default');
        final job = (await jobs.pop('default'))!;
        await forgetTokens();
        final watch = Stopwatch()..start();
        final waiting = jobs.waitForWork([
          'default',
        ], const Duration(seconds: 8));
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await jobs.release(job, const Duration(seconds: 1));
        await waiting;
        expect(await next(jobs), 'J');
        expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
      });

      /// The tokens that wait for a worker.
      Future<int> tokens() async {
        var sum = 0;
        for (final key
            in await client.scan(match: '$prefix*:notify').toList()) {
          sum += (await client.command(['LLEN', key]))! as int;
        }
        return sum;
      }

      test('who takes the first delayed job tells another worker of the '
          'second', () async {
        final [first, second] = [queue(), queue()];
        final watch = Stopwatch()..start();
        const long = Duration(seconds: 8);
        // The second waits longest: it is told of the first job.
        final told = second.waitForWork(['default'], long);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        final other = first.waitForWork(['default'], long);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await first.push(
          payload('A'),
          queue: 'default',
          delay: const Duration(seconds: 1),
        );
        await told;
        await first.push(
          payload('B'),
          queue: 'default',
          delay: const Duration(seconds: 2),
        );
        expect(await next(second), 'A');
        // It is at work from here on; the other one has to come for B.
        await other;
        expect(await next(first), 'B');
        expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      });

      test('jobs that are due at once wake a worker each', () async {
        Clock.travelTo(DateTime.utc(2026, 12, 30, 9));
        addTearDown(Clock.restore);
        final jobs = queue();
        for (final id in ['A', 'B', 'C']) {
          await jobs.push(
            payload(id),
            queue: 'default',
            delay: const Duration(seconds: 1),
          );
        }
        await forgetTokens();
        Clock.travel(const Duration(seconds: 2));
        expect((await jobs.pop('default'))?.id, 'A');
        expect(await tokens(), greaterThanOrEqualTo(2));
      });

      test('a job of a worker that died wakes one for the next', () async {
        final died = queue(retryAfter: const Duration(milliseconds: 200));
        for (final id in ['A', 'B']) {
          await died.push(payload(id), queue: 'default');
          await died.pop('default');
        }
        await forgetTokens();
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect((await died.pop('default'))?.id, 'A');
        expect(await tokens(), 1);
      });

      test('a job taken while none has a delay tells nobody', () async {
        final jobs = queue();
        await jobs.push(payload('A'), queue: 'default');
        await jobs.push(payload('B'), queue: 'default');
        await forgetTokens();
        expect((await jobs.pop('default'))?.id, 'A');
        expect(await tokens(), 0);
      });

      test('the words that nobody waits for do not pile up', () async {
        final jobs = queue();
        await jobs.push(
          payload('later'),
          queue: 'default',
          delay: const Duration(hours: 1),
        );
        for (var i = 0; i < 260; i++) {
          await jobs.push(payload('$i'), queue: 'default');
        }
        await forgetTokens();
        for (var i = 0; i < 260; i++) {
          expect(await jobs.pop('default'), isNotNull);
        }
        expect(await tokens(), inInclusiveRange(1, 200));
      });

      test('one due after another that waits wakes nobody', () async {
        final jobs = queue();
        await jobs.push(
          payload('first'),
          queue: 'default',
          delay: const Duration(seconds: 60),
        );
        await forgetTokens();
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
