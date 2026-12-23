import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

int _runs = 0;
Completer<void>? _running;

final class _Work extends Job {
  const _Work();

  @override
  String get jobName => 'work';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    _runs++;
    await _running?.future;
  }
}

/// Fails each time it runs.
final class _Fails extends Job {
  const _Fails();

  @override
  String get jobName => 'fails';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    _runs++;
    throw StateError('run $_runs');
  }
}

/// A failed job provider of an application, which has no transaction to
/// share: it only passes on, and refuses a second record of a job as a unique
/// `uuid` does.
final class _OwnProvider implements FailedJobProvider {
  final MemoryFailedJobProvider _inner = MemoryFailedJobProvider();

  @override
  Future<Object> log({
    required String connection,
    required String queue,
    required String payload,
    required String exception,
  }) async {
    final uuid = JobPayload.decode(payload).uuid;
    if ((await _inner.all()).any((failed) => failed.uuid == uuid)) {
      throw UniqueConstraintViolationException(
        'own',
        'a second record of $uuid',
        const [],
        StateError('duplicate uuid'),
      );
    }
    return _inner.log(
      connection: connection,
      queue: queue,
      payload: payload,
      exception: exception,
    );
  }

  @override
  Future<List<FailedJob>> all() => _inner.all();
  @override
  Future<FailedJob?> find(Object id) => _inner.find(id);
  @override
  Future<bool> forget(Object id) => _inner.forget(id);
  @override
  Future<int> flush() => _inner.flush();
  @override
  Future<int> prune(Duration olderThan) => _inner.prune(olderThan);
}

Future<Application> _boot(String path) async {
  String file(String name) => '$path${Platform.pathSeparator}$name';
  final app = Application.configure(basePath: path)
      .withEnv({
        'APP_ENV': 'testing',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': file('app.sqlite'),
        'QUEUE_CONNECTION': 'database',
        'QUEUE_UNIQUE_LOCK_STORE': 'memory',
        'QUEUE_SIGNAL_STORE': 'memory',
      })
      .withLogLevel(LogLevel.critical)
      .withDatabaseConnection(
        'other',
        (_) =>
            ConnectionConfig(driver: 'sqlite', database: file('other.sqlite')),
      )
      // The same file under a second name: it has one write lock.
      .withDatabaseConnection(
        'same',
        (_) => ConnectionConfig(driver: 'sqlite', database: file('app.sqlite')),
      )
      .withQueueDriver(
        'other',
        (c) => DatabaseQueue(c.make<DatabaseManager>(), connection: 'other'),
      )
      .withQueueDriver(
        'same',
        (c) => DatabaseQueue(c.make<DatabaseManager>(), connection: 'same'),
      )
      .withJobs([
        JobDefinition('work', (_) => const _Work()),
        JobDefinition('fails', (_) => const _Fails()),
      ])
      .create();
  await app.boot();
  return app;
}

/// Another process: retries [ids] from [start] on; how many it pushed.
Future<int> _retryAt(DateTime start, String path, List<Object> ids) async {
  final app = await _boot(path);
  await Future<void>.delayed(start.difference(DateTime.now()));
  var pushed = 0;
  await app.run(() async {
    for (final id in ids) {
      if (await Queue.manager.retryFailed(id) != null) {
        pushed++;
      }
    }
  });
  await app.shutdown();
  return pushed;
}

/// A failed job is one job: of two retries at once (two clicks, the dashboard
/// beside `queue:retry`) one pushes it. Pushed twice it ran twice, and on
/// Redis the second push started the count of its attempts again under the
/// worker that ran it.
void main() {
  late Directory dir;

  setUp(() {
    _runs = 0;
    _running = null;
    dir = Directory.systemTemp.createTempSync('daravel_two_retries_');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows may still hold the file.
      }
    });
  });

  Future<Application> boot() async {
    final app = await _boot(dir.path);
    addTearDown(app.shutdown);
    await app.run(() async {
      await const CreateJobsTable().up(await Schema.builder());
      await const CreateJobsTable().up(await Schema.builder('other'));
    });
    return app;
  }

  Future<Object> fail(
    String connection, [
    FailedJobProvider? provider,
    Job job = const _Work(),
  ]) => (provider ?? Queue.manager.processor.failedJobs).log(
    connection: connection,
    queue: 'default',
    payload: JobPayload.forJob(job).encode(),
    exception: 'boom',
  );

  /// The queues of an application that keeps failed jobs in [provider].
  QueueManager keeping(FailedJobProvider provider) =>
      QueueManager(
          config: Queue.manager.config,
          registry: Queue.manager.registry,
          events: Queue.manager.events,
          container: Queue.manager.container,
          processor: JobProcessor(
            registry: Queue.manager.registry,
            events: Queue.manager.events,
            failedJobs: provider,
            container: Queue.manager.container,
          ),
          lockStore: Queue.manager.lockStore,
        )
        ..extend('memory', MemoryQueue.new)
        ..extend('sync', SyncQueue.new);

  Future<List<FailedJob>> failed() => Queue.manager.processor.failedJobs.all();

  for (final connection in ['database', 'other', 'same', 'memory']) {
    test('$connection: two at once push the job once', () async {
      final app = await boot();
      await app.run(() async {
        final id = await fail(connection);
        final retried = await [
          Queue.manager.retryFailed(id),
          Queue.manager.retryFailed(id),
        ].wait;
        expect(retried.nonNulls, hasLength(1));
        expect(await Queue.connection(connection).size('default'), 1);
        expect(await failed(), isEmpty);
      });
    });
  }

  test('two processes at once push each job once', () async {
    final app = await boot();
    final ids = await app.run(
      () async => [for (var i = 0; i < 50; i++) await fail('database')],
    );
    final path = dir.path;
    final start = DateTime.now().add(const Duration(seconds: 1));
    final pushed = await [
      Isolate.run(() => _retryAt(start, path, ids)),
      Isolate.run(() => _retryAt(start, path, ids)),
    ].wait;
    expect(pushed.first + pushed.last, 50);
    await app.run(() async => expect(await Queue.size('default'), 50));
  });

  test(
    'a retry beside a retry of all: each job once, and counted once',
    () async {
      final app = await boot();
      await app.run(() async {
        final ids = [for (var i = 0; i < 5; i++) await fail('database')];
        final (one, all) = await (
          Queue.manager.retryFailed(ids.first),
          Queue.manager.retryAllFailed(),
        ).wait;
        expect((one == null ? 0 : 1) + all.retried.length, 5);
        expect(all.remaining, 0);
        expect(await Queue.size('default'), 5);
      });
    },
  );

  test('sync: a second retry while the job runs does not run it', () async {
    final app = await boot();
    await app.run(() async {
      final id = await fail('sync');
      _running = Completer<void>();
      final first = Queue.manager.retryFailed(id);
      await pumpEventQueue();
      final second = Queue.manager.retryFailed(id);
      await pumpEventQueue();
      _running!.complete();
      expect(await first, isNotNull);
      expect(await second, isNull);
      expect(_runs, 1);
      expect(await failed(), isEmpty);
    });
  });

  test('a provider of the application: two at once push it once', () async {
    final app = await boot();
    await app.run(() async {
      final provider = _OwnProvider();
      final own = keeping(provider);
      final id = await fail('memory', provider);
      final retried = await [own.retryFailed(id), own.retryFailed(id)].wait;
      expect(retried.nonNulls, hasLength(1));
      expect(await own.connection('memory').size('default'), 1);
    });
  });

  test('a provider of the application: a job that fails again as it is retried '
      'has a record, of the new failure', () async {
    final app = await boot();
    await app.run(() async {
      final provider = _OwnProvider();
      final own = keeping(provider);
      // `sync` runs it in the push, before the retry deletes the record.
      final id = await fail('sync', provider, const _Fails());
      await own.retryFailed(id);
      expect(_runs, 1);
      expect(
        (await provider.all()).single.exception,
        contains('Bad state: run 1'),
      );
    });
  });

  test(
    'a push that fails leaves the record, and the next retry works',
    () async {
      final app = await boot();
      await app.run(() async {
        final id = await fail('other');
        await DB.manager.statement(
          'ALTER TABLE jobs RENAME TO away',
          const [],
          'other',
        );
        await expectLater(Queue.manager.retryFailed(id), throwsA(anything));
        expect(await failed(), hasLength(1));
        await DB.manager.statement(
          'ALTER TABLE away RENAME TO jobs',
          const [],
          'other',
        );
        expect(await Queue.manager.retryFailed(id), isNotNull);
        expect(await Queue.connection('other').size('default'), 1);
      });
    },
  );
}
