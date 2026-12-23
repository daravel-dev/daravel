@Tags(['integration'])
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/queue_132.dart';

final class _Job extends Job {
  const _Job();

  @override
  String get jobName => 'job';

  @override
  Map<String, Object?> toJson() => const {'é': '1.0', 'n': 1};

  @override
  Future<void> handle(JobContext ctx) async {}
}

/// Every reservation of a job is one of its own, also when the job left the
/// queue and was queued again under its uuid (`queue:retry`), which starts the
/// count of its attempts anew. Workers of 1.32, which know a reservation by
/// that count alone, run beside those of this version. With
/// `DARAVEL_TEST_REDIS`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test(
      'queue reservations (skipped: DARAVEL_TEST_REDIS not set)',
      () {},
      skip: true,
    );
    return;
  }

  for (final engine in RedisQueueEngine.values) {
    group('${engine.name}:', () {
      late RedisClient client;
      late RedisQueue queue;
      late Queue132 old;
      final payload = JobPayload.forJob(const _Job());
      const retryAfter = Duration(milliseconds: 300);

      setUp(() {
        client = RedisClient(RedisConnectionConfig.fromUrl(url));
        queue = RedisQueue(
          client,
          prefix: 'test_${Random().nextInt(1 << 32)}_',
          retryAfter: retryAfter,
          engine: engine,
        );
        old = Queue132(queue);
      });
      tearDown(() async {
        await queue.clear('default');
        await client.close();
      });

      Future<void> push() => queue.push(payload, queue: 'default');
      Future<QueuedJob> pop() async => (await queue.pop('default'))!;
      Future<void> expired() =>
          Future<void>.delayed(retryAfter + const Duration(milliseconds: 100));

      /// Nothing that the worker of [job] does reaches the job any more.
      Future<void> isOver(QueuedJob job) async {
        expect(await queue.owns(job), isFalse);
        expect(await queue.reservationOf(job), ReservationState.lost);
        expect(await queue.extend(job), isNull);
        await queue.release(job, Duration.zero);
        expect(
          await queue.reclaimReservation(
            'default',
            job.id,
            attempts: job.attempts,
            reservation: job.reservation,
          ),
          isFalse,
        );
        expect(await queue.pop('default'), isNull, reason: 'not put back');
        expect(await queue.deleteOwned(job), isFalse);
        expect(await queue.size('default'), 1);
      }

      /// A job reserved by a worker that lost it, done by another one and
      /// queued again: the reservation of the first.
      Future<QueuedJob> queuedAgain() async {
        await push();
        final first = await pop();
        await expired();
        expect(await queue.deleteOwned(await pop()), isTrue);
        await push();
        return first;
      }

      test('a job that is queued again is not the worker\'s that had it '
          'before', () async {
        final first = await queuedAgain();
        final again = await pop();
        expect(again.attempts, first.attempts);
        await isOver(first);
        expect(await queue.owns(again), isTrue);
        expect(await queue.reservationOf(again), ReservationState.held);
        expect(await queue.extend(again), isNotNull);
        expect(await queue.deleteOwned(again), isTrue);
        expect(await queue.size('default'), 0);
      });

      test('nor when a worker of 1.32 has it now', () async {
        final first = await queuedAgain();
        final (id, _, attempts) = (await old.pop())!;
        expect(attempts, first.attempts);
        await isOver(first);
        expect(await old.touch(id, attempts), isTrue);
        expect(await old.delete(id, attempts), isTrue);
        expect(await queue.size('default'), 0);
      });

      test('nor is one whose payload does not decode removed by the worker '
          'that had it before', () async {
        final hash =
            '${queue.prefix}daravel:'
            '${engine == RedisQueueEngine.stream ? 'stream' : 'queue'}'
            ':{default}:job:${payload.uuid}';
        Future<CorruptPayloadException> corrupt() async {
          await push();
          await client.command(['HSET', hash, 'payload', '{']);
          try {
            await queue.pop('default');
          } on CorruptPayloadException catch (error) {
            return error;
          }
          fail('it decoded');
        }

        final first = await corrupt();
        expect(await first.remove!(), isTrue);
        final again = await corrupt();
        expect(await first.remove!(), isFalse);
        expect(await queue.size('default'), 1);
        expect(await again.remove!(), isTrue);
      });

      test('nor when the queue had lost all but what is stored of the '
          'job', () async {
        await push();
        final first = await pop();
        final list =
            '${queue.prefix}daravel:'
            '${engine == RedisQueueEngine.stream ? 'stream' : 'queue'}'
            ':{default}';
        await client.command(['DEL', list]);
        await client.command(['DEL', '$list:reserved']);
        await push();
        expect((await old.pop())!.$3, first.attempts);
        await isOver(first);
      });

      test('a job pushed by 1.32 runs here, and one pushed here runs there, '
          'byte for byte what was pushed', () async {
        await old.push(payload);
        final here = await pop();
        expect(here.raw, payload.encode());
        expect(await queue.owns(here), isTrue);
        expect(await queue.deleteOwned(here), isTrue);

        await push();
        final (id, raw, attempts) = (await old.pop())!;
        expect(raw, payload.encode());
        expect(attempts, 1);
        expect(await old.release(id, attempts), isTrue);
        expect((await old.pop())!.$3, 2);
        expect(await old.reclaim(id, 2), isTrue);
        expect((await old.pop())!.$3, 3);
        expect(await old.delete(id, 3), isTrue);
        expect(await queue.size('default'), 0);
      });

      test('a job that 1.32 took from a worker of this version, and one that '
          'this version took from 1.32', () async {
        await push();
        final first = await pop();
        await expired();
        final (id, _, attempts) = (await old.pop())!;
        expect(attempts, 2);
        await isOver(first);
        await expired();
        final last = await pop();
        expect(last.attempts, 3);
        expect(await old.touch(id, attempts), isFalse);
        expect(await old.release(id, attempts), isFalse);
        expect(await old.reclaim(id, attempts), isFalse);
        expect(await old.delete(id, attempts), isFalse);
        expect(await queue.owns(last), isTrue);
        expect(await queue.deleteOwned(last), isTrue);
      });
    });
  }
}
