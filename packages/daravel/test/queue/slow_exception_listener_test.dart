import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<String> _log = [];
int? _maxExceptions;

/// Counts exceptions, slowly; its locks are never asked for.
final class _SlowCounter implements CacheStore {
  final MemoryStore inner = MemoryStore();

  @override
  StateScope get scope => inner.scope;
  @override
  Future<Object?> get(String key) => inner.get(key);
  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      inner.put(key, value, ttl: ttl);
  @override
  Future<int> increment(String key, [int by = 1]) async {
    await Future<void>.delayed(const Duration(milliseconds: 4500));
    return inner.increment(key, by);
  }

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

final class _Payment extends Job {
  const _Payment(this.rejected);

  final bool rejected;

  @override
  String get jobName => 'payment';

  @override
  int get tries => 3;

  @override
  int? get maxExceptions => _maxExceptions;

  @override
  List<Duration> get backoff => const [Duration(hours: 1)];

  @override
  Duration get timeout => const Duration(milliseconds: 500);

  @override
  Map<String, Object?> toJson() => {'rejected': rejected};

  @override
  Future<void> handle(JobContext ctx) async {
    _log.add('ran ${ctx.attempt}');
    if (rejected) {
      ctx.fail('Payment rejected');
    } else {
      throw StateError('gateway down');
    }
  }
}

/// A `JobExceptionOccurred` listener runs before the failure is recorded, or
/// the job released. The worker let go of the reservation before it: a
/// listener slower than `retry_after` gave a job that had failed to another
/// worker, which ran it again, and nothing was recorded by the first.
void main() {
  late Application app;

  setUp(() async {
    _log.clear();
    _maxExceptions = null;
    final dir = Directory.systemTemp.createTempSync('daravel_slow_listener_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': '${dir.path}${Platform.pathSeparator}app.sqlite',
          'QUEUE_CONNECTION': 'database',
          'QUEUE_RETRY_AFTER': '4',
          'QUEUE_UNIQUE_LOCK_STORE': 'slow',
          'QUEUE_SIGNAL_STORE': 'memory',
        })
        .withLogLevel(LogLevel.emergency)
        .withCacheStore('slow', (_) => _SlowCounter())
        .withJobs([
          JobDefinition(
            'payment',
            (json) => _Payment(json['rejected']! as bool),
          ),
        ])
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

  /// Runs one job beside another worker that looks for work while the
  /// listener is busy for longer than `retry_after`.
  Future<void> work({required bool rejected}) async {
    app.container.make<EventDispatcher>().listen<JobExceptionOccurred>((
      _,
    ) async {
      final watch = Stopwatch()..start();
      while (watch.elapsed < const Duration(milliseconds: 5500)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        // That worker is in another process, and this one stood still alone if it
        // did: the extension that is due by now goes before it asks.
        await pumpEventQueue();
        if (await Queue.connection().pop('default') != null) {
          _log.add('taken');
        }
      }
    });
    await Queue.push(_Payment(rejected));
    await QueueWorker(Queue.manager)
        .runNextJob(Queue.connection(), const WorkerOptions());
  }

  test('the time of the listener begins with it, not before the exceptions '
      'are counted', () async {
    await app.run(() async {
      _maxExceptions = 3;
      Queue.manager.processor.listenerPatience = const Duration(
        milliseconds: 5700,
      );
      await work(rejected: false);
      expect(_log, ['ran 1']);
      final row = (await DB.table('jobs').first())!;
      expect(row['attempts'], 1);
      expect(row['reserved_at'], isNull);
    });
  });

  test('nor when the count of the exceptions took longer than they '
      'may', () async {
    await app.run(() async {
      _maxExceptions = 3;
      // The count ends after `retry_after`, and nobody has asked for a job.
      Queue.manager.processor.listenerPatience = const Duration(seconds: 1);
      await work(rejected: false);
      expect(_log, ['ran 1']);
      expect((await DB.table('jobs').first())!['attempts'], 1);
    });
  });

  test('a job that failed is not taken by another worker', () async {
    await app.run(() async {
      await work(rejected: true);
      expect(_log, ['ran 1']);
      expect(await Queue.manager.processor.failedJobs.all(), hasLength(1));
      expect(await Queue.size('default'), 0);
    });
  });

  test('one that is tried again waits for its backoff', () async {
    await app.run(() async {
      await work(rejected: false);
      expect(_log, ['ran 1']);
      final row = (await DB.table('jobs').first())!;
      expect(row['attempts'], 1);
      expect(row['reserved_at'], isNull);
    });
  });
}
