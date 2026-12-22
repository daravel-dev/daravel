import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../database/support/test_databases.dart';

/// Always fails: retried on the `sync` queue, it fails again at once and
/// gets a new `failed_jobs` row.
final class Doomed extends Job {
  const Doomed();

  static int runs = 0;

  @override
  String get jobName => 'doomed';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    runs++;
    throw StateError('doomed');
  }
}

final class Fine extends Job {
  const Fine();

  @override
  String get jobName => 'fine';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {}
}

/// `QueueManager.retryAllFailed` (`queue:retry all`, Horizon's retry-all):
/// a page at a time, bounded by the last failed job there was when it
/// began, one run at a time.
void main() {
  test('sync: a job failing again at once is retried once per run; the '
      'call ends', () async {
    Doomed.runs = 0;
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'sync',
        })
        .withLogLevel(LogLevel.critical)
        .withJobs([JobDefinition('doomed', (_) => const Doomed())])
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      final manager = App.make<QueueManager>();
      final failed = manager.processor.failedJobs;
      for (var i = 0; i < 5; i++) {
        await failed.log(
          connection: 'sync',
          queue: 'default',
          payload: JobPayload.forJob(const Doomed(), uuid: 'd$i').encode(),
          exception: 'StateError: doomed',
        );
      }
      final result = await manager
          .retryAllFailed()
          .then<RetryAllResult?>((r) => r, onError: (Object e) => null)
          .timeout(const Duration(seconds: 20));
      expect(Doomed.runs, 5, reason: 'each of the 5 rows once');
      expect(result?.remaining, 0);
      expect(result?.upTo, 5);
      // The 5 rows retried are gone; each failed again: 5 new rows.
      expect([
        for (final job in await failed.all()) job.id,
      ], unorderedEquals([6, 7, 8, 9, 10]));
    });
  });

  group('a store that is slow when the budget passes (#582)', () {
    // The budget is looked at before each page and each row. Once it has
    // passed, the call ends the operation under way, forgets the row whose
    // push that was (or it would run again), and counts the rows left: the
    // read or the row under way and one count past the budget, however
    // slow the store. Here the budget passes during the operation [slow]
    // names, which alone takes longer than the whole budget. The ones
    // before it are in memory and take microseconds: a whole second leaves
    // a stalled runner room.
    const budget = Duration(seconds: 1);
    List<String> rows(int from, int to) => [
      for (var id = from; id <= to; id++) ...['push $id', 'forget $id'],
    ];
    final firstPages = ['page after 0', ...rows(1, 2), 'page after 2'];
    for (final (slow, before, done) in [
      ('lastId', <String>[], 0),
      // The last row of a page: no next page is read.
      ('forget 2', ['page after 0', ...rows(1, 1), 'push 2'], 2),
      ('page after 2', ['page after 0', ...rows(1, 2)], 2),
      ('push 3', firstPages, 3),
      ('forget 3', [...firstPages, 'push 3'], 3),
    ]) {
      test('during $slow', () async {
        final ops = <String>[];
        final (manager, failed, queue) = _slowManager(ops, slow, budget);
        for (var i = 0; i < 10; i++) {
          await failed.log(
            connection: 'slow',
            queue: 'default',
            payload: JobPayload.forJob(const Fine(), uuid: 'u$i').encode(),
            exception: 'StateError: boom',
          );
        }
        final result = await manager.retryAllFailed(
          budget: budget,
          pageSize: 2,
        );
        expect(ops, [
          if (slow != 'lastId') 'lastId',
          ...before,
          slow,
          if (slow == 'push 3') 'forget 3',
          'count',
        ], reason: 'the operations of the call, in order');
        expect(result.retried, hasLength(done));
        expect(queue.pushed, done);
        expect(result.after, done);
        expect(result.remaining, 10 - done);
        expect(result.upTo, 10);
      });
    }
  });

  final rows = int.tryParse(
    Platform.environment['DARAVEL_RETRY_ALL_ROWS'] ?? '',
  );
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  // The MySQL run is in daravel_mysql (test/retry_all_test.dart).
  final runs = <String, Map<String, String> Function(Directory base)>{
    'SQLite': (base) => {
      'DB_CONNECTION': 'sqlite',
      'DB_DATABASE': p.join(base.path, 'db.sqlite'),
    },
    if (pg != null && pg.isNotEmpty)
      'PostgreSQL': (_) => {'DB_CONNECTION': 'pgsql', 'DB_URL': pg},
  };
  for (final MapEntry(key: name, value: env) in runs.entries) {
    group(name, () {
      late Application app;
      late Directory base;
      // The job tables, held from setUp to the end of tearDown: other test
      // files recreate them on the shared PostgreSQL database (#808).
      Future<void> Function() release = () async {};

      setUp(() async {
        // A base path of its own: with the database queue the lock of a
        // run is a file below it, and under the system's temporary
        // directory every process of the machine that runs this file
        // would take the same one.
        base = Directory.systemTemp.createTempSync('retry_all_');
        app = Application.configure(basePath: base.path)
            .withEnv({
              'APP_ENV': 'testing',
              'QUEUE_CONNECTION': 'database',
              'CACHE_STORE': 'array',
              ...env(base),
            })
            .withLogLevel(LogLevel.critical)
            .withMigrations(const [CreateJobsTable()])
            .withJobs([JobDefinition('fine', (_) => const Fine())])
            .create();
        await app.boot();
        await app.run(() async {
          release = await holdTables(DB.manager, const [
            'jobs',
            'job_batches',
            'failed_jobs',
          ]);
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
        await release();
        release = () async {};
        await app.shutdown();
        try {
          base.deleteSync(recursive: true);
        } on FileSystemException {
          // Windows: a file that is still open stays.
        }
      });

      /// [count] failed jobs, the one at [corrupt] unreadable; inserted in
      /// chunks, directly (as many workers would have logged them).
      Future<void> seed(int count, {int? corrupt}) => app.run(() async {
        final now = Clock.now().toUtc();
        for (var start = 0; start < count; start += 500) {
          await DB.table('failed_jobs').insert([
            for (var i = start; i < start + 500 && i < count; i++)
              {
                'uuid': 'u$i',
                'connection': 'database',
                'queue': 'default',
                'payload': i == corrupt
                    ? '{"job":"fine","uuid":5}'
                    : JobPayload.forJob(const Fine(), uuid: 'u$i').encode(),
                'exception': 'StateError: boom',
                'failed_at': now,
              },
          ]);
        }
      });

      test('pages: limit, budget and remaining; an unreadable row is '
          'skipped and reported; nothing is pushed after the answer', () async {
        final count = rows ?? 3000;
        await seed(count, corrupt: count ~/ 2);
        await app.run(() async {
          final manager = App.make<QueueManager>();
          final rssBefore = ProcessInfo.currentRss;
          var maxRss = rssBefore;
          var after = 0;
          int? upTo;
          var retried = 0;
          var skipped = 0;
          var calls = 0;
          const budget = Duration(seconds: 10);
          final watch = Stopwatch()..start();
          while (true) {
            // The budget is looked at before each row, so of the rows
            // done after it has passed there is at most the one that was
            // under way. The clock for that starts at the first row done,
            // after the one the budget is held against.
            //
            // The budget does not bound the call: taking and releasing
            // the lock, the row under way and the count of the rows left
            // are outside it. The call is held to what the code itself
            // derives from the budget, the time its lock lasts.
            final call = Stopwatch()..start();
            Stopwatch? sinceFirstRow;
            var doneAfterBudget = 0;
            Duration? firstRowAt;
            var lastRowAt = Duration.zero;
            var longestRow = Duration.zero;
            void rowDone() {
              final at = call.elapsed;
              if (firstRowAt == null) {
                firstRowAt = at;
              } else if (at - lastRowAt > longestRow) {
                longestRow = at - lastRowAt;
              }
              lastRowAt = at;
              final since = sinceFirstRow ??= Stopwatch()..start();
              if (since.elapsed >= budget) {
                doneAfterBudget++;
              }
            }

            // The slowest statement of the call, for the line below.
            QueryExecuted? slowest;
            final stopListening = App.make<DatabaseManager>().listen((query) {
              if (slowest == null || query.time > slowest!.time) {
                slowest = query;
              }
            });
            final RetryAllResult result;
            try {
              result = await manager.retryAllFailed(
                limit: 1000,
                budget: budget,
                after: after,
                upTo: upTo,
                onRetried: (_) => rowDone(),
                onSkipped: (_, _) => rowDone(),
              );
            } finally {
              stopListening();
            }
            final took = call.elapsed;
            calls++;
            expect(
              doneAfterBudget,
              lessThanOrEqualTo(1),
              reason: 'rows done after the budget had passed',
            );
            expect(
              took,
              lessThan(budget * 3 + const Duration(seconds: 30)),
              reason: 'the lock of the run lasts no longer',
            );
            if (took > budget + const Duration(seconds: 2)) {
              // Seen on windows-latest (#582): calls of 244 to 693 rows
              // that took 12.1 to 14.9 s, each with a gap of 5.8 to 9.4 s
              // between two rows done, and 2 to 6 ms after the last one.
              // That last row was begun before the budget had passed (its
              // check let it through) and was done seconds after it, so
              // the time past the budget went to that row's own work
              // (reading its payload, its INSERT into jobs and its DELETE
              // from failed_jobs), not to the count or the lock after it.
              // The line names the slowest statement of the call as well.
              final query = slowest;
              stdout.writeln(
                'RETRY_ALL $name: a call of '
                '${result.retried.length + result.skippedCount} rows took '
                '$took with a budget of $budget: $firstRowAt until its '
                'first row was done, $longestRow at most between two rows '
                'done, ${took - lastRowAt} after its last one; its slowest '
                'statement took ${query?.time}: '
                '${query?.sql.substring(0, min(query.sql.length, 60))}',
              );
            }
            final rss = ProcessInfo.currentRss;
            if (rss > maxRss) {
              maxRss = rss;
            }
            retried += result.retried.length;
            skipped += result.skippedCount;
            // Nothing goes on after the answer.
            final queued = await Queue.size('default');
            await Future<void>.delayed(const Duration(milliseconds: 200));
            expect(await Queue.size('default'), queued);
            if (result.remaining == 0) {
              break;
            }
            expect(
              result.remaining,
              count - (result.after),
              reason: 'the rows after the cursor',
            );
            after = result.after;
            upTo = result.upTo;
          }
          expect(retried, count - 1);
          expect(skipped, 1);
          expect(await Queue.size('default'), count - 1);
          expect(
            [
              for (final job in await manager.processor.failedJobs.all())
                job.id,
            ],
            [count ~/ 2 + 1],
          );
          printOnFailure(
            '$name: $count rows, $calls calls in ${watch.elapsed}, RSS '
            '+${(maxRss - rssBefore) >> 20} MiB at most',
          );
          if (rows != null) {
            stdout.writeln(
              'RETRY_ALL $name: $count rows, $calls calls in '
              '${watch.elapsed}, RSS +${(maxRss - rssBefore) >> 20} MiB '
              'at most',
            );
          }
        });
      }, timeout: const Timeout(Duration(minutes: 10)));

      test('budget: no row is begun after it has passed; the next call '
          'goes on behind the cursor and not past the bound', () async {
        const count = 40;
        // The first row cannot be read: it is skipped and stays.
        await seed(count, corrupt: 0);
        await app.run(() async {
          final manager = App.make<QueueManager>();
          // A call that ends at the skipped row leaves its cursor behind
          // that row.
          final skip = await manager.retryAllFailed(limit: 1);
          expect(skip.skippedCount, 1);
          expect(skip.retried, isEmpty);
          expect(skip.after, 1);
          expect(skip.remaining, count - 1);
          expect(skip.upTo, count);

          // Each retried row takes 110 ms at least, on any machine: after
          // three of them the budget has passed.
          const budget = Duration(milliseconds: 300);
          var done = 0;
          final call = Stopwatch()..start();
          final first = await manager.retryAllFailed(
            budget: budget,
            after: skip.after,
            upTo: skip.upTo,
            onRetried: (_) {
              done++;
              sleep(const Duration(milliseconds: 110));
            },
          );
          final took = call.elapsed;
          expect(done, lessThanOrEqualTo(3));
          expect(first.retried, hasLength(done));
          expect(first.after, skip.after + done);
          expect(first.remaining, count - first.after);
          expect(first.upTo, count);
          expect(await Queue.size('default'), done);
          // It left rows behind, so it is the budget that ended it. (On a
          // machine that takes the whole budget to reach its first row,
          // no row is done.)
          expect(took, greaterThanOrEqualTo(budget));

          // A job that fails after the run began is not part of it.
          await DB.table('failed_jobs').insert({
            'uuid': 'late',
            'connection': 'database',
            'queue': 'default',
            'payload': JobPayload.forJob(const Fine(), uuid: 'late').encode(),
            'exception': 'StateError: boom',
            'failed_at': Clock.now().toUtc(),
          });
          final rest = await manager.retryAllFailed(
            after: first.after,
            upTo: first.upTo,
          );
          expect(
            first.skippedCount + rest.skippedCount,
            0,
            reason: 'the row that cannot be read is behind the cursor',
          );
          expect(rest.retried, hasLength(count - 1 - done));
          expect(rest.remaining, 0);
          expect(await Queue.size('default'), count - 1);
          expect([
            for (final job in await manager.processor.failedJobs.all())
              job.uuid,
          ], unorderedEquals(['u0', 'late']));
        });
      });

      test('two runs at once: the second is refused', () async {
        await seed(600);
        await app.run(() async {
          final manager = App.make<QueueManager>();
          final first = manager.retryAllFailed(pageSize: 50);
          await expectLater(
            manager.retryAllFailed(),
            throwsA(isA<RetryAllRunningException>()),
          );
          final result = await first;
          expect(result.retried, hasLength(600));
          expect(await Queue.size('default'), 600, reason: 'each once');
          // Free again.
          expect((await manager.retryAllFailed()).remaining, 0);
        });
      });
    }, tags: name == 'PostgreSQL' ? 'integration' : null);
  }
}

/// A [QueueManager] on a queue named `slow` ([_SlowQueue]) whose failed
/// jobs are in [_SlowPages]: each operation of either is written to [ops]
/// as it begins, and the one named [slow] takes longer than [budget].
(QueueManager, _SlowPages, _SlowQueue) _slowManager(
  List<String> ops,
  String slow,
  Duration budget,
) {
  Future<void> begin(String op) async {
    ops.add(op);
    if (op != slow) {
      return;
    }
    // Longer than the budget by this stopwatch, which starts after the
    // call's: so the budget has passed by the call's as well.
    final took = Stopwatch()..start();
    while (took.elapsed <= budget) {
      await Future<void>.delayed(
        budget - took.elapsed + const Duration(milliseconds: 1),
      );
    }
  }

  final container = Container();
  final events = EventDispatcher();
  final registry = JobRegistry([JobDefinition('fine', (_) => const Fine())]);
  final failed = _SlowPages(begin);
  final queue = _SlowQueue(begin);
  final manager = QueueManager(
    config: const QueueConfig(defaultConnection: 'slow'),
    registry: registry,
    events: events,
    container: container,
    processor: JobProcessor(
      registry: registry,
      events: events,
      failedJobs: failed,
      container: container,
    ),
  )..extend('slow', () => queue);
  return (manager, failed, queue);
}

/// Failed jobs in memory, read a page at a time; [begin] is called with
/// the name of each operation of a retry-all before it runs.
final class _SlowPages implements FailedJobProvider, FailedJobPages {
  _SlowPages(this.begin);

  final Future<void> Function(String op) begin;
  final MemoryFailedJobProvider _inner = MemoryFailedJobProvider();

  @override
  Future<int?> lastId({String? queue}) async {
    await begin('lastId');
    return _inner.lastId(queue: queue);
  }

  @override
  Future<List<FailedJob>> page({
    required int after,
    required int upTo,
    int limit = 500,
    String? queue,
  }) async {
    await begin('page after $after');
    return _inner.page(after: after, upTo: upTo, limit: limit, queue: queue);
  }

  @override
  Future<int> countBetween({
    required int after,
    required int upTo,
    String? queue,
  }) async {
    await begin('count');
    return _inner.countBetween(after: after, upTo: upTo, queue: queue);
  }

  @override
  Future<bool> forget(Object id) async {
    await begin('forget $id');
    return _inner.forget(id);
  }

  @override
  Future<Object> log({
    required String connection,
    required String queue,
    required String payload,
    required String exception,
  }) => _inner.log(
    connection: connection,
    queue: queue,
    payload: payload,
    exception: exception,
  );

  @override
  Future<List<FailedJob>> all() => _inner.all();

  @override
  Future<FailedJob?> find(Object id) => _inner.find(id);

  @override
  Future<int> flush() => _inner.flush();

  @override
  Future<int> prune(Duration olderThan) => _inner.prune(olderThan);
}

/// A queue that only counts its pushes; [begin] is called with `push` and
/// the number of the push before each.
final class _SlowQueue implements QueueDriver {
  _SlowQueue(this.begin);

  final Future<void> Function(String op) begin;
  int pushed = 0;

  @override
  String get name => 'slow';

  @override
  StateScope get scope => StateScope.isolate;

  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) async {
    await begin('push ${pushed + 1}');
    return ++pushed;
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
