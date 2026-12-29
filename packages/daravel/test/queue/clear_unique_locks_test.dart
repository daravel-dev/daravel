import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart';

final class _Invoice extends Job {
  const _Invoice(this.number);

  final int number;

  @override
  String get jobName => 'invoice';

  @override
  int get tries => 3;

  @override
  String get uniqueId => 'invoice-$number';

  @override
  Map<String, Object?> toJson() => {'number': number};

  @override
  Future<void> handle(JobContext ctx) async {}
}

/// What others do to the queue while it is cleared. Also run on MySQL and
/// MariaDB, by `daravel_mysql/test/orm_matrix_test.dart`.
void clearRaceTests(DatabaseOpener open) {
  const patience = Duration(seconds: 20);
  late DatabaseManager db;
  late DatabaseQueue queue;
  late List<String?> given;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    await const CreateJobsTable().up(
      await freshSchema(db, ['jobs', 'job_batches', 'failed_jobs']),
    );
    given = [];
    queue = DatabaseQueue(db)
      ..onCleared = (payload) async => given.add(payload.uniqueKey);
  });

  Future<Object> push(String key) => queue.push(
    JobPayload.forJob(
      const _Invoice(1),
      uniqueKey: key,
      uniqueOwner: 'dispatch-$key',
    ),
    queue: 'default',
  );

  test('a job that comes after the clear began stays, with its lock', () async {
    queue.onCleared = (payload) async {
      given.add(payload.uniqueKey);
      await push('new');
    };
    await push('old');
    expect(await queue.clear('default').timeout(patience), 1);
    expect(given, ['old']);
    expect((await queue.pop('default'))?.payload.uniqueKey, 'new');
  });

  test('one that a worker releases meanwhile gives its lock back', () async {
    await push('released');
    final held = (await queue.pop('default'))!;
    await push('waiting');
    queue.onCleared = (payload) async {
      given.add(payload.uniqueKey);
      if (payload.uniqueKey == 'waiting') {
        await queue.release(held, const Duration(minutes: 10));
      }
    };
    expect(await queue.clear('default').timeout(patience), 2);
    expect(given, ['waiting', 'released']);
    expect(await queue.size('default'), 0);
  });

  test('one that a worker takes while two clears look at it is left to that '
      'worker', () async {
    // Two managers cannot share a SQLite database in memory; there the clears
    // wait for the transaction itself.
    final alone = db.dialectOf() == SqlDialect.sqlite;
    final other = alone ? db : open();
    if (!alone) {
      addTearDown(other.closeAll);
    }
    await push('taken');
    await push('waiting');
    late final Future<List<int>> clears;
    // The clears begin outside of the transaction of the worker.
    final outside = Zone.current;
    await other.transaction(() async {
      final job = await DatabaseQueue(other).pop('default');
      expect(job?.payload.uniqueKey, 'taken');
      final began = Completer<void>();
      addTearDown(
        db.listen((_) => began.isCompleted ? null : began.complete()),
      );
      clears = outside.run(
        () => [queue.clear('default'), queue.clear('default')].wait,
      );
      if (!alone) {
        // Both have read, or wait for the row, when the worker commits.
        await began.future.timeout(patience);
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    });
    final counts = await clears.timeout(patience);
    expect(counts.fold(0, (sum, count) => sum + count), 2);
    expect(given, ['waiting']);
    expect(await queue.size('default'), 0);
  });
}

/// `queue:clear` took the jobs away and left their unique locks: every
/// dispatch of those ids was skipped until the lock ended, by default a year
/// later (in Laravel, never).
void main() {
  late Application app;

  Future<void> boot(String locks) async {
    final dir = Directory.systemTemp.createTempSync('daravel_clear_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': '${dir.path}${Platform.pathSeparator}app.sqlite',
          'QUEUE_CONNECTION': 'database',
          'QUEUE_UNIQUE_LOCK_STORE': locks,
          'QUEUE_SIGNAL_STORE': 'memory',
        })
        .withLogLevel(LogLevel.emergency)
        .withJobs([
          JobDefinition('invoice', (json) => _Invoice(json['number']! as int)),
        ])
        .create();
    await app.boot();
    await app.run(() async {
      await const CreateJobsTable().up(await Schema.builder());
      await const CreateCacheTable().up(await Schema.builder());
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
  }

  for (final connection in ['database', 'memory']) {
    for (final locks in ['memory', 'database']) {
      group('$connection, locks in $locks:', () {
        QueueDriver driver() => Queue.connection(connection);
        Future<Object?> push(int number, {String? queue, Duration? delay}) =>
            Queue.push(
              _Invoice(number),
              connection: connection,
              queue: queue,
              delay: delay,
            );

        test('the ids of the jobs that waited are free', () async {
          await boot(locks);
          await app.run(() async {
            await push(1);
            await push(2, delay: 1.hours);
            await push(3, queue: 'other');
            expect(await driver().clear('default'), 2);
            expect(await push(1), isNotNull);
            expect(await push(2), isNotNull);
            expect(await push(3), isNull, reason: 'still queued');
            expect(await driver().size('default'), 2);
          });
        });

        test('that of a job a worker has is its own to give back', () async {
          await boot(locks);
          await app.run(() async {
            await push(1);
            final running = (await driver().pop('default'))!;
            expect(await driver().clear('default'), 1);
            expect(await push(1), isNull, reason: 'it runs');
            await Queue.manager.processor.process(driver(), running);
            expect(await push(1), isNotNull);
          });
        });

        test('a lock that a later dispatch has stays', () async {
          await boot(locks);
          await app.run(() async {
            await push(1);
            await Queue.manager.releaseUniqueLock(
              QueueLockKeys.unique('_Invoice', 'invoice-1'),
            );
            await push(1, queue: 'later');
            expect(await driver().clear('default'), 1);
            expect(await push(1), isNull);
          });
        });
      });
    }
  }

  group('beside others:', () => forEachDatabase(clearRaceTests));

  group('database:', () {
    test('one whose worker is gone is a job that waits', () async {
      await boot('memory');
      await app.run(() async {
        await Queue.push(const _Invoice(1));
        await Queue.connection().pop('default');
        Clock.travel(91.seconds);
        expect(await Queue.connection().clear('default'), 1);
        expect(await Queue.push(const _Invoice(1)), isNotNull);
      });
    });

    test('taken by a worker and gone before the clear is done with it: its '
        'lock is not given back', () async {
      final db = sqliteInMemory();
      addTearDown(db.closeAll);
      await const CreateJobsTable().up(SchemaBuilder(await db.executor()));
      final given = <String?>[];
      final queue = DatabaseQueue(db)
        ..onCleared = (payload) async => given.add(payload.uniqueKey);
      await queue.push(
        JobPayload.forJob(
          const _Invoice(1),
          uniqueKey: 'invoice-1',
          uniqueOwner: 'dispatch-1',
        ),
        queue: 'default',
      );
      final outside = Zone.current;
      Future<int>? taken;
      Future<int>? removed;
      final stop = db.listen((event) {
        if (taken == null && '${event.bindings}'.contains('uniqueOwner')) {
          // A worker, right after the clear has read the job.
          taken = outside.run(
            () => db.table('jobs').update({
              'attempts': 1,
              'reserved_at': Clock.now().millisecondsSinceEpoch ~/ 1000,
            }),
          );
        } else if (removed == null &&
            event.sql.toLowerCase().startsWith('delete')) {
          // Another clear, right after this one tried to delete it.
          removed = outside.run(() => db.table('jobs').delete());
        }
      });
      await queue.clear('default').timeout(const Duration(seconds: 20));
      stop();
      await removed;
      expect(
        given,
        await taken == 1 ? isEmpty : ['invoice-1'],
        reason: 'the worker has the lock when it has the job',
      );
    });

    test('a payload that somebody wrote with spaces', () async {
      await boot('memory');
      await app.run(() async {
        await Queue.push(const _Invoice(1));
        final row = (await DB.table('jobs').first())!;
        await DB.table('jobs').update({
          'payload': const JsonEncoder.withIndent('  ')
              .convert(jsonDecode(row['payload']! as String))
              .replaceAll('":', '" :'),
        });
        expect(await Queue.connection().clear('default'), 1);
        expect(await Queue.push(const _Invoice(1)), isNotNull);
      });
    });

    test('more than are read at once', () async {
      await boot('memory');
      await app.run(() async {
        await DB.transaction(() async {
          for (var number = 0; number < 1003; number++) {
            await Queue.manager.push(_Invoice(number), afterCommit: false);
          }
        });
        expect(await Queue.connection().clear('default'), 1003);
        for (final number in [0, 999, 1000, 1002]) {
          expect(await Queue.push(_Invoice(number)), isNotNull);
        }
      });
    });

    test('a clear that is rolled back leaves the locks', () async {
      await boot('memory');
      await app.run(() async {
        await Queue.push(const _Invoice(1));
        await expectLater(
          DB.transaction(() async {
            await Queue.connection().clear('default');
            throw StateError('no');
          }),
          throwsStateError,
        );
        expect(await Queue.connection().size('default'), 1);
        expect(await Queue.push(const _Invoice(1)), isNull);
      });
    });
  });
}
