import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// As the Redis queue: a wait ends at once while a job of its queues is due,
/// which the next pop would take.
final class _DueQueue implements WakeableQueueDriver {
  final MemoryQueue _inner = MemoryQueue();
  final List<List<String>> waits = [];

  @override
  String get name => 'due';
  @override
  StateScope get scope => StateScope.isolate;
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
  @override
  Future<void> waitForWork(List<String> queues, Duration maxWait) async {
    waits.add(queues);
    await Future<void>.delayed(const Duration(milliseconds: 1)); // It asks.
    for (final queue in queues) {
      if (await _inner.size(queue) > 0) {
        return;
      }
    }
    await _inner.waitForWork(queues, maxWait);
  }

  @override
  Future<void> stopWaiting() async {}
}

final class _Ping extends Job {
  const _Ping();

  @override
  String get jobName => 'ping';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async {}
}

/// A worker waits for work only on the queues that it takes jobs from. It
/// waited on the paused ones too: one with a job that was due ended each wait
/// at once, and the worker asked again without a pause between; and a word
/// about a new job went to a worker that would not take it.
void main() {
  late Application app;
  late _DueQueue queue;

  setUp(() async {
    queue = _DueQueue();
    app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'QUEUE_CONNECTION': 'due',
          'CACHE_STORE': 'memory',
          'QUEUE_SIGNAL_STORE': 'memory',
          'QUEUE_UNIQUE_LOCK_STORE': 'memory',
          'APP_MAINTENANCE_DRIVER': 'cache',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': ':memory:',
        })
        .withQueueDriver('due', (_) => queue)
        .withJobs([JobDefinition('ping', (_) => const _Ping())])
        .create();
    await app.boot();
    addTearDown(app.shutdown);
  });

  Future<void> runFor(Duration time, QueueWorker worker) async {
    final run = worker.run(
      const WorkerOptions(queues: ['high', 'low'], sleep: Duration(seconds: 5)),
    );
    await Future<void>.delayed(time);
    worker.stop();
    await run.timeout(const Duration(seconds: 5));
  }

  test('a paused queue with a due job does not keep the worker busy', () async {
    await app.run(() async {
      await Queue.manager.pause('high');
      await Queue.push(const _Ping(), queue: 'high');
      await runFor(
        const Duration(milliseconds: 300),
        QueueWorker(Queue.manager),
      );
      expect(queue.waits, [
        ['low'],
      ]);
      expect(await Queue.size('high'), 1);
    });
  });

  test('nor does one of a worker that is paused itself', () async {
    await app.run(() async {
      await Queue.push(const _Ping(), queue: 'high');
      await runFor(
        const Duration(milliseconds: 300),
        QueueWorker(Queue.manager)..pause(),
      );
      expect(queue.waits, isEmpty);
      expect(await Queue.size('high'), 1);
    });
  });

  test('nor does one of an application in maintenance mode', () async {
    await app.run(() async {
      await app.maintenanceMode.activate(MaintenanceModeDriver.payload());
      await Queue.push(const _Ping(), queue: 'high');
      await runFor(
        const Duration(milliseconds: 300),
        QueueWorker(Queue.manager),
      );
      expect(queue.waits, isEmpty);
      expect(await Queue.size('high'), 1);
    });
  });

  test('a worker that goes on looks at its queues at once', () async {
    await app.run(() async {
      await Queue.push(const _Ping(), queue: 'high');
      final worker = QueueWorker(Queue.manager)..pause();
      final run = worker.run(
        const WorkerOptions(
          queues: ['high'],
          sleep: Duration(seconds: 30),
          maxJobs: 1,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      worker.resume();
      await run.timeout(const Duration(seconds: 5));
      expect(await Queue.size('high'), 0);
    });
  });
}
