import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<String> _log = [];

Future<int> _tell() async {
  await Future<void>.delayed(const Duration(milliseconds: 50));
  _log.add('failed()');
  return 1;
}

final class _Mail extends Job {
  const _Mail();

  @override
  String get jobName => 'mail';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async => throw StateError('boom');

  /// A `Future<int>` at run time, as of `=> DB.table('x').insert({...})`.
  @override
  Future<void> failed(Object error, StackTrace stackTrace) => _tell();
}

/// A `failed()` that gives back the future of an insert or an update was not
/// waited for, and logged as a hook that threw a type error.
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
        .withJobs([JobDefinition('mail', (_) => const _Mail())])
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(
      () async => const CreateJobsTable().up(await Schema.builder()),
    );
    app.container.make<EventDispatcher>().listen<JobFailed>(
      (_) => _log.add('told'),
    );
  });

  Future<void> work() => app.run(() async {
    await Queue.push(const _Mail());
    await QueueWorker(Queue.manager)
        .run(const WorkerOptions(stopWhenEmpty: true));
  });

  test('a failed() whose future holds a value is waited for', () async {
    await work();
    expect(_log, ['failed()', 'told']);
  });
}
