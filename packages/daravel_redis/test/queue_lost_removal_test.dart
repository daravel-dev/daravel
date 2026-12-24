@Tags(['integration'])
@Timeout(Duration(seconds: 15))
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/queue_app.dart';
import 'support/queue_trace.dart';

final List<String> _log = [];

/// Fails for good when it is [_failing], whatever tries are left.
final class _Order extends Job {
  const _Order(this.tries);

  static bool _failing = true;

  @override
  final int tries;

  @override
  String get jobName => 'order';

  @override
  Map<String, Object?> toJson() => {'tries': tries};

  @override
  Future<void> handle(JobContext ctx) async {
    if (_failing) {
      ctx.fail(StateError('boom'));
    }
  }

  @override
  Future<void> failed(Object error, StackTrace stackTrace) async =>
      _log.add('hook');
}

/// A worker has failed a job for good, recorded it, and the reply to its
/// removal does not come: `LostDelete` of `test_models/queue`, on a real Redis
/// (`DARAVEL_TEST_REDIS`). The other workers reach Redis all the time.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test('a lost removal (skipped: DARAVEL_TEST_REDIS not set)', () {
      markTestSkipped('DARAVEL_TEST_REDIS not set');
    });
    return;
  }
  const retryAfter = Duration(milliseconds: 300);

  for (final engine in RedisQueueEngine.values) {
    group('${engine.name}:', () {
      late TracingProxy proxy;

      setUp(() async {
        _log.clear();
        _Order._failing = true;
        final log = 'lost_${Random().nextInt(1 << 32)}';
        proxy = await TracingProxy.start(url, 'A', log);
        addTearDown(() async {
          await proxy.close();
          final client = RedisClient(RedisConnectionConfig.fromUrl(url));
          await client.del([log]);
          await client.close();
        });
      });

      /// Runs [body] with the queue of the worker behind the proxy, and that
      /// of the others.
      Future<void> run(
        Future<void> Function(RedisQueue queue, RedisQueue others) body,
      ) async {
        final app = await bootRedisQueue(
          proxy.url,
          engine,
          [JobDefinition('order', (json) => _Order(json['tries']! as int))],
          retryAfter: retryAfter,
          // A command that is held is not a server that is gone.
          database: const {'REDIS_COMMAND_TIMEOUT': '60'},
        );
        app.container.make<EventDispatcher>()
          ..listen<JobProcessed>((_) => _log.add('processed'))
          ..listen<JobFailed>((_) => _log.add('failed'));
        final client = RedisClient(RedisConnectionConfig.fromUrl(url));
        addTearDown(client.close);
        await app.run(() {
          final queue = Queue.connection() as RedisQueue;
          return body(
            queue,
            RedisQueue(
              client,
              prefix: queue.prefix,
              namespace: queue.namespace,
              retryAfter: retryAfter,
              engine: engine,
            ),
          );
        });
      }

      Future<JobOutcome> work(RedisQueue queue, QueuedJob job) =>
          Queue.manager.processor.process(queue, job);
      Future<void> expired() =>
          Future<void>.delayed(retryAfter + const Duration(milliseconds: 100));
      Future<List<FailedJob>> records() =>
          Queue.manager.processor.failedJobs.all();
      Future<QueuedJob> pop(RedisQueue queue) async =>
          (await queue.pop('default'))!;

      /// What `queue:retry` does, while the way of the first worker is held.
      Future<void> retry(FailedJob failed, RedisQueue others) async {
        expect(
          await Queue.manager.processor.failedJobs.forget(failed.id),
          isTrue,
        );
        await others.push(JobPayload.decode(failed.payload), queue: 'default');
      }

      /// The worker behind the proxy fails a job of [tries] that another one
      /// takes before its removal, whose refusal is lost: that job, and the end
      /// of the first worker's work.
      Future<(QueuedJob, Future<JobOutcome>)> takenAndRefused(
        RedisQueue queue,
        RedisQueue others,
        int tries,
      ) async {
        await Queue.push(_Order(tries));
        final a = await pop(queue);
        final removal = proxy.hold('delete');
        proxy.loseReply('delete');
        final ended = work(queue, a);
        await removal.there;
        await expired();
        final b = await pop(others);
        expect(b.id, a.id);
        removal.go();
        return (b, ended);
      }

      test(
        'it was refused, as another worker has the job: that one tells how '
        'it ends, and no record is left to retry a job that is done',
        () async {
          await run((queue, others) async {
            final (b, ended) = await takenAndRefused(queue, others, 5);
            expect(await ended, JobOutcome.failed);
            expect(_log, isEmpty);
            expect(await records(), isEmpty);
            _Order._failing = false;
            expect(await work(others, b), JobOutcome.processed);
            expect(_log, ['processed']);
            expect(await others.size('default'), 0);
            expect(await Queue.manager.retryFailed(b.id), isNull);
          });
        },
      );

      test('it never reached Redis: the job is removed all the same, and fails '
          'once', () async {
        await run((queue, others) async {
          await Queue.push(const _Order(1));
          proxy.loseReply('delete', ran: false);
          expect(await work(queue, await pop(queue)), JobOutcome.failed);
          expect(await others.size('default'), 0);
          await expired();
          expect(await others.pop('default'), isNull);
          expect(await records(), hasLength(1));
          expect(_log, ['hook', 'failed']);
        });
      });

      for (final retried in [false, true]) {
        test(
          'it ran: the job failed once'
          '${retried ? ', and a retry before that queues it for good' : ''}',
          () async {
            await run((queue, others) async {
              await Queue.push(const _Order(1));
              final a = await pop(queue);
              final answer = proxy.hold('delete', reply: true);
              proxy.loseReply('delete');
              final ended = work(queue, a);
              await answer.there;
              expect(await others.size('default'), 0);
              final record = (await records()).single;
              if (retried) {
                await retry(record, others);
              }
              answer.go();
              expect(await ended, JobOutcome.failed);
              expect(_log, ['hook', 'failed']);
              expect(await records(), hasLength(retried ? 0 : 1));
              expect(
                (await others.pop('default'))?.attempts,
                retried ? 1 : null,
              );
            });
          },
        );
      }

      test('one that is answered costs no other question', () async {
        await run((queue, others) async {
          await Queue.push(const _Order(1));
          await work(queue, await pop(queue));
          expect(proxy.calls.values.map((call) => call.script), [
            'push', 'pop', 'owns', 'delete', //
          ]);
          expect(_log, ['hook', 'failed']);
        });
      });

      // What no order of the steps can avoid.

      for (final (how, failing, told, left) in [
        ('has done', false, ['processed', 'hook', 'failed'], 1),
        ('has failed', true, ['hook', 'failed', 'hook', 'failed'], 1),
      ]) {
        test('it was refused, and the other worker $how the job before the '
            'first one asks again: that one finds the job gone, and tells of '
            'its failure', () async {
          await run((queue, others) async {
            final (b, ended) = await takenAndRefused(queue, others, 5);
            final again = proxy.hold('delete');
            await again.there;
            _Order._failing = failing;
            await work(others, b);
            again.go();
            expect(await ended, JobOutcome.failed);
            expect(_log, told);
            expect(await records(), hasLength(left));
            expect(await others.size('default'), 0);
          });
        });
      }

      test('it ran, and a retry and another worker have the job before the '
          'first one asks again: that one tells nobody', () async {
        await run((queue, others) async {
          await Queue.push(const _Order(1));
          final a = await pop(queue);
          final answer = proxy.hold('delete', reply: true);
          proxy.loseReply('delete');
          final ended = work(queue, a);
          await answer.there;
          final again = proxy.hold('delete');
          answer.go();
          await again.there;
          await retry((await records()).single, others);
          final c = await pop(others);
          expect(c.attempts, a.attempts);
          again.go();
          expect(await ended, JobOutcome.failed);
          expect(_log, isEmpty);
          expect(await others.reservationOf(c), ReservationState.held);
          _Order._failing = false;
          expect(await work(others, c), JobOutcome.processed);
          expect(await records(), isEmpty);
        });
      });

      test('Redis stays away: the failure is told, the job is in the queue '
          'still, a retry is refused, and it fails once more', () async {
        await run((queue, others) async {
          await Queue.push(const _Order(1));
          final a = await pop(queue);
          proxy
            ..loseReply('delete', ran: false)
            ..loseReply('delete', ran: false);
          expect(await work(queue, a), JobOutcome.failed);
          expect(_log, ['hook', 'failed']);
          final record = (await records()).single;
          await expectLater(
            Queue.manager.retryFailed(record.id),
            throwsA(isA<JobStillQueuedException>()),
          );
          expect((await records()).single.id, record.id);
          await expired();
          await work(others, await pop(others));
          expect(_log, ['hook', 'failed', 'hook', 'failed']);
          expect(await records(), hasLength(1));
          expect(await others.size('default'), 0);
          expect(await Queue.manager.retryFailed(a.id), isNotNull);
        });
      });
    });
  }
}
