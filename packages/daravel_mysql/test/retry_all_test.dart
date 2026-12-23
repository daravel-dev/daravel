@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

final class Fine extends Job {
  const Fine();

  @override
  String get jobName => 'fine';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {}
}

/// The MySQL run of `daravel`'s `test/queue/retry_all_test.dart`:
/// `QueueManager.retryAllFailed` a page at a time on a MySQL
/// `failed_jobs`. `DARAVEL_RETRY_ALL_ROWS` sets how many (3 000 by
/// default). Runs only with `DARAVEL_TEST_MYSQL`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  final rows = int.tryParse(
    Platform.environment['DARAVEL_RETRY_ALL_ROWS'] ?? '',
  );

  group('MySQL', () {
    late Application app;
    late Directory base;

    setUp(() async {
      final uri = Uri.parse(url!);
      final user = uri.userInfo.split(':');
      // A base path of its own, as in the test of the core: the lock of
      // a run is a file below it.
      base = Directory.systemTemp.createTempSync('retry_all_mysql_');
      app = Application.configure(basePath: base.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_CONNECTION': 'mysql',
            'DB_HOST': uri.host,
            'DB_PORT': '${uri.port}',
            'DB_DATABASE': uri.path.replaceFirst('/', ''),
            'DB_USERNAME': user.first,
            'DB_PASSWORD': user.length > 1 ? user[1] : '',
            'QUEUE_CONNECTION': 'database',
            'CACHE_STORE': 'array',
          })
          .withLogLevel(LogLevel.critical)
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .withJobs([JobDefinition('fine', (_) => const Fine())])
          .create();
      await app.boot();
      await app.run(() async {
        final schema = await Schema.builder();
        for (final table in ['jobs', 'job_batches', 'failed_jobs']) {
          await schema.dropIfExists(table);
        }
        await const CreateJobsTable().up(schema);
      });
    });

    tearDown(() async {
      await app.run(() async {
        final schema = await Schema.builder();
        for (final table in ['jobs', 'job_batches', 'failed_jobs']) {
          await schema.dropIfExists(table);
        }
      });
      await app.shutdown();
      try {
        base.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows: a file that is still open stays.
      }
    });

    test(
      'two retries of each failed job at once: each is pushed once',
      () async {
        await app.run(() async {
          final failed = Queue.manager.processor.failedJobs;
          for (var i = 0; i < 20; i++) {
            final id = await failed.log(
              connection: 'database',
              queue: 'default',
              payload: JobPayload.forJob(const Fine()).encode(),
              exception: 'boom',
            );
            final retried = await [
              Queue.manager.retryFailed(id),
              Queue.manager.retryFailed(id),
            ].wait;
            expect(retried.nonNulls, hasLength(1));
          }
          expect(await Queue.size('default'), 20);
          expect(await failed.all(), isEmpty);
        });
      },
    );

    test('a job that fails while its uuid is in failed_jobs already leaves '
        'the queue', () async {
      await app.run(() async {
        await Queue.push(const Fine());
        final job = (await Queue.connection().pop('default'))!;
        final failed = Queue.manager.processor.failedJobs;
        await failed.log(
          connection: 'database',
          queue: 'default',
          payload: job.raw,
          exception: 'before',
        );
        await Queue.manager.processor.failReserved(
          Queue.connection(),
          job,
          StateError('now'),
        );
        expect(await Queue.size('default'), 0);
        final record = (await failed.all()).single;
        expect(record.exception, startsWith('Bad state: now'));
        expect(
          await (Queue.connection() as DatabaseQueue).reservationOf(job),
          ReservationState.gone,
        );
      });
    });

    test('pages, the bound, an unreadable row skipped', () async {
      final count = rows ?? 3000;
      await app.run(() async {
        final now = Clock.now().toUtc();
        for (var start = 0; start < count; start += 500) {
          await DB.table('failed_jobs').insert([
            for (var i = start; i < start + 500 && i < count; i++)
              {
                'uuid': 'u$i',
                'connection': 'database',
                'queue': 'default',
                'payload': i == count ~/ 2
                    ? '{"job":"fine","uuid":5}'
                    : JobPayload.forJob(const Fine(), uuid: 'u$i').encode(),
                'exception': 'StateError: boom',
                'failed_at': now,
              },
          ]);
        }
        final manager = App.make<QueueManager>();
        final rssBefore = ProcessInfo.currentRss;
        var maxRss = rssBefore;
        var after = 0;
        int? upTo;
        var retried = 0;
        var calls = 0;
        const budget = Duration(seconds: 10);
        final watch = Stopwatch()..start();
        while (true) {
          // As in the test of the core: of the rows done after the
          // budget has passed there is at most the one that was under
          // way (the clock for that starts at the first row done), and
          // the call takes no longer than its lock lasts.
          final call = Stopwatch()..start();
          Stopwatch? sinceFirstRow;
          var doneAfterBudget = 0;
          void rowDone() {
            final since = sinceFirstRow ??= Stopwatch()..start();
            if (since.elapsed >= budget) {
              doneAfterBudget++;
            }
          }

          final result = await manager.retryAllFailed(
            limit: 1000,
            budget: budget,
            after: after,
            upTo: upTo,
            onRetried: (_) => rowDone(),
            onSkipped: (_, _) => rowDone(),
          );
          calls++;
          expect(
            doneAfterBudget,
            lessThanOrEqualTo(1),
            reason: 'rows done after the budget had passed',
          );
          expect(
            call.elapsed,
            lessThan(budget * 3 + const Duration(seconds: 30)),
            reason: 'the lock of the run lasts no longer',
          );
          if (ProcessInfo.currentRss > maxRss) {
            maxRss = ProcessInfo.currentRss;
          }
          retried += result.retried.length;
          if (result.remaining == 0) {
            break;
          }
          after = result.after;
          upTo = result.upTo;
        }
        expect(retried, count - 1);
        expect(await Queue.size('default'), count - 1);
        expect(
          [for (final job in await manager.processor.failedJobs.all()) job.id],
          [count ~/ 2 + 1],
        );
        if (rows != null) {
          stdout.writeln(
            'RETRY_ALL MySQL: $count rows, $calls calls in ${watch.elapsed}, '
            'RSS +${(maxRss - rssBefore) >> 20} MiB at most',
          );
        }
      });
    }, timeout: const Timeout(Duration(minutes: 10)));
  }, skip: url == null || url.isEmpty ? 'needs DARAVEL_TEST_MYSQL' : false);
}
