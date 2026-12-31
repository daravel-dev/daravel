import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

int _ran = 0;

final class _Known extends Job {
  const _Known();

  @override
  String get jobName => 'known';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async => _ran++;
}

/// One look of a worker reads past 5336 waiting jobs of a Laravel application
/// at most. It then said that the queue was empty: a worker that stops when it
/// is (`--stop-when-empty`, `--once`) left without the job behind them, and so
/// did each one after it.
void main() {
  late Application app;

  setUp(() async {
    _ran = 0;
    app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'QUEUE_CONNECTION': 'database',
          'QUEUE_RETRY_AFTER': '90',
          'CACHE_STORE': 'memory',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': ':memory:',
        })
        .withJobs([JobDefinition('known', (_) => const _Known())])
        .create();
    await app.boot();
    await app.run(
      () async => const CreateJobsTable().up(await Schema.builder()),
    );
    addTearDown(() async {
      Clock.restore();
      await app.shutdown();
    });
  });

  Future<void> laravel(
    int count, {
    String queue = 'default',
    int? reservedAt,
  }) async {
    final now = Clock.now().millisecondsSinceEpoch ~/ 1000;
    final payload = jsonEncode({
      'uuid': 'a',
      'job': r'Illuminate\Queue\CallQueuedHandler@call',
      'data': {'commandName': r'App\Jobs\Report', 'command': 'O:1'},
    });
    for (var at = 0; at < count; at += 1000) {
      await DB.table('jobs').insert([
        for (var i = at; i < count && i < at + 1000; i++)
          {
            'queue': queue,
            'payload': payload,
            'attempts': reservedAt == null ? 0 : 1,
            'reserved_at': reservedAt,
            'available_at': now,
            'created_at': now,
          },
      ]);
    }
  }

  Future<int> work(WorkerOptions options, {QueueWorker? worker}) =>
      (worker ?? QueueWorker(Queue.manager))
          .run(options)
          .timeout(const Duration(seconds: 20));

  test('a worker that stops when the queue is empty finds the job behind '
      'them', () async {
    await app.run(() async {
      await laravel(12000);
      await Queue.push(const _Known());
      await work(const WorkerOptions(stopWhenEmpty: true));
      expect(_ran, 1);
      expect(await Queue.size('default'), 12000);
    });
  });

  test('and one that was not due yet when it read past it', () async {
    await app.run(() async {
      final driver = Queue.connection() as DatabaseQueue;
      Clock.freeze();
      await laravel(8000);
      await Queue.push(const _Known(), delay: const Duration(seconds: 1));
      await laravel(2672);
      while (await driver.pop('default') == null &&
          driver.hasUnseen('default')) {}
      Clock.travel(const Duration(seconds: 1));
      await work(const WorkerOptions(stopWhenEmpty: true));
      expect(_ran, 1);
    });
  });

  test('and one that fell due in the part it had just read', () async {
    await app.run(() async {
      final driver = Queue.connection() as DatabaseQueue;
      Clock.freeze();
      await Queue.push(const _Known(), delay: const Duration(seconds: 1));
      await laravel(8001);
      for (var look = 0; look < 3; look++) {
        expect(await driver.pop('default'), isNull);
      }
      expect(driver.hasUnseen('default'), isTrue);
      Clock.travel(const Duration(seconds: 1));
      await work(const WorkerOptions(stopWhenEmpty: true));
      expect(_ran, 1);
    });
  });

  test('two queues that never end their looks together: the worker '
      'ends', () async {
    await app.run(() async {
      const both = ['default', 'other'];
      for (final queue in both) {
        await laravel(8000, queue: queue, reservedAt: 1);
      }
      await Queue.connection().pop('default');
      await work(const WorkerOptions(queues: both, stopWhenEmpty: true));
      expect(_ran, 0);

      // What it did not look at again is looked at by the next one.
      await Queue.push(const _Known(), queue: 'default');
      await work(const WorkerOptions(queues: both, stopWhenEmpty: true));
      expect(_ran, 1);
    });
  });

  test('so does one that sleeps for longer than retry_after', () async {
    await app.run(() async {
      await laravel(5336);
      await Queue.push(const _Known());
      final driver = Queue.connection();
      final worker = QueueWorker(Queue.manager);
      const options = WorkerOptions();
      for (var look = 0; look < 3; look++) {
        await worker.runNextJob(driver, options);
        Clock.travel(const Duration(seconds: 91));
      }
      expect(_ran, 1);
    });
  });

  test('with nothing behind them it ends', () async {
    await app.run(() async {
      await laravel(5336);
      await work(const WorkerOptions(stopWhenEmpty: true));
      expect(await Queue.size('default'), 5336);
    });
  });

  test('a worker that is paused meanwhile waits', () async {
    await app.run(() async {
      await laravel(5337);
      final driver = Queue.connection();
      final worker = QueueWorker(Queue.manager);
      await worker.runNextJob(driver, const WorkerOptions());
      worker.pause();
      // Rather than look on again and again.
      final watch = Stopwatch()..start();
      await work(
        const WorkerOptions(
          sleep: Duration(milliseconds: 300),
          maxTime: Duration(milliseconds: 200),
        ),
        worker: worker,
      );
      expect(watch.elapsed, greaterThan(const Duration(milliseconds: 290)));
    });
  });
}
