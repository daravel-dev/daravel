@Tags(['integration'])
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

/// Fails for good in its handler, whatever tries are left.
final class _GivesUp extends Job {
  const _GivesUp();

  @override
  String get jobName => 'gives-up';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async => ctx.fail(StateError('boom'));

  @override
  Future<void> failed(Object error, StackTrace stackTrace) async =>
      _log.add('hook');
}

/// What the model in `test_models/queue` leaves out, on a real Redis
/// (`DARAVEL_TEST_REDIS`): a second job, whose worker moves the first one; a
/// hand-back that names no reservation; and a removal whose reply is lost.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test('queue beyond its model (skipped: DARAVEL_TEST_REDIS not set)', () {
      markTestSkipped('DARAVEL_TEST_REDIS not set');
    });
    return;
  }
  const retryAfter = Duration(milliseconds: 300);

  for (final engine in RedisQueueEngine.values) {
    final list = engine == RedisQueueEngine.list;
    group('${engine.name}:', () {
      setUp(_log.clear);

      Future<void> run(
        Future<void> Function(RedisQueue queue) body, {
        String? through,
      }) async {
        final app = await bootRedisQueue(through ?? url, engine, [
          JobDefinition('gives-up', (_) => const _GivesUp()),
        ], retryAfter: retryAfter);
        app.container.make<EventDispatcher>()
          ..listen<JobProcessed>((_) => _log.add('processed'))
          ..listen<JobFailed>((_) => _log.add('failed'));
        await app.run(() => body(Queue.connection() as RedisQueue));
      }

      Future<void> expired() =>
          Future<void>.delayed(retryAfter + const Duration(milliseconds: 100));
      Future<List<FailedJob>> records() =>
          Queue.manager.processor.failedJobs.all();

      /// A had the first of two jobs until its reservation ended, and B asked
      /// for a job then. On lists B gets the second one: the first waits
      /// behind it, with the attempts and the reservation of A. A stream gives
      /// B the first at once.
      Future<(QueuedJob, QueuedJob)> two(RedisQueue queue) async {
        await Queue.push(const _GivesUp());
        await Queue.push(const _GivesUp());
        final a = (await queue.pop('default'))!;
        await expired();
        final b = (await queue.pop('default'))!;
        expect(b.id == a.id, !list);
        expect(
          await queue.reservationOf(a),
          list ? ReservationState.ended : ReservationState.lost,
        );
        return (a, b);
      }

      test('a job that waits again, moved by the pop of another one, is there '
          'once whatever its first worker still asks', () async {
        await run((queue) async {
          final (a, b) = await two(queue);
          expect(await queue.extend(a), isNull, reason: 'not taken back');
          await queue.release(a, const Duration(minutes: 1));
          expect(
            await queue.reclaimReservation(
              'default',
              a.id,
              attempts: a.attempts,
              reservation: a.reservation,
            ),
            isFalse,
          );
          expect(await queue.size('default'), 2);
          final c = (await queue.pop('default'))!;
          expect({b.id, c.id}, hasLength(2));
          expect(c.attempts, list ? 2 : 1);
          expect(await queue.pop('default'), isNull, reason: 'no copy');
          // Now the job is another worker's on both engines.
          expect(await queue.deleteOwned(a), isFalse);
          expect(await queue.deleteOwned(b), isTrue);
          expect(await queue.deleteOwned(c), isTrue);
          expect(await queue.size('default'), 0);
        });
      });

      test('its first worker, when it is through before anybody has it again, '
          'ends it: it is failed once and does not run again', () async {
        await run((queue) async {
          final (a, b) = await two(queue);
          await Queue.manager.processor.process(queue, a);
          if (list) {
            expect((await records()).single.uuid, a.id);
            expect(_log, ['hook', 'failed']);
          } else {
            expect(await records(), isEmpty);
            expect(_log, isEmpty);
          }
          expect(await queue.deleteOwned(b), isTrue);
          final c = await queue.pop('default');
          expect(c == null, list, reason: 'the second job of the stream');
          expect(await queue.size('default'), list ? 0 : 1);
        });
      });

      test('a hand-back by the id alone takes the job from the worker that has '
          'it by now: it runs twice, and is there once', () async {
        await run((queue) async {
          await Queue.push(const _GivesUp());
          final a = (await queue.pop('default'))!;
          await expired();
          final b = (await queue.pop('default'))!;
          // With the reservation of A it is refused, which Horizon passes.
          expect(
            await queue.reclaimReservation(
              'default',
              a.id,
              attempts: a.attempts,
              reservation: a.reservation,
            ),
            isFalse,
          );
          expect(await queue.reservationOf(b), ReservationState.held);

          expect(await queue.reclaim('default', a.id), isTrue);
          expect(await queue.reservationOf(b), ReservationState.ended);
          expect(await queue.extend(b), isNull);
          final c = (await queue.pop('default'))!;
          expect((c.id, c.attempts), (a.id, 3));
          expect(await queue.pop('default'), isNull, reason: 'no copy');
          // B cannot put it back, fail it or remove it under C.
          await queue.release(b, Duration.zero);
          await Queue.manager.processor.process(queue, b);
          expect(await records(), isEmpty);
          expect(_log, isEmpty);
          expect(await queue.reservationOf(c), ReservationState.held);
          await Queue.manager.processor.process(queue, c);
          expect(await records(), hasLength(1));
          expect(_log, ['hook', 'failed']);
          expect(await queue.size('default'), 0);
        });
      });

      test('nor does the job run again when the worker it was taken from ends '
          'it first', () async {
        await run((queue) async {
          await Queue.push(const _GivesUp());
          final b = (await queue.pop('default'))!;
          expect(await queue.reclaim('default', b.id), isTrue);
          // It waits, with what B knows it by.
          expect(await queue.reclaim('default', b.id), isFalse);
          await queue.release(b, Duration.zero);
          expect(await queue.extend(b), isNull);
          expect(await queue.size('default'), 1, reason: 'no copy');
          await Queue.manager.processor.process(queue, b);
          expect(await records(), hasLength(1));
          expect(_log, ['hook', 'failed']);
          expect(await queue.pop('default'), isNull);
          expect(await queue.size('default'), 0);
        });
      });

      for (final retried in [false, true]) {
        test(
          'a failed job whose removal is not answered is recorded and '
          'announced once'
          '${retried ? ', and a retry before that queues it for good' : ''}',
          () async {
            final log = 'beyond_${Random().nextInt(1 << 32)}';
            final proxy = await TracingProxy.start(url, 'A', log);
            addTearDown(() async {
              await proxy.close();
              final client = RedisClient(RedisConnectionConfig.fromUrl(url));
              await client.del([log]);
              await client.close();
            });
            await run(through: proxy.url, (queue) async {
              // Somebody else's way to Redis.
              final client = RedisClient(RedisConnectionConfig.fromUrl(url));
              addTearDown(client.close);
              final others = RedisQueue(
                client,
                prefix: queue.prefix,
                namespace: queue.namespace,
                retryAfter: retryAfter,
                engine: engine,
              );
              await Queue.push(const _GivesUp());
              final a = (await queue.pop('default'))!;
              final answer = proxy.hold('delete', reply: true);
              proxy.loseReply('delete');
              final ended = Queue.manager.processor.process(queue, a);
              await answer.there;
              expect(await others.size('default'), 0, reason: 'it is removed');
              final record = (await records()).single;
              expect(_log, isEmpty);
              if (retried) {
                // What `queue:retry` does.
                expect(
                  await Queue.manager.processor.failedJobs.forget(record.id),
                  isTrue,
                );
                await others.push(a.payload, queue: 'default');
              }
              answer.go();
              expect(await ended, JobOutcome.failed);
              expect(_log, ['hook', 'failed']);
              expect(
                proxy.calls.values.where((call) => call.script == 'delete'),
                hasLength(1),
                reason: 'a second one could remove the job of the retry',
              );
              expect(await records(), hasLength(retried ? 0 : 1));
              final again = await others.pop('default');
              expect(again?.attempts, retried ? 1 : null);
              if (again != null) {
                expect(await others.deleteOwned(again), isTrue);
              }
              expect(await others.size('default'), 0);
            });
          },
        );
      }
    });
  }
}
