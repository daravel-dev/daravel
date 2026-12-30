import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<String> _log = [];
bool _throws = false;
Future<void> Function()? _hook;

final class _Mail extends Job {
  const _Mail();

  @override
  String get jobName => 'mail';

  @override
  Duration get timeout => const Duration(milliseconds: 100);

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    _log.add('ran');
    if (_throws) {
      throw StateError('boom');
    }
  }

  @override
  Future<void> failed(Object error, StackTrace stackTrace) async {
    _log.add('failed()');
    await _hook?.call();
  }
}

/// A listener of a job's events, or its `failed()`, that never returns held
/// its worker for ever, also one told to stop: the job's timeout covers the
/// handler and its middleware. Laravel's alarm covers these too, and ends the
/// process.
void main() {
  late Application app;
  late JobProcessor processor;

  setUp(() async {
    _log.clear();
    _throws = false;
    _hook = null;
    app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'QUEUE_CONNECTION': 'database',
          'CACHE_STORE': 'memory',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': ':memory:',
        })
        .withJobs([JobDefinition('mail', (_) => const _Mail())])
        .create();
    await app.boot();
    await app.run(
      () async => const CreateJobsTable().up(await Schema.builder()),
    );
    processor = app.container.make<QueueManager>().processor
      ..listenerPatience = const Duration(milliseconds: 400);
    app.container.make<EventDispatcher>()
      ..listen<JobProcessed>((_) => _log.add('processed'), priority: 1)
      ..listen<JobFailed>((_) => _log.add('told'), priority: 1);
    addTearDown(app.shutdown);
  });

  Future<void> hangs() => Completer<void>().future;
  Future<int> work() =>
      QueueWorker(Queue.manager)
          .run(const WorkerOptions(stopWhenEmpty: true))
          .timeout(const Duration(seconds: 10));
  Future<int> recorded() async => (await processor.failedJobs.all()).length;
  void listen<E extends Object>(Future<void> Function() listener) =>
      app.container.make<EventDispatcher>().listen<E>((_) => listener());

  for (final (name, register) in [
    ('JobProcessing', () => listen<JobProcessing>(hangs)),
    ('JobProcessed', () => listen<JobProcessed>(hangs)),
  ]) {
    test('a $name listener that never returns: the job runs, and the worker '
        'goes on', () async {
      await app.run(() async {
        register();
        await Queue.push(const _Mail());
        await Queue.push(const _Mail());
        await work();
        expect(_log, ['ran', 'processed', 'ran', 'processed']);
        expect(await Queue.size('default'), 0);
        expect(processor.abandonedHandlers, 2, reason: 'it may still run');
      });
    });
  }

  for (final (name, register) in [
    (
      'a JobExceptionOccurred listener',
      () => listen<JobExceptionOccurred>(hangs),
    ),
    ('failed()', () => _hook = hangs),
    ('a JobFailed listener', () => listen<JobFailed>(hangs)),
  ]) {
    test('$name that never returns: the job has failed', () async {
      await app.run(() async {
        _throws = true;
        register();
        await Queue.push(const _Mail());
        await work();
        expect(_log, ['ran', 'failed()', 'told']);
        expect(await recorded(), 1);
        expect(await Queue.size('default'), 0);
      });
    });
  }

  for (final event in ['JobProcessing', 'JobExceptionOccurred', 'failed()']) {
    test('$event: the timeout of the worker counts, not that of the job', () {
      return app.run(() async {
        _throws = true;
        Future<void> slow() async {
          await Future<void>.delayed(const Duration(milliseconds: 700));
          _log.add('slow');
        }

        switch (event) {
          case 'JobProcessing':
            listen<JobProcessing>(slow);
          case 'JobExceptionOccurred':
            listen<JobExceptionOccurred>(slow);
          case _:
            _hook = slow;
        }
        Future<void> next(Duration timeout) async {
          _log.clear();
          await Queue.push(const _Mail());
          await QueueWorker(Queue.manager)
              .runNextJob(Queue.connection(), WorkerOptions(timeout: timeout));
          _log.removeWhere((line) => line == 'told');
        }

        await next(const Duration(seconds: 5));
        expect(processor.abandonedHandlers, 0);
        expect(_log, switch (event) {
          'failed()' => ['ran', 'failed()', 'slow'],
          'JobProcessing' => ['slow', 'ran', 'failed()'],
          _ => ['ran', 'slow', 'failed()'],
        });
      });
    });
  }

  test('a JobProcessing listener slower than retry_after, within its time: '
      'no other worker gets the job', () {
    return app.run(() async {
      final driver = DatabaseQueue(
        app.container.make<DatabaseManager>(),
        retryAfter: const Duration(seconds: 2),
      );
      processor.listenerPatience = const Duration(seconds: 20);
      QueuedJob? other;
      listen<JobProcessing>(() async {
        await Future<void>.delayed(const Duration(milliseconds: 3500));
        other = await driver.pop('default');
      });
      await Queue.push(const _Mail());
      await QueueWorker(Queue.manager)
          .runNextJob(driver, const WorkerOptions());
      expect(other, isNull);
      expect(_log, ['ran', 'processed']);
    });
  });

  test('also for a job that a supervisor has failed before it ran', () {
    return app.run(() async {
      _hook = () async {
        await Future<void>.delayed(const Duration(milliseconds: 700));
        _log.add('slow');
      };
      await Queue.push(const _Mail());
      await QueueWorker(Queue.manager).runNextJob(
        Queue.connection(),
        WorkerOptions(
          timeout: const Duration(seconds: 5),
          failBeforeRun: (_) => StateError('its worker was killed'),
        ),
      );
      expect(_log, ['failed()', 'slow', 'told']);
      expect(processor.abandonedHandlers, 0);
    });
  });

  test('one that is slower than the job may be is waited for', () async {
    await app.run(() async {
      _throws = true;
      _hook = () async {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        _log.add('sent');
      };
      await Queue.push(const _Mail());
      await work();
      expect(_log, ['ran', 'failed()', 'sent', 'told']);
      expect(processor.abandonedHandlers, 0);
    });
  });
}
