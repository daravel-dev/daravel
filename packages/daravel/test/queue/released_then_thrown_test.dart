import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Asks to run again in ten minutes, then throws or hangs.
final class _Poll extends Job {
  const _Poll({this.attempts = 3, this.hangs = false});

  final int attempts;
  final bool hangs;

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
  Map<String, Object?> toJson() => {'attempts': attempts, 'hangs': hangs};

  @override
  Future<void> handle(JobContext ctx) async {
    ctx.release(const Duration(minutes: 10));
    if (hangs) {
      await ctx.cancellation.whenCancelled;
    }
    throw StateError('after the release');
  }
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
        .withJobs([
          JobDefinition(
            'poll',
            (json) => _Poll(
              attempts: json['attempts']! as int,
              hangs: json['hangs']! as bool,
            ),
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
  Future<Duration?> wait(_Poll job) => app.run(() async {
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

  test('on its last try it fails, as in Laravel', () async {
    expect(await wait(const _Poll(attempts: 1)), isNull);
    expect(exceptions, [false]);
    expect(await Queue.manager.processor.failedJobs.all(), hasLength(1));
  });
}
