import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<String> _log = [];
Future<void> Function(JobContext ctx)? _during;

final class _Only extends Job {
  const _Only();

  @override
  String get jobName => 'only';

  @override
  int get tries => 3;

  @override
  Duration get timeout => const Duration(seconds: 1);

  @override
  String get uniqueId => 'one';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    _log.add('ran ${ctx.attempt}');
    await _during?.call(ctx);
  }
}

/// A memory queue that says it reserves, and counts how often a worker asks
/// for more time.
final class _Counting implements ReservingQueueDriver {
  final MemoryQueue _inner = MemoryQueue();
  int touches = 0;

  @override
  Duration get retryAfter => const Duration(milliseconds: 100);
  @override
  Future<void> touch(QueuedJob job) async => touches++;
  @override
  String get name => 'counting';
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

/// A reservation is a worker's from the moment it takes the job, not from the
/// start of the handler; and one that another worker has by now is not
/// started, finished or announced, nor is its unique lock given back.
void main() {
  late Application app;
  late _Counting counting;

  Future<void> boot({String locks = 'memory', String retryAfter = '90'}) async {
    _log.clear();
    _during = null;
    counting = _Counting();
    final dir = Directory.systemTemp.createTempSync('daravel_lost_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': '${dir.path}${Platform.pathSeparator}app.sqlite',
          'QUEUE_CONNECTION': 'database',
          'QUEUE_RETRY_AFTER': retryAfter,
          'QUEUE_UNIQUE_LOCK_STORE': locks,
          'QUEUE_SIGNAL_STORE': 'memory',
        })
        .withLogLevel(LogLevel.critical)
        .withQueueDriver('counting', (_) => counting)
        .withJobs([JobDefinition('only', (_) => const _Only())])
        .create();
    await app.boot();
    await app.run(() async {
      await const CreateJobsTable().up(await Schema.builder());
      await const CreateCacheTable().up(await Schema.builder());
    });
    app.container.make<EventDispatcher>().listen<JobProcessed>(
      (e) => _log.add('processed ${e.attempt}'),
    );
    addTearDown(() async {
      Clock.restore();
      await app.shutdown();
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows may still hold the file.
      }
    });
  }

  void onProcessing(Future<void> Function() listener) => app.container
      .make<EventDispatcher>()
      .listen<JobProcessing>((_) => listener());

  Future<bool> workOne([
    String? connection,
    WorkerOptions options = const WorkerOptions(),
  ]) =>
      QueueWorker(Queue.manager)
          .runNextJob(Queue.connection(connection), options);

  /// The reservation ends, and another worker takes the job.
  Future<QueuedJob> takeOver() async {
    Clock.travel(const Duration(seconds: 91));
    return (await Queue.connection().pop('default'))!;
  }

  test('a JobProcessing listener slower than retry_after: no other worker '
      'takes the job', () async {
    // Renewed every three seconds, and gone after five at the earliest: a
    // machine that stalls for a second or so does not decide this.
    await boot(retryAfter: '6');
    await app.run(() async {
      onProcessing(() async {
        final watch = Stopwatch()..start();
        while (watch.elapsed < const Duration(milliseconds: 6500)) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          if (await Queue.connection().pop('default') != null) {
            _log.add('taken');
          }
        }
      });
      await Queue.push(const _Only());
      // The job may run for longer than the listener takes.
      await workOne(null, const WorkerOptions(timeout: Duration(seconds: 30)));
      expect(_log, ['ran 1', 'processed 1']);
      expect(await Queue.size('default'), 0);
    });
  });

  test('so does failBeforeRun', () async {
    await boot();
    await app.run(() async {
      await Queue.push(const _Only(), connection: 'counting');
      await workOne(
        'counting',
        WorkerOptions(
          failBeforeRun: (_) async {
            await Future<void>.delayed(const Duration(milliseconds: 300));
            _log.add('touched ${counting.touches > 0}');
            return null;
          },
        ),
      );
      expect(_log, ['touched true', 'ran 1', 'processed 1']);
    });
  });

  test('a listener that never returns does not keep the job for ever: not '
      'longer than it is waited for', () async {
    await boot();
    Queue.manager.processor.listenerPatience = const Duration(seconds: 1);
    await app.run(() async {
      final hangs = Completer<void>();
      onProcessing(() => hangs.future);
      await Queue.push(const _Only(), connection: 'counting');
      final work = workOne('counting');
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      final touches = counting.touches;
      expect(touches, greaterThan(0));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(counting.touches, touches);
      hangs.complete();
      await work;
    });
  });

  test('a worker that slept between the reservation and the start does not '
      'run a job that another one has by now', () async {
    await boot();
    await app.run(() async {
      late QueuedJob other;
      onProcessing(() async {
        other = (await Queue.connection().pop('default'))!;
      });
      await Queue.push(const _Only());
      await workOne(
        null,
        WorkerOptions(onReserved: (_) => Clock.travel(91.seconds)),
      );
      expect(other.attempts, 2);
      expect(_log, isEmpty);
    });
  });

  test('nor when only the clock of the queue tells', () async {
    await boot();
    await app.run(() async {
      var now = DateTime.now().toUtc();
      final queue = DatabaseQueue(DB.manager, clock: () => now);
      late QueuedJob other;
      await Queue.push(const _Only());
      await QueueWorker(Queue.manager).runNextJob(
        queue,
        WorkerOptions(
          onReserved: (_) {
            now = now.add(91.seconds);
            onProcessing(() async => other = (await queue.pop('default'))!);
          },
        ),
      );
      expect(other.attempts, 2);
      expect(_log, isEmpty);
    });
  });

  test('it runs one that nobody took, and has it for another '
      'retry_after', () async {
    await boot();
    await app.run(() async {
      await Queue.push(const _Only());
      _during = (_) async =>
          _log.add('${await Queue.connection().pop('default')}');
      await workOne(
        null,
        WorkerOptions(onReserved: (_) => Clock.travel(91.seconds)),
      );
      expect(_log, ['ran 1', 'null', 'processed 1']);
    });
  });

  for (final locks in ['memory', 'database']) {
    group('unique locks in $locks:', () {
      test('a job another worker took before its handler began is not run '
          'here', () async {
        await boot(locks: locks);
        await app.run(() async {
          late QueuedJob other;
          onProcessing(() async {
            if (_log.isEmpty) {
              _log.add('slow');
              other = await takeOver();
            }
          });
          await Queue.push(const _Only());
          expect(await workOne(), isTrue);
          expect(_log, ['slow']);
          expect(await Queue.push(const _Only()), isNull, reason: 'locked');

          await Queue.manager.processor.process(Queue.connection(), other);
          expect(_log, ['slow', 'ran 2', 'processed 2']);
          expect(await Queue.push(const _Only()), isNotNull);
        });
      });

      test('a job another worker took while it ran: its lock stays, and only '
          'the other worker announces it', () async {
        await boot(locks: locks);
        await app.run(() async {
          late QueuedJob other;
          _during = (ctx) async {
            if (ctx.attempt == 1) {
              other = await takeOver();
            }
          };
          await Queue.push(const _Only());
          expect(await workOne(), isTrue);
          expect(_log, ['ran 1']);
          expect(await Queue.size('default'), 1);
          expect(await Queue.push(const _Only()), isNull, reason: 'locked');

          await Queue.manager.processor.process(Queue.connection(), other);
          expect(_log, ['ran 1', 'ran 2', 'processed 2']);
          expect(await Queue.push(const _Only()), isNotNull);
        });
      });

      test('a job cleared while it ran is done: its lock is free', () async {
        await boot(locks: locks);
        await app.run(() async {
          _during = (_) => Queue.connection().clear('default');
          await Queue.push(const _Only());
          await workOne();
          expect(_log, ['ran 1', 'processed 1']);
          expect(await Queue.push(const _Only()), isNotNull);
        });
      });

      for (final (how, tries) in [('is tried again', 3), ('has failed', 1)]) {
        test('so it is when its handler threw and it $how', () async {
          await boot(locks: locks);
          await app.run(() async {
            _during = (_) async {
              await Queue.connection().clear('default');
              throw StateError('boom');
            };
            await Queue.push(const _Only());
            await workOne(null, WorkerOptions(tries: tries));
            expect(_log, ['ran 1']);
            expect(await Queue.manager.processor.failedJobs.all(), isEmpty);
            expect(await Queue.push(const _Only()), isNotNull);
          });
        });
      }

      test('a job released for another try keeps its lock', () async {
        await boot(locks: locks);
        await app.run(() async {
          _during = (_) async => throw StateError('boom');
          await Queue.push(const _Only());
          await workOne();
          expect(await Queue.push(const _Only()), isNull, reason: 'locked');
        });
      });

      test(
        'a job cleared before its handler began: its lock is free',
        () async {
          await boot(locks: locks);
          await app.run(() async {
            onProcessing(() async {
              await Queue.connection().clear('default');
              Clock.travel(const Duration(seconds: 91));
            });
            await Queue.push(const _Only());
            await workOne();
            expect(_log, isEmpty);
            expect(await Queue.push(const _Only()), isNotNull);
          });
        },
      );
    });
  }
}
