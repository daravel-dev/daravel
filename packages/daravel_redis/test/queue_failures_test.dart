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

Future<void> Function(JobContext ctx)? _during;

final class _Only extends Job {
  const _Only();

  @override
  String get jobName => 'only';

  @override
  int get tries => 3;

  @override
  String get uniqueId => 'one';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    _log.add('ran ${ctx.attempt}');
    await _during?.call(ctx);
  }
}

/// Waits for ever for what its middleware asks.
final class _Stuck extends Job implements JobMiddleware {
  const _Stuck();

  @override
  String get jobName => 'stuck';

  @override
  Duration get timeout => const Duration(milliseconds: 700);

  @override
  List<JobMiddleware> get middleware => const [_Stuck()];

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx, [Job? job, JobNext? next]) =>
      Completer<void>().future;
}

/// The records of [_inner]; calls [_then] once one is there, before the worker
/// goes on.
final class _Between implements FailedJobProvider {
  _Between(this._inner, this._then);

  final FailedJobProvider _inner;
  final Future<void> Function(Object id) _then;

  @override
  Future<Object> log({
    required String connection,
    required String queue,
    required String payload,
    required String exception,
  }) async {
    final id = await _inner.log(
      connection: Queue.manager.config.defaultConnection,
      queue: queue,
      payload: payload,
      exception: exception,
    );
    await _then(id);
    return id;
  }

  @override
  Future<List<FailedJob>> all() => _inner.all();
  @override
  Future<FailedJob?> find(Object id) => _inner.find(id);
  @override
  Future<bool> forget(Object id) => _inner.forget(id);
  @override
  Future<int> flush() => _inner.flush();
  @override
  Future<int> prune(Duration olderThan) => _inner.prune(olderThan);
}

final List<JobDefinition> _jobs = [
  JobDefinition('stuck', (_) => const _Stuck()),
  JobDefinition('only', (_) => const _Only()),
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

  setUp(() {
    _log.clear();
    _during = null;
  });

  /// Blocks the isolate until the reservation has ended, as synchronous work
  /// does: no timer can ask for more time.
  void block() => sleep(
    (Queue.connection() as RedisQueue).retryAfter +
        const Duration(milliseconds: 100),
  );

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
      for (final state in ['waits', 'is delayed']) {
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
            final id = await Queue.manager.processor.failedJobs.log(
              connection: 'jobs',
              queue: 'default',
              payload: payload.encode(),
              exception: 'boom',
            );
            expect(await Queue.manager.retryFailed(id), isNotNull);
            expect(await failed(), isEmpty);
            expect(await queue.size('default'), 1);
            await Future<void>.delayed(const Duration(milliseconds: 250));
            final job = (await queue.pop('default'))!;
            expect(job.attempts, 1);
            expect(await queue.pop('default'), isNull, reason: 'one copy');
            await queue.delete(job);
            expect(await queue.size('default'), 0);
          });
        });
      }

      test('a retry between the record of a failure and the removal of the job '
          'does not lose it', () async {
        final app = await bootRedisQueue(url, engine, _jobs);
        await app.run(() async {
          Object? answer;
          final manager = Queue.manager;
          final processor = JobProcessor(
            registry: manager.registry,
            events: manager.events,
            container: manager.container,
            failedJobs: _Between(manager.processor.failedJobs, (id) async {
              try {
                answer = await manager.retryFailed(id);
              } on JobStillQueuedException catch (error) {
                answer = error;
              }
            }),
          );
          await Queue.push(const _Fails());
          final queue = Queue.connection();
          await processor.process(queue, (await queue.pop('default'))!);
          expect(answer, isNotNull);
          expect(
            (await failed()).length + await queue.size('default'),
            1,
            reason: 'recorded or queued: not lost, and not both',
          );
          expect(answer, isA<JobStillQueuedException>());
          expect(
            await manager.retryFailed((await failed()).single.id),
            isNotNull,
          );
          expect(await workOne(), isTrue);
          expect(_log, ['ran', 'failed', 'ran', 'failed']);
        });
      });

      test('a job that waits again after an attempt, as one that Horizon takes '
          'out of the queue does, is not lost to a retry', () async {
        final app = await bootRedisQueue(url, engine, _jobs);
        await app.run(() async {
          final queue = Queue.connection() as RedisQueue;
          await Queue.push(const _Fails());
          final job = (await queue.pop('default'))!;
          await queue.reclaim('default', job.id);
          final id = await Queue.manager.processor.failedJobs.log(
            connection: 'jobs',
            queue: 'default',
            payload: job.raw,
            exception: 'quarantined',
          );
          await expectLater(
            Queue.manager.retryFailed(id),
            throwsA(isA<JobStillQueuedException>()),
          );
          expect(await queue.size('default'), 1);
          await queue.delete(job);
          expect(await Queue.manager.retryFailed(id), isNotNull);
          expect(await queue.size('default'), 1);
          expect(await failed(), isEmpty);
        });
      });

      test('a retry while the reservation of a worker that died lasts: it says '
          'so, and the record keeps why the job failed', () async {
        final app = await bootRedisQueue(url, engine, _jobs);
        await app.run(() async {
          final queue = Queue.connection() as RedisQueue;
          await Queue.push(const _Fails());
          final job = (await queue.pop('default'))!;
          final id = await Queue.manager.processor.failedJobs.log(
            connection: 'jobs',
            queue: 'default',
            payload: job.raw,
            exception: 'Bad state: boom',
          );
          await expectLater(
            Queue.manager.retryFailed(id),
            throwsA(
              isA<JobStillQueuedException>().having(
                (e) => e.message,
                'message',
                allOf(contains(job.payload.uuid), contains('[default]')),
              ),
            ),
          );
          final all = await Queue.manager.retryAllFailed();
          expect(all.retried, isEmpty);
          expect(all.skipped.single.uuid, job.payload.uuid);
          expect(await queue.owns(job), isTrue);
          expect(await queue.pop('default'), isNull, reason: 'one owner');

          await Future<void>.delayed(const Duration(milliseconds: 450));
          expect(await workOne(), isTrue);
          final record = (await failed()).single;
          expect(record.exception, 'Bad state: boom');
          expect(
            record.id,
            isNot(id),
            reason:
                'whoever wrote it may take it '
                'back by its id',
          );
          expect(await Queue.manager.retryFailed(job.payload.uuid), isNotNull);
          expect(await workOne(), isTrue);
          expect(_log, ['failed', 'ran', 'failed']);
        });
      });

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

      test('a JobProcessing listener slower than retry_after: no other worker '
          'takes the job', () async {
        final app = await bootRedisQueue(
          url,
          engine,
          _jobs,
          // Renewed every two seconds, and gone after four: a machine
          // that stalls for a second does not decide this.
          retryAfter: const Duration(seconds: 4),
        );
        await app.run(() async {
          app.container.make<EventDispatcher>().listen<JobProcessing>((
            _,
          ) async {
            final watch = Stopwatch()..start();
            while (watch.elapsed < const Duration(milliseconds: 4500)) {
              await Future<void>.delayed(const Duration(milliseconds: 100));
              if (await Queue.connection().pop('default') != null) {
                _log.add('taken');
              }
            }
          });
          await Queue.push(const _Only());
          await workOne();
          expect(_log, ['ran 1']);
          expect(await Queue.connection().size('default'), 0);
        });
      });

      // Behind a backlog the job waits again, with nobody to run it yet.
      for (final backlog in [false, true]) {
        test('a job whose reservation ended before its handler began'
            '${backlog ? ', and that waits behind others,' : ''} is not run '
            'here', () async {
          final app = await bootRedisQueue(url, engine, _jobs);
          await app.run(() async {
            QueuedJob? other;
            app.container.make<EventDispatcher>().listen<JobProcessing>((
              _,
            ) async {
              if (_log.isEmpty) {
                _log.add('slow');
                if (backlog) {
                  await Queue.push(const _Fails());
                }
                block();
                other = await Queue.connection().pop('default');
              }
            });
            await Queue.push(const _Only());
            await workOne();
            if (backlog && engine == RedisQueueEngine.list) {
              expect(other!.payload.jobName, 'fails');
            } else {
              expect(other!.payload.jobName, 'only');
            }
            expect(_log, ['slow']);
          });
        });
      }

      test('a job another worker took while it ran: its unique lock stays, and '
          'only the other worker announces it', () async {
        final app = await bootRedisQueue(url, engine, _jobs);
        await app.run(() async {
          app.container.make<EventDispatcher>().listen<JobProcessed>(
            (e) => _log.add('processed ${e.attempt}'),
          );
          late QueuedJob other;
          _during = (ctx) async {
            if (ctx.attempt == 1) {
              block();
              other = (await Queue.connection().pop('default'))!;
            }
          };
          await Queue.push(const _Only());
          await workOne();
          expect(_log, ['ran 1']);
          expect(await Queue.push(const _Only()), isNull, reason: 'locked');
          await Queue.manager.processor.process(Queue.connection(), other);
          expect(_log, ['ran 1', 'ran 2', 'processed 2']);
          expect(await Queue.push(const _Only()), isNotNull);
        });
      });

      test(
        'a job cleared while it ran is done: its unique lock is free',
        () async {
          final app = await bootRedisQueue(url, engine, _jobs);
          await app.run(() async {
            _during = (_) => Queue.connection().clear('default');
            await Queue.push(const _Only());
            await workOne();
            expect(await Queue.push(const _Only()), isNotNull);
          });
        },
      );

      test('a middleware that never goes on: the job fails once its timeout '
          'has passed, and a worker told to stop stops', () async {
        final app = await bootRedisQueue(url, engine, _jobs);
        await app.run(() async {
          await Queue.push(const _Stuck());
          final worker = QueueWorker(Queue.manager);
          Timer(const Duration(milliseconds: 100), worker.stop);
          await worker
              .run(const WorkerOptions())
              .timeout(const Duration(seconds: 5));
          expect((await failed()).single.exception, contains('has timed out'));
          expect(await Queue.connection().size('default'), 0);
        });
      });
    });
  }
}
