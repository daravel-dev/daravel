import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

String? _seen;

final class _Fails extends Job {
  const _Fails();

  @override
  String get jobName => 'fails';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    _seen = ctx.connection;
    throw StateError('boom');
  }
}

/// Two connections of the application use one kind of driver, whose own name
/// is that of the kind (`database`): what a job tells of its connection, and
/// where its retry goes, is the name the application gave it.
void main() {
  late Application app;
  late List<String> events;

  setUp(() async {
    _seen = null;
    events = [];
    final dir = Directory.systemTemp.createTempSync('daravel_queue_name_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': '${dir.path}${Platform.pathSeparator}app.sqlite',
          'QUEUE_CONNECTION': 'database',
          'QUEUE_UNIQUE_LOCK_STORE': 'memory',
        })
        .withLogLevel(LogLevel.critical)
        .withDatabaseConnection(
          'tenant_b',
          (_) => ConnectionConfig(
            driver: 'sqlite',
            database: '${dir.path}${Platform.pathSeparator}b.sqlite',
          ),
        )
        .withQueueDriver(
          'tenant_b',
          (c) =>
              DatabaseQueue(c.make<DatabaseManager>(), connection: 'tenant_b'),
        )
        .withQueueDriver('inline', (_) => SyncQueue())
        .withJobs([JobDefinition('fails', (_) => const _Fails())])
        .create();
    await app.boot();
    await app.run(() async {
      await const CreateJobsTable().up(await Schema.builder());
      await const CreateJobsTable().up(await Schema.builder('tenant_b'));
    });
    app.container.make<EventDispatcher>()
      ..listen<JobProcessing>((e) => events.add('processing ${e.connection}'))
      ..listen<JobExceptionOccurred>(
        (e) => events.add('exception ${e.connection}'),
      )
      ..listen<JobFailed>((e) => events.add('failed ${e.connection}'));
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

  Future<int> work() => QueueWorker(Queue.manager)
      .run(const WorkerOptions(connection: 'tenant_b', stopWhenEmpty: true));

  test('a failed job is retried on the connection it came from', () async {
    await app.run(() async {
      await Queue.push(const _Fails(), connection: 'tenant_b');
      await work();
      expect(_seen, 'tenant_b');
      expect(events, [
        'processing tenant_b',
        'exception tenant_b',
        'failed tenant_b',
      ]);
      final record = (await failed()).single;
      expect(record.connection, 'tenant_b');

      expect(await Queue.manager.retryFailed(record.id), isNotNull);
      expect(await Queue.connection('tenant_b').size('default'), 1);
      expect(await Queue.connection('database').size('default'), 0);
    });
  });

  test('so is one whose payload does not decode', () async {
    await app.run(() async {
      await Queue.push(const _Fails(), connection: 'tenant_b');
      await DB.table('jobs', connection: 'tenant_b').update({
        'payload': '{"uuid":"u-1","job":"fails","data":7}',
      });
      await work();
      expect((await failed()).single.connection, 'tenant_b');
    });
  });

  test('and one that ran at its dispatch', () async {
    await app.run(() async {
      await Queue.push(const _Fails(), connection: 'inline');
      expect(_seen, 'inline');
      expect((await failed()).single.connection, 'inline');
    });
  });
}
