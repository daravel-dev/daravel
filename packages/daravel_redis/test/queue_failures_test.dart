import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/queue_app.dart';

final List<String> _log = [];

final class _Fails extends Job {
  const _Fails();

  @override
  String get jobName => 'fails';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    _log.add('ran');
    throw StateError('boom');
  }

  @override
  Future<void> failed(Object error, StackTrace stackTrace) async =>
      _log.add('failed');
}

final List<JobDefinition> _jobs = [
  JobDefinition('fails', (_) => const _Fails()),
];

/// What the Redis queue and `failed_jobs`, which no transaction holds
/// together, make of a job that fails and of its retry. With
/// `DARAVEL_TEST_REDIS`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test('Redis (skipped: DARAVEL_TEST_REDIS not set)', () {}, skip: true);
    return;
  }

  setUp(_log.clear);

  Future<bool> workOne() =>
      QueueWorker(Queue.manager)
          .runNextJob(Queue.connection(), const WorkerOptions());
  Future<List<FailedJob>> failed() => Queue.manager.processor.failedJobs.all();

  for (final engine in RedisQueueEngine.values) {
    group('${engine.name}:', () {
      test('a job whose worker died between its record and its removal leaves '
          'the queue when it comes back', () async {
        final app = await bootRedisQueue(url, engine, _jobs);
        await app.run(() async {
          await Queue.push(const _Fails());
          final job = (await Queue.connection().pop('default'))!;
          await Queue.manager.processor.failedJobs.log(
            connection: 'jobs',
            queue: 'default',
            payload: job.raw,
            exception: 'Bad state: boom',
          );
          await Future<void>.delayed(const Duration(milliseconds: 450));
          expect(await workOne(), isTrue);
          expect(await Queue.connection().size('default'), 0);
          expect((await failed()).single.exception, 'Bad state: boom');
          expect(_log, ['failed']);
        });
      });

      test('a failed job is retried on the connection it came from, not on '
          'the one named redis', () async {
        final app = await bootRedisQueue(url, engine, _jobs);
        await app.run(() async {
          await Queue.push(const _Fails());
          expect(await workOne(), isTrue);
          final record = (await failed()).single;
          expect(record.connection, 'jobs');
          expect(await Queue.manager.retryFailed(record.id), isNotNull);
          expect(await Queue.connection('jobs').size('default'), 1);
          expect(await Queue.connection('redis').size('default'), 0);
          expect(await workOne(), isTrue);
          expect(_log, ['ran', 'failed', 'ran', 'failed']);
        });
      });

      test('two retries at once push the job once', () async {
        final app = await bootRedisQueue(url, engine, _jobs);
        await app.run(() async {
          await Queue.push(const _Fails());
          await workOne();
          final id = (await failed()).single.id;
          final retried = await [
            Queue.manager.retryFailed(id),
            Queue.manager.retryFailed(id),
          ].wait;
          expect(retried.nonNulls, hasLength(1));
          expect(await Queue.connection().size('default'), 1);
          expect(await failed(), isEmpty);
        });
      });

      // The record is there still: the process that retried the job died
      // between its push and the end of the record.
      for (final state in ['waits', 'is delayed', 'runs']) {
        test('a job that $state already is not pushed over', () async {
          final app = await bootRedisQueue(url, engine, _jobs);
          await app.run(() async {
            final queue = Queue.connection() as RedisQueue;
            final payload = JobPayload.forJob(const _Fails());
            await queue.push(
              payload,
              queue: 'default',
              delay: state == 'is delayed'
                  ? const Duration(milliseconds: 200)
                  : null,
            );
            final running = state == 'runs' ? await queue.pop('default') : null;
            final id = await Queue.manager.processor.failedJobs.log(
              connection: 'jobs',
              queue: 'default',
              payload: payload.encode(),
              exception: 'boom',
            );
            expect(await Queue.manager.retryFailed(id), isNotNull);
            expect(await queue.size('default'), 1);
            if (running != null) {
              expect(await queue.pop('default'), isNull, reason: 'one owner');
              expect(await queue.owns(running), isTrue);
              await queue.delete(running);
            } else {
              await Future<void>.delayed(const Duration(milliseconds: 250));
              final job = (await queue.pop('default'))!;
              expect(job.attempts, 1);
              expect(await queue.pop('default'), isNull, reason: 'one copy');
              await queue.delete(job);
            }
            expect(await queue.size('default'), 0);
          });
        });
      }

      test('what is left of a job that is in no queue any more does not keep '
          'it from being pushed', () async {
        final app = await bootRedisQueue(url, engine, _jobs);
        await app.run(() async {
          final queue = Queue.connection() as RedisQueue;
          final payload = JobPayload.forJob(const _Fails());
          await queue.push(payload, queue: 'default');
          final kind = engine == RedisQueueEngine.stream ? 'stream' : 'queue';
          await queue.client.command([
            'DEL',
            '${queue.prefix}${queue.namespace}:$kind:{default}',
          ]);
          await queue.push(payload, queue: 'default');
          expect((await queue.pop('default'))?.payload.uuid, payload.uuid);
        });
      });
    });
  }
}
