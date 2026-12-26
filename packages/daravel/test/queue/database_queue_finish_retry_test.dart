import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// SQLite whose `DELETE FROM "jobs"` fails [failDeletes] times with an error
/// it calls retryable (as SQLite busy or a deadlock is), or with a plain one.
final class _FlakySqlite implements DatabaseDriver, RetryableErrors {
  _FlakySqlite(this._inner);

  final SqliteDriver _inner;
  static int failDeletes = 0;
  static bool retryable = true;
  static int deleteAttempts = 0;
  static int records = 0;

  /// The next one runs, and its answer is lost.
  static bool loseDelete = false;

  @override
  bool isRetryableError(Object error) =>
      error is StateError && error.message == 'database is locked';

  @override
  SqlDialect get dialect => _inner.dialect;
  @override
  String get name => _inner.name;
  @override
  bool get isConnected => _inner.isConnected;
  @override
  Future<void> connect() => _inner.connect();
  @override
  Future<void> close() => _inner.close();
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.select(sql, bindings);
  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    _failDelete(sql);
    final count = await _inner.execute(sql, bindings);
    if (loseDelete && sql.startsWith('DELETE FROM "jobs"')) {
      loseDelete = false;
      throw StateError('connection lost');
    }
    return count;
  }

  static void _failDelete(String sql) {
    if (sql.startsWith('DELETE FROM "jobs"')) {
      deleteAttempts++;
      if (failDeletes > 0) {
        failDeletes--;
        throw retryable
            ? StateError('database is locked')
            : StateError('disk I/O error');
      }
    }
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(sql, bindings);
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _inner.transaction((tx) => body(_FlakyTransaction(tx)));
}

/// The same inside a transaction.
final class _FlakyTransaction implements QueryExecutor {
  _FlakyTransaction(this._inner);

  final QueryExecutor _inner;

  @override
  SqlDialect get dialect => _inner.dialect;
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) {
    // An insert that returns the key of its row.
    if (sql.startsWith('INSERT INTO "failed_jobs"')) {
      _FlakySqlite.records++;
    }
    return _inner.select(sql, bindings);
  }

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) {
    _FlakySqlite._failDelete(sql);
    return _inner.execute(sql, bindings);
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(sql, bindings);
}

/// Counts its runs.
final class Once extends Job {
  const Once();

  static int runs = 0;

  @override
  String get jobName => 'once';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async => runs++;
}

/// Fails on its only try.
final class Broken extends Job {
  const Broken();

  static int runs = 0;

  @override
  String get jobName => 'broken';

  @override
  int get tries => 1;

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    runs++;
    throw const FormatException('broken');
  }
}

/// Fails for good on the first of its tries.
final class GivesUp extends Job {
  const GivesUp();

  @override
  String get jobName => 'gives-up';

  @override
  int get tries => 5;

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async => ctx.fail(StateError('boom'));
}

/// Failed jobs in memory; [_then] runs once one is there, before its worker
/// goes on.
final class _Records implements FailedJobProvider {
  _Records(this._then);

  final FailedJobProvider _inner = MemoryFailedJobProvider();
  final Future<void> Function() _then;

  @override
  Future<Object> log({
    required String connection,
    required String queue,
    required String payload,
    required String exception,
  }) async {
    final id = await _inner.log(
      connection: connection,
      queue: queue,
      payload: payload,
      exception: exception,
    );
    await _then();
    return id;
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

/// A transient error on the delete after a job ran no longer leaves its row
/// reserved (so the job ran again once `retry_after` passed): the delete is
/// retried while the reservation is still this worker's.
void main() {
  late Directory dir;
  late Application app;

  setUp(() async {
    Once.runs = Broken.runs = 0;
    _FlakySqlite.failDeletes = 0;
    _FlakySqlite.retryable = true;
    _FlakySqlite.loseDelete = false;
    _FlakySqlite.deleteAttempts = _FlakySqlite.records = 0;
    dir = await Directory.systemTemp.createTemp('queue_finish_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': p.join(dir.path, 'db.sqlite'),
          'QUEUE_CONNECTION': 'database',
        })
        // The sqlite driver wrapped, under its own name (its dialect).
        .withDatabaseDriver(
          'sqlite',
          (name, connection) =>
              _FlakySqlite(SqliteDriver.fromConfig(name, connection)),
        )
        .withMigrations(const [CreateJobsTable()])
        .withJobs([
          JobDefinition('once', (_) => const Once()),
          JobDefinition('broken', (_) => const Broken()),
          JobDefinition('gives-up', (_) => const GivesUp()),
        ])
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });
  tearDown(() async {
    await app.shutdown();
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // Windows may still hold the file.
    }
  });

  Future<bool> runOne() => app.run(() async {
    final worker = QueueWorker(Queue.manager);
    return worker.runNextJob(Queue.connection(), const WorkerOptions());
  });

  test('a busy delete after the job ran is retried: the job ran once and '
      'its row is gone', () async {
    await app.run(() => Queue.push(const Once()));
    _FlakySqlite.failDeletes = 2;
    expect(await runOne(), isTrue);
    expect(Once.runs, 1);
    expect(_FlakySqlite.deleteAttempts, 3, reason: 'two failures, then done');
    expect(await app.run(() => Queue.connection().size('default')), 0);
    expect(await runOne(), isFalse, reason: 'nothing left to run again');
    expect(Once.runs, 1);
  });

  test('an error a retry cannot clear is not retried: the row stays, so the '
      'job runs again after retry_after (at-least-once)', () async {
    await app.run(() => Queue.push(const Once()));
    _FlakySqlite.failDeletes = 1;
    _FlakySqlite.retryable = false;
    await runOne().then<bool>((ran) => ran, onError: (Object _) => true);
    expect(Once.runs, 1);
    expect(_FlakySqlite.deleteAttempts, 1, reason: 'not retried');
    expect(await app.run(() => Queue.connection().size('default')), 1);
  });

  Future<List<FailedJob>> failed() =>
      app.run(() => Queue.manager.processor.failedJobs.all());

  test('a job that failed is recorded and removed in one transaction, which '
      'is run again as a whole: recorded once, nothing left', () async {
    await app.run(() => Queue.push(const Broken()));
    _FlakySqlite.failDeletes = 2;
    expect(await runOne(), isTrue);
    expect(_FlakySqlite.deleteAttempts, 3);
    expect(_FlakySqlite.records, 3, reason: 'not the removal alone');
    expect(await failed(), hasLength(1));
    expect(await app.run(() => Queue.connection().size('default')), 0);
    expect(Broken.runs, 1);
  });

  group('failed jobs in a store of their own, and a removal without an '
      'answer:', () {
    /// Fails a job, which another worker takes after its record when it is
    /// [taken]: how often that was told, how many records there are and how
    /// many jobs in the queue.
    Future<(int, int, int)> fail({bool taken = false}) => app.run(() async {
      _FlakySqlite.retryable = false;
      var told = 0;
      final store = _Records(() async {
        if (taken) {
          await DB.table('jobs').update({'attempts': 2});
        }
      });
      final processor = JobProcessor(
        registry: app.container.make<JobRegistry>(),
        events: EventDispatcher()..listen<JobFailed>((_) => told++),
        failedJobs: store,
        container: app.container,
      );
      await Queue.push(const GivesUp());
      final queue = Queue.connection();
      await processor.process(queue, (await queue.pop('default'))!);
      return (told, (await store.all()).length, await queue.size('default'));
    });

    test('it never ran: the job is removed all the same', () async {
      _FlakySqlite.failDeletes = 1;
      expect(await fail(), (1, 1, 0));
    });

    test('it ran: the job has failed, once', () async {
      _FlakySqlite.loseDelete = true;
      expect(await fail(), (1, 1, 0));
    });

    test('it was refused, as another worker has the job: that one tells', () {
      _FlakySqlite.loseDelete = true;
      expect(fail(taken: true), completion((0, 0, 1)));
    });
  });

  test(
    'a job of an unknown name has its record before the worker goes on',
    () async {
      await app.run(() async {
        final store = _Records(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        final processor = JobProcessor(
          registry: JobRegistry(const []),
          events: EventDispatcher(),
          failedJobs: store,
          container: app.container,
        );
        await Queue.push(const Once());
        final queue = Queue.connection();
        final outcome = await processor.process(
          queue,
          (await queue.pop('default'))!,
        );
        expect(outcome, JobOutcome.failed);
        expect(await store.all(), hasLength(1));
        expect(await queue.size('default'), 0);
      });
    },
  );

  test('an error that stays ends the tries of that transaction soon: the job '
      'keeps its row and has no record without it', () async {
    await app.run(() => Queue.push(const Broken()));
    _FlakySqlite.failDeletes = 1000;
    final watch = Stopwatch()..start();
    expect(await runOne(), isFalse);
    // Not half of retry_after (45 s by default), with a connection held.
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    expect(_FlakySqlite.deleteAttempts, 3);
    expect(await failed(), isEmpty);
    expect(await app.run(() => Queue.connection().size('default')), 1);
  });
}
