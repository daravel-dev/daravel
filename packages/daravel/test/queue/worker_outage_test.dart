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

  /// What a job waits for, before it needs its store.
  static Future<void>? first;

  @override
  String get jobName => 'needy';

  @override
  Map<String, Object?> toJson() => {'number': number};

  @override
  Future<void> handle(JobContext ctx) async {
    begun++;
    if (Needy.first case final first? when number == 0) {
      await first;
    }
    if (down case final error?) {
      throw error;
    }
    done.add(number);
  }
}

/// A queue without jobs, whose driver knows of no new one before it is asked.
final class _Plain implements QueueDriver {
  @override
  String get name => 'plain';
  @override
  StateScope get scope => StateScope.isolate;
  @override
  Future<QueuedJob?> pop(String queue) async => null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// [_Plain], with a wake-up connection that cannot be opened.
final class _Deaf extends _Plain implements WakeableQueueDriver {
  int looks = 0;
  @override
  Future<QueuedJob?> pop(String queue) async {
    looks++;
    return null;
  }

  @override
  Future<void> waitForWork(List<String> queues, Duration maxWait) async =>
      throw StateError('no connection');
  @override
  Future<void> stopWaiting() async {}
}

/// A timer that runs out when it is told to.
final class _Held implements Timer {
  _Held(this._callback);
  final void Function() _callback;
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
  void end() {
    isActive = false;
    _callback();
  }
}

void main() {
  late Application app;
  setUp(() async {
    Needy.first = null;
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

  Future<void> until(FutureOr<bool> Function() isSo) async {
    final waited = Stopwatch()..start();
    while (!await isSo()) {
      if (waited.elapsed > const Duration(seconds: 20)) {
        fail('It did not come to that.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  for (final (name, error) in [
    ('the database', unreachable),
    ('what the application calls unavailable', () => const SearchDown()),
  ]) {
    test('a worker whose job could not reach $name waits before it takes the '
        'next one, so that an outage does not fail every job that waits', () {
      return app.run(() async {
        await push(3);
        down = error();
        final worker = QueueWorker(Queue.manager);
        final running = worker.run(
          const WorkerOptions(sleep: Duration(minutes: 1)),
        );
        await until(() async => await failed() == 1);
        // Far longer than a job takes.
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(begun, 1);
        expect(await Queue.size(), 2);
        worker.stop(); // Does not wait to the end.
        await running.timeout(const Duration(seconds: 10));
      });
    });
  }

  test('it waits longer for each further one in a row, and no longer after one '
      'that came through', () {
    return app.run(() async {
      await push(5);
      down = unreachable();
      final log = MemoryHandler();
      final worker = QueueWorker(
        Queue.manager,
        logger: Logger(minimumLevel: LogLevel.notice, handlers: [log]),
      );
      final running = worker.run(
        const WorkerOptions(sleep: Duration(milliseconds: 50)),
      );
      List<int> waits() => [
        for (final record in log.records)
          if (RegExp(r'next one in (\d+) ms').firstMatch(record.message)
              case final found?)
            int.parse(found[1]!),
      ];
      await until(() => waits().length == 3);
      down = null;
      await until(() => done.length == 2);
      await push(1);
      down = unreachable();
      await until(() => waits().length == 4);
      worker.stop();
      await running;
      // Up to a fifth less.
      expect(waits(), [
        inInclusiveRange(40, 50),
        inInclusiveRange(80, 100),
        inInclusiveRange(160, 200),
        inInclusiveRange(40, 50),
      ]);
    });
  });

  test('an outage is that of the worker whose job it was: another one beside '
      'it goes on', () {
    return app.run(() async {
      await push(2);
      await Queue.push(const Needy(9), queue: 'other');
      final gate = Completer<void>();
      Needy.first = gate.future;
      final good = QueueWorker(Queue.manager)
          .run(const WorkerOptions(stopWhenEmpty: true));
      await until(() => begun == 1);
      down = unreachable();
      await QueueWorker(Queue.manager)
          .run(const WorkerOptions(queues: ['other'], stopWhenEmpty: true));
      expect(await failed(), 1);
      down = null;
      gate.complete();
      await good;
      expect(done, [0, 1]);
    });
  });

  test('a job that is failed without being run, after one that could not reach '
      'what it needs, is no outage', () {
    return app.run(() async {
      await push(3);
      down = unreachable();
      final log = MemoryHandler();
      var asked = 0;
      final worker = QueueWorker(
        Queue.manager,
        logger: Logger(minimumLevel: LogLevel.notice, handlers: [log]),
      );
      final running = worker.run(
        WorkerOptions(
          sleep: const Duration(milliseconds: 1),
          failBeforeRun: (_) => asked++ == 0 ? null : StateError('no more'),
        ),
      );
      await until(() async => await failed() == 3 && await Queue.size() == 0);
      worker.stop();
      await running;
      expect(begun, 1);
      expect(
        log.records.where((record) => record.message.contains('next one in')),
        hasLength(1),
      );
    });
  });

  test('past its --max-time it takes no further job after a wait', () {
    return app.run(() async {
      await push(2);
      down = unreachable();
      final code = await QueueWorker(Queue.manager).run(
        const WorkerOptions(
          sleep: Duration(milliseconds: 400),
          maxTime: Duration(milliseconds: 300),
        ),
      );
      expect((code, begun, await Queue.size()), (0, 1, 1));
    });
  });

  test('nor after a wait for work', () {
    return app.run(() async {
      final running = QueueWorker(Queue.manager).run(
        const WorkerOptions(
          sleep: Duration(milliseconds: 400),
          maxTime: Duration(milliseconds: 300),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));
      await push(1);
      expect(await running, 0);
      expect(begun, 0);
    });
  });

  test('a worker that is told to restart while it waits takes no further job, '
      'which may be one of the next release', () {
    return app.run(() async {
      final running = QueueWorker(Queue.manager)
          .run(const WorkerOptions(sleep: Duration(milliseconds: 400)));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await Queue.manager.restart();
      await push(1);
      expect(await running.timeout(const Duration(seconds: 10)), 1);
      expect(begun, 0);
    });
  });

  for (final (name, queue, isDown) in [
    ('the pause of an outage', 'memory', true),
    ('a wait for work', 'plain', false),
    ('a wait for work (memory)', 'memory', false),
    ('a wait for work (database)', 'database', false),
  ]) {
    test('a worker that is told to stop leaves no timer of $name', () {
      return app.run(() async {
        Queue.manager.extend('plain', _Plain.new);
        if (isDown) {
          await push(2);
          down = unreachable();
        }
        final timers = <Timer>[];
        await runZoned(
          () async {
            final worker = QueueWorker(Queue.manager);
            final running = worker.run(
              WorkerOptions(
                connection: queue,
                sleep: const Duration(minutes: 1),
              ),
            );
            await until(
              () => isDown
                  ? begun == 1 && timers.any((timer) => timer.isActive)
                  : timers.any((timer) => timer.isActive),
            );
            // It has come to its wait, which is a minute long.
            await Future<void>.delayed(const Duration(milliseconds: 100));
            worker.stop();
            await running;
          },
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              final timer = parent.createTimer(zone, duration, callback);
              if (duration > const Duration(seconds: 30)) {
                timers.add(timer);
              }
              return timer;
            },
          ),
        );
        await pumpEventQueue();
        expect(timers, isNotEmpty);
        expect(timers.where((timer) => timer.isActive), isEmpty);
      });
    });
  }

  for (final (name, connection) in [
    ('of an outage', 'memory'),
    ('after a wake-up connection that failed', 'deaf'),
  ]) {
    test('a new assignment does not end the pause $name', () {
      return app.run(() async {
        final deaf = _Deaf();
        Queue.manager.extend('deaf', () => deaf);
        await push(1);
        await Queue.push(const Needy(9), queue: 'other');
        down = unreachable();
        // The pause, known by its length, ends as the test says.
        const sleep = Duration(seconds: 61);
        final pauses = <_Held>[];
        await runZoned(
          () async {
            final worker = QueueWorker(Queue.manager);
            final running = worker.run(
              WorkerOptions(connection: connection, sleep: sleep),
            );
            int looks() => connection == 'deaf' ? deaf.looks : begun;
            await until(() => pauses.isNotEmpty);
            expect(looks(), 1);
            worker.reassign(['other']);
            await Future<void>.delayed(const Duration(milliseconds: 50));
            expect(pauses.single.isActive, isTrue);
            expect(looks(), 1);
            pauses.single.end();
            await until(() => looks() == 2); // And from the new queue.
            worker.stop();
            await running;
          },
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              if (duration != sleep) {
                return parent.createTimer(zone, duration, callback);
              }
              final pause = _Held(callback);
              pauses.add(pause);
              return pause;
            },
          ),
        );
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
