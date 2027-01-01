// Issue #161: the worker's own bookkeeping (listeners, signal store, lock
// stores, outages) must not leave jobs reserved, end the worker or leak
// unique and debounce locks.
import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;
import 'package:test/test.dart';

final List<String> log = <String>[];

final class Plain extends Job {
  const Plain(this.name, {this.fail = false});
  final String name;
  final bool fail;
  @override
  String get jobName => 'plain';
  @override
  String? get uniqueId =>
      name.startsWith('unique') ? name.replaceFirst('unique', 'u') : null;
  @override
  Map<String, Object?> toJson() => {'name': name, 'fail': fail};
  @override
  Future<void> handle(JobContext ctx) async {
    log.add('plain:$name');
    if (fail) {
      throw StateError('boom');
    }
  }
}

/// Runs alone; an attempt that finds another one gives up.
final class Alone extends Job {
  const Alone();
  @override
  String get jobName => 'alone';
  @override
  List<JobMiddleware> get middleware => const [
    WithoutOverlapping(
      'alone',
      dontRelease: true,
      expiresAfter: Duration(hours: 1),
    ),
  ];
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async => log.add('alone');
}

/// Runs alone, tried for an hour; one exception of its own fails it.
final class Patient extends Job {
  const Patient();
  @override
  String get jobName => 'patient';
  @override
  Duration? get retryUntil => const Duration(hours: 1);
  @override
  int? get maxExceptions => 1;
  @override
  List<JobMiddleware> get middleware => const [WithoutOverlapping('patient')];
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async => log.add('patient');
}

final class Saved extends Job {
  const Saved(this.value);
  final int value;
  @override
  String get jobName => 'saved';
  @override
  Duration? get debounceFor => const Duration(seconds: 1);
  @override
  String get debounceId => 'doc';
  @override
  Map<String, Object?> toJson() => {'value': value};
  @override
  Future<void> handle(JobContext ctx) async => log.add('saved:$value');
}

final List<JobDefinition> definitions = [
  JobDefinition(
    'plain',
    (j) => Plain(j['name']! as String, fail: j['fail']! as bool),
  ),
  JobDefinition('alone', (_) => const Alone()),
  JobDefinition('patient', (_) => const Patient()),
  JobDefinition('saved', (j) => Saved(j['value']! as int)),
];

/// A memory store whose reads throw while [failing].
final class FlakyStore implements CacheStore {
  CacheStore inner = MemoryStore();
  bool failing = false;
  int reads = 0;

  /// While a read of a key is under way.
  Future<void> Function(String key)? onGet;
  Future<void> Function()? beforeAcquire;

  /// Between the lock taken in the store and the answer the caller gets.
  Future<void> Function()? afterAcquire;
  Future<void> Function()? beforeRelease;

  void _check() {
    reads++;
    if (failing) {
      throw const FileSystemException('No space left on device');
    }
  }

  @override
  StateScope get scope => StateScope.process;
  @override
  Future<Object?> get(String key) async {
    _check();
    await onGet?.call(key);
    return inner.get(key);
  }

  @override
  Future<Map<String, Object?>> many(List<String> keys) => inner.many(keys);
  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      inner.put(key, value, ttl: ttl);
  @override
  Future<void> putMany(Map<String, Object?> values, {Duration? ttl}) =>
      inner.putMany(values, ttl: ttl);
  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) =>
      inner.add(key, value, ttl: ttl);
  @override
  Future<int> increment(String key, [int by = 1]) => inner.increment(key, by);
  @override
  Future<int> decrement(String key, [int by = 1]) => inner.decrement(key, by);
  @override
  Future<void> forever(String key, Object? value) => inner.forever(key, value);
  @override
  Future<bool> forget(String key) => inner.forget(key);
  @override
  Future<void> flush() => inner.flush();
  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    await beforeAcquire?.call();
    final taken = await inner.acquireLock(name, owner, ttl);
    await afterAcquire?.call();
    return taken;
  }

  @override
  Future<bool> releaseLock(String name, String owner) async {
    await beforeRelease?.call();
    return inner.releaseLock(name, owner);
  }

  @override
  Future<void> forceReleaseLock(String name) => inner.forceReleaseLock(name);
  @override
  Future<String?> lockOwner(String name) => inner.lockOwner(name);
}

/// A memory queue that is down for its first [outage] calls of `pop` and
/// `waitForWork`, and whose pushes fail while [refusePush].
final class Unreliable implements WakeableQueueDriver {
  Unreliable({this.outage = 0});
  final MemoryQueue inner = MemoryQueue();
  int outage;
  bool refusePush = false;
  int pops = 0;

  void _down() {
    if (outage > 0) {
      outage--;
      throw const SocketException('Connection refused');
    }
  }

  @override
  String get name => 'unreliable';
  @override
  StateScope get scope => StateScope.isolate;
  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) async {
    if (refusePush) {
      throw const SocketException('Connection refused');
    }
    return inner.push(payload, queue: queue, delay: delay);
  }

  @override
  Future<QueuedJob?> pop(String queue) async {
    pops++;
    _down();
    return inner.pop(queue);
  }

  @override
  Future<void> waitForWork(List<String> queues, Duration maxWait) async {
    _down();
    await inner.waitForWork(queues, maxWait);
  }

  @override
  Future<void> stopWaiting() => inner.stopWaiting();
  @override
  Future<void> release(QueuedJob job, Duration delay) =>
      inner.release(job, delay);
  @override
  Future<void> delete(QueuedJob job) => inner.delete(job);
  @override
  Future<int> size(String queue) => inner.size(queue);
  @override
  Future<Duration?> oldestWait(String queue) => inner.oldestWait(queue);
  @override
  Future<int> clear(String queue) => inner.clear(queue);
}

/// A database driver with PostgreSQL-style notifications that can be down
/// and whose `LISTEN` connection can drop.
final class FakeNotifying implements NotifyingDriver {
  bool down = false;

  /// Until when the server takes no connection, and says nothing.
  Completer<void>? silent;
  final List<StreamController<String>> listens = [];

  /// Gives the same stream to everybody.
  bool same = false;

  @override
  String get name => 'fake';
  @override
  SqlDialect get dialect => SqlDialect.postgres;
  @override
  bool get isConnected => !down;
  @override
  Future<void> connect() async {
    if (down) {
      throw const SocketException('Connection refused');
    }
    await silent?.future;
  }

  @override
  Future<void> close() async {}
  @override
  Stream<String> listen(String channel) {
    if (same && listens.isNotEmpty) {
      return listens.first.stream;
    }
    final controller = StreamController<String>();
    listens.add(controller);
    return controller.stream;
  }

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => throw UnimplementedError();
  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => throw UnimplementedError();
  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => throw UnimplementedError();
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      throw UnimplementedError();
}

/// SQLite in memory that waits before each COMMIT for [beforeCommit].
final class _GatedCommit implements DatabaseDriver {
  _GatedCommit(this._inner);

  final SqliteDriver _inner;
  Future<void> Function()? beforeCommit;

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
  ]) => _inner.execute(sql, bindings);
  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(sql, bindings);
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _inner.transaction((tx) async {
        final result = await body(tx);
        final wait = beforeCommit;
        beforeCommit = null;
        await wait?.call();
        return result;
      });
}

void main() {
  Application? app;
  _GatedCommit? gated;
  late FlakyStore flaky;
  late Unreliable unreliable;

  Future<void> boot([
    Map<String, String> env = const {},
    bool gateCommits = false,
  ]) async {
    log.clear();
    flaky = FlakyStore();
    unreliable = Unreliable();
    final builder =
        Application.configure(
              basePath: Directory.systemTemp
                  .createTempSync('daravel_bookkeeping_')
                  .path,
            )
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'QUEUE_CONNECTION': 'memory',
              ...env,
            })
            .withCacheStore('flaky', (_) => flaky)
            .withQueueDriver('unreliable', (_) => unreliable)
            .withMigrations(const [CreateCacheTable()])
            .withJobs(definitions);
    if (gateCommits) {
      builder.withDatabaseDriver(
        'sqlite',
        (name, connection) =>
            gated = _GatedCommit(SqliteDriver.fromConfig(name, connection)),
      );
    }
    app = builder.create();
    await app!.boot();
  }

  tearDown(() async {
    await app?.shutdown();
    app = null;
  });

  group('lifecycle listeners that throw', () {
    test('JobProcessing: the job still runs and is removed', () async {
      await boot();
      await app!.run(() async {
        final spy = Log.spy();
        Event.listen<JobProcessing>((_) => throw StateError('listener'));
        await Queue.push(const Plain('a'));
        await QueueWorker(Queue.manager)
            .run(const WorkerOptions(stopWhenEmpty: true));
        expect(log, ['plain:a']);
        expect(await Queue.size(), 0);
        spy.assertLogged(LogLevel.error, 'JobProcessing listener threw');
      });
    });

    test('JobExceptionOccurred and JobFailed: the failure is recorded and '
        'the unique lock released', () async {
      await boot();
      await app!.run(() async {
        Event.listen<JobExceptionOccurred>((_) => throw StateError('one'));
        Event.listen<JobFailed>((_) => throw StateError('two'));
        await Queue.push(const Plain('unique', fail: true));
        await QueueWorker(Queue.manager)
            .run(const WorkerOptions(stopWhenEmpty: true));
        expect(await Queue.size(), 0);
        expect(await Queue.manager.processor.failedJobs.all(), hasLength(1));
        expect(await Queue.push(const Plain('unique')), isNotNull);
      });
    });
  });

  test('a signal store that fails does not end the worker', () async {
    await boot({'QUEUE_SIGNAL_STORE': 'flaky'});
    await app!.run(() async {
      await Queue.push(const Plain('a'));
      await Queue.push(const Plain('b'));
      final worker = QueueWorker(Queue.manager, logger: Log.logger);
      final spy = Log.spy();
      // The read at start succeeds; every later one throws.
      Event.listen<JobProcessed>((_) => flaky.failing = true);
      expect(
        await worker.run(const WorkerOptions(maxJobs: 2, sleep: Duration.zero)),
        0,
      );
      expect(log, ['plain:a', 'plain:b']);
      expect(flaky.reads, greaterThan(2));
      spy.assertLogged(LogLevel.error, 'queue:restart signal');
    });
  });

  test('a worker told to stop while it reads the pause flag takes no '
      'further job, nor waits for one (#1038)', () async {
    await boot({'QUEUE_SIGNAL_STORE': 'flaky'});
    await app!.run(() async {
      await Queue.push(const Plain('left'));
      final worker = QueueWorker(Queue.manager);
      flaky.onGet = (key) async {
        if (key.contains('paused')) {
          worker.stop();
        }
      };
      final run = worker.run(const WorkerOptions(sleep: Duration(minutes: 1)));
      expect(await run.timeout(const Duration(seconds: 5)), 0);
      expect(worker.processed, 0);
      expect(await Queue.size(), 1);
      // A single job is not a run: it is taken after a stop too.
      flaky.onGet = null;
      final driver = Queue.connection();
      expect(await worker.runNextJob(driver, const WorkerOptions()), isTrue);
    });
  });

  test('a worker told to stop while it reads the restart signal takes no '
      'further job (#1038)', () async {
    await boot({'QUEUE_SIGNAL_STORE': 'flaky'});
    await app!.run(() async {
      final worker = QueueWorker(Queue.manager);
      var reads = 0;
      flaky.onGet = (key) async {
        // The first is the one at the start of the run.
        if (key.contains('restart') && ++reads == 2) {
          await Queue.push(const Plain('left'));
          worker.stop();
        }
      };
      final run = worker.run(
        const WorkerOptions(sleep: Duration(milliseconds: 20)),
      );
      expect(await run.timeout(const Duration(seconds: 5)), 0);
      expect(worker.processed, 0);
      expect(reads, 2);
      expect(await Queue.size(), 1);
    });
  });

  for (final failures in [1, 2, 3]) {
    test('a worker that could not read the restart signal as it began hears of '
        'a restart that was asked for before the first read that succeeds '
        '($failures)', () async {
      await boot({'QUEUE_SIGNAL_STORE': 'flaky'});
      await app!.run(() async {
        final earlier = DateTime.now().subtract(const Duration(days: 1));
        await flaky.inner.forever(
          'daravel:queue:restart',
          earlier.millisecondsSinceEpoch,
        );
        var reads = 0;
        flaky.onGet = (key) async {
          if (!key.contains('restart')) {
            return;
          }
          if (++reads <= failures) {
            throw const FileSystemException('No space left on device');
          }
          if (reads == failures + 1) {
            await Queue.manager.restart();
            await Queue.push(const Plain('of the next release'));
          }
        };
        final worker = QueueWorker(Queue.manager);
        final code = await worker
            .run(const WorkerOptions(sleep: Duration(milliseconds: 5)))
            .timeout(const Duration(seconds: 5));
        expect((code, worker.processed), (1, 0));
      });
    });
  }

  test('a worker goes on when the restart that it knew of is not told for a '
      'while', () async {
    await boot({'QUEUE_SIGNAL_STORE': 'flaky'});
    await app!.run(() async {
      // As a store that gives null while it cannot be reached.
      const signal = 'daravel:queue:restart';
      await flaky.inner.forever(signal, 10);
      var reads = 0;
      flaky.onGet = (key) async {
        if (!key.contains('restart')) {
          return;
        }
        switch (++reads) {
          case 2:
            await flaky.inner.forget(signal);
          case 3:
            await flaky.inner.forever(signal, 10);
          case 4:
            await Queue.push(const Plain('of this release'));
        }
      };
      final worker = QueueWorker(Queue.manager);
      final code = await worker
          .run(
            const WorkerOptions(sleep: Duration(milliseconds: 5), maxJobs: 1),
          )
          .timeout(const Duration(seconds: 5));
      expect((code, worker.processed), (0, 1));
    });
  });

  test(
    'and of one that a machine whose clock is behind has asked for',
    () async {
      await boot({'QUEUE_SIGNAL_STORE': 'flaky'});
      await app!.run(() async {
        var reads = 0;
        flaky.onGet = (key) async {
          if (key.contains('restart') && ++reads == 1) {
            throw const FileSystemException('No space left on device');
          }
        };
        final behind = DateTime.now().subtract(const Duration(seconds: 20));
        await flaky.inner.forever(
          'daravel:queue:restart',
          behind.millisecondsSinceEpoch,
        );
        final worker = QueueWorker(Queue.manager);
        final code = await worker
            .run(const WorkerOptions(sleep: Duration(milliseconds: 5)))
            .timeout(const Duration(seconds: 5));
        expect(code, 1);
      });
    },
  );

  test('a worker that could not read the restart signal as it began goes on '
      'when the last restart was long before that', () async {
    await boot({'QUEUE_SIGNAL_STORE': 'flaky'});
    await app!.run(() async {
      final before = DateTime.now().subtract(const Duration(minutes: 2));
      await flaky.inner.forever(
        'daravel:queue:restart',
        before.millisecondsSinceEpoch,
      );
      var reads = 0;
      flaky.onGet = (key) async {
        if (key.contains('restart') && ++reads == 1) {
          throw const FileSystemException('No space left on device');
        }
        if (reads == 3) {
          await Queue.push(const Plain('of this release'));
        }
      };
      final worker = QueueWorker(Queue.manager);
      final code = await worker
          .run(
            const WorkerOptions(sleep: Duration(milliseconds: 5), maxJobs: 1),
          )
          .timeout(const Duration(seconds: 5));
      expect((code, worker.processed), (0, 1));
    });
  });

  test('a worker whose --max-time is over once it has read the restart signal '
      'takes no further job', () async {
    await boot({'QUEUE_SIGNAL_STORE': 'flaky'});
    await app!.run(() async {
      var reads = 0;
      flaky.onGet = (key) async {
        if (key.contains('restart') && ++reads == 2) {
          await Queue.push(const Plain('left'));
          await Future<void>.delayed(const Duration(milliseconds: 400));
        }
      };
      final worker = QueueWorker(Queue.manager);
      final run = worker.run(
        const WorkerOptions(
          sleep: Duration(milliseconds: 20),
          maxTime: Duration(milliseconds: 300),
        ),
      );
      expect(await run.timeout(const Duration(seconds: 5)), 0);
      expect((worker.processed, await Queue.size()), (0, 1));
    });
  });

  group('a signal store that', () {
    /// Runs [worker] where the time that a look may take is a few
    /// milliseconds.
    Future<int> quickly(QueueWorker worker, WorkerOptions options) => runZoned(
      () => worker.run(options),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) =>
            parent.createTimer(
              zone,
              duration >= const Duration(seconds: 1)
                  ? const Duration(milliseconds: 20)
                  : duration,
              callback,
            ),
      ),
    );
    Future<void> until(bool Function() isSo) async {
      for (var i = 0; !isSo(); i++) {
        expect(i, lessThan(1000), reason: 'the worker is held');
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    const often = WorkerOptions(
      queues: ['held', 'default'],
      sleep: Duration(milliseconds: 5),
    );

    for (final (fails, failing) in <(String, Future<void> Function())>[
      ('throws', () => throw const FileSystemException('the disk is gone')),
      ('never answers', () => Completer<void>().future),
    ]) {
      test('$fails leaves a worker what it knew, and its end', () async {
        await boot({'QUEUE_SIGNAL_STORE': 'flaky'});
        await app!.run(() async {
          await Queue.manager.pause('held');
          final worker = QueueWorker(Queue.manager);
          final run = quickly(worker, often);
          await Queue.push(const Plain('a'));
          await until(() => worker.processed == 1);

          var reads = 0;
          flaky.onGet = (_) {
            reads++;
            return failing();
          };
          await until(() => reads > 2);
          await Queue.push(const Plain('paused'), queue: 'held');
          await Queue.push(const Plain('b'));
          await until(() => worker.processed == 2);
          final now = reads;
          await until(() => reads > now + 6);
          expect(log, ['plain:a', 'plain:b'], reason: 'it stays paused');

          worker.stop();
          expect(await run.timeout(const Duration(seconds: 5)), 0);
        });
      });

      test('$fails as the worker begins holds none of its jobs, and it hears '
          'of a restart afterwards', () async {
        await boot({'QUEUE_SIGNAL_STORE': 'flaky'});
        await app!.run(() async {
          flaky.onGet = (_) => failing();
          final worker = QueueWorker(Queue.manager);
          final run = quickly(worker, often);
          await Queue.push(const Plain('a'), queue: 'held');
          await until(() => worker.processed == 1);
          flaky.onGet = null;
          await Queue.manager.restart();
          expect(await run.timeout(const Duration(seconds: 5)), 1);
        });
      });
    }

    test('throws leaves each connection of a worker what it knew of that '
        'one', () async {
      await boot({'QUEUE_SIGNAL_STORE': 'flaky'});
      await app!.run(() async {
        const here = WorkerOptions();
        const there = WorkerOptions(connection: 'there');
        await Queue.manager.pause('default', connection: 'there');
        for (final order in [
          [here, there],
          [there, here],
        ]) {
          final worker = QueueWorker(Queue.manager);
          final jobs = Queue.connection();
          for (final options in order) {
            expect(await worker.runNextJob(jobs, options), isFalse);
          }
          flaky.onGet = (_) => throw const FileSystemException('gone');
          await Queue.push(const Plain('a'));
          expect(await worker.runNextJob(jobs, there), isFalse);
          expect(await worker.runNextJob(jobs, here), isTrue);
          flaky.onGet = null;
        }
      });
    });

    test(
      'never answers is asked for one queue of a look, not for each',
      () async {
        await boot({'QUEUE_SIGNAL_STORE': 'flaky'});
        await app!.run(() async {
          final asked = <String>[];
          flaky.onGet = (key) {
            asked.add(key);
            return Completer<void>().future;
          };
          await runZoned(
            () =>
                QueueWorker(Queue.manager)
                    .runNextJob(Queue.connection(), often),
            zoneSpecification: ZoneSpecification(
              createTimer: (self, parent, zone, duration, callback) =>
                  parent.createTimer(zone, Duration.zero, callback),
            ),
          );
          expect(asked, [contains('held')]);
        });
      },
    );
  });

  test('a worker started during an outage waits and recovers', () async {
    await boot();
    await app!.run(() async {
      unreliable.outage = 4;
      await Queue.push(const Plain('a'), connection: 'unreliable');
      final spy = Log.spy();
      final code = await QueueWorker(Queue.manager, logger: Log.logger).run(
        const WorkerOptions(
          connection: 'unreliable',
          sleep: Duration(milliseconds: 1),
          maxJobs: 1,
        ),
      );
      expect(code, 0);
      expect(log, ['plain:a']);
      expect(unreliable.pops, 5);
      // One stack trace for the outage, not one per poll.
      expect(spy.matching(LogLevel.error), hasLength(1));
      spy.assertLogged(LogLevel.info, 'recovered after 4 errors');
    });
  });

  test('the wait between failed polls doubles up to a minute', () {
    const sleep = Duration(seconds: 3);
    expect(QueueWorker.errorBackoff(sleep, 1), sleep);
    expect(QueueWorker.errorBackoff(sleep, 2), const Duration(seconds: 6));
    expect(QueueWorker.errorBackoff(sleep, 4), const Duration(seconds: 24));
    expect(QueueWorker.errorBackoff(sleep, 30), const Duration(minutes: 1));
    expect(
      QueueWorker.errorBackoff(const Duration(minutes: 2), 5),
      const Duration(minutes: 2),
    );
  });

  test('--memory stops the worker with exit code 12', () async {
    await boot();
    await app!.run(() async {
      await Queue.push(const Plain('a'));
      await Queue.push(const Plain('b'));
      final code = await QueueWorker(Queue.manager)
          .run(const WorkerOptions(stopWhenEmpty: true, memory: 1));
      expect(code, QueueWorker.exitMemoryLimit);
      expect(log, ['plain:a']);
    });
  });

  test('a unique push still acquiring at rollback waits for release', () async {
    await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
    await app!.run(() async {
      const job = Plain('unique');
      final acquiring = Completer<void>();
      final acquire = Completer<void>();
      final releasing = Completer<void>();
      final release = Completer<void>();
      flaky.beforeAcquire = () {
        flaky.beforeAcquire = null;
        acquiring.complete();
        return acquire.future;
      };
      flaky.beforeRelease = () {
        flaky.beforeRelease = null;
        releasing.complete();
        return release.future;
      };
      late Future<void> push;
      var finished = false;
      await expectLater(
        DB.transaction(() async {
          push = Queue.manager.push(job, afterCommit: true).then<void>((_) {
            finished = true;
          });
          await acquiring.future;
          throw StateError('abort');
        }),
        throwsStateError,
      );
      acquire.complete();
      await releasing.future.timeout(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);
      expect(finished, isFalse);
      release.complete();
      await push;
      expect(await Queue.size(), 0);
      expect(await Queue.push(job), isNotNull);
    });
  }, timeout: const Timeout(Duration(seconds: 6)));

  test('a unique push rolled back while it waits for the release of another '
      'asks for no lock', () async {
    await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
    await app!.run(() async {
      const job = Plain('unique');
      final answer = Completer<void>();
      var asked = 0;
      flaky.beforeAcquire = () {
        asked++;
        return answer.future;
      };
      final pushes = <Future<Object?>>[];
      for (var i = 0; i < 2; i++) {
        await expectLater(
          DB.transaction(() async {
            pushes.add(Queue.manager.push(job, afterCommit: true));
            await pumpEventQueue();
            throw StateError('abort');
          }),
          throwsStateError,
        );
      }
      answer.complete();
      expect(await Future.wait(pushes), [null, null]);
      expect(asked, 1);
      expect(await Queue.push(job), isNotNull);
    });
  }, timeout: const Timeout(Duration(seconds: 6)));

  group('a dispatch nobody awaits, its lock being taken when the body '
      'returns', () {
    test('is queued by the commit, with the locks in the database', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'database'});
      await app!.run(() async {
        await App.make<Migrator>().run();
        final spy = Log.spy();
        // One turn later each time, to return at every point of the take.
        for (var turns = 0; turns < 120; turns++) {
          await Queue.manager.connection('memory').clear('default');
          await DB.table('cache_locks').delete();
          await DB.transaction(() async {
            unawaited(Queue.dispatch(const Plain('unique')));
            for (var i = 0; i < turns; i++) {
              await null;
            }
          });
          await Future<void>.delayed(Duration.zero);
          expect(await Queue.size(), 1, reason: '$turns turns');
        }
        expect(spy.matching(LogLevel.error), isEmpty);
      });
    });

    test('is in the transaction that does not wait for the commit, though '
        'the lock store takes its time', () async {
      await boot({
        'QUEUE_CONNECTION': 'database',
        'QUEUE_UNIQUE_LOCK_STORE': 'flaky',
      });
      flaky.beforeAcquire = () =>
          Future<void>.delayed(const Duration(milliseconds: 30));
      await app!.run(() async {
        await const CreateJobsTable().up(
          SchemaBuilder(await DB.manager.executor()),
        );
        for (final nested in [false, true]) {
          final name = 'unique $nested';
          Future<void> body() async =>
              unawaited(Queue.dispatch(Plain(name)).beforeCommit());
          await expectLater(
            DB.transaction(() async {
              await DB.transaction(body);
              throw StateError('mine');
            }),
            throwsStateError,
          );
          expect(await Queue.size(), nested ? 1 : 0);
          // The rollback gave the lock back.
          await DB.transaction(() => nested ? DB.transaction(body) : body());
          expect(await Queue.size(), nested ? 2 : 1);
        }

        // So a retry is not skipped as a duplicate of what was rolled back.
        var runs = 0;
        await DB.transaction(() async {
          await Queue.dispatch(const Plain('unique again')).beforeCommit();
          if (++runs == 1) {
            throw SqliteException(extendedResultCode: 5, message: 'busy');
          }
        }, attempts: 2);
        expect(runs, 2);
        expect(await Queue.size(), 3);
      });
    });

    test('rolls back when the store never answers', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
      await app!.run(() async {
        final asked = Completer<void>();
        flaky.beforeAcquire = () {
          asked.complete();
          return Completer<void>().future;
        };
        await runZoned(
          () => expectLater(
            DB.transaction(() async {
              Queue.dispatch(const Plain('unique')).ignore();
              await asked.future;
            }),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                contains('Plain'),
              ),
            ),
          ),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) =>
                parent.createTimer(
                  zone,
                  duration > const Duration(seconds: 9)
                      ? const Duration(milliseconds: 20)
                      : duration,
                  callback,
                ),
          ),
        );
      });
    });

    // Laravel throws from the dispatch, so there the closure fails with it.
    for (final during in ['the body', 'the wait after it']) {
      test('rolls back with the error of a store that fails during '
          '$during', () async {
        await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
        await app!.run(() async {
          final asked = Completer<void>();
          flaky.beforeAcquire = () async {
            asked.complete();
            await Future<void>.delayed(
              Duration(milliseconds: during == 'the body' ? 0 : 20),
            );
            throw const SocketException('Connection refused');
          };
          final spy = Log.spy();
          final events = <String>[];
          await expectLater(
            DB.transaction(() async {
              await DB.manager.afterCommit(() => events.add('committed'));
              DB.afterRollback(() => events.add('rolled back'));
              unawaited(Queue.dispatch(const Plain('unique')));
              await asked.future;
              if (during == 'the body') {
                await Future<void>.delayed(const Duration(milliseconds: 20));
              }
            }),
            throwsA(isA<SocketException>()),
          );
          expect(events, ['rolled back']);
          expect(await Queue.size(), 0);
          spy.assertLogged(LogLevel.error, 'Dispatching Plain failed');

          // Nothing of it stays: the next one is queued.
          flaky.beforeAcquire = null;
          await DB.transaction(() async {
            unawaited(Queue.dispatch(const Plain('unique')));
          });
          expect(await Queue.size(), 1);
        });
      });
    }

    // Its push begins in a microtask, and the body may return before that.
    test('rolls back also when the dispatch is the last thing the body '
        'does', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
      await app!.run(() async {
        flaky.beforeAcquire = () => throw const SocketException('down');
        final events = <String>[];
        for (var turns = 0; turns < 10; turns++) {
          await expectLater(
            DB.transaction(() async {
              await DB.manager.afterCommit(() => events.add('committed'));
              await DB.select('select 1');
              for (var i = 0; i < turns; i++) {
                await null;
              }
              unawaited(Queue.dispatch(const Plain('unique')));
            }),
            throwsA(isA<SocketException>()),
            reason: '$turns turns',
          );
        }
        expect(events, isEmpty);
      });
    });

    test('commits when its error is caught, late or in the body', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
      await app!.run(() async {
        const refused = SocketException('Connection refused');
        flaky.beforeAcquire = () => throw refused;
        final caught = <Object>[];
        var committed = 0;
        final ways = <String, Future<void> Function()>{
          'try': () async {
            try {
              await Queue.dispatch(const Plain('unique'));
            } on SocketException catch (error) {
              caught.add(error);
            }
          },
          'catchError': () async {
            unawaited(
              Queue.dispatch(const Plain('unique')).catchError((Object error) {
                caught.add(error);
                return null;
              }),
            );
          },
          'ignore': () async => Queue.dispatch(const Plain('unique')).ignore(),
          'awaited after it failed': () async {
            final dispatch = Queue.dispatch(const Plain('unique'));
            await Future<void>.delayed(const Duration(milliseconds: 5));
            try {
              await dispatch;
            } on SocketException catch (error) {
              caught.add(error);
            }
          },
        };
        for (final MapEntry(key: way, value: body) in ways.entries) {
          await DB.transaction(() async {
            await DB.manager.afterCommit(() => committed++);
            await body();
          });
          expect(committed, 1, reason: way);
          committed = 0;
        }
        expect(caught, [refused, refused, refused]);
      });
    });

    test('rolls back its own savepoint only', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
      await app!.run(() async {
        flaky.beforeAcquire = () => throw const SocketException('down');
        final events = <String>[];
        await DB.transaction(() async {
          await DB.manager.afterCommit(() => events.add('outer committed'));
          await expectLater(
            DB.transaction(() async {
              DB.afterRollback(() => events.add('inner rolled back'));
              unawaited(Queue.dispatch(const Plain('unique')));
            }),
            throwsA(isA<SocketException>()),
          );
        });
        expect(events, ['inner rolled back', 'outer committed']);
      });
    });

    test('waits ten seconds for all its locks, not for each', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
      await app!.run(() async {
        const slow = Duration(milliseconds: 300);
        final waits = <Duration>[];
        var asked = 0;
        flaky.beforeAcquire = () => switch (++asked) {
          1 => Future<void>.delayed(slow),
          2 => Completer<void>().future, // The other job.
          _ => Future<void>.value(),
        };
        await runZoned(
          () => expectLater(
            DB.transaction(() async {
              Queue.dispatch(const Plain('unique')).ignore();
              Queue.dispatch(const Plain('unique two')).ignore();
            }),
            throwsStateError,
          ),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              // Five seconds are the time to give one of them back.
              if (duration <= const Duration(seconds: 5)) {
                return parent.createTimer(zone, duration, callback);
              }
              waits.add(duration);
              return parent.createTimer(
                zone,
                waits.length == 2 ? const Duration(milliseconds: 20) : duration,
                callback,
              );
            },
          ),
        );
        expect(waits, hasLength(2));
        expect(waits.last, lessThan(waits.first - slow ~/ 2));
      });
    });
  }, timeout: const Timeout(Duration(seconds: 20)));

  // Issue #1025: a timer started in a body that rolled back loses every
  // push of its own; the log says so.
  group('a push that its rolled-back transaction drops is logged', () {
    const reason = 'has rolled back';

    test('late, after the rollback, and not after a commit', () async {
      await boot();
      await app!.run(() async {
        final spy = Log.spy();
        for (final commit in [true, false]) {
          final resume = Completer<void>();
          late Future<Object?> later;
          final done = DB.transaction(() async {
            later = resume.future.then(
              (_) => Queue.manager.push(const Plain('late')),
            );
            if (!commit) {
              // Not late: dropped as expected, without a line.
              await Queue.manager.push(const Plain('in time'));
              throw StateError('abort');
            }
          });
          await (commit ? done : expectLater(done, throwsStateError));
          expect(spy.matching(LogLevel.debug, reason), isEmpty);
          resume.complete();
          expect(await later, commit ? isNotNull : isNull);
        }
        expect(await Queue.size(), 1);
        final lines = spy.matching(LogLevel.debug, reason);
        expect(lines, hasLength(1));
        expect(lines.single.message, contains('Plain'));
      });
    });

    test('while it was taking its unique lock', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
      await app!.run(() async {
        final spy = Log.spy();
        final acquiring = Completer<void>();
        final answer = Completer<void>();
        flaky.beforeAcquire = () {
          flaky.beforeAcquire = null;
          acquiring.complete();
          return answer.future;
        };
        late Future<Object?> push;
        await expectLater(
          DB.transaction(() async {
            push = Queue.manager.push(const Plain('unique'));
            await acquiring.future;
            throw StateError('abort');
          }),
          throwsStateError,
        );
        answer.complete();
        expect(await push, isNull);
        final lines = spy.matching(LogLevel.debug, reason);
        expect(lines.single.message, contains('Plain'));
      });
    });

    test('an after-commit callback of the application', () async {
      await boot();
      await app!.run(() async {
        final spy = Log.spy();
        late Zone ended;
        await expectLater(
          DB.transaction<void>(() async {
            ended = Zone.current;
            throw StateError('abort');
          }),
          throwsStateError,
        );
        await ended.run(
          () => DB.manager.afterCommit(() => fail('it rolled back')),
        );
        spy.assertLogged(LogLevel.debug, 'after-commit callback');
        expect(spy.matching(LogLevel.debug, reason), hasLength(1));
      });
    });
  });

  // Issue #1024: the lock of a push whose transaction rolled back, still
  // being taken, made the next push of that id look like a duplicate.
  group('a unique push still taking its lock when its transaction rolls '
      'back does not cost the next push', () {
    const job = Plain('unique');

    /// Holds the answer of the first acquire until the completer completes.
    (Future<void> taken, Completer<void> answer) holdFirstAnswer() {
      final taken = Completer<void>();
      final answer = Completer<void>();
      flaky.afterAcquire = () async {
        flaky.afterAcquire = null;
        taken.complete();
        return answer.future;
      };
      return (taken.future, answer);
    }

    void answerSoon(Completer<void> answer) =>
        Timer(const Duration(milliseconds: 50), answer.complete);

    test('a retry of transaction(attempts:)', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
      await app!.run(() async {
        final (taken, answer) = holdFirstAnswer();
        late Future<void> first;
        var attempts = 0;
        await DB.transaction(() async {
          if (++attempts == 1) {
            first = Queue.manager.push(job, afterCommit: true);
            await taken;
            throw SqliteException(extendedResultCode: 5, message: 'busy');
          }
          answerSoon(answer);
          await Queue.manager.push(job, afterCommit: true);
        }, attempts: 2);
        await first;
        expect(attempts, 2);
        expect(await Queue.size(), 1);
        // Still pending: the second attempt holds the lock.
        expect(await Queue.push(job), isNull);
      });
    });

    test('its release still running', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
      await app!.run(() async {
        final (taken, answer) = holdFirstAnswer();
        flaky.beforeRelease = () {
          flaky.beforeRelease = null;
          return Future<void>.delayed(const Duration(milliseconds: 50));
        };
        late Future<void> first;
        await expectLater(
          DB.transaction(() async {
            first = Queue.manager.push(job, afterCommit: true);
            await taken;
            throw StateError('abort');
          }),
          throwsStateError,
        );
        answer.complete();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await DB.transaction(() => Queue.manager.push(job, afterCommit: true));
        await first;
        expect(await Queue.size(), 1);
      });
    });

    test('a savepoint whose error the parent caught', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
      await app!.run(() async {
        final (taken, answer) = holdFirstAnswer();
        late Future<void> first;
        await DB.transaction(() async {
          await expectLater(
            DB.transaction(() async {
              first = Queue.manager.push(job, afterCommit: true);
              await taken;
              throw StateError('abort');
            }),
            throwsStateError,
          );
          answerSoon(answer);
          await Queue.manager.push(job, afterCommit: true);
        });
        await first;
        expect(await Queue.size(), 1);
      });
    });

    for (final again in ['in a transaction', 'outside one']) {
      test('a timeout, then a push $again', () async {
        await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
        await app!.run(() async {
          final (_, answer) = holdFirstAnswer();
          late Future<void> first;
          await expectLater(
            DB
                .transaction(
                  () => first = Queue.manager.push(job, afterCommit: true),
                  timeout: const Duration(milliseconds: 50),
                )
                // Not held up by the store that has not answered.
                .timeout(const Duration(seconds: 2)),
            throwsA(isA<TransactionTimeoutException>()),
          );
          answerSoon(answer);
          if (again == 'outside one') {
            expect(await Queue.push(job), isNotNull);
          } else {
            await DB.transaction(
              () => Queue.manager.push(job, afterCommit: true),
            );
          }
          await first;
          expect(await Queue.size(), 1);
        });
      });
    }

    for (final nested in [false, true]) {
      test(
        'a lock in the database of the ${nested ? 'savepoint' : 'transaction'}'
        ': given back by a query that can still run',
        () async {
          await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
          await app!.run(() async {
            await App.make<Migrator>().run();
            flaky.inner = DatabaseStore(DB.manager);
            final spy = Log.spy();
            final (taken, answer) = holdFirstAnswer();
            late Future<void> first;
            Future<void> twice() async {
              await expectLater(
                DB.transaction(() async {
                  first = Queue.manager.push(job, afterCommit: true);
                  await taken;
                  throw StateError('abort');
                }),
                throwsStateError,
              );
              answerSoon(answer);
              await Queue.manager.push(job, afterCommit: true);
            }

            await (nested ? DB.transaction(twice) : twice()).timeout(
              const Duration(seconds: 5),
            );
            await first;
            expect(await Queue.size(), 1);
            expect(spy.matching(LogLevel.error), isEmpty);
          });
        },
      );
    }

    test('its lock queued behind a nested call that hangs past the '
        'timeout', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'database'});
      await app!.run(() async {
        await App.make<Migrator>().run();
        final hung = Completer<void>();
        await expectLater(
          DB.transaction(() async {
            Queue.dispatch(job).ignore();
            await DB.transaction(() => hung.future);
          }, timeout: const Duration(milliseconds: 50)),
          throwsA(isA<TransactionTimeoutException>()),
        );
        final next = DB.transaction(
          () => Queue.manager.push(job, afterCommit: true),
        );
        await next.timeout(const Duration(seconds: 2));
        expect(await Queue.size(), 1);
        hung.complete();
      });
    });

    test('its release waiting for the COMMIT of the parent', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'}, true);
      await app!.run(() async {
        final (taken, answer) = holdFirstAnswer();
        final committing = Completer<void>();
        final commit = Completer<void>();
        late Future<void> first;
        final parent = DB.transaction(() async {
          await expectLater(
            DB.transaction(() async {
              first = Queue.manager.push(job, afterCommit: true);
              await taken;
              throw StateError('abort');
            }),
            throwsStateError,
          );
          gated!.beforeCommit = () {
            committing.complete();
            return commit.future;
          };
        });
        // Another request.
        final other = committing.future.then((_) => Queue.push(job));
        await committing.future;
        answer.complete();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        commit.complete();
        await parent;
        await first;
        expect(await other, isNotNull);
        expect(await Queue.size(), 1);
      });
    });

    for (final where in ['in a transaction', 'outside one']) {
      test('a push $where that waits for it stops when its request is '
          'cancelled, and the lock is given back', () async {
        await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
        await app!.run(() async {
          final (taken, answer) = holdFirstAnswer();
          late Future<void> first;
          await expectLater(
            DB.transaction(() async {
              first = Queue.manager.push(job, afterCommit: true);
              await taken;
              throw StateError('abort');
            }),
            throwsStateError,
          );
          final token = CancellationToken();
          final second = token.run(
            () => where == 'outside one'
                ? Queue.push(job)
                : DB.transaction(
                    () => Queue.manager.push(job, afterCommit: true),
                  ),
          );
          Object? ended;
          final settled = second.then<void>(
            (_) => ended = 'no error',
            onError: (Object error) => ended = error,
          );
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(ended, isNull, reason: 'it waits');
          token.cancel('the request timed out');
          await settled.timeout(const Duration(seconds: 2));
          expect(ended, isA<OperationCancelledException>());
          expect(token.listenerCount, 0);

          // The store answers at last: a job of another request is queued.
          answer.complete();
          await first;
          expect(await Queue.push(job), isNotNull);
          expect(await Queue.size(), 1);
        });
      });
    }

    for (final awaited in [true, false]) {
      test('a request cancelled while its own ${awaited ? '' : 'un-awaited '}'
          'push takes the lock', () async {
        await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
        await app!.run(() async {
          final (taken, answer) = holdFirstAnswer();
          final token = CancellationToken();
          late Future<void> push;
          final request = token.run(
            () => DB.transaction(() async {
              push = Queue.manager.push(job, afterCommit: true);
              if (awaited) {
                await push;
              }
            }),
          );
          await taken;
          token.cancel('the request timed out');
          // The cancel, not the StateError of a body that returned early,
          // and at once: not when the store answers.
          await expectLater(
            request.timeout(const Duration(seconds: 2)),
            throwsA(isA<OperationCancelledException>()),
          );
          answer.complete();
          await push;
          expect(await Queue.size(), 0);
          expect(await Queue.push(job), isNotNull, reason: 'the lock is free');
        });
      });
    }

    test('a store that never answers: the next push fails instead of '
        'waiting for ever or being skipped', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
      await app!.run(() async {
        final (taken, _) = holdFirstAnswer();
        final committed = <String>[];
        await expectLater(
          DB.transaction(() async {
            Queue.manager.push(job, afterCommit: true).ignore();
            await taken;
            throw StateError('abort');
          }),
          throwsStateError,
        );
        // The wait's own timer, without its ten seconds.
        await runZoned(
          () => expectLater(
            DB.transaction(() async {
              await DB.manager.afterCommit(() => committed.add('committed'));
              await Queue.manager.push(job, afterCommit: true);
            }),
            throwsA(isA<TimeoutException>()),
          ),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) =>
                parent.createTimer(
                  zone,
                  duration == const Duration(seconds: 10)
                      ? const Duration(milliseconds: 20)
                      : duration,
                  callback,
                ),
          ),
        );
        expect(committed, isEmpty);
        expect(await Queue.size(), 0);
      });
    });

    test('a push of a transaction still open is still a duplicate', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
      await app!.run(() async {
        final (taken, answer) = holdFirstAnswer();
        final first = DB.transaction(
          () => Queue.manager.push(job, afterCommit: true),
        );
        await taken;
        expect(
          await Queue.push(job).timeout(const Duration(seconds: 2)),
          isNull,
        );
        answer.complete();
        await first;
        expect(await Queue.size(), 1);
      });
    });
  }, timeout: const Timeout(Duration(seconds: 15)));

  // The key used to stay behind for `uniqueFor` when the store had taken it
  // and only its answer was lost.
  group('an error while a lock is taken gives its key back', () {
    const job = Plain('unique');

    /// The next acquire throws, once it is [when]'s turn. With [taken] the
    /// store has the key by then, and only its answer is lost.
    void failNext({bool taken = false, Future<void>? when}) {
      Future<void> hook() async {
        flaky.beforeAcquire = flaky.afterAcquire = null;
        await when;
        throw const SocketException('Connection reset');
      }

      taken ? flaky.afterAcquire = hook : flaky.beforeAcquire = hook;
    }

    for (final taken in [false, true]) {
      final how = taken ? 'its answer lost' : 'refused';
      test('of a push ($how)', () async {
        await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
        await app!.run(() async {
          failNext(taken: taken);
          await expectLater(Queue.push(job), throwsA(isA<SocketException>()));
          expect(await Queue.push(job), isNotNull);
        });
      });

      test('of a push in a transaction ($how)', () async {
        await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
        await app!.run(() async {
          failNext(taken: taken);
          await expectLater(
            DB.transaction(() => Queue.manager.push(job, afterCommit: true)),
            throwsA(isA<SocketException>()),
          );
          expect(await Queue.push(job), isNotNull);
        });
      });
    }

    test('also when the transaction ended with it: the push fails at once, '
        'and so does its transaction', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
      await app!.run(() async {
        flaky.beforeAcquire = () async {
          flaky.beforeAcquire = null;
          // As a deadlock does on MySQL: the transaction is gone, and with
          // it the savepoint the lock was being taken in.
          await DB.transaction(() async {
            await DB.unprepared('ROLLBACK');
            throw const SocketException('Connection reset');
          });
        };
        await expectLater(
          DB
              .transaction(() => Queue.manager.push(job, afterCommit: true))
              .timeout(const Duration(seconds: 2)),
          throwsA(
            isA<Exception>().having(
              (e) => e,
              'type',
              isNot(isA<TimeoutException>()),
            ),
          ),
        );
        expect(await Queue.push(job), isNotNull);
      });
    });

    for (final taken in [false, true]) {
      final how = taken ? 'its answer lost' : 'refused';
      test('of a push whose transaction timed out meanwhile, with the locks '
          'in its database ($how)', () async {
        await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
        await app!.run(() async {
          await App.make<Migrator>().run();
          flaky.inner = DatabaseStore(DB.manager);
          final spy = Log.spy();
          final answer = Completer<void>();
          failNext(taken: taken, when: answer.future);
          late Future<void> push;
          await expectLater(
            DB.transaction(
              () => push = Queue.manager.push(job, afterCommit: true),
              timeout: const Duration(milliseconds: 50),
            ),
            throwsA(isA<TransactionTimeoutException>()),
          );
          answer.complete();
          await expectLater(push, throwsA(isA<SocketException>()));
          // The body's own error, which its transaction no longer waits
          // for; none of giving the key back.
          expect(spy.matching(LogLevel.error).map((record) => record.error), [
            isA<SocketException>(),
          ]);
          expect(await Queue.push(job), isNotNull);
        });
      });

      test('of WithoutOverlapping: the next attempt runs ($how)', () async {
        await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
        await app!.run(() async {
          await Queue.push(const Alone());
          failNext(taken: taken);
          final worker = QueueWorker(Queue.manager);
          const options = WorkerOptions(stopWhenEmpty: true, tries: 2);
          await worker.run(options);
          expect(log, isEmpty);
          Clock.travel(const Duration(seconds: 5));
          addTearDown(Clock.restore);
          await worker.run(options);
          expect(log, ['alone']);
        });
      });
    }
  }, timeout: const Timeout(Duration(seconds: 15)));

  group('a lock store that is down', () {
    test('does not use up the tries of a WithoutOverlapping job: each waits, '
        'and none counts as an exception of the job', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
      Clock.travelTo(DateTime.utc(2027, 1, 4, 7, 30));
      addTearDown(Clock.restore);
      await app!.run(() async {
        var asked = 0;
        flaky.beforeAcquire = () {
          asked++;
          throw const SocketException('Connection refused');
        };
        await Queue.push(const Patient());
        Future<void> work() =>
            QueueWorker(Queue.manager)
                .run(const WorkerOptions(stopWhenEmpty: true));
        // Forty minutes, a worker that looks every ten seconds.
        for (var i = 0; i < 240; i++) {
          await work();
          Clock.travel(const Duration(seconds: 10));
        }
        expect(log, isEmpty);
        expect(await Queue.manager.processor.failedJobs.all(), isEmpty);
        // 5, 10, 20 and 40 seconds, then a minute each.
        expect(asked, inInclusiveRange(35, 50));

        flaky.beforeAcquire = null;
        Clock.travel(const Duration(minutes: 1));
        await work();
        expect(log, ['patient']);
        expect(await Queue.manager.processor.failedJobs.all(), isEmpty);
      });
    });

    test('when a WithoutOverlapping job ends does not run it again', () async {
      await boot({'QUEUE_UNIQUE_LOCK_STORE': 'flaky'});
      await app!.run(() async {
        final spy = Log.spy();
        flaky.beforeRelease = () =>
            throw const SocketException('Connection refused');
        await Queue.push(const Patient());
        await QueueWorker(Queue.manager)
            .run(const WorkerOptions(stopWhenEmpty: true));
        expect(log, ['patient']);
        expect(await Queue.size(), 0);
        expect(
          spy.matching(LogLevel.warning).map((record) => record.message),
          contains(contains('could not be released')),
        );
      });
    });
  });

  group('a push that fails', () {
    test('releases the unique lock', () async {
      await boot();
      await app!.run(() async {
        unreliable.refusePush = true;
        await expectLater(
          Queue.push(const Plain('unique'), connection: 'unreliable'),
          throwsA(isA<SocketException>()),
        );
        expect(await Queue.push(const Plain('unique')), isNotNull);
      });
    });

    test('keeps the debounced dispatch already queued', () async {
      await boot();
      await app!.run(() async {
        await Queue.push(const Saved(1), connection: 'unreliable');
        unreliable.refusePush = true;
        await expectLater(
          Queue.push(const Saved(2), connection: 'unreliable'),
          throwsA(isA<SocketException>()),
        );
        unreliable.refusePush = false;
        final clock = DateTime.now().add(const Duration(seconds: 2));
        Clock.travelTo(clock);
        addTearDown(Clock.restore);
        await QueueWorker(Queue.manager).run(
          const WorkerOptions(connection: 'unreliable', stopWhenEmpty: true),
        );
        expect(log, ['saved:1']);
      });
    });
  });

  test('listeners of one priority run in registration order', () async {
    final events = EventDispatcher();
    final order = <int>[];
    for (var i = 0; i < 40; i++) {
      events.listen<String>((_) => order.add(i));
    }
    events.listen<String>((_) => order.add(-1), priority: 10);
    events.listen<String>((_) => order.add(100), priority: -1);
    await events.dispatch('go');
    expect(order, [-1, for (var i = 0; i < 40; i++) i, 100]);
  });

  test('a unique-lock store of one isolate cannot serve several', () async {
    for (final options in const [
      ServeOptions(isolates: 2, port: 0),
      ServeOptions(embedQueue: true, port: 0),
    ]) {
      // An application each: a start that is refused releases it.
      await boot({
        'QUEUE_CONNECTION': 'database',
        'QUEUE_UNIQUE_LOCK_STORE': 'memory',
      });
      await expectLater(
        app!.serve(options: options),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('QUEUE_UNIQUE_LOCK_STORE=memory'),
          ),
        ),
      );
    }
  });

  group('DatabaseQueue LISTEN', () {
    late FakeNotifying driver;
    late DatabaseManager db;

    setUp(() {
      driver = FakeNotifying();
      db = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'fake',
          connections: {
            'fake': ConnectionConfig(driver: 'fake', database: 'fake'),
          },
        ),
        drivers: {'fake': (_, _) => driver},
      );
    });

    test('a database down at start is listened to once it is back', () async {
      final queue = DatabaseQueue(db, listenRetry: Duration.zero);
      addTearDown(queue.stopWaiting);
      driver.down = true;
      await queue.waitForWork(['default'], Duration.zero);
      expect(driver.listens, isEmpty);

      driver.down = false;
      final waiting = queue.waitForWork(['default'], const Duration(hours: 1));
      await Future<void>.delayed(Duration.zero);
      expect(driver.listens, hasLength(1));
      driver.listens.single.add('default');
      await waiting;
    });

    test(
      'a server that does not answer does not make the wait longer',
      () async {
        final queue = DatabaseQueue(db);
        final silent = driver.silent = Completer();
        await queue
            .waitForWork(['default'], const Duration(milliseconds: 50))
            .timeout(const Duration(seconds: 5));

        // The next wait has the connection, once it is there.
        final waiting = queue.waitForWork([
          'default',
        ], const Duration(hours: 1));
        silent.complete();
        await pumpEventQueue();
        driver.listens.single.add('default');
        await waiting.timeout(const Duration(seconds: 5));
        await queue.stopWaiting();
        expect(driver.listens.single.hasListener, isFalse);
      },
    );

    test('nor does it leave a LISTEN to a worker that has stopped', () async {
      final queue = DatabaseQueue(db);
      final silent = driver.silent = Completer();
      final waiting = queue.waitForWork([
        'default',
      ], const Duration(milliseconds: 50));
      await queue.stopWaiting();
      silent.complete();
      await waiting;
      await pumpEventQueue();
      expect(driver.listens.where((listen) => listen.hasListener), isEmpty);

      // A worker that starts again listens again.
      unawaited(queue.waitForWork(['default'], Duration.zero));
      await pumpEventQueue();
      expect(driver.listens.last.hasListener, isTrue);
      await queue.stopWaiting();
    });

    test('an answer after listenRetry is too late, and the server is asked '
        'again', () async {
      final queue = DatabaseQueue(
        db,
        listenRetry: const Duration(milliseconds: 100),
      );
      addTearDown(queue.stopWaiting);
      final silent = driver.silent = Completer();
      await queue.waitForWork(['default'], const Duration(milliseconds: 300));
      silent.complete();
      await pumpEventQueue();
      expect(driver.listens.where((listen) => listen.hasListener), isEmpty);
      await queue.waitForWork(['default'], const Duration(milliseconds: 300));
      expect(
        driver.listens.where((listen) => listen.hasListener),
        hasLength(1),
      );
    });

    test(
      'a stream that cannot be listened to is a LISTEN that failed',
      () async {
        driver.same = true;
        final queue = DatabaseQueue(db);
        await queue.waitForWork(['default'], Duration.zero);
        await queue.stopWaiting();
        await queue.waitForWork(['default'], Duration.zero);
        await pumpEventQueue();
        await queue.stopWaiting();
      },
    );

    test('a worker that has stopped waits for no answer', () async {
      final timers = <Timer>[];
      driver.silent = Completer();
      await runZoned(
        () async {
          final queue = DatabaseQueue(db);
          await queue.waitForWork(['default'], Duration.zero);
          await queue.stopWaiting();
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            timers.add(timer);
            return timer;
          },
        ),
      );
      expect(timers, isNotEmpty);
      expect(timers.where((timer) => timer.isActive), isEmpty);
    });

    test('a dropped LISTEN is opened again after listenRetry', () async {
      final queue = DatabaseQueue(db, listenRetry: Duration.zero);
      addTearDown(queue.stopWaiting);
      await queue.waitForWork(['default'], Duration.zero);
      expect(driver.listens, hasLength(1));
      await driver.listens.single.close();
      await Future<void>.delayed(Duration.zero);

      final waiting = queue.waitForWork(['default'], const Duration(hours: 1));
      await Future<void>.delayed(Duration.zero);
      expect(driver.listens, hasLength(2));
      driver.listens.last.add('default');
      await waiting;
    });

    test('within listenRetry the wait sleeps instead', () async {
      final queue = DatabaseQueue(db);
      addTearDown(queue.stopWaiting);
      await queue.waitForWork(['default'], Duration.zero);
      await driver.listens.single.close();
      await Future<void>.delayed(Duration.zero);
      await queue.waitForWork(['default'], Duration.zero);
      expect(driver.listens, hasLength(1));
    });
  });
}
