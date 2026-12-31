import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

final String _temp = '${Directory.systemTemp.path}${Platform.pathSeparator}';

/// What the worker isolates read: the Redis queue engine of the test
/// running (they cannot be handed arguments).
final String _engineMarker = '${_temp}horizon_redis_engine_$pid.txt';
final String _dbPath = '${_temp}horizon_redis_quarantine_$pid.sqlite';

final class Boom extends Job {
  const Boom();
  factory Boom.fromJson(Map<String, Object?> json) => const Boom();

  @override
  String get jobName => 'boom';

  @override
  int get tries => 3;

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    // Brings its worker down: the master counts the crash, takes the job
    // back and, after two, quarantines it.
    Isolate.current.kill(priority: Isolate.immediate);
    await Completer<void>().future;
  }
}

/// Runs until its worker is killed.
final class Holds extends Job {
  const Holds();
  factory Holds.fromJson(Map<String, Object?> json) => const Holds();

  @override
  String get jobName => 'holds';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) =>
      Future<void>.delayed(const Duration(seconds: 50));
}

/// Blocks its worker, so only the master's kill ends it.
final class Blocks extends Job {
  const Blocks();
  factory Blocks.fromJson(Map<String, Object?> json) => const Blocks();

  @override
  String get jobName => 'blocks';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    final watch = Stopwatch()..start();
    while (watch.elapsed < const Duration(seconds: 20)) {}
  }
}

/// The Redis queue as the master sees it: [beforeReclaim] runs before the
/// master hands a job back, [beforeDelete] before it removes one, as what other
/// processes did just before.
final class _Racing
    implements
        ExtendingQueueDriver,
        ReservationReclaimableQueueDriver,
        BrowsableQueueDriver,
        OwnershipQueueDriver {
  _Racing(this._queue, {this.beforeReclaim, this.beforeDelete});

  final RedisQueue _queue;
  final Future<void> Function()? beforeReclaim;
  final Future<void> Function()? beforeDelete;

  /// What the master asked to hold, and until when the queue does.
  final List<(QueuedJob, DateTime?)> held = [];

  @override
  Future<DateTime?> extend(QueuedJob job) async {
    final until = await _queue.extend(job);
    held.add((job, until));
    return until;
  }

  @override
  Future<bool> owns(QueuedJob job) => _queue.owns(job);

  @override
  Future<bool> deleteOwned(QueuedJob job) async {
    await beforeDelete?.call();
    return _queue.deleteOwned(job);
  }

  @override
  Future<void> delete(QueuedJob job) => deleteOwned(job);

  @override
  Future<List<QueuedJobView>> pending(
    String queue, {
    int limit = 50,
    int offset = 0,
  }) => _queue.pending(queue, limit: limit, offset: offset);

  @override
  Future<bool> reclaimReservation(
    String queue,
    Object jobId, {
    required int attempts,
    String? reservation,
  }) async {
    await beforeReclaim?.call();
    return _queue.reclaimReservation(
      queue,
      jobId,
      attempts: attempts,
      reservation: reservation,
    );
  }

  @override
  Duration get retryAfter => _queue.retryAfter;
  @override
  String get name => _queue.name;
  @override
  Future<int> size(String queue) => _queue.size(queue);
  @override
  Future<Duration?> oldestWait(String queue) => _queue.oldestWait(queue);

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

/// The application of the master and its workers: a Redis queue.
Application redisApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': _dbPath,
          'QUEUE_CONNECTION': 'redis',
          'QUEUE_RETRY_AFTER': '90s',
          'REDIS_URL': Platform.environment['DARAVEL_TEST_REDIS'] ?? '',
          'REDIS_PREFIX': 'horizon-quarantine-$pid-',
          'QUEUE_REDIS_ENGINE': File(_engineMarker).existsSync()
              ? File(_engineMarker).readAsStringSync()
              : 'list',
          'CACHE_STORE': 'file',
        })
        .withLogLevel(LogLevel.error)
        .withRedis()
        .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
        .withJobs([
          JobDefinition('boom', Boom.fromJson),
          JobDefinition('holds', Holds.fromJson),
          JobDefinition('blocks', Blocks.fromJson),
        ])
        .create();

/// `daravel_horizon` quarantines a job that crashed two workers by deleting
/// it while it waits (after the reclaim): on a real Redis queue, the job
/// leaves the queue, list and stream engines alike. And the master hands back
/// the reservation of the worker it killed only, not a later one of the same
/// job. A job that a worker takes before the master could remove it is not
/// quarantined. With `DARAVEL_TEST_REDIS`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test(
      'quarantine on Redis (skipped: DARAVEL_TEST_REDIS not set)',
      () {},
      skip: true,
    );
    return;
  }

  for (final engine in RedisQueueEngine.values) {
    group(engine.name, () {
      late Application app;
      late Coordinator coordinator;
      final events = <(String, Map<String, Object?>)>[];

      setUp(() async {
        events.clear();
        File(_engineMarker).writeAsStringSync(engine.name);
        if (File(_dbPath).existsSync()) {
          File(_dbPath).deleteSync();
        }
        coordinator = createStandardCoordinator()..register(HorizonService());
        app = redisApp();
        await app.boot();
        await app.run(() async {
          await App.make<Migrator>().run();
          await (Queue.connection() as RedisQueue).clear('a');
        });
      });

      tearDown(() async {
        await app.run(() => (Queue.connection() as RedisQueue).clear('a'));
        await app.shutdown();
        for (final path in [_engineMarker, _dbPath]) {
          try {
            File(path).deleteSync();
          } on FileSystemException {
            // A worker may still hold it; the temporary directory's own.
          }
        }
      });

      test(
        'the reservation of a job killed for its timeout is held while the '
        'master decides, and no other one',
        timeout: const Timeout(Duration(minutes: 2)),
        () async {
          await app.run(() => Queue.push(const Blocks(), queue: 'a'));
          final queue = await app.run(() => Queue.connection() as RedisQueue);
          final racing = _Racing(queue);
          final events = <String, Map<String, Object?>>{};
          final m = HorizonMaster(
            redisApp,
            HorizonConfig(
              plans: const [
                SupervisorPlan(
                  name: SupervisorName('s'),
                  connection: 'redis',
                  queues: [QueueName('a')],
                  balance: BalanceStrategy.off,
                  maxProcesses: 1,
                  timeout: Duration(seconds: 1),
                  sleep: Duration(milliseconds: 50),
                ),
              ],
              heartbeat: const Duration(milliseconds: 100),
              killGrace: const Duration(seconds: 1),
            ),
            driver: (_) => racing,
            logger: Logger(minimumLevel: LogLevel.critical),
            coordinator: coordinator.listen(),
            store: LocalCoordinatorChannel(coordinator),
            signals: app.container.make<QueueManager>().signalStore,
            failsAfterTimeout: (_, _, {tries}) async => true,
            onEvent: (event, data) => events[event] ??= data,
          );
          addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
          await m.start();
          final deadline = DateTime.now().add(const Duration(seconds: 60));
          while (!events.containsKey('JobTimedOut')) {
            if (DateTime.now().isAfter(deadline)) {
              fail('timed out waiting for the timeout');
            }
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          final (job, until) = racing.held.single;
          expect(job.reservation, isNotNull);
          expect(
            until!.difference(DateTime.now()),
            greaterThan(const Duration(seconds: 60)),
          );
          expect(events['JobTimedOut'], containsPair('reclaimed', true));
          expect(
            events['JobTimedOut'],
            containsPair('fate', 'will fail on next reservation'),
          );
          // It is over: the same request holds nothing any more.
          expect(await queue.extend(job), isNull);
        },
      );

      test(
        'the job of a killed worker that was done, queued again and reserved '
        'by another worker before the hand-back stays with that worker',
        timeout: const Timeout(Duration(minutes: 2)),
        () async {
          await app.run(() => Queue.push(const Holds(), queue: 'a'));
          final queue = await app.run(() => Queue.connection() as RedisQueue);
          final payload = (await queue.pending('a')).single;
          QueuedJob? later;
          final racing = _Racing(
            queue,
            beforeReclaim: () async {
              await queue.delete(
                QueuedJob(
                  id: payload.id,
                  queue: 'a',
                  payload: JobPayload.decode(payload.payload),
                  attempts: 1,
                  raw: payload.payload,
                ),
              );
              await queue.push(JobPayload.decode(payload.payload), queue: 'a');
              later = await queue.pop('a');
            },
          );
          final m = HorizonMaster(
            redisApp,
            HorizonConfig(
              plans: const [
                SupervisorPlan(
                  name: SupervisorName('s'),
                  connection: 'redis',
                  queues: [QueueName('a')],
                  balance: BalanceStrategy.off,
                  maxProcesses: 1,
                  sleep: Duration(milliseconds: 50),
                ),
              ],
              heartbeat: const Duration(milliseconds: 100),
            ),
            driver: (_) => racing,
            logger: Logger(minimumLevel: LogLevel.critical),
            coordinator: coordinator.listen(),
            store: LocalCoordinatorChannel(coordinator),
          );
          addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
          await m.start();
          final deadline = DateTime.now().add(const Duration(seconds: 60));
          while (!m.workers('s').any((w) => w.busy)) {
            if (DateTime.now().isAfter(deadline)) {
              fail('the job does not run');
            }
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          await m.stop(timeout: const Duration(milliseconds: 300));
          expect(later?.attempts, 1, reason: 'the first attempt of both');
          expect(await queue.reservationOf(later!), ReservationState.held);
          expect(await queue.pop('a'), isNull, reason: 'no third worker');
        },
      );

      test(
        'a job that a worker takes just before the master removes it is that '
        'worker\'s: no record of a quarantine stays, and none is announced',
        timeout: const Timeout(Duration(minutes: 2)),
        () async {
          await app.run(() => Queue.push(const Boom(), queue: 'a'));
          final queue = await app.run(() => Queue.connection() as RedisQueue);
          final failedJobs = app.container
              .make<QueueManager>()
              .processor
              .failedJobs;
          final taken = Completer<QueuedJob?>();
          var recorded = 0;
          final m = HorizonMaster(
            redisApp,
            HorizonConfig(
              plans: const [
                SupervisorPlan(
                  name: SupervisorName('s'),
                  connection: 'redis',
                  queues: [QueueName('a')],
                  balance: BalanceStrategy.off,
                  maxProcesses: 1,
                  sleep: Duration(milliseconds: 50),
                ),
              ],
              heartbeat: const Duration(milliseconds: 100),
            ),
            driver: (_) => _Racing(
              queue,
              beforeDelete: () async {
                recorded = (await app.run(failedJobs.all)).length;
                taken.complete(await queue.pop('a'));
              },
            ),
            logger: Logger(minimumLevel: LogLevel.critical),
            coordinator: coordinator.listen(),
            store: LocalCoordinatorChannel(coordinator),
            failedJobs: failedJobs,
            onEvent: (event, data) => events.add((event, data)),
            // The second crash starts no worker that could take the job first.
            crashDelay: (crashes) => crashes < 2
                ? const Duration(milliseconds: 50)
                : const Duration(seconds: 30),
          );
          addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
          await m.start();
          final job = await taken.future.timeout(const Duration(seconds: 60));
          expect(job?.attempts, 3, reason: 'the third and last try');
          expect(recorded, 1, reason: 'the master had recorded it');
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while ((await app.run(failedJobs.all)).isNotEmpty &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          await m.stop(timeout: const Duration(seconds: 20));
          expect(await app.run(failedJobs.all), isEmpty);
          expect(events.map((e) => e.$1), isNot(contains('JobQuarantined')));
          expect(await queue.reservationOf(job!), ReservationState.held);
        },
      );

      // A master can die between the record and the removal of the job.
      for (final recorded in [false, true]) {
        test(
          'a job that brings its worker down twice is quarantined and leaves '
          'the queue${recorded ? ', also when it is recorded already' : ''}',
          timeout: const Timeout(Duration(minutes: 2)),
          () async {
            await app.run(() async {
              await Queue.push(const Boom(), queue: 'a');
              if (recorded) {
                final queue = Queue.connection() as RedisQueue;
                await App.make<QueueManager>().processor.failedJobs.log(
                  connection: 'redis',
                  queue: 'a',
                  payload: (await queue.pending('a')).single.payload,
                  exception: 'before',
                );
              }
            });
            final m = HorizonMaster(
              redisApp,
              HorizonConfig(
                plans: const [
                  SupervisorPlan(
                    name: SupervisorName('s'),
                    connection: 'redis',
                    queues: [QueueName('a')],
                    balance: BalanceStrategy.off,
                    maxProcesses: 1,
                    sleep: Duration(milliseconds: 50),
                  ),
                ],
                heartbeat: const Duration(milliseconds: 100),
              ),
              driver: (connection) =>
                  app.container.make<QueueManager>().connection(connection),
              logger: Logger(minimumLevel: LogLevel.critical),
              coordinator: coordinator.listen(),
              store: LocalCoordinatorChannel(coordinator),
              failedJobs: app.container
                  .make<QueueManager>()
                  .processor
                  .failedJobs,
              onEvent: (event, data) => events.add((event, data)),
              crashDelay: (_) => const Duration(milliseconds: 50),
            );
            addTearDown(() => m.stop(timeout: const Duration(seconds: 20)));
            await m.start();
            final deadline = DateTime.now().add(const Duration(seconds: 60));
            while (!events.any((e) => e.$1 == 'JobQuarantined')) {
              if (DateTime.now().isAfter(deadline)) {
                fail('no quarantine: ${events.map((e) => e.$1).toList()}');
              }
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
            final failed = await app.run(
              () => App.make<QueueManager>().processor.failedJobs.all(),
            );
            expect(failed, hasLength(1));
            expect(
              failed.single.exception,
              contains('JobQuarantinedException'),
            );
            expect(
              await app.run(() => Queue.size('a')),
              0,
              reason:
                  'the waiting job left the list or stream, not only its '
                  'hash',
            );
            await m.stop(timeout: const Duration(seconds: 20));
          },
        );
      }
    });
  }
}
