import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What the jobs of a test find.
Object? down;
final List<int> done = <int>[];
int begun = 0;

final class SearchDown implements Exception {
  const SearchDown();
}

/// Needs a store; one try, as a job has that says nothing.
final class Needy extends Job {
  const Needy(this.number);

  final int number;

  @override
  String get jobName => 'needy';

  @override
  Map<String, Object?> toJson() => {'number': number};

  @override
  Future<void> handle(JobContext ctx) async {
    begun++;
    if (down case final error?) {
      throw error;
    }
    done.add(number);
  }
}

void main() {
  late Application app;

  setUp(() async {
    down = null;
    done.clear();
    begun = 0;
    app =
        Application.configure(
              basePath: Directory.systemTemp
                  .createTempSync('daravel_outage_')
                  .path,
            )
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'QUEUE_CONNECTION': 'memory',
            })
            .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
            .withJobs([
              JobDefinition('needy', (json) => Needy(json['number']! as int)),
            ])
            .withExceptions(
              (exceptions) => exceptions.unavailable<SearchDown>(),
            )
            .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });

  tearDown(() => app.shutdown());

  Object unreachable() => DatabaseUnreachableException(
    'pgsql',
    const SocketException('Connection refused'),
  );

  Future<void> push(int count) async {
    for (var i = 0; i < count; i++) {
      await Queue.push(Needy(i));
    }
  }

  Future<int> failed() async =>
      (await Queue.manager.processor.failedJobs.all()).length;

  for (final (name, error) in [
    ('the database', unreachable),
    ('what the application calls unavailable', () => const SearchDown()),
  ]) {
    test('a worker whose job could not reach $name waits before it takes the '
        'next one, so that an outage does not fail every job that waits', () {
      return app.run(() async {
        await push(40);
        down = error();
        final worker = QueueWorker(Queue.manager);
        final running = worker.run(
          const WorkerOptions(sleep: Duration(milliseconds: 20)),
        );
        // Tries after 0, 20, 60, 140 and 300 ms, at the most.
        await Future<void>.delayed(const Duration(milliseconds: 300));
        final tried = begun;
        down = null;
        while (await Queue.size() > 0) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        worker.stop();
        await running;
        expect(tried, inInclusiveRange(1, 8));
        expect(await failed(), lessThanOrEqualTo(8));
        expect(done, hasLength(40 - await failed()));
      });
    });
  }

  test('with --stop-when-empty it ends, as the worker of Laravel does, and '
      'leaves the others to the next one', () {
    return app.run(() async {
      await push(5);
      down = unreachable();
      final code = await QueueWorker(Queue.manager).run(
        const WorkerOptions(
          stopWhenEmpty: true,
          sleep: Duration(milliseconds: 1),
        ),
      );
      expect((code, begun, await failed()), (0, 1, 1));
      expect(await Queue.size(), 4);
    });
  });

  test('after any other error it takes the next job at once', () {
    return app.run(() async {
      await push(5);
      down = StateError('boom');
      final clock = Stopwatch()..start();
      await QueueWorker(Queue.manager).run(
        const WorkerOptions(stopWhenEmpty: true, sleep: Duration(seconds: 5)),
      );
      expect(await failed(), 5);
      expect(clock.elapsed, lessThan(const Duration(seconds: 4)));
    });
  });
}
