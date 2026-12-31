@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/queue_app.dart';

final List<String> _log = [];

/// What the next handler does before it gives up.
Future<void> Function()? _first;

/// Fails for good in its handler, whatever tries are left.
final class _GivesUp extends Job {
  const _GivesUp();

  @override
  String get jobName => 'gives-up';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    final first = _first;
    _first = null;
    await first?.call();
    ctx.fail(StateError('boom'));
  }

  @override
  Future<void> failed(Object error, StackTrace stackTrace) async =>
      _log.add('hook');
}

/// What the model in `test_models/queue` leaves out, on a real Redis
/// (`DARAVEL_TEST_REDIS`): a second job, whose worker moves the first one, and a
/// hand-back that names no reservation.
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
      setUp(() {
        _log.clear();
        _first = null;
      });

      Future<void> run(Future<void> Function(RedisQueue queue) body) async {
        final app = await bootRedisQueue(url, engine, [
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
          await Queue.push(const _GivesUp());
          await Queue.push(const _GivesUp());
          final a = (await queue.pop('default'))!;
          late final QueuedJob b;
          _first = () async {
            // Blocked, so that it extends nothing.
            sleep(retryAfter + const Duration(milliseconds: 100));
            b = (await queue.pop('default'))!;
          };
          await Queue.manager.processor.process(queue, a);
          expect(b.id == a.id, !list);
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

      test(
        'one that begins only then leaves it to who takes it next',
        () async {
          await run((queue) async {
            final (a, _) = await two(queue);
            expect(
              await Queue.manager.processor.process(queue, a),
              JobOutcome.released,
            );
            expect(_log, isEmpty);
            expect(await records(), isEmpty);
            expect(await queue.size('default'), 2);
          });
        },
      );

      test(
        'which costs a try: a job with one fails without having run',
        () async {
          await run((queue) async {
            final (a, b) = await two(queue);
            _first = () async => _log.add('ran');
            await Queue.manager.processor.process(queue, a, tries: 1);
            // On lists it waits for the next pop, a stream gave it to B.
            final next = list ? (await queue.pop('default'))! : b;
            expect((next.id, next.attempts), (a.id, 2));
            expect(
              await Queue.manager.processor.process(queue, next, tries: 1),
              JobOutcome.failed,
            );
            expect(_log, ['hook', 'failed'], reason: 'it never ran');
            expect(
              (await records()).single.exception,
              contains('MaxAttemptsExceededException'),
            );
          });
        },
      );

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
    });
  }
}
