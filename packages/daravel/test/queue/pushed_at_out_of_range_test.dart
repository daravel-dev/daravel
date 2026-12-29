import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<String> _log = [];

final class _Report extends Job {
  const _Report();

  @override
  String get jobName => 'report';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async => _log.add('ran');
}

/// A `pushedAt` beyond what a `DateTime` holds (microseconds where seconds
/// belong) threw before the job was looked at: it never ran, never failed, and
/// came back every `retry_after`. It is only shown, so it counts as missing.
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
        .withJobs([JobDefinition('report', (_) => const _Report())])
        .create();
    await app.boot();
    await app.run(
      () async => const CreateJobsTable().up(await Schema.builder()),
    );
    addTearDown(app.shutdown);
  });

  for (final pushedAt in [8640000000001, 1767000000000000, -1 << 62, 1e300]) {
    test('$pushedAt', () async {
      await app.run(() async {
        DateTime? announced = DateTime(2000);
        app.container.make<EventDispatcher>().listen<JobProcessing>(
          (event) => announced = event.pushedAt,
        );
        await Queue.push(const _Report());
        final row = (await DB.table('jobs').first())!;
        await DB.table('jobs').update({
          'payload': jsonEncode({
            ...jsonDecode(row['payload']! as String) as Map<String, Object?>,
            'pushedAt': pushedAt,
          }),
        });
        final driver = Queue.connection();
        final shown = await (driver as BrowsableQueueDriver).pending('default');
        expect(shown.single.pushedAt, isNull);
        await QueueWorker(Queue.manager)
            .runNextJob(driver, const WorkerOptions());
        expect(_log, ['ran']);
        expect(announced, isNull);
        expect(await Queue.size('default'), 0);
      });
    });
  }
}
