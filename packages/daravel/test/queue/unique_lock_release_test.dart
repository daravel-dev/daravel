import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Runs in the job, by its number.
final Map<int, Future<void> Function()> during = {};
final List<int> ran = [];

final class Report extends Job {
  const Report(this.number);
  final int number;
  @override
  String get jobName => 'report';
  @override
  String get uniqueId => number < 10 ? 'daily' : 'report $number';
  @override
  Duration get uniqueFor => const Duration(hours: 8);
  @override
  int get tries => 1;
  @override
  Map<String, Object?> toJson() => {'number': number};
  @override
  Future<void> handle(JobContext ctx) async {
    ran.add(number);
    await during[number]?.call();
  }
}

/// A lock store that can be out of reach.
final class _Locks implements CacheStore {
  final MemoryStore _inner = MemoryStore();
  bool down = false;

  /// The locks whose part of the store takes none back: it fails, or, when it
  /// is [silent], does not answer.
  RegExp? broken;
  bool silent = false;

  /// How many of the next releases fail, and how many have failed so far
  /// because the store was [broken].
  int failing = 0;
  int refused = 0;

  /// The locks that were asked for, with the prefix of the store.
  final List<String> asked = [];
  String get first => asked.first;

  /// Whether it goes away once it has taken a lock, before it says so.
  bool losesAnswer = false;

  /// Until when a release waits, and a try to take a lock.
  Completer<void>? stalls;
  Completer<void>? holds;

  T _ask<T>(T Function() answer) =>
      down ? throw StateError('the lock store is down') : answer();

  @override
  StateScope get scope => _inner.scope;
  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    asked.add(name);
    await holds?.future;
    final taken = _ask(() => _inner.acquireLock(name, owner, ttl));
    if (losesAnswer) {
      down = true;
      throw StateError('the lock store went away');
    }
    return taken;
  }

  @override
  Future<bool> releaseLock(String name, String owner) async {
    await stalls?.future;
    if (failing > 0) {
      failing--;
      throw StateError('the lock store is still away');
    }
    if (broken?.hasMatch(name) ?? false) {
      await (silent ? Completer<void>().future : null);
      refused++;
      throw StateError('this part of the lock store is down');
    }
    return _ask(() => _inner.releaseLock(name, owner));
  }

  /// Whether another process gets the lock of [id].
  Future<bool> takes(String id) => _inner.acquireLock(
    asked.firstWhere((name) => name.endsWith(id)),
    'other',
    const Duration(hours: 1),
  );

  @override
  Future<void> forceReleaseLock(String name) =>
      _ask(() => _inner.forceReleaseLock(name));

  @override
  Object? noSuchMethod(Invocation invocation) => Function.apply(
    switch (invocation.memberName) {
      #get => _inner.get,
      #put => _inner.put,
      #forget => _inner.forget,
      _ => throw UnimplementedError('${invocation.memberName}'),
    },
    invocation.positionalArguments,
    invocation.namedArguments,
  );
}

/// A cache store whose locks alone are in the database.
final class _Split extends ServiceProvider {
  @override
  void boot(Container container) => container.make<CacheManager>().extend(
    'split',
    MemoryStore.new,
    lockStore: DatabaseStore(container.make<DatabaseManager>()),
  );
}

/// A queue whose worker dies as it removes a job.
final class _Dying implements QueueDriver {
  final MemoryQueue _inner = MemoryQueue();
  bool dies = false;

  /// What a push does before it fails.
  void Function()? refuses;

  /// Whether the job is on the queue all the same: only the answer is lost.
  bool queuesAnyway = false;

  @override
  String get name => 'dying';
  @override
  StateScope get scope => _inner.scope;
  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) async {
    if (refuses case final refuses?) {
      refuses();
      if (queuesAnyway) {
        await _inner.push(payload, queue: queue, delay: delay);
      }
      throw StateError('the queue is down');
    }
    return _inner.push(payload, queue: queue, delay: delay);
  }

  @override
  Future<QueuedJob?> pop(String queue) => _inner.pop(queue);
  @override
  Future<void> release(QueuedJob job, Duration delay) =>
      _inner.release(job, delay);
  @override
  Future<void> delete(QueuedJob job) =>
      dies ? throw StateError('the worker was killed') : _inner.delete(job);
  @override
  Future<int> size(String queue) => _inner.size(queue);
  @override
  Future<Duration?> oldestWait(String queue) => _inner.oldestWait(queue);
  @override
  Future<int> clear(String queue) => _inner.clear(queue);
}

/// The lock of a unique job that is done is given back, whatever happens to
/// the worker or the store then: one left behind skips every dispatch of
/// that id until `uniqueFor` ends, a year by default.
void main() {
  late Application app;
  late _Locks locks;
  late _Dying dying;
  late MemoryHandler log;

  Future<void> boot(String queue, {String store = 'flaky'}) async {
    ran.clear();
    during.clear();
    locks = _Locks();
    dying = _Dying();
    log = MemoryHandler();
    app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'QUEUE_CONNECTION': queue,
          'QUEUE_UNIQUE_LOCK_STORE': store,
          'CACHE_STORE': 'memory',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': ':memory:',
        })
        .withJobs([
          JobDefinition('report', (json) => Report(json['number']! as int)),
        ])
        .withCacheStore('flaky', (_) => locks)
        .withProviders([_Split()])
        .create();
    await app.boot();
    app.container.make<Logger>().addHandler(log);
    await app.run(() async {
      Queue.manager.extend('dying', () => dying);
      final schema = await Schema.builder();
      await const CreateJobsTable().up(schema);
      await const CreateCacheTable().up(schema);
    });
    addTearDown(() async {
      Clock.restore();
      await app.shutdown();
    });
  }

  Future<Object?> push(int number) => app.run(() => Queue.push(Report(number)));
  Future<bool> workOne() => app.run(
    () =>
        QueueWorker(Queue.manager)
            .runNextJob(Queue.connection(), const WorkerOptions()),
  );
  List<LogRecord> told(LogLevel level) => [
    for (final record in log.records)
      if (record.level == level) record,
  ];

  test('a worker that dies as it removes the job: the id is free', () async {
    await boot('dying');
    await push(1);
    dying.dies = true;
    await workOne();
    dying.dies = false;
    expect(ran, [1]);
    expect(await push(2), isNotNull);
  });

  group('a push fails and the store is down then:', () {
    /// Whether another process gets the lock.
    Future<bool> isFree([String? id]) async {
      await pumpEventQueue();
      final key = locks.asked.firstWhere((name) => name.endsWith(id ?? ''));
      if (!await locks.acquireLock(key, 'other', const Duration(hours: 1))) {
        return false;
      }
      return locks.releaseLock(key, 'other');
    }

    Future<void> outage() async {
      dying.refuses = () => locks.down = true;
      await expectLater(push(1), throwsStateError);
      locks.down = false;
      dying.refuses = null;
      expect(await isFree(), isFalse);
    }

    setUp(() => boot('dying'));

    test('the next dispatch of the id is queued', () async {
      await outage();
      expect(await push(2), isNotNull);
      expect(await push(3), isNull, reason: 'the second one has the lock');
      expect(await isFree(), isFalse);
      await workOne();
      expect(ran, [2]);
      expect(await isFree(), isTrue);
    });

    test('the job of the push that failed is on the queue all the same: it '
        'leaves the lock of the next dispatch alone', () async {
      dying.queuesAnyway = true;
      await outage();
      expect(await push(2), isNotNull);
      await workOne();
      expect(ran, [1]);
      expect(await isFree(), isFalse, reason: 'the second one still waits');
      expect(await push(3), isNull);
      await workOne();
      expect(ran, [1, 2]);
      expect(await isFree(), isTrue);
    });

    test('so it is when the answer of the store was lost', () async {
      locks.losesAnswer = true;
      await expectLater(push(1), throwsStateError);
      locks
        ..losesAnswer = false
        ..down = false;
      expect(await isFree(), isFalse);
      expect(await push(2), isNotNull);
      expect(await push(3), isNull);
    });

    test('the push whose answer was lost ends when its lock is given '
        'back', () async {
      final stalls = locks.stalls = Completer<void>();
      locks.losesAnswer = true;
      var ended = false;
      final first = expectLater(
        push(1).whenComplete(() => ended = true),
        throwsStateError,
      );
      await pumpEventQueue();
      expect(ended, isFalse);
      locks
        ..losesAnswer = false
        ..down = false;
      stalls.complete();
      await first;
      expect(await isFree(), isTrue);
    });

    test('a dispatch of the id that comes while that lock is given back waits '
        'for it', () async {
      final stalls = locks.stalls = Completer<void>();
      locks.losesAnswer = true;
      final first = expectLater(push(1), throwsStateError);
      await pumpEventQueue();
      locks
        ..losesAnswer = false
        ..down = false;
      final second = push(2);
      await pumpEventQueue();
      stalls.complete();
      await first;
      expect(await second, isNotNull);
      expect(await push(3), isNull);
    });

    test('a release that fails after the next dispatch has given the lock back '
        'changes nothing', () async {
      final stalls = locks.stalls = Completer<void>();
      dying.refuses = () {};
      final first = expectLater(push(1), throwsStateError);
      await pumpEventQueue();
      locks.stalls = null;
      dying.refuses = null;
      expect(await push(2), isNotNull);
      locks.failing = 1;
      stalls.complete();
      await first;
      locks.broken = RegExp('');
      expect(await push(3), isNull, reason: 'nothing is left to give back');
      expect(locks.refused, 0);
    });

    test('so it is after a thousand dispatches of the id that failed, and for '
        'an id that came after them', () async {
      locks.losesAnswer = true;
      await expectLater(push(1), throwsStateError);
      for (var i = 0; i < 1000; i++) {
        await expectLater(push(2), throwsStateError);
      }
      locks.down = false;
      await expectLater(push(10), throwsStateError);
      locks
        ..losesAnswer = false
        ..down = false;
      expect(await push(3), isNotNull);
      expect(await push(10), isNotNull);
    });

    test('a try that fails leaves each of a thousand locks to the next '
        'dispatch of its id', () async {
      locks.broken = RegExp('');
      dying.refuses = () {};
      for (var id = 10; id < 1010; id++) {
        await expectLater(push(id), throwsStateError);
      }
      final refused = locks.refused;
      while (locks.refused == refused) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await workOne();
        await pumpEventQueue();
      }
      locks.broken = null;
      dying.refuses = null;
      for (var id = 10; id < 1010; id++) {
        expect(await push(id), isNotNull, reason: 'report $id');
      }
    });

    test('two dispatches of an id fail at once, and the store takes back only '
        'the lock of the second: the next one is queued', () async {
      // A try that failed just now: none for a second.
      locks.broken = RegExp('report 10');
      dying.refuses = () {};
      await expectLater(push(10), throwsStateError);
      await expectLater(push(11), throwsStateError);
      await pumpEventQueue();
      dying.refuses = null;

      final stalls = locks.stalls = Completer<void>();
      locks.losesAnswer = true;
      final both = [
        for (final number in [1, 2])
          expectLater(push(number), throwsStateError),
      ];
      await pumpEventQueue();
      locks
        ..losesAnswer = false
        ..down = false
        ..failing = 1;
      stalls.complete();
      await Future.wait(both);
      expect(await isFree('daily'), isFalse);
      expect(await push(3), isNotNull);
    });

    test('so it is when the store takes back only that of the first, and the '
        'second has the lock', () async {
      final acquires = locks.holds = Completer<void>();
      final second = expectLater(push(2), throwsStateError);
      await pumpEventQueue();
      locks
        ..holds = null
        ..down = true;
      final stalls = locks.stalls = Completer<void>();
      final first = expectLater(push(1), throwsStateError);
      await pumpEventQueue();
      locks
        ..stalls = null
        ..down = false
        ..failing = 1;
      dying.refuses = () {};
      acquires.complete();
      await second;
      dying.refuses = null;
      stalls.complete();
      await first;
      expect(await isFree(), isFalse);
      expect(await push(3), isNotNull);
    });

    test('the push of another job gives it back', () async {
      await outage();
      await push(10);
      expect(await isFree(), isTrue);
    });

    test('a worker that looks for a job gives it back', () async {
      await outage();
      expect(await workOne(), isFalse);
      expect(await isFree(), isTrue);
    });

    for (final (minutes, freed) in [(50, true), (61, false)]) {
      test('after $minutes minutes it is ${freed ? '' : 'not '}tried again, '
          'and a second after a try that failed', () async {
        Clock.fake(DateTime.utc(2026, 12, 23, 8));
        await outage();
        locks.down = true;
        await workOne();
        await pumpEventQueue();
        locks.down = false;
        await workOne();
        expect(await isFree(), isFalse, reason: 'too soon');
        Clock.travel(Duration(minutes: minutes));
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        await workOne();
        expect(await isFree(), freed);
      });
    }

    test('the hour in which it is tried is not begun anew by a try', () async {
      Clock.fake(DateTime.utc(2026, 12, 23, 8));
      await outage();
      locks.down = true;
      Clock.travel(const Duration(minutes: 40));
      await workOne();
      await pumpEventQueue();
      locks.down = false;
      Clock.travel(const Duration(minutes: 21));
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await workOne();
      expect(await isFree(), isFalse);
    });

    test('a later owner keeps the lock', () async {
      await outage();
      await locks.forceReleaseLock(locks.first);
      expect(
        await locks.acquireLock(locks.first, 'other', const Duration(hours: 1)),
        isTrue,
      );
      await push(10);
      await pumpEventQueue();
      expect(await push(2), isNull);
    });

    test('the next dispatch of the id fails after five seconds without an '
        'answer, and the one after it is queued', () async {
      await outage();
      final stalls = locks.stalls = Completer<void>();
      await expectLater(
        push(2).timeout(const Duration(seconds: 15), onTimeout: () => 'waits'),
        throwsA(isA<TimeoutException>()),
      );
      locks.stalls = null;
      stalls.complete();
      expect(await push(3), isNotNull);
      await workOne();
      expect(ran, [3]);
      expect(await isFree(), isTrue);
    });

    test('a try without an answer is not the last', () async {
      await outage();
      locks.stalls = Completer<void>();
      await workOne();
      locks.stalls = null;
      await Future<void>.delayed(const Duration(milliseconds: 5100));
      expect(await isFree(), isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await workOne();
      expect(await isFree(), isTrue);
    });

    test('a dispatch of the id that comes during a try waits for it', () async {
      await outage();
      final stalls = locks.stalls = Completer<void>();
      await workOne();
      final second = push(2);
      await pumpEventQueue();
      stalls.complete();
      expect(await second, isNotNull);
      expect(await push(3), isNull);
    });

    for (final silent in [false, true]) {
      test(
        'one lock that the store ${silent ? 'does not answer for' : 'does '
                  'not take back'} leaves the others their try',
        () async {
          locks.broken = RegExp('');
          dying.refuses = () {};
          await expectLater(push(1), throwsStateError);
          await expectLater(push(10), throwsStateError);
          locks
            ..broken = RegExp('daily')
            ..silent = silent;
          await Future<void>.delayed(const Duration(milliseconds: 1100));
          await workOne();
          expect(await isFree('report 10'), isTrue);
          expect(await locks.takes('daily'), isFalse);
        },
      );
    }
  });

  for (final silent in [false, true]) {
    test('the locks of two finished jobs are left, and the store '
        '${silent ? 'does not answer for' : 'does not take back'} the one: '
        'the other is given back', () async {
      await boot('database');
      await push(1);
      await push(10);
      during[1] = () async => locks.broken = RegExp('');
      await workOne();
      await workOne(); // Tries the first one again.
      expect(ran, [1, 10]);
      locks
        ..broken = RegExp('daily')
        ..silent = silent;
      await Future<void>.delayed(const Duration(milliseconds: 2100));
      await workOne();
      await pumpEventQueue();
      expect(await push(10), isNotNull);
      expect(await push(2), isNull);
      if (silent) {
        return;
      }
      locks.broken = null;
      await Future<void>.delayed(const Duration(milliseconds: 4100));
      await workOne();
      await pumpEventQueue();
      expect(await push(2), isNotNull);
    });
  }

  for (final fails in [false, true]) {
    test('the store is down as the job ${fails ? 'fails' : 'is done'}: it is '
        'removed, one warning, and its lock is released later', () async {
      await boot('database');
      await push(1);
      during[1] = () async {
        locks.down = true;
        if (fails) {
          throw StateError('no report');
        }
      };
      expect(await workOne(), isTrue);
      expect(await app.run(() => Queue.connection().size('default')), 0);
      expect(
        await app.run(() => Queue.manager.processor.failedJobs.all()),
        hasLength(fails ? 1 : 0),
      );
      final warning = told(.warning)
          .where((record) => record.message.contains('unique lock'))
          .single;
      expect(warning.context, {
        'job': 'Report',
        'unique_key': 'laravel_unique_job:Report:daily',
      });

      locks.down = false;
      expect(await push(2), isNull);
      await workOne();
      await pumpEventQueue();
      expect(await push(3), isNotNull);
    });
  }

  test(
    'a job that outlived its lock leaves the one of a later dispatch',
    () async {
      await boot('memory');
      Clock.fake(DateTime.utc(2026, 12, 23, 8));
      await push(1);
      during[1] = () async {
        Clock.travel(const Duration(hours: 9));
        expect(await push(2), isNotNull);
      };
      await workOne();
      expect(await push(3), isNull);
    },
  );

  test('a payload without the owner, from 1.30, still frees its id', () async {
    await boot('memory');
    await push(1);
    await app.run(() async {
      final queue = Queue.connection();
      final job = (await queue.pop('default'))!;
      await Queue.manager.processor.process(
        queue,
        QueuedJob(
          id: job.id,
          queue: job.queue,
          payload: JobPayload.fromJson(
            job.payload.toJson()..remove('uniqueOwner'),
          ),
          attempts: 1,
          raw: job.raw,
        ),
      );
    });
    expect(await push(2), isNotNull);
  });

  Future<List<Object?>> owners() => app.run(
    () async => [
      for (final row in await DB.table('cache_locks').get()) row['owner'],
    ],
  );

  /// A push that fails and leaves its lock in the database: its owner.
  Future<Object?> leavesALock(String store) async {
    await boot('dying', store: store);
    await app.run(
      () => DB.statement(
        'CREATE TRIGGER keeps BEFORE DELETE ON cache_locks '
        "BEGIN SELECT RAISE(ABORT, 'read only'); END",
      ),
    );
    dying.refuses = () {};
    await expectLater(push(1), throwsStateError);
    dying.refuses = null;
    final left = (await owners()).single;
    await app.run(() => DB.statement('DROP TRIGGER keeps'));
    return left;
  }

  for (final store in ['database', 'split']) {
    test(
      'a push that failed left its lock in the database ($store): a rollback '
      'of the next dispatch brings it back, and it is given back',
      () async {
        final left = await leavesALock(store);
        List<Object?>? during;
        await app.run(
          () => expectLater(
            DB.transaction(() async {
              await Queue.push(const Report(2));
              during = [
                for (final row in await DB.table('cache_locks').get())
                  row['owner'],
              ];
              throw const FormatException('no');
            }),
            throwsFormatException,
          ),
        );
        expect(during, hasLength(1));
        expect(during, isNot([left]));
        await pumpEventQueue();
        expect(await owners(), isEmpty);
        expect(await push(3), isNotNull);
      },
    );

    for (final (commits, again) in [
      (true, false),
      (false, false),
      (true, true),
      (false, true),
    ]) {
      test(
        'so it is when that was in an inner transaction ($store), and the outer one '
        '${commits ? 'commits' : 'rolls back too'}'
        '${again ? ', with another dispatch of the id' : ''}',
        () async {
          final left = await leavesALock(store);
          const no = FormatException('no');
          final outer = app.run(
            () => DB.transaction(() async {
              await expectLater(
                DB.transaction(() async {
                  await Queue.push(const Report(2));
                  throw no;
                }),
                throwsFormatException,
              );
              if (again) {
                await Queue.push(const Report(3));
              }
              if (!commits) {
                throw no;
              }
            }),
          );
          await (commits ? outer : expectLater(outer, throwsFormatException));
          await pumpEventQueue();
          final queued = [if (commits && again) 3];
          final now = await owners();
          expect(now, hasLength(queued.length));
          expect(now, isNot(contains(left)));
          await workOne();
          expect(ran, queued);
          expect(await push(4), isNotNull);
        },
      );
    }
  }

  test('queue and locks in one database: one transaction', () async {
    await boot('database', store: 'database');
    await push(1);
    final steps = <String>[];
    during[1] = () async {
      DB.manager
        ..listenTransactions((event) => steps.add('${event.runtimeType}'))
        ..listen((query) {
          if (query.sql.startsWith('DELETE')) {
            steps.add(query.sql.split('"')[1]);
          }
        });
    };
    await workOne();
    expect(steps, [
      'DbTransactionBeginning',
      'cache_locks',
      'jobs',
      'DbTransactionCommitted',
    ]);
    expect(await push(2), isNotNull);
  });

  test('queue, failed jobs and locks in one database: the lock goes in the '
      'transaction that records the failure', () async {
    await boot('database', store: 'database');
    await push(1);
    final steps = <String>[];
    during[1] = () async {
      DB.manager
        ..listenTransactions((event) => steps.add('${event.runtimeType}'))
        ..listen((query) {
          if (RegExp('^(DELETE|INSERT)').hasMatch(query.sql)) {
            steps.add(query.sql.split('"')[1]);
          }
        });
      throw StateError('no report');
    };
    await workOne();
    expect(steps.first, 'DbTransactionBeginning');
    expect(steps.last, 'DbTransactionCommitted');
    expect(steps, containsAll(['failed_jobs', 'jobs', 'cache_locks']));
    // The savepoint around the record commits too, before both removals.
    expect(
      steps.sublist(steps.indexOf('DbTransactionCommitted') + 1),
      unorderedEquals(['jobs', 'cache_locks', 'DbTransactionCommitted']),
    );
    expect(await push(2), isNotNull);
  });

  test('the locks of that database cannot be written: the job is removed '
      'all the same', () async {
    await boot('database', store: 'database');
    await push(1);
    during[1] = () => DB.statement('DROP TABLE cache_locks');
    expect(await workOne(), isTrue);
    expect(await app.run(() => Queue.connection().size('default')), 0);
    expect(
      told(.warning).where((record) => record.message.contains('unique lock')),
      hasLength(1),
    );
  });

  test('a lock store that does not answer holds the finished job for five '
      'seconds, no longer', () async {
    await boot('database');
    await push(1);
    during[1] = () async => locks.stalls = Completer<void>();
    final watch = Stopwatch()..start();
    expect(await workOne(), isTrue);
    expect(watch.elapsed, lessThan(const Duration(seconds: 15)));
    expect(await app.run(() => Queue.connection().size('default')), 0);
    locks.stalls!.complete();
    await pumpEventQueue();
    expect(await push(2), isNotNull);
  });

  test('nor does it answer the next try: the one after that gives the lock '
      'back', () async {
    await boot('database');
    await push(1);
    during[1] = () async => locks.stalls = Completer<void>();
    await workOne();
    await workOne(); // Tries again, and hears nothing.
    locks.stalls = null;
    await Future<void>.delayed(const Duration(milliseconds: 5100));
    expect(await push(2), isNull);
    await Future<void>.delayed(const Duration(milliseconds: 2100));
    await workOne();
    await pumpEventQueue();
    expect(await push(3), isNotNull);
  });

  test('a skipped dispatch is told at notice level once an hour', () async {
    await boot('memory');
    Clock.fake(DateTime.utc(2026, 12, 23, 8));
    await push(1);
    for (var number = 2; number < 5; number++) {
      expect(await push(number), isNull);
    }
    expect(told(.notice).single.message, contains('[daily] was not queued'));
    Clock.travel(const Duration(minutes: 61));
    await push(5);
    expect(told(.notice), hasLength(2));
  });
}
