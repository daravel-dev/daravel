@Tags(['integration'])
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

final class _Ping extends Job {
  const _Ping();

  @override
  String get jobName => 'ping';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {}
}

/// Counts how often a worker waited.
final class _Counting implements WakeableQueueDriver {
  _Counting(this._inner);

  final RedisQueue _inner;
  int waits = 0;

  @override
  Future<void> waitForWork(List<String> queues, Duration maxWait) {
    waits++;
    return _inner.waitForWork(queues, maxWait);
  }

  @override
  Future<void> stopWaiting() => _inner.stopWaiting();
  @override
  String get name => _inner.name;
  @override
  StateScope get scope => _inner.scope;
  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) => _inner.push(payload, queue: queue, delay: delay);
  @override
  Future<QueuedJob?> pop(String queue) => _inner.pop(queue);
  @override
  Future<void> release(QueuedJob job, Duration delay) =>
      _inner.release(job, delay);
  @override
  Future<void> delete(QueuedJob job) => _inner.delete(job);
  @override
  Future<int> size(String queue) => _inner.size(queue);
  @override
  Future<Duration?> oldestWait(String queue) => _inner.oldestWait(queue);
  @override
  Future<int> clear(String queue) => _inner.clear(queue);
}

/// A delayed job that is due ends a wait at once, for the next pop to take it.
/// A paused queue has none: its workers asked again and again without a pause.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  for (final engine in RedisQueueEngine.values) {
    test('${engine.name}: a due job of a paused queue does not keep the worker '
        'busy', () async {
      final client = RedisClient(RedisConnectionConfig.fromUrl(url!));
      addTearDown(client.close);
      final queue = _Counting(
        RedisQueue(
          client,
          prefix: 'test_${Random().nextInt(1 << 32)}_',
          engine: engine,
        ),
      );
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'LOG_CHANNEL': 'null',
            'QUEUE_CONNECTION': 'counting',
            'CACHE_STORE': 'memory',
            'QUEUE_SIGNAL_STORE': 'memory',
            'QUEUE_UNIQUE_LOCK_STORE': 'memory',
            'DB_DATABASE': ':memory:',
          })
          .withQueueDriver('counting', (_) => queue)
          .withJobs([JobDefinition('ping', (_) => const _Ping())])
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(() async {
        await Queue.manager.pause('mail');
        await Queue.later(
          const Duration(milliseconds: 100),
          const _Ping(),
          queue: 'mail',
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
        final worker = QueueWorker(Queue.manager);
        final run = worker.run(
          const WorkerOptions(
            queues: ['mail', 'default'],
            sleep: Duration(seconds: 5),
          ),
        );
        await Future<void>.delayed(const Duration(seconds: 1));
        expect(queue.waits, 1);
        // A job of the other queue still wakes it, once it is needed.
        await Queue.push(const _Ping(), queue: 'default');
        await Future<void>.delayed(const Duration(seconds: 1));
        expect(await Queue.size('default'), 0);
        expect(await Queue.size('mail'), 1);
        worker.stop();
        await run;
        await queue.clear('mail');
      });
    }, skip: url == null || url.isEmpty ? 'needs DARAVEL_TEST_REDIS' : false);
  }
}
