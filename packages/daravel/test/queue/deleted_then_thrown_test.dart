import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<String> _log = [];

final class _Charge extends Job {
  const _Charge(this.attempts);

  final int attempts;

  @override
  String get jobName => 'charge';

  @override
  int get tries => attempts;

  @override
  Map<String, Object?> toJson() => {'attempts': attempts};

  @override
  Future<void> handle(JobContext ctx) async {
    _log.add('ran');
    ctx.delete();
    throw StateError('cleaning up');
  }

  @override
  Future<void> failed(Object error, StackTrace stackTrace) async =>
      _log.add('failed()');
}

/// `ctx.delete()` is the last word about a job, also when the handler throws
/// after it: Laravel's worker neither releases a deleted job
/// (`Worker::handleJobException`) nor fails it (`Job::fail`).
void main() {
  late Application app;

  setUp(() async {
    _log.clear();
    app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'QUEUE_CONNECTION': 'database',
          'CACHE_STORE': 'memory',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': ':memory:',
        })
        .withJobs([
          JobDefinition('charge', (json) => _Charge(json['attempts']! as int)),
        ])
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(
      () async => const CreateJobsTable().up(await Schema.builder()),
    );
    app.container.make<EventDispatcher>()
      ..listen<JobExceptionOccurred>(
        (event) => _log.add('threw, again: ${event.willRetry}'),
      )
      ..listen<JobFailed>((_) => _log.add('told'));
  });

  for (final tries in [1, 3]) {
    test('a job with $tries tries that deleted itself and then threw is '
        'gone', () async {
      await app.run(() async {
        await Queue.push(_Charge(tries));
        await QueueWorker(Queue.manager)
            .run(const WorkerOptions(stopWhenEmpty: true))
            .timeout(const Duration(seconds: 10));
        expect(_log, ['ran', 'threw, again: false']);
        expect(await Queue.size('default'), 0);
        expect(await Queue.manager.processor.failedJobs.all(), isEmpty);
      });
    });
  }
}
