import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<String> _log = [];

final class _Fails extends Job {
  const _Fails(this.error);

  final String error;

  @override
  String get jobName => 'fails';

  @override
  Map<String, Object?> toJson() => {'error': error};

  @override
  Future<void> handle(JobContext ctx) async {
    _log.add('ran');
    throw StateError(error);
  }

  @override
  Future<void> failed(Object error, StackTrace stackTrace) async =>
      _log.add('failed');
}

/// The jobs and `failed_jobs` in two databases: no transaction holds both, so
/// a worker can die after the record and before the removal. The job comes
/// back once its reservation ends, and has to leave the queue then: refused
/// for the uuid that is there already, it came back for ever.
void main() {
  late Application app;

  setUp(() async {
    _log.clear();
    final dir = Directory.systemTemp.createTempSync('daravel_crash_record_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': '${dir.path}${Platform.pathSeparator}app.sqlite',
          'QUEUE_CONNECTION': 'jobs',
          'QUEUE_UNIQUE_LOCK_STORE': 'memory',
        })
        .withLogLevel(LogLevel.critical)
        .withDatabaseConnection(
          'jobs',
          (_) => ConnectionConfig(
            driver: 'sqlite',
            database: '${dir.path}${Platform.pathSeparator}jobs.sqlite',
          ),
        )
        .withQueueDriver(
          'jobs',
          (c) => DatabaseQueue(c.make<DatabaseManager>(), connection: 'jobs'),
        )
        .withJobs([
          JobDefinition('fails', (json) => _Fails(json['error']! as String)),
        ])
        .create();
    await app.boot();
    await app.run(() async {
      await const CreateJobsTable().up(await Schema.builder());
      await const CreateJobsTable().up(await Schema.builder('jobs'));
    });
    addTearDown(() async {
      Clock.restore();
      await app.shutdown();
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows may still hold the file.
      }
    });
  });

  Future<bool> workOne([String? connection]) =>
      QueueWorker(Queue.manager)
          .runNextJob(Queue.connection(connection), const WorkerOptions());

  /// What the worker that died left: its job reserved, and the record.
  Future<QueuedJob> recorded(String exception, {String? raw}) async {
    await Queue.push(const _Fails('first'));
    final job = (await Queue.connection().pop('default'))!;
    await Queue.manager.processor.failedJobs.log(
      connection: 'jobs',
      queue: job.queue,
      payload: raw ?? job.raw,
      exception: exception,
    );
    Clock.travel(const Duration(seconds: 91));
    return job;
  }

  Future<List<FailedJob>> failed() => Queue.manager.processor.failedJobs.all();

  test('the job leaves the queue when it comes back, its record says why it '
      'failed, and its failed() hook runs', () async {
    await app.run(() async {
      final job = await recorded('Bad state: first');
      expect(await workOne(), isTrue);
      expect(await Queue.connection().size('default'), 0);
      final record = (await failed()).single;
      expect(record.uuid, job.payload.uuid);
      expect(record.exception, 'Bad state: first');
      expect(_log, ['failed']);
    });
  });

  test('a payload that does not decode leaves it too', () async {
    await app.run(() async {
      const raw = '{"uuid":"u-1","job":"fails","data":7}';
      await recorded('corrupt', raw: raw);
      await DB.table('jobs', connection: 'jobs').update({'payload': raw});
      expect(await workOne(), isTrue);
      expect(await Queue.connection().size('default'), 0);
      expect((await failed()).single.exception, 'corrupt');
    });
  });

  for (final connection in ['jobs', 'database']) {
    test('$connection: a job retried by a process that died before it forgot '
        'the record, and that fails again: the record is of this failure, and '
        'the job is gone', () async {
      await app.run(() async {
        await Queue.push(const _Fails('now'), connection: connection);
        final row = await DB
            .table('jobs', connection: connection == 'jobs' ? 'jobs' : null)
            .first();
        await Queue.manager.processor.failedJobs.log(
          connection: connection,
          queue: 'default',
          payload: row!['payload']! as String,
          exception: 'before',
        );
        expect(await workOne(connection), isTrue);
        expect(await Queue.connection(connection).size('default'), 0);
        expect((await failed()).single.exception, startsWith('Bad state: now'));
        expect(_log, ['ran', 'failed']);
      });
    });
  }
}
