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

  group('beside workers that take jobs:', () {
    forEachDatabase((open) {
      test(
        'each lock is given back by the clear or left to a worker',
        () async {
          final first = open();
          addTearDown(first.closeAll);
          await const CreateJobsTable().up(
            await freshSchema(first, ['jobs', 'job_batches', 'failed_jobs']),
          );
          // Two managers cannot share a SQLite database in memory.
          var second = first;
          if (first.dialectOf() != SqlDialect.sqlite) {
            second = open();
            addTearDown(second.closeAll);
          }
          const jobs = 2500;
          final cleared = <int>[];
          final queue = DatabaseQueue(first)
            ..onCleared = (payload) async {
              cleared.add(payload.data['number']! as int);
            };
          await first.transaction(() async {
            for (var number = 0; number < jobs; number++) {
              await queue.push(
                JobPayload.forJob(
                  _Invoice(number),
                  uniqueKey: 'invoice-$number',
                  uniqueOwner: 'dispatch-$number',
                ),
                queue: 'default',
              );
            }
          });
          final taken = <int>[];
          var done = false;
          Future<void> worker() async {
            final own = DatabaseQueue(second);
            while (!done) {
              if (await own.pop('default') case final job?) {
                taken.add(job.payload.data['number']! as int);
              }
              await Future<void>.delayed(Duration.zero);
            }
          }

          final workers = [worker(), worker()];
          while (taken.length < 5) {
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
          final count = await queue.clear('default');
          done = true;
          await workers.wait;
          printOnFailure('${cleared.length} cleared, ${taken.length} taken');
          expect(count, jobs);
          expect([...cleared, ...taken]..sort(), [
            for (var number = 0; number < jobs; number++) number,
          ]);
        },
      );
    });
  });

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
