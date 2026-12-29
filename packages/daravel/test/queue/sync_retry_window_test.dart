import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<String> _log = [];
Future<void> Function(JobContext ctx)? _during;

final class _Window extends Job {
  const _Window();

  @override
  String get jobName => 'window';

  @override
  Duration get retryUntil => const Duration(minutes: 5);

  @override
  Duration get timeout => const Duration(milliseconds: 200);

  @override
  String get uniqueId => 'one';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    _log.add('ran');
    await _during?.call(ctx);
  }

  @override
  Future<void> failed(Object error, StackTrace stackTrace) async =>
      _log.add('failed $error');
}

/// The `sync` queue cannot try a job again, whatever window the job has for
/// it: Laravel's `SyncQueue::handleException` fails it at the first exception.
/// With `retryUntil` ahead it was "released", to nowhere: no record, no
/// `failed()`, and its unique lock kept for a year.
void main() {
  late Application app;

  setUp(() async {
    _log.clear();
    _during = null;
    final dir = Directory.systemTemp.createTempSync('daravel_sync_window_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': '${dir.path}${Platform.pathSeparator}app.sqlite',
          'QUEUE_CONNECTION': 'sync',
          'QUEUE_UNIQUE_LOCK_STORE': 'memory',
          'QUEUE_SIGNAL_STORE': 'memory',
        })
        .withLogLevel(LogLevel.emergency)
        .withJobs([JobDefinition('window', (_) => const _Window())])
        .create();
    await app.boot();
    await app.run(
      () async => const CreateJobsTable().up(await Schema.builder()),
    );
    addTearDown(() async {
      await app.shutdown();
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows may still hold the file.
      }
    });
  });

  Future<List<FailedJob>> failed() => Queue.manager.processor.failedJobs.all();

  test('a job that throws within its retry window fails', () async {
    await app.run(() async {
      final retries = <bool>[];
      app.container.make<EventDispatcher>().listen<JobExceptionOccurred>(
        (e) => retries.add(e.willRetry),
      );
      _during = (_) => throw StateError('boom');
      await Queue.push(const _Window());
      expect(_log, ['ran', 'failed Bad state: boom']);
      expect((await failed()).single.exception, contains('boom'));
      expect(retries, [false]);
      expect(await Queue.push(const _Window()), isNotNull, reason: 'its lock');
    });
  });

  test('a job that is released does not run again: its lock is free', () async {
    await app.run(() async {
      _during = (ctx) async => ctx.release(const Duration(minutes: 1));
      await Queue.push(const _Window());
      _during = null;
      expect(await Queue.push(const _Window()), isNotNull);
      expect(_log, ['ran', 'ran']);
    });
  });

  test('so does one that runs out of time', () async {
    await app.run(() async {
      _during = (_) => Completer<void>().future;
      await Queue.push(const _Window());
      expect(_log, [
        'ran',
        'failed TimeoutExceededException: _Window has timed out.',
      ]);
      expect(await failed(), hasLength(1));
    });
  });

  test('a failed job that fails again when it is retried is still in '
      'failed_jobs', () async {
    await app.run(() async {
      _during = (_) => throw StateError('boom');
      await Queue.push(const _Window());
      final before = _log.where((line) => line == 'ran').length;
      for (final job in await failed()) {
        await Queue.manager.retryFailed(job.uuid);
      }
      expect(_log.where((line) => line == 'ran').length, before + 1);
      expect(await failed(), hasLength(1));
    });
  });
}
