@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/queue_132.dart';
import 'support/queue_app.dart';

final List<String> _log = [];

/// Fails for good in its handler, whatever tries are left.
final class _GivesUp extends Job {
  const _GivesUp([this.tries = 1]);

  @override
  final int tries;

  @override
  String get jobName => 'gives-up';

  @override
  Map<String, Object?> toJson() => {'tries': tries};

  @override
  Future<void> handle(JobContext ctx) async => ctx.fail(StateError('boom'));

  @override
  Future<void> failed(Object error, StackTrace stackTrace) async =>
      _log.add('hook');
}

/// The Redis queue as one worker sees it: [afterOwns] runs between the answer
/// to `owns` and what the worker does with it, [beforeDelete] before its job is
/// removed. What the other workers do in there is what a slow network lets
/// them do. With [cutOff] its connection is gone once a removal was refused.
final class _Worker implements ReservationQueueDriver {
  _Worker(
    this._queue, {
    this.afterOwns,
    this.beforeDelete,
    this.cutOff = false,
  });

  final RedisQueue _queue;
  final Future<void> Function()? afterOwns;
  final Future<void> Function()? beforeDelete;
  final bool cutOff;
  bool _refused = false;

  @override
  String get name => _queue.name;
  @override
  StateScope get scope => _queue.scope;

  @override
  Future<bool> owns(QueuedJob job) async {
    final owns = await _queue.owns(job);
    await afterOwns?.call();
    return owns;
  }

  @override
  Future<bool> deleteOwned(QueuedJob job) async {
    await beforeDelete?.call();
    final deleted = await _queue.deleteOwned(job);
    _refused = !deleted;
    return deleted;
  }

  @override
  Future<void> delete(QueuedJob job) => deleteOwned(job);
  @override
  Future<ReservationState> reservationOf(QueuedJob job) async =>
      cutOff && _refused
      ? throw const SocketException('gone')
      : await _queue.reservationOf(job);
  @override
  Future<void> release(QueuedJob job, Duration delay) =>
      _queue.release(job, delay);
  @override
  Future<QueuedJob?> pop(String queue) => _queue.pop(queue);
  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) => _queue.push(payload, queue: queue, delay: delay);
  @override
  Future<int> size(String queue) => _queue.size(queue);
  @override
  Future<Duration?> oldestWait(String queue) => _queue.oldestWait(queue);
  @override
  Future<int> clear(String queue) => _queue.clear(queue);
}

/// The schedules that the model in `test_models/queue` found, one step of
/// another worker or of a retry between two of a worker's own, on a real Redis
/// (`DARAVEL_TEST_REDIS`) with `failed_jobs` in SQLite, and in PostgreSQL when
/// `DARAVEL_TEST_PG` is set.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test(
      'queue races (skipped: DARAVEL_TEST_REDIS not set)',
      () {},
      skip: true,
    );
    return;
  }
  final pg = Platform.environment['DARAVEL_TEST_PG'];

  for (final engine in RedisQueueEngine.values) {
    for (final sql in ['sqlite', if (pg != null && pg.isNotEmpty) 'pgsql']) {
      group('${engine.name}, failed_jobs in $sql:', () {
        const retryAfter = Duration(milliseconds: 300);
        var database = const <String, String>{};

        if (sql == 'pgsql') {
          final uri = Uri.parse(pg!);
          final [user, password] = uri.userInfo.split(':');
          final name = 'queue_races_${Random().nextInt(1 << 32)}';
          Future<void> admin(String statement) async {
            final db = DatabaseManager(
              DatabaseConfig(
                defaultConnection: 'admin',
                connections: {
                  'admin': ConnectionConfig(
                    driver: 'pgsql',
                    database: uri.path.substring(1),
                    host: uri.host,
                    port: uri.port,
                    username: user,
                    password: password,
                  ),
                },
              ),
            );
            await db.unprepared(statement);
            await db.closeAll();
          }

          setUpAll(() => admin('CREATE DATABASE $name'));
          tearDownAll(
            () => admin('DROP DATABASE IF EXISTS $name WITH (FORCE)'),
          );
          database = {
            'DB_CONNECTION': 'pgsql',
            'DB_HOST': uri.host,
            'DB_PORT': '${uri.port}',
            'DB_DATABASE': name,
            'DB_USERNAME': user,
            'DB_PASSWORD': password,
          };
        }

        setUp(_log.clear);

        Future<void> run(Future<void> Function(RedisQueue queue) body) async {
          final app = await bootRedisQueue(
            url,
            engine,
            [
              JobDefinition(
                'gives-up',
                (json) => _GivesUp(json['tries']! as int),
              ),
            ],
            retryAfter: retryAfter,
            database: database,
          );
          app.container.make<EventDispatcher>()
            ..listen<JobProcessed>((e) => _log.add('processed ${e.attempt}'))
            ..listen<JobFailed>((_) => _log.add('failed'));
          await app.run(() => body(Queue.connection() as RedisQueue));
        }

        /// What a worker does with [job], taken from [queue].
        Future<JobOutcome> work(QueueDriver queue, QueuedJob job) =>
            Queue.manager.processor.process(queue, job);
        Future<void> expired() => Future<void>.delayed(
          retryAfter + const Duration(milliseconds: 100),
        );
        FailedJobProvider failedJobs() => Queue.manager.processor.failedJobs;
        Future<Object> recorded(QueuedJob job, String why) => failedJobs().log(
          connection: 'jobs',
          queue: 'default',
          payload: job.raw,
          exception: why,
        );
        Future<List<String>> records() async => [
          for (final failed in await failedJobs().all())
            failed.exception.split('\n').first,
        ];

        /// From now on a worker dies when it writes into `failed_jobs`.
        Future<void> noMoreRecords() async {
          for (final statement
              in sql == 'sqlite'
                  ? [
                      'CREATE TRIGGER dies BEFORE INSERT ON failed_jobs '
                          "BEGIN SELECT RAISE(ABORT, 'the worker died'); END",
                    ]
                  : [
                      'CREATE OR REPLACE FUNCTION dies() RETURNS trigger AS '
                          r"$$ BEGIN RAISE EXCEPTION 'the worker died'; END $$ "
                          'LANGUAGE plpgsql',
                      'CREATE TRIGGER dies BEFORE INSERT ON failed_jobs '
                          'FOR EACH ROW EXECUTE FUNCTION dies()',
                    ]) {
            await Queue.manager.database!.unprepared(statement);
          }
        }

        for (final (outcome, ends, cutOff) in [
          ('has it still', false, false),
          ('has done it meanwhile', true, false),
          ('has it still, and Redis is gone after the refusal', false, true),
        ]) {
          test(
            'a worker whose job another one took between its question and its '
            'record takes the record back and tells nobody; the other '
            '$outcome',
            () => run((queue) async {
              await Queue.push(const _GivesUp(5));
              final a = (await queue.pop('default'))!;
              late QueuedJob b;
              final outcome = await work(
                _Worker(
                  queue,
                  cutOff: cutOff,
                  afterOwns: () async {
                    await expired();
                    b = (await queue.pop('default'))!;
                    if (ends) {
                      expect(await queue.deleteOwned(b), isTrue);
                    }
                  },
                ),
                a,
              );
              expect(outcome, JobOutcome.failed);
              expect(await records(), isEmpty);
              expect(_log, isEmpty);
              expect(await queue.size('default'), ends ? 0 : 1);
              if (!ends) {
                expect(await queue.owns(b), isTrue);
                // And fails it in its turn: once.
                await work(queue, b);
                expect(await records(), ['Bad state: boom']);
                expect(_log, ['hook', 'failed']);
              }
            }),
          );
        }

        test(
          'a worker takes back its own record only, not the one that another '
          'worker put in its place',
          () => run((queue) async {
            await Queue.push(const _GivesUp(5));
            final a = (await queue.pop('default'))!;
            late QueuedJob b;
            await work(
              _Worker(
                queue,
                afterOwns: () async {
                  await expired();
                  b = (await queue.pop('default'))!;
                },
                // Its record is there: the other worker fails too.
                beforeDelete: () => work(queue, b),
              ),
              a,
            );
            expect(await queue.size('default'), 0);
            expect(await records(), ['Bad state: boom'], reason: 'not lost');
            expect(_log, ['hook', 'failed']);
          }),
        );

        test(
          'on the last try the record stays: the worker that has the job now '
          'can only fail it, and one of 1.32 counts on the record it finds',
          () => run((queue) async {
            await Queue.push(const _GivesUp());
            final a = (await queue.pop('default'))!;
            final old = Queue132(queue);
            await work(
              _Worker(
                queue,
                afterOwns: () async {
                  await expired();
                  // Attempt 2 of 1. It finds the record of the first, keeps it
                  // and removes the job, sooner or later.
                  expect((await old.pop())!.$3, 2);
                },
              ),
              a,
            );
            expect(await old.delete('${a.id}', 2), isTrue);
            expect(await records(), ['Bad state: boom'], reason: 'not lost');
            expect(_log, isEmpty, reason: 'the other worker tells');
          }),
        );

        test(
          'a worker that goes on from an earlier record after another one did, '
          'and removed the job, leaves the record of that one alone',
          () => run((queue) async {
            await Queue.push(const _GivesUp(2));
            await recorded((await queue.pop('default'))!, 'earlier');
            await expired();
            final a = (await queue.pop('default'))!;
            var asked = 0;
            await work(
              _Worker(
                queue,
                afterOwns: () async {
                  if (++asked == 2) {
                    await expired();
                    await work(queue, (await queue.pop('default'))!);
                  }
                },
              ),
              a,
            );
            expect(await records(), ['earlier']);
            expect(_log, ['hook', 'failed'], reason: 'told once');
          }),
        );

        test(
          'a worker that dies while its record takes the place of an '
          'earlier one leaves a record, when another worker has removed the '
          'job for that one',
          () => run((queue) async {
            await Queue.push(const _GivesUp(2));
            // A worker recorded the job and died.
            await recorded((await queue.pop('default'))!, 'earlier');
            await expired();
            final a = (await queue.pop('default'))!;
            var asked = 0;
            final other = Completer<JobOutcome>();
            await expectLater(
              work(
                _Worker(
                  queue,
                  afterOwns: () async {
                    // The second time: its record was refused, the job is its
                    // own still.
                    if (++asked == 2) {
                      await expired();
                      other.complete(
                        await work(queue, (await queue.pop('default'))!),
                      );
                      await noMoreRecords();
                    }
                  },
                ),
                a,
              ),
              throwsA(isA<QueryException>()),
            );
            expect(await other.future, JobOutcome.failed);
            expect(await queue.size('default'), 0);
            expect(await records(), ['earlier'], reason: 'not lost');
          }),
        );
      });
    }
  }
}
