import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<int> ran = [];

/// The [Job.retryUntil] of [Sync].
Duration? window;

/// How [Sync] number N ends: the first of its list, then the next.
final Map<int, List<String>> ends = {};

final class Sync extends Job {
  const Sync(this.number);
  final int number;
  @override
  String get jobName => 'sync';
  @override
  int get tries => 3;
  @override
  Duration? get retryUntil => window;
  @override
  List<Duration> get backoff => const [Duration(hours: 3)];
  @override
  Duration? get debounceFor => const Duration(seconds: 10);
  @override
  Duration? get debounceMaxWait => const Duration(minutes: 1);
  @override
  String get debounceId => 'stock';
  @override
  Map<String, Object?> toJson() => {'number': number};
  @override
  Future<void> handle(JobContext ctx) async {
    ran.add(number);
    final left = ends[number] ?? const [];
    if (left.firstOrNull == 'dispatch') {
      left.removeAt(0);
      await Queue.push(Sync(number + 1));
    }
    switch (left.isEmpty ? 'done' : left.removeAt(0)) {
      case 'throw':
        throw StateError('try again');
      case 'fail':
        ctx.fail();
      case 'release':
        ctx.release(const Duration(hours: 3));
    }
  }
}

/// Names no [Job.debounceId].
final class _Rebuild extends Job {
  const _Rebuild(this.number);
  final int number;
  @override
  String get jobName => 'rebuild';
  @override
  Duration? get debounceFor => const Duration(seconds: 10);
  @override
  Map<String, Object?> toJson() => {'number': number};
  @override
  Future<void> handle(JobContext ctx) async => ran.add(number);
}

/// While [keeps] it forgets nothing; while [down] nothing answers; while [mute] reads are misses and writes
/// fail, as on Redis without a connection.
final class _Failing implements CacheStore {
  final MemoryStore _inner = MemoryStore();
  bool keeps = false;
  bool down = false;
  bool mute = false;

  /// Called once the owner is written.
  void Function()? afterKey;

  @override
  StateScope get scope => _inner.scope;
  @override
  Future<Object?> get(String key) async => down
      ? throw const SocketException('Connection refused')
      : mute
      ? null
      : await _inner.get(key);
  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async {
    if (down || mute) {
      throw const SocketException('Connection refused');
    }
    await _inner.put(key, value, ttl: ttl);
    if (key.contains('laravel_debounced_job:') && key.endsWith(':stock')) {
      afterKey?.call();
    }
  }

  @override
  Future<bool> forget(String key) async => down || mute || keeps
      ? throw const SocketException('Connection refused')
      : await _inner.forget(key);
  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) async =>
      down || mute
      ? throw const SocketException('Connection refused')
      : await _inner.add(key, value, ttl: ttl);
  @override
  Future<int> increment(String key, [int by = 1]) async => down || mute
      ? throw const SocketException('Connection refused')
      : await _inner.increment(key, by);
  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

/// A memory queue whose [push] first waits for [inserting], which may throw.
final class _Gated implements QueueDriver {
  final MemoryQueue _inner = MemoryQueue();
  Future<void> Function(JobPayload payload)? inserting;

  /// Once the job is on the queue, before the dispatch hears of it.
  Future<void> Function(JobPayload payload)? inserted;

  @override
  String get name => 'gated';
  @override
  StateScope get scope => _inner.scope;
  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) async {
    await inserting?.call(payload);
    final id = await _inner.push(payload, queue: queue, delay: delay);
    await inserted?.call(payload);
    return id;
  }

  @override
  Future<QueuedJob?> pop(String queue) => _inner.pop(queue);
  @override
  Future<void> release(QueuedJob job, Duration delay) =>
      _inner.release(job, delay);
  @override
  Future<void> delete(QueuedJob job) => _inner.delete(job);
  @override
  Future<int> size(String queue) => _inner.size(queue);
  @override
  Future<Duration?> oldestWait(String queue) => _inner.oldestWait(queue);
  @override
  Future<int> clear(String queue) => _inner.clear(queue);
}

/// Of the dispatches of one debounced job only the newest runs, also when
/// the others fall due after it has run: with a shorter delay of its own, or
/// at once since the burst passed `debounceMaxWait`.
void main() {
  for (final connection in ['memory', 'database']) {
    group(connection, () {
      late Application app;

      setUp(() async {
        ran.clear();
        ends.clear();
        Clock.fake(DateTime.utc(2026, 12, 22, 8));
        app = Application.configure(basePath: '.')
            .withEnv({
              'APP_ENV': 'testing',
              'LOG_CHANNEL': 'null',
              'QUEUE_CONNECTION': connection,
              'CACHE_STORE': 'memory',
              'QUEUE_UNIQUE_LOCK_STORE': 'memory',
              'DB_CONNECTION': 'sqlite',
              'DB_DATABASE': ':memory:',
            })
            .withJobs([
              JobDefinition('sync', (json) => Sync(json['number']! as int)),
              JobDefinition(
                'rebuild',
                (json) => _Rebuild(json['number']! as int),
              ),
            ])
            .create();
        await app.boot();
        await app.run(
          () async => const CreateJobsTable().up(await Schema.builder()),
        );
      });
      tearDown(() async {
        Clock.restore();
        await app.shutdown();
      });

      Future<void> push(int number, [Duration? delay]) =>
          app.run(() => Queue.push(Sync(number), delay: delay));
      Future<void> work([Duration after = Duration.zero]) {
        Clock.travel(after);
        return app.run(
          () =>
              QueueWorker(Queue.manager)
                  .run(const WorkerOptions(stopWhenEmpty: true)),
        );
      }

      Future<int> size() => app.run(() => Queue.connection().size('default'));

      test('the newest runs at once: the older ones do not follow', () async {
        await push(1);
        await push(2);
        await push(3, Duration.zero);
        await work();
        expect(ran, [3]);
        await work(const Duration(minutes: 1));
        expect(ran, [3]);
        expect(await size(), 0);
      });

      test('without a debounceId all of a class are one group, whatever they '
          'hold (`DebounceLock::getKey`)', () async {
        await app.run(() => Queue.push(const _Rebuild(1)));
        await app.run(() => Queue.push(const _Rebuild(2)));
        await push(3);
        await work(const Duration(minutes: 1));
        expect(ran, [2, 3]);
      });

      test('a burst past debounceMaxWait', () async {
        for (var number = 1; number < 8; number++) {
          await push(number);
          Clock.travel(const Duration(seconds: 9));
        }
        await push(8);
        await work();
        expect(ran, [8]);
        await work(const Duration(minutes: 1));
        expect(ran, [8]);
      });

      test('debounceMaxWait counts from the first dispatch, however long '
          'that one waits', () async {
        await push(1, const Duration(hours: 5));
        Clock.travel(const Duration(hours: 4));
        await push(2);
        await work();
        expect(ran, [2]);
      });

      test('an older one with a delay of days', () async {
        await push(1, const Duration(days: 2));
        await push(2);
        await work(const Duration(minutes: 1));
        // A burst in between does not shorten what the first one needs.
        await push(3);
        await work(const Duration(hours: 5));
        expect(ran, [2, 3]);
        // Half an hour late: a backlog, or a paused queue.
        await work(const Duration(days: 1, hours: 19, minutes: 30));
        expect(ran, [2, 3]);
        expect(await size(), 0);
      });

      test('the newest failed for good', () async {
        ends[2] = ['fail'];
        await push(1);
        await push(2, Duration.zero);
        await work();
        await work(const Duration(minutes: 1));
        expect(ran, [2]);
      });

      for (final end in ['throw', 'release']) {
        test('the newest is tried again ($end): it stays the newest, and a '
            'later one takes over', () async {
          ends[2] = [end];
          await push(1, const Duration(hours: 2));
          await push(2);
          await work(const Duration(minutes: 1));
          await work(const Duration(hours: 2));
          expect(ran, [2]);
          await work(const Duration(hours: 2));
          expect(ran, [2, 2]);

          ran.clear();
          ends[3] = [end];
          await push(3);
          await work(const Duration(minutes: 1));
          await work(const Duration(hours: 2));
          await push(4);
          await work(const Duration(minutes: 1));
          await work(const Duration(minutes: 90));
          expect(ran, [3, 4]);
          expect(await size(), 0);
        });

        test('one replaced while it runs is not tried again ($end)', () async {
          ends[1] = ['dispatch', end];
          await push(1);
          await work(const Duration(minutes: 1));
          await work(const Duration(minutes: 1));
          await work(const Duration(hours: 4));
          expect(ran, [1, 2]);
          expect(await size(), 0);
        });
      }

      test('a dispatch after the newest is done is a burst of its own: it '
          'runs, and debounceMaxWait counts from it', () async {
        await push(1);
        await push(2, Duration.zero);
        await work();
        Clock.travel(const Duration(seconds: 55));
        await push(3);
        await work(const Duration(seconds: 6));
        // 61 s after the first dispatch, 6 s after the first of this burst.
        await push(4);
        await work(const Duration(seconds: 9));
        expect(ran, [2]);
        await work(const Duration(seconds: 2));
        expect(ran, [2, 4]);
      });

      test(
        'the store lost its keys: a job rather runs twice than never',
        () async {
          await push(1);
          await push(2);
          await app.run(() => Cache.flush());
          await work(const Duration(minutes: 1));
          expect(ran, [1, 2]);
        },
      );

      test('a worker of 1.28 to 1.30 beside this one forgets the key of a '
          'job that is done', () async {
        await push(1);
        await push(2, Duration.zero);
        await work();
        await app.run(
          () => Queue.manager.processor.debounceStore!()!.forget(
            JobProcessor.debounceKey(const Sync(2)),
          ),
        );
        await work(const Duration(minutes: 1));
        expect(ran, [2]);
      });

      test('what marks the newest ends by itself', () async {
        final key = app.run(
          () async => JobProcessor.debounceKey(const Sync(0)),
        );
        await push(1);
        await push(2, Duration.zero);
        await work();
        Clock.travel(const Duration(hours: 2));
        final store = app.run(
          () async => Queue.manager.processor.debounceStore!()!,
        );
        expect(await (await store).get<Object>(await key), isNull);
      });
    });
  }

  Future<Application> boot(
    String database,
    CacheStore store, {
    String queue = 'database',
    QueueDriver? gated,
  }) async {
    final app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'QUEUE_CONNECTION': queue,
          'CACHE_STORE': 'memory',
          'QUEUE_UNIQUE_LOCK_STORE': 'given',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': database,
        })
        .withCacheStore('given', (_) => store)
        .withQueueDriver('gated', (_) => gated!)
        .withJobs([
          JobDefinition('sync', (json) => Sync(json['number']! as int)),
        ])
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  Future<void> work(Application app) => app.run(
    () =>
        QueueWorker(Queue.manager)
            .run(const WorkerOptions(stopWhenEmpty: true)),
  );

  test('the near copy a worker isolate keeps does not hide a dispatch of '
      'another isolate', () async {
    ran.clear();
    final dir = Directory.systemTemp.createTempSync('daravel_debounce_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final coordinator = createStandardCoordinator();
    addTearDown(coordinator.close);
    ProcessStore store([Duration? near]) =>
        ProcessStore(LocalCoordinatorChannel(coordinator), l1Ttl: near);
    final web = await boot('${dir.path}/app.sqlite', store());
    final worker = await boot(
      '${dir.path}/app.sqlite',
      store(const Duration(minutes: 5)),
    );
    await web.run(
      () async => const CreateJobsTable().up(await Schema.builder()),
    );
    for (final number in [1, 2]) {
      await web.run(() => Queue.push(Sync(number), delay: Duration.zero));
      await work(worker);
    }
    expect(ran, [1, 2]);
  });

  group('no dispatch makes an older one disappear before it is on the queue '
      'itself:', () {
    late _Failing store;
    late _Gated queue;
    late Application app;

    setUp(() async {
      ran.clear();
      ends.clear();
      Clock.fake(DateTime.utc(2026, 12, 22, 8));
      addTearDown(Clock.restore);
      store = _Failing();
      queue = _Gated();
      app = await boot(':memory:', store, queue: 'gated', gated: queue);
    });

    Future<void> push(int number, [Duration? delay]) =>
        app.run(() => Queue.push(Sync(number), delay: delay));

    test('one released while the insert of a newer one, which then fails, is '
        'under way runs again', () async {
      ends[1] = ['release'];
      await push(1, Duration.zero);
      final releasing = Completer<void>();
      final inserting = Completer<void>();
      queue.inserting = (_) {
        inserting.complete();
        return releasing.future.then((_) => throw StateError('refused'));
      };
      final newer = expectLater(push(2), throwsStateError);
      await inserting.future;
      await work(app);
      expect(ran, [1]);
      releasing.complete();
      await newer;
      Clock.travel(const Duration(hours: 4));
      await work(app);
      expect(ran, [1, 1]);
    });

    for (final how in ['refuses', 'answers reads as misses']) {
      test('the store goes down between the two writes of the newer one '
          '($how)', () async {
        await push(1);
        store.afterKey = () =>
            how == 'refuses' ? store.down = true : store.mute = true;
        try {
          await push(2);
        } on Object {
          // Whether the dispatch hears of it is not asked here.
        }
        store
          ..afterKey = null
          ..down = false
          ..mute = false;
        Clock.travel(const Duration(minutes: 1));
        await work(app);
        expect(ran, [2]);
      });
    }

    test('one that a worker takes before its dispatch has returned runs, and '
        'the older one does not follow', () async {
      await push(1);
      queue.inserted = (_) => work(app);
      await push(2, Duration.zero);
      queue.inserted = null;
      expect(ran, [2]);
      Clock.travel(const Duration(minutes: 1));
      await work(app);
      expect(ran, [2]);
    });

    test('one that it dispatches itself, before its own dispatch has '
        'returned, is the newest', () async {
      ends[1] = ['dispatch'];
      queue.inserted = (_) {
        queue.inserted = null;
        return work(app);
      };
      await push(1, Duration.zero);
      expect(ran, [1]);
      Clock.travel(const Duration(minutes: 1));
      await work(app);
      expect(ran, [1, 2]);
    });

    /// What a worker of 1.30 or 1.31.0 does with [payload]: it drops the job
    /// when the key names any other dispatch.
    Future<bool> earlierWorkerDrops(Map<String, Object?> payload) =>
        app.run(() async {
          final owner = payload['debounceOwner'];
          final current = await Queue.manager.processor.debounceStore!()!
              .get<Object>(JobProcessor.debounceKey(const Sync(0)));
          return owner != null && current != null && current != owner;
        });

    for (final delay in [Duration.zero, null]) {
      test('a worker of an earlier release does not drop the newest whose '
          'dispatch has not noted it, or never could (delay $delay)', () async {
        await push(1);
        late Map<String, Object?> newest;
        queue.inserted = (payload) async {
          newest = payload.toJson();
          expect(await earlierWorkerDrops(newest), isFalse);
          store.down = true;
        };
        await push(2, delay);
        store.down = false;
        expect(await earlierWorkerDrops(newest), isFalse);
      });
    }

    test('one of an earlier release, made while the push of this one is '
        'under way, keeps the key', () async {
      await push(1);
      final key = JobProcessor.debounceKey(const Sync(0));
      Future<CacheRepository> keys() =>
          app.run(() async => Queue.manager.processor.debounceStore!()!);
      queue.inserted = (_) async => (await keys()).put(key, 'random');
      await push(2);
      expect(await (await keys()).get<Object>(key), 'random');
    });

    test('the order does not come from the clocks: a counter that the store '
        'lost starts above the owner it still has', () async {
      final key = JobProcessor.debounceKey(const Sync(0));
      final keys = await app.run(
        () async => Queue.manager.processor.debounceStore!()!,
      );
      // From a machine whose clock is a day ahead.
      final ahead = DateTime.now()
          .add(const Duration(days: 1))
          .microsecondsSinceEpoch;
      await keys.put(key, '$ahead:random');
      final names = <String>[];
      queue.inserted = (payload) async => names.add(payload.debounceOwner!);
      await push(1);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await push(2);
      final moments = [
        for (final name in names) int.parse(name.split(':').first),
      ];
      expect(moments.first, greaterThan(ahead));
      expect(moments.last, moments.first + 1);
      Clock.travel(const Duration(minutes: 1));
      await work(app);
      expect(ran, [2]);
    });

    test('one made outside a transaction, while the push of an older one '
        'inside is under way, is the newest', () async {
      await push(1);
      // The clock moves on from where the counter started.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final outside = Zone.current;
      final between = Completer<void>();
      final owned = Completer<void>();
      late Future<void> newest;
      queue.inserted = (_) async {
        queue.inserted = null;
        await outside.run(() => work(app));
        expect(ran, [2]);
        // It has read the key before the older one owns it.
        queue.inserting = (_) async {
          queue.inserting = null;
          between.complete();
          await owned.future;
        };
        newest = outside.run(() => push(3));
        await between.future;
      };
      await app.run(
        () => DB.transaction(
          () => Queue.manager.push(
            const Sync(2),
            delay: Duration.zero,
            afterCommit: false,
          ),
        ),
      );
      owned.complete();
      await newest;
      Clock.travel(const Duration(minutes: 1));
      await work(app);
      expect(ran, [2, 3]);
    });

    test('a store that fails once the job is queued: the dispatch does not '
        'throw, and the newest runs', () async {
      await push(1);
      queue.inserted = (_) async => store.down = true;
      await push(2);
      queue.inserted = null;
      store.down = false;
      Clock.travel(const Duration(minutes: 1));
      await work(app);
      expect(ran, contains(2));
    });
  });

  test('a push inside a transaction that commits replaces the older one, '
      'and not before', () async {
    ran.clear();
    final app = await boot(':memory:', _Failing());
    Clock.fake(DateTime.utc(2026, 12, 22, 8));
    addTearDown(Clock.restore);
    await app.run(() async {
      await const CreateJobsTable().up(await Schema.builder());
      final keys = Queue.manager.processor.debounceStore!()!;
      final key = JobProcessor.debounceKey(const Sync(0));
      await Queue.push(const Sync(1));
      final before = await keys.get<Object>(key);
      await DB.transaction(() async {
        await Queue.manager.push(const Sync(2), afterCommit: false);
        expect(await keys.get<Object>(key), before);
      });
      expect(await keys.get<Object>(key), isNot(before));
      Clock.travel(const Duration(minutes: 1));
    });
    await work(app);
    expect(ran, [2]);
  });

  test('a job that an earlier release queued runs, unless a dispatch of this '
      'one replaced it', () async {
    Clock.fake(DateTime.utc(2026, 12, 22, 8));
    addTearDown(Clock.restore);
    for (final replaced in [false, true]) {
      ran.clear();
      final app = await boot(':memory:', _Failing());
      await app.run(() async {
        await const CreateJobsTable().up(await Schema.builder());
        await Queue.push(const Sync(1));
        // Its owner is a random part alone.
        final row = (await DB.table('jobs').first())!;
        final payload = row['payload']! as String;
        final owner = RegExp(r'"debounceDispatch":"(\d+:([^"]+))"')
            .firstMatch(payload)!;
        await DB.table('jobs').update({
          'payload': payload
              .replaceAll(owner[1]!, owner[2]!)
              .replaceAll('debounceDispatch', 'debounceOwner'),
        });
        await Queue.manager.processor.debounceStore!()!.put(
          JobProcessor.debounceKey(const Sync(1)),
          owner[2],
        );
        if (replaced) {
          await Queue.push(const Sync(2));
        }
        Clock.travel(const Duration(minutes: 1));
      });
      await work(app);
      expect(ran, [replaced ? 2 : 1]);
    }
  });

  test('a push inside a transaction that rolls back leaves the older one '
      'the newest', () async {
    ran.clear();
    final app = await boot(':memory:', _Failing());
    Clock.fake(DateTime.utc(2026, 12, 22, 8));
    addTearDown(Clock.restore);
    await app.run(() async {
      await const CreateJobsTable().up(await Schema.builder());
      await Queue.push(const Sync(1));
      await expectLater(
        DB.transaction(() async {
          await Queue.manager.push(const Sync(2), afterCommit: false);
          throw StateError('abort');
        }),
        throwsStateError,
      );
      Clock.travel(const Duration(minutes: 1));
    });
    await work(app);
    expect(ran, [1]);
  });

  group('while the store of the keys is down', () {
    late _Failing store;
    late Application app;

    Future<void> start([String queue = 'database']) async {
      ran.clear();
      ends.clear();
      Clock.fake(DateTime.utc(2026, 12, 22, 8));
      addTearDown(() {
        Clock.restore();
        window = null;
      });
      store = _Failing();
      app = await boot(':memory:', store, queue: queue);
      await app.run(
        () async => const CreateJobsTable().up(await Schema.builder()),
      );
    }

    /// One look of a worker; its options replace the job's own.
    Future<void> look({int? tries}) => app.run(
      () => QueueWorker(Queue.manager).run(
        WorkerOptions(stopWhenEmpty: true, tries: tries, backoff: const []),
      ),
    );
    Future<List<FailedJob>> failed() =>
        app.run(() => Queue.manager.processor.failedJobs.all());
    Future<void> burst() => app.run(() async {
      await Queue.push(const Sync(1));
      await Queue.push(const Sync(2));
      Clock.travel(const Duration(seconds: 20));
    });

    for (final how in ['refuses', 'answers reads as misses']) {
      test('($how) its jobs wait, and only the newest runs after it', () async {
        await start();
        await burst();
        how == 'refuses' ? store.down = true : store.mute = true;
        await look();
        Clock.travel(const Duration(seconds: 4));
        await look();
        expect(ran, isEmpty);
        store.down = store.mute = false;
        Clock.travel(const Duration(seconds: 1));
        await look();
        expect(ran, [2]);
        expect(await failed(), isEmpty);
      });
    }

    test('a job on its last try runs rather than being lost', () async {
      await start();
      await burst();
      store.down = true;
      await look(tries: 2);
      expect(ran, isEmpty);
      Clock.travel(const Duration(seconds: 5));
      await look(tries: 2);
      expect(ran, [1, 2]);
      expect(await failed(), isEmpty);
    });

    test('a job with retryUntil runs before its window ends', () async {
      window = const Duration(minutes: 10);
      await start();
      await burst();
      store.down = true;
      for (var seconds = 20; seconds < 420; seconds += 10) {
        await look();
        Clock.travel(const Duration(seconds: 10));
      }
      expect(ran, isEmpty, reason: 'the store may still come back');
      for (var seconds = 420; seconds < 900; seconds += 10) {
        await look();
        Clock.travel(const Duration(seconds: 10));
      }
      expect(ran, unorderedEquals([1, 2]));
      expect(await failed(), isEmpty);
    });

    test('a job of the database queue runs before its attempts can no longer '
        'be counted', () async {
      await start();
      await burst();
      await app.run(() => DB.table('jobs').update({'attempts': 253}));
      store.down = true;
      await look(tries: 0);
      expect(ran, isEmpty);
      Clock.travel(const Duration(minutes: 1));
      await look(tries: 0);
      expect(ran, [1, 2]);
      expect(await failed(), isEmpty);
    });

    test('a job of the sync queue, which has one try, runs', () async {
      window = const Duration(minutes: 10);
      await start('sync');
      store.keeps = true;
      await app.run(() => Queue.push(const Sync(1)));
      expect(ran, [1]);
    });
  });
}
