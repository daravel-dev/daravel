import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Pruning `job_batches` and `failed_jobs` as Laravel's
/// `DatabaseBatchRepository::prune` / `pruneUnfinished` / `pruneCancelled`
/// and `DatabaseUuidFailedJobProvider::prune` do: the same columns and
/// comparisons (strictly before the cutoff), in chunks.
void main() {
  late Application app;
  final now = DateTime.utc(2026, 12, 14, 12);
  final cutoff = now.subtract(const Duration(hours: 24));
  final cutoffSeconds = cutoff.millisecondsSinceEpoch ~/ 1000;

  setUp(() async {
    Clock.fake(now);
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'database',
        })
        .withLogLevel(LogLevel.critical)
        .withMigrations(const [CreateJobsTable()])
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });

  tearDown(() async {
    await app.shutdown();
    Clock.restore();
  });

  Future<void> batch(
    String id, {
    required int createdAt,
    int? finishedAt,
    int? cancelledAt,
  }) => DB.table('job_batches').insert({
    'id': id,
    'name': '',
    'total_jobs': 1,
    'pending_jobs': 0,
    'failed_jobs': 0,
    'failed_job_ids': '[]',
    'options': null,
    'cancelled_at': cancelledAt,
    'created_at': createdAt,
    'finished_at': finishedAt,
  });

  Future<List<String>> batchesLeft() async => [
    for (final row in await DB.table('job_batches').orderBy('id').get())
      row['id']! as String,
  ];

  Future<List<String>> deletes(Future<void> Function() body) async {
    final (_, queries) = await App.make<DatabaseManager>().captureQueries(body);
    return [
      for (final query in queries)
        if (query.sql.trimLeft().toUpperCase().startsWith('DELETE')) query.sql,
    ];
  }

  test(
    'the container gives a DatabaseBatchRepository on job_batches',
    () async {
      await app.run(() async {
        final repository = App.make<DatabaseBatchRepository>();
        expect(repository.table, 'job_batches');
        expect(repository.connection, isNull);
        expect(repository.pruneChunkSize, 1000);
      });
    },
  );

  test('prune: finished batches whose finished_at is before the cutoff, '
      'the cutoff itself kept', () async {
    await app.run(() async {
      final old = cutoffSeconds - 100000;
      await batch(
        'a-finished-before',
        createdAt: old,
        finishedAt: cutoffSeconds - 1,
      );
      await batch('b-finished-at', createdAt: old, finishedAt: cutoffSeconds);
      await batch(
        'c-finished-after',
        createdAt: old,
        finishedAt: cutoffSeconds + 1,
      );
      await batch('d-unfinished', createdAt: old);
      await batch('e-cancelled-unfinished', createdAt: old, cancelledAt: old);
      final deleted = await App.make<DatabaseBatchRepository>().prune(cutoff);
      expect(deleted, 1);
      expect(await batchesLeft(), [
        'b-finished-at',
        'c-finished-after',
        'd-unfinished',
        'e-cancelled-unfinished',
      ]);
    });
  });

  test('pruneUnfinished: batches without finished_at created before the '
      'cutoff, cancelled ones too', () async {
    await app.run(() async {
      await batch('a-unfinished-before', createdAt: cutoffSeconds - 1);
      await batch('b-unfinished-at', createdAt: cutoffSeconds);
      await batch('c-unfinished-after', createdAt: cutoffSeconds + 1);
      await batch(
        'd-finished-old',
        createdAt: cutoffSeconds - 100000,
        finishedAt: cutoffSeconds - 100000,
      );
      await batch(
        'e-cancelled-before',
        createdAt: cutoffSeconds - 1,
        cancelledAt: cutoffSeconds + 10,
      );
      final deleted = await App.make<DatabaseBatchRepository>().pruneUnfinished(
        cutoff,
      );
      expect(deleted, 2);
      expect(await batchesLeft(), [
        'b-unfinished-at',
        'c-unfinished-after',
        'd-finished-old',
      ]);
    });
  });

  test('pruneCancelled: cancelled batches created before the cutoff '
      '(created_at, as Laravel compares, not cancelled_at)', () async {
    await app.run(() async {
      await batch(
        'a-created-before-cancelled-now',
        createdAt: cutoffSeconds - 1,
        cancelledAt: cutoffSeconds + 80000,
      );
      await batch(
        'b-created-at-cancelled-long-ago',
        createdAt: cutoffSeconds,
        cancelledAt: cutoffSeconds - 100000,
      );
      await batch(
        'c-finished-and-cancelled-before',
        createdAt: cutoffSeconds - 5,
        finishedAt: cutoffSeconds + 5,
        cancelledAt: cutoffSeconds - 4,
      );
      await batch('d-not-cancelled-old', createdAt: cutoffSeconds - 100000);
      final deleted = await App.make<DatabaseBatchRepository>().pruneCancelled(
        cutoff,
      );
      expect(deleted, 2);
      expect(await batchesLeft(), [
        'b-created-at-cancelled-long-ago',
        'd-not-cancelled-old',
      ]);
    });
  });

  test('the batches go in chunks of pruneChunkSize, one DELETE each', () async {
    await app.run(() async {
      for (var i = 0; i < 7; i++) {
        await batch('f$i', createdAt: 0, finishedAt: cutoffSeconds - 10 - i);
        await batch('u$i', createdAt: cutoffSeconds - 10 - i);
        await batch('x$i', createdAt: cutoffSeconds - 10 - i, cancelledAt: 1);
      }
      await batch('keep', createdAt: cutoffSeconds, finishedAt: cutoffSeconds);
      final small = DatabaseBatchRepository(
        App.make<DatabaseManager>(),
        pruneChunkSize: 3,
      );
      var count = 0;
      expect(
        await deletes(() async => count = await small.prune(cutoff)),
        hasLength(3),
      );
      expect(count, 7);
      // The 7 cancelled ones are unfinished as well: 14 in 5 chunks.
      expect(
        await deletes(() async => count = await small.pruneUnfinished(cutoff)),
        hasLength(5),
      );
      expect(count, 14);
      expect(await batchesLeft(), ['keep']);
    });
  });

  test('pruneCancelled goes in chunks too; the default chunk is one DELETE '
      'for a few rows', () async {
    await app.run(() async {
      for (var i = 0; i < 5; i++) {
        await batch('x$i', createdAt: cutoffSeconds - 1, cancelledAt: 1);
      }
      var count = 0;
      final small = DatabaseBatchRepository(
        App.make<DatabaseManager>(),
        pruneChunkSize: 2,
      );
      expect(
        await deletes(() async => count = await small.pruneCancelled(cutoff)),
        hasLength(3),
      );
      expect(count, 5);
      for (var i = 0; i < 5; i++) {
        await batch('f$i', createdAt: 0, finishedAt: 0);
      }
      expect(
        await deletes(
          () async =>
              count = await App.make<DatabaseBatchRepository>().prune(cutoff),
        ),
        hasLength(1),
      );
      expect(count, 5);
    });
  });

  test('a chunk size from 1 to 10000 is taken, any other refused: above '
      'about 32766 ids SQLite refuses the statement, above 65535 PostgreSQL '
      'and MySQL do', () async {
    await app.run(() async {
      final db = App.make<DatabaseManager>();
      for (final size in [1, 10000]) {
        expect(
          DatabaseBatchRepository(db, pruneChunkSize: size).pruneChunkSize,
          size,
        );
        expect(
          DatabaseFailedJobProvider(db, pruneChunkSize: size).pruneChunkSize,
          size,
        );
      }
      for (final size in [0, -1, 10001, 70000]) {
        expect(
          () => DatabaseBatchRepository(db, pruneChunkSize: size),
          throwsArgumentError,
          reason: '$size',
        );
        expect(
          () => DatabaseFailedJobProvider(db, pruneChunkSize: size),
          throwsArgumentError,
          reason: '$size',
        );
      }
    });
  });

  group('failed_jobs', () {
    Future<void> failed(String uuid, Object failedAt) =>
        DB.table('failed_jobs').insert({
          'uuid': uuid,
          'connection': 'database',
          'queue': 'default',
          'payload': '{}',
          'exception': 'StateError: boom',
          'failed_at': failedAt,
        });

    Future<List<String>> failedLeft() async => [
      for (final row in await DB.table('failed_jobs').orderBy('uuid').get())
        row['uuid']! as String,
    ];

    test('prune: failed_at before now less the hours, the cutoff kept; '
        "Laravel's text format read alike", () async {
      await app.run(() async {
        await failed('a-before', cutoff.subtract(const Duration(seconds: 1)));
        await failed('b-at', cutoff);
        await failed('c-after', cutoff.add(const Duration(seconds: 1)));
        // As a Laravel application writes it (Y-m-d H:i:s).
        await failed('d-laravel-before', '2026-12-13 11:59:59');
        await failed('e-laravel-at', '2026-12-13 12:00:00');
        final provider = App.make<QueueManager>().processor.failedJobs;
        expect(provider, isA<DatabaseFailedJobProvider>());
        expect(await provider.prune(const Duration(hours: 24)), 2);
        expect(await failedLeft(), ['b-at', 'c-after', 'e-laravel-at']);
      });
    });

    test('prune follows Clock (time travel)', () async {
      await app.run(() async {
        await failed('a', now.subtract(const Duration(hours: 2)));
        final provider = App.make<QueueManager>().processor.failedJobs;
        expect(await provider.prune(const Duration(hours: 3)), 0);
        Clock.travel(const Duration(hours: 1, seconds: 1));
        expect(await provider.prune(const Duration(hours: 3)), 1);
        expect(await failedLeft(), isEmpty);
      });
    });

    test('prune goes in chunks of pruneChunkSize', () async {
      await app.run(() async {
        for (var i = 0; i < 5; i++) {
          await failed('old$i', cutoff.subtract(Duration(minutes: i + 1)));
        }
        await failed('new', now);
        final small = DatabaseFailedJobProvider(
          App.make<DatabaseManager>(),
          pruneChunkSize: 2,
        );
        var count = 0;
        expect(
          await deletes(
            () async => count = await small.prune(const Duration(hours: 24)),
          ),
          hasLength(3),
        );
        expect(count, 5);
        expect(await failedLeft(), ['new']);
      });
    });
  });
}
