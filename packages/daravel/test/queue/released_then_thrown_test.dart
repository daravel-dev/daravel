import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Asks to run again after [delay], then throws or hangs.
final class _Poll extends Job {
  const _Poll({
    this.attempts = 3,
    this.hangs = false,
    this.delay = const Duration(minutes: 10),
  });

  final int attempts;
  final bool hangs;
  final Duration delay;

  @override
  String get jobName => 'poll';

  @override
  int get tries => attempts;

  @override
  List<Duration> get backoff => const [Duration(seconds: 5)];

  @override
  Duration get timeout =>
      hangs ? const Duration(milliseconds: 50) : super.timeout;

  @override
  Map<String, Object?> toJson() => {
    'attempts': attempts,
    'hangs': hangs,
    'delay': delay.inSeconds,
  };

  @override
  Future<void> handle(JobContext ctx) async {
    ctx.release(delay);
    if (hangs) {
      await ctx.cancellation.whenCancelled;
    }
    throw StateError('after the release');
  }
}

/// Says when the job runs again before it is known whether it can run now.
final class _Again implements JobMiddleware {
  const _Again(this.delay);

  final Duration delay;

  @override
  Future<void> handle(JobContext ctx, Job job, JobNext next) {
    ctx.release(delay);
    return next();
  }
}

/// May not overlap, with its locks in a store that is out of reach.
final class _Alone extends Job {
  const _Alone(this.delay);

  final Duration delay;

  @override
  String get jobName => 'alone';

  @override
  int get tries => 3;

  @override
  List<JobMiddleware> get middleware => [
    _Again(delay),
    const WithoutOverlapping('alone', store: 'gone'),
  ];

  @override
  Map<String, Object?> toJson() => {'delay': delay.inSeconds};

  @override
  Future<void> handle(JobContext ctx) async => fail('it has no lock');
}

final class _Gone implements CacheStore {
  @override
  StateScope get scope => StateScope.cluster;
  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async =>
      throw const SocketException('Connection refused');
  @override
  Future<bool> releaseLock(String name, String owner) async =>
      throw const SocketException('Connection refused');
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// `ctx.release(delay)` says when a job runs again, also when it throws after
/// it: Laravel's `Worker::handleJobException` releases with the backoff only
/// a job that is not released already.
void main() {
  late Application app;
  final exceptions = <bool>[];

  setUp(() async {
    exceptions.clear();
    Clock.fake(DateTime.utc(2026, 12, 31, 8));
    addTearDown(Clock.restore);
    app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'QUEUE_CONNECTION': 'memory',
          'CACHE_STORE': 'memory',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': ':memory:',
        })
        .withMigrations(const [CreateJobsTable()])
        .withCacheStore('gone', (_) => _Gone())
        .withJobs([
          JobDefinition(
            'poll',
            (json) => _Poll(
              attempts: json['attempts']! as int,
              hangs: json['hangs']! as bool,
              delay: Duration(seconds: json['delay']! as int),
            ),
          ),
          JobDefinition(
            'alone',
            (json) => _Alone(Duration(seconds: json['delay']! as int)),
          ),
        ])
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() => App.make<Migrator>().run());
    app.container.make<EventDispatcher>().listen<JobExceptionOccurred>(
      (event) => exceptions.add(event.willRetry),
    );
  });

  /// How long after its first try [job] is due again; null when it is gone.
  Future<Duration?> wait(Job job) => app.run(() async {
    await Queue.push(job);
    await QueueWorker(Queue.manager)
        .run(const WorkerOptions(stopWhenEmpty: true))
        .timeout(const Duration(seconds: 10));
    final queue = Queue.connection() as MemoryQueue;
    final waiting = await queue.delayed('default');
    return waiting.isEmpty
        ? null
        : waiting.single.availableAt.difference(Clock.now());
  });

  test('a job that throws after release(delay) waits for that delay', () async {
    expect(await wait(const _Poll()), const Duration(minutes: 10));
    expect(exceptions, [true], reason: 'it counts as an exception');
  });

  test('so does one that runs out of time after it', () async {
    expect(await wait(const _Poll(hangs: true)), const Duration(minutes: 10));
  });

  test(
    'one whose handler still runs waits until its process has ended, when it '
    'asked for less',
    () async {
      // The scheduler's process, which goes on for two minutes at most.
      app.container.make<QueueManager>().processor.onHandlerLeft = () =>
          const Duration(minutes: 2);
      for (final (asked, waits) in const [
        (Duration(seconds: 5), Duration(minutes: 2)),
        (Duration(minutes: 10), Duration(minutes: 10)),
      ]) {
        expect(await wait(_Poll(hangs: true, delay: asked)), waits);
        await app.run(() => Queue.connection().clear('default'));
      }
    },
  );

  test('one that its middleware released before the lock store failed waits '
      'for that delay, and for the store', () async {
    for (final (asked, waits) in const [
      (Duration.zero, Duration(seconds: 5)),
      (Duration(minutes: 10), Duration(minutes: 10)),
    ]) {
      expect(await wait(_Alone(asked)), waits);
      await app.run(() => Queue.connection().clear('default'));
    }
  });

  test('on its last try it fails, as in Laravel', () async {
    expect(await wait(const _Poll(attempts: 1)), isNull);
    expect(exceptions, [false]);
    expect(await Queue.manager.processor.failedJobs.all(), hasLength(1));
  });
}
