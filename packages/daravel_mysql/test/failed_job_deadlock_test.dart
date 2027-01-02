@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`;
/// skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

/// Fails on its only try, after [_meanwhile].
final class _Fails extends Job {
  const _Fails();

  static Future<void> Function() meanwhile = () async {};

  @override
  String get jobName => 'fails';

  @override
  int get tries => 1;

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    await meanwhile();
    throw const FormatException('broken');
  }
}

/// The record in `failed_jobs` and the removal from `jobs` are one
/// transaction. A deadlock (1213) on the removal ends all of it, and the
/// client answers every later statement of it with the same error: trying
/// the removal again there held the worker, and its connection, for half of
/// `retry_after`.
void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;

  test('a deadlock while a failed job is removed: recorded once, removed, and '
      'the worker goes on', () async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'mysql',
          'DB_URL': _url!,
          'QUEUE_CONNECTION': 'database',
          'LOG_CHANNEL': 'null',
        })
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withJobs([JobDefinition('fails', (_) => const _Fails())])
        .create();
    await app.boot();
    // Another session, with connections of its own.
    final other = DatabaseManager(
      app.config.section<DatabaseConfig>(),
      drivers: {'mysql': MySqlDriver.fromConfig},
    );
    Future<SchemaBuilder> dropped() async {
      final schema = await Schema.builder();
      for (final table in ['failed_jobs', 'job_batches', 'jobs']) {
        await schema.dropIfExists(table);
      }
      return schema;
    }

    addTearDown(() async {
      await app.run(() async {
        await dropped();
        await DB.statement('DROP TABLE IF EXISTS heavier');
      });
      await other.closeAll();
      await app.shutdown();
      Container.setRoot(null);
    });

    await app.run(() async {
      await const CreateJobsTable().up(await dropped());
      await DB.statement('DROP TABLE IF EXISTS heavier');
      await DB.statement('CREATE TABLE heavier (id INT PRIMARY KEY)');

      // It holds the job's row, then wants the new row of failed_jobs, while
      // the worker holds that one and wants the job's. The server ends the
      // one that has written less: the worker.
      final holding = Completer<void>();
      final recorded = Completer<void>();
      late Future<void> theirs;
      _Fails.meanwhile = () {
        theirs = Zone.root.run(
          () => other.transaction(() async {
            await other.table('heavier').insert([
              for (var id = 0; id < 50; id++) {'id': id},
            ]);
            await other.table('jobs').lockForUpdate().get();
            holding.complete();
            await recorded.future;
            await other.table('failed_jobs').lockForUpdate().get();
          }),
        );
        return holding.future;
      };
      final errors = <Object>[];
      DB.manager.listen((query) {
        if (query.sql.startsWith('INSERT INTO `failed_jobs`') &&
            !recorded.isCompleted) {
          recorded.complete();
        }
      });
      DB.manager.listenTransactions((event) {
        if (event case DbTransactionRolledBack(:final error)) {
          errors.add(error);
        }
      });

      await Queue.push(const _Fails());
      final watch = Stopwatch()..start();
      final ran = await QueueWorker(Queue.manager)
          .runNextJob(Queue.connection(), const WorkerOptions());
      await theirs;

      expect(ran, isTrue);
      expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
      expect('$errors', contains('[1213]'), reason: 'there was a deadlock');
      expect(await DB.table('jobs').count(), 0);
      final failed = await Queue.manager.processor.failedJobs.all();
      expect(failed.single.exception, contains('broken'));
    });
  }, skip: skip);
}
