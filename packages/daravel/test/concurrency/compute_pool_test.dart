import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/concurrency/compute_pool.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// Holds its worker until [path] exists: the test decides when it ends, so
/// nothing depends on how long anything takes.
int holdUntil(String path) {
  final deadline = DateTime.now().add(const Duration(seconds: 30));
  while (!File(path).existsSync()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('Never released.');
    }
    sleep(const Duration(milliseconds: 5));
  }
  return 0;
}

/// Turns the event loop until [ready].
Future<void> pumpUntil(bool Function() ready) async {
  final deadline = DateTime.now().add(const Duration(seconds: 30));
  while (!ready()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('Never ready.');
    }
    await Future<void>.delayed(Duration.zero);
  }
}

FutureOr<int> Function() holder(String path) =>
    () => holdUntil(path);

int Function() number(int value) =>
    () => value;

void main() {
  late Directory dir;
  late String gate;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('daravel_pool_');
    gate = '${dir.path}/release';
  });
  tearDown(() => deleteTempDirectory(dir));

  void release() => File(gate).writeAsStringSync('go');

  group('ComputePool', () {
    test('timeout runs from the call: it covers the wait for a busy '
        'worker', () async {
      final pool = ComputePool(() => 1);
      addTearDown(pool.shutdown);
      final busy = pool.run(holder(gate));
      await expectLater(
        pool.run(() => 1, timeout: const Duration(milliseconds: 100)),
        throwsA(isA<TimeoutException>()),
      );
      // The waiter that timed out left the queue.
      expect(pool.waiting, 0);
      release();
      expect(await busy, 0);
      expect(await pool.run(() => 2), 2);
    });

    test('past maxQueue a task fails at once', () async {
      final pool = ComputePool(() => 1, maxQueue: () => 2);
      addTearDown(pool.shutdown);
      final busy = pool.run(holder(gate));
      final queued = [pool.run(() => 1), pool.run(() => 2)];
      expect(pool.waiting, 2);
      await expectLater(
        pool.run(() => 3),
        throwsA(isA<ComputePoolSaturatedError>()),
      );
      release();
      expect(await busy, 0);
      expect(await Future.wait(queued), [1, 2]);
    });

    test('queueTimeout bounds the wait alone, as saturation', () async {
      final pool = ComputePool(() => 1);
      addTearDown(pool.shutdown);
      final busy = pool.run(holder(gate));
      await expectLater(
        pool.run(() => 1, queueTimeout: const Duration(milliseconds: 50)),
        throwsA(isA<ComputePoolSaturatedError>()),
      );
      release();
      expect(await busy, 0);
    });

    test('fewer workers allowed than there are: the surplus goes, idle or as '
        'its task ends', () async {
      var limit = 4;
      final pool = ComputePool(() => limit);
      addTearDown(pool.shutdown);
      final warm = [for (var i = 0; i < 4; i++) pool.run(holder(gate))];
      await pumpUntil(() => pool.size == 4);
      limit = 2;
      final queued = [for (var i = 0; i < 6; i++) pool.run(number(i))];
      release();
      expect(await Future.wait(warm), [0, 0, 0, 0]);
      expect(await Future.wait(queued), [0, 1, 2, 3, 4, 5]);
      expect(pool.size, 2);

      // Both idle now.
      limit = 1;
      File(gate).deleteSync();
      final busy = pool.run(holder(gate));
      await expectLater(
        pool.run(() => 1, queueTimeout: Duration.zero),
        throwsA(isA<ComputePoolSaturatedError>()),
      );
      expect(pool.size, 1);
      release();
      expect(await busy, 0);

      limit = 3;
      File(gate).deleteSync();
      final again = [for (var i = 0; i < 3; i++) pool.run(holder(gate))];
      await pumpUntil(() => pool.size == 3);
      release();
      expect(await Future.wait(again), [0, 0, 0]);
    });

    test('a failed spawn does not strand the tasks queued behind it', () async {
      var spawns = 0;
      final pool = ComputePool(
        () => 1,
        beforeSpawn: () {
          if (spawns++ == 0) {
            throw StateError('The worker exited at start.');
          }
        },
      );
      addTearDown(pool.shutdown);
      final first = pool.run(() => 1);
      // Queued while the first spawn is in flight.
      final second = pool.run(() => 2);
      expect(pool.waiting, 1);
      await expectLater(first, throwsStateError);
      expect(await second.timeout(const Duration(seconds: 20)), 2);
    });
  });

  group('ComputePool, a worker slow to start', () {
    late Completer<void> start;
    late int spawns;

    /// A pool whose workers start once [start] is completed.
    ComputePool slowPool({int workers = 1, int? maxQueue}) {
      final pool = ComputePool(
        () => workers,
        maxQueue: () => maxQueue,
        beforeSpawn: () {
          spawns++;
          return start.future;
        },
      );
      addTearDown(pool.shutdown);
      return pool;
    }

    setUp(() {
      start = Completer<void>();
      spawns = 0;
    });

    test('queueTimeout covers the start; the worker that comes later serves '
        'the next task', () async {
      final pool = slowPool();
      await expectLater(
        pool.run(() => 1, queueTimeout: const Duration(milliseconds: 1)),
        throwsA(isA<ComputePoolSaturatedError>()),
      );
      final next = pool.run(() => 2);
      expect(pool.waiting, 1);
      start.complete();
      expect(await next, 2);
      expect((spawns, pool.size), (1, 1));
    });

    test('a start that shutdown leaves behind holds nobody up', () async {
      final pool = slowPool();
      final before = expectLater(pool.run(() => 1), throwsStateError);
      await pool.shutdown();
      await before.timeout(const Duration(seconds: 5));

      final stalled = start;
      start = Completer<void>()..complete();
      expect(await pool.run(() => 2, queueTimeout: Duration.zero), 2);
      expect((spawns, pool.size), (2, 1));

      // It may end later, or not: its worker is not one of this pool's, and
      // its place was given up already.
      stalled.complete();
      final busy = [for (var i = 0; i < 4; i++) pool.run(number(i))];
      expect(await Future.wait(busy), [0, 1, 2, 3]);
      expect((spawns, pool.size), (2, 1));
    });

    test('a start that has brought no worker makes none surplus', () async {
      var limit = 2;
      final starts = [Completer<void>()..complete(), Completer<void>()];
      final pool = ComputePool(
        () => limit,
        beforeSpawn: () => starts.removeAt(0).future,
      );
      addTearDown(pool.shutdown);
      final slow = starts.last;
      final busy = pool.run(holder(gate));
      await pumpUntil(() => pool.size == 1);
      final starting = pool.run(number(1));
      final queued = pool.run(number(2));
      limit = 1;
      release();
      expect(await busy, 0);
      const soon = Duration(seconds: 10);
      expect(await queued.timeout(soon), 2);
      expect(await starting.timeout(soon), 1);
      expect(await pool.run(number(3), queueTimeout: Duration.zero), 3);
      slow.complete();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(pool.size, 1, reason: 'the late one is above the limit');
      expect(await pool.run(number(4)), 4);
    });

    test('a start above the limit serves its task, and then ends', () async {
      var limit = 2;
      final starts = [Completer<void>()..complete(), Completer<void>()];
      final pool = ComputePool(
        () => limit,
        maxQueue: () => 0,
        beforeSpawn: () => starts.removeAt(0).future,
      );
      addTearDown(pool.shutdown);
      final slow = starts.last;
      final busy = pool.run(holder(gate));
      await pumpUntil(() => pool.size == 1);
      // No place in the queue, and no time for one.
      final starting = pool.run(number(1), queueTimeout: Duration.zero);
      limit = 1;
      slow.complete();
      expect(await starting.timeout(const Duration(seconds: 10)), 1);
      expect(pool.size, 1);
      release();
      expect(await busy, 0);
      expect(await pool.run(number(2)), 2);
    });

    test('timeout covers the start, and costs no worker', () async {
      final pool = slowPool();
      await expectLater(
        pool.run(() => 1, timeout: const Duration(milliseconds: 1)),
        throwsA(isA<TimeoutException>()),
      );
      // The shorter one ends the wait, also when queueTimeout is zero.
      await expectLater(
        slowPool().run(
          () => 1,
          timeout: const Duration(milliseconds: 1),
          queueTimeout: Duration.zero,
        ),
        throwsA(isA<TimeoutException>()),
      );
      start.complete();
      await pumpUntil(() => pool.size == 1);
      expect(await pool.run(() => 2, queueTimeout: Duration.zero), 2);
      expect(pool.size, 1);
    });

    test('shutdown fails a task that waits for the start, which no later '
        'worker runs; the next task gets a worker of its own', () async {
      final pool = slowPool(workers: 2);
      final waiting = expectLater(pool.run(() => 1), throwsStateError);
      final slow = start;
      start = Completer<void>()..complete();
      await pool.shutdown();
      // Its worker is idle after this, while the first start still waits.
      expect(await pool.run(() => 2), 2);
      slow.complete();
      await waiting;
      expect(await pool.run(() => 3), 3);
      expect(pool.size, 1, reason: 'the worker of before was stopped');
    });

    test(
      'a task whose start outlives a shutdown fails by that, once',
      () async {
        final pool = slowPool();
        final waiting = expectLater(
          pool.run(() => 1, queueTimeout: const Duration(milliseconds: 1)),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('shut down'),
            ),
          ),
        );
        await pool.shutdown();
        await waiting;
        start.complete();
        expect(await pool.run(() => 2), 2);
      },
    );

    test('a worker that comes free first serves a task that waits for a '
        'start', () async {
      start.complete();
      final pool = slowPool(workers: 2);
      final busy = pool.run(holder(gate));
      await pumpUntil(() => pool.size == 1);
      start = Completer<void>();
      final starting = pool.run(() => 1);
      expect(spawns, 2);
      release();
      expect(await busy, 0);
      expect(await starting, 1, reason: 'the second never started');
      expect(pool.size, 1);
      start.complete();
      await pumpUntil(() => pool.size == 2);
    });

    test('a zero queueTimeout waits for the worker it starts', () async {
      final pool = slowPool();
      var done = false;
      final first = pool.run(() => 1, queueTimeout: Duration.zero);
      unawaited(first.whenComplete(() => done = true));
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(done, isFalse);
      start.complete();
      expect(await first, 1);
    });

    test('a zero or negative queueTimeout with every worker busy is refused '
        'at once: no waiter, no timer, no place of maxQueue', () async {
      final pool = slowPool(maxQueue: 1);
      final first = pool.run(() => 1);
      var timers = 0;
      for (final wait in [Duration.zero, const Duration(seconds: -1)]) {
        final refused = runZoned(
          () => pool.run(() => 2, queueTimeout: wait),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              timers++;
              return parent.createTimer(zone, duration, callback);
            },
          ),
        );
        final failed = expectLater(
          refused,
          throwsA(isA<ComputePoolSaturatedError>()),
        );
        expect(pool.waiting, 0);
        await failed;
      }
      expect(timers, 0);
      final queued = pool.run(() => 3);
      start.complete();
      expect(await Future.wait([first, queued]), [1, 3]);
    });
  });

  test('Concurrency.maxQueue refuses tasks past it', () async {
    Concurrency.maxWorkers = 1;
    Concurrency.maxQueue = 0;
    addTearDown(() async {
      Concurrency.maxQueue = null;
      Concurrency.maxWorkers = 2;
      await Concurrency.shutdown();
    });
    final busy = Concurrency.run<int>([holder(gate)]);
    await expectLater(
      Concurrency.run<int>([() => 1]),
      throwsA(isA<StateError>()),
    );
    release();
    expect(await busy, [0]);
    expect(() => Concurrency.maxQueue = -1, throwsRangeError);
  });

  group('HashManager', () {
    HashManager manager({int concurrency = 2, int? maxQueue = 1024}) {
      final hash = HashManager(
        HashConfig(
          bcryptRounds: 4,
          concurrency: concurrency,
          maxQueue: maxQueue,
        ),
      );
      addTearDown(hash.close);
      return hash;
    }

    test('never runs more hashes at once than HASH_CONCURRENCY', () async {
      final hash = manager();
      final hashed = await hash.make('secret');
      final checks = [for (var i = 0; i < 8; i++) hash.check('secret', hashed)];
      // Two isolates at most; the other six wait for them.
      expect(hash.waiting, 6);
      expect(hash.isolates, lessThanOrEqualTo(2));
      expect(await Future.wait(checks), everyElement(isTrue));
      expect(hash.isolates, 2);
      // Still Laravel's format (ADR-024).
      expect(hashed, startsWith(r'$2y$04$'));
    });

    test('refused hashes spread Retry-After, and one exception keeps its '
        'value', () {
      final seen = <String?>{};
      for (var i = 0; i < 300; i++) {
        final error = HashingSaturatedException('full $i');
        seen.add(error.headers['Retry-After']);
        expect(error.headers, same(error.headers));
      }
      expect(seen, {'1', '2', '3'});
    });

    test('a full queue is a 503, and checkAgainstDummy runs again after a '
        'refused check', () async {
      final hash = manager(concurrency: 1, maxQueue: 1);
      final running = hash.make('a');
      final queued = hash.make('b');
      final refused = hash.make('c');
      await expectLater(
        refused,
        throwsA(
          isA<HashingSaturatedException>()
              .having((e) => e.status, 'status', 503)
              .having(
                (e) => e.headers['Retry-After'],
                'Retry-After',
                anyOf('1', '2', '3'),
              ),
        ),
      );
      // The check against the dummy hash is refused too, and the next runs.
      await expectLater(
        hash.checkAgainstDummy('x'),
        throwsA(isA<HashingSaturatedException>()),
      );
      await Future.wait([running, queued]);
      await hash.checkAgainstDummy('x');
    });

    test('HASH_CONCURRENCY, HASH_QUEUE and HASH_QUEUE_TIMEOUT', () {
      final defaults = HashConfig.fromEnv(Env.fromMap(const {}));
      expect(defaults.concurrency, isNull);
      // No longer one per processor: what the isolates the VM runs at a
      // time leave (#574; test/auth/hash_concurrency_test.dart).
      expect(
        defaults.effectiveConcurrency,
        HashConfig.defaultConcurrency(
          processors: usableProcessors,
          budget: isolateRunBudget(),
          isolates: 1,
          concurrency: Concurrency.maxWorkers,
        ),
      );
      expect(defaults.maxQueue, HashConfig.defaultMaxQueue);
      expect(defaults.queueTimeout, const Duration(seconds: 30));
      final set = HashConfig.fromEnv(
        Env.fromMap(const {
          'HASH_CONCURRENCY': '3',
          'HASH_QUEUE': '0',
          'HASH_QUEUE_TIMEOUT': '5s',
        }),
      );
      expect(set.effectiveConcurrency, 3);
      expect(set.maxQueue, isNull);
      expect(set.queueTimeout, const Duration(seconds: 5));
      expect(
        () => HashConfig.fromEnv(Env.fromMap(const {'HASH_CONCURRENCY': '-1'})),
        throwsA(isA<ConfigException>()),
      );
    });
  });
}
