import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<String> log = [];

final class Slow extends Job {
  const Slow({this.limit = const Duration(minutes: 1)});

  final Duration limit;

  @override
  String get jobName => 'slow';

  @override
  int get tries => 1;

  @override
  Duration get timeout => limit;

  @override
  Map<String, Object?> toJson() => {};

  @override
  Future<void> handle(JobContext ctx) async {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    log.add('done, cancelled: ${ctx.cancelled}');
  }

  @override
  Future<void> failed(Object error, StackTrace stackTrace) async =>
      log.add('failed: ${error.runtimeType}');
}

void main() {
  late Application app;

  setUp(() async {
    log.clear();
    app =
        Application.configure(
              basePath: Directory.systemTemp
                  .createTempSync('daravel_ntl_')
                  .path,
            )
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'QUEUE_CONNECTION': 'database',
            })
            .withLogLevel(LogLevel.critical)
            .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
            .withJobs([JobDefinition('slow', (_) => const Slow())])
            .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });
  tearDown(() => app.shutdown());

  Future<void> work(Job job, {Duration? timeout}) => app.run(() async {
    await Queue.dispatch(job);
    await QueueWorker(Queue.manager)
        .run(WorkerOptions(stopWhenEmpty: true, timeout: timeout));
  });

  // Laravel: `$options->maxTime && …`, `$options->maxJobs && …`, and
  // `config/horizon.php` ships 0 for both.
  test('a worker with maxJobs 0 and maxTime 0 works until it is stopped', () {
    return app.run(() async {
      for (var i = 0; i < 3; i++) {
        await Queue.dispatch(const Slow());
      }
      await QueueWorker(Queue.manager).run(
        const WorkerOptions(
          stopWhenEmpty: true,
          maxJobs: 0,
          maxTime: Duration.zero,
        ),
      );
      expect(log, hasLength(3));
    });
  });

  // Only 0 is false in PHP.
  for (final (name, options) in const [
    ('maxJobs', WorkerOptions(stopWhenEmpty: true, maxJobs: -1)),
    (
      'maxTime',
      WorkerOptions(stopWhenEmpty: true, maxTime: Duration(seconds: -1)),
    ),
  ]) {
    test('a worker with a $name below 0 ends after its first job', () {
      return app.run(() async {
        for (var i = 0; i < 3; i++) {
          await Queue.dispatch(const Slow());
        }
        await QueueWorker(Queue.manager).run(options);
        expect(log, hasLength(1));
      });
    });
  }

  // Laravel: `pcntl_alarm(max($this->timeoutForJob($job, $options), 0))`.
  for (final none in [Duration.zero, const Duration(seconds: -1)]) {
    test('queue:work --timeout=${none.inSeconds} is no time limit', () async {
      await work(const Slow(), timeout: none);
      expect(log, ['done, cancelled: false']);
    });

    test('nor is one of ${none.inSeconds} of the job itself', () async {
      await work(Slow(limit: none));
      expect(log, ['done, cancelled: false']);
    });
  }
}
