// Issue #530, second round: the edges of sub-minute scheduling (minute
// hand-off, locks of several servers, stopping, interrupts, frozen time and
// streaming).
import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A store shared "between servers" in one test: a memory store that says
/// it is cluster-wide, counts the locks taken, and can hold until [gate]
/// completes its first value read or removal ([gated]), its first lock
/// taken ([gateLocks]) or its first write ([gateWrites]); with
/// [holdReleases] a lock release never answers, with [failReads] a read
/// throws. The releases of the locks named in [failReleases] throw, those
/// of [slowReleases] take their time; with
/// [blip] the first read answers a miss and the first `add` throws, as the
/// Redis store does while its connection is down.
final class SharedStore implements CacheStore {
  SharedStore({
    this.gated = false,
    this.gateLocks = false,
    this.gateWrites = false,
    this.holdReleases = false,
    this.failReads = false,
    this.blip = false,
  });

  final MemoryStore _inner = MemoryStore();
  final bool gated;
  final bool gateLocks;
  final bool gateWrites;
  final bool holdReleases;
  final bool failReads;
  final bool blip;
  bool _blipRead = false;
  bool _blipAdd = false;
  final Set<String> failReleases = <String>{};
  final Set<String> slowReleases = <String>{};
  final Completer<void> gate = Completer<void>();
  bool _held = false;
  bool _heldLock = false;
  bool _heldWrite = false;
  final List<String> acquired = <String>[];

  /// Completes when the first held lock or write is waiting on [gate].
  final Completer<void> waiting = Completer<void>();

  Future<void> _hold() async {
    if (gated && !_held) {
      _held = true;
      await gate.future;
    }
  }

  Future<void> _holdWrite() async {
    if (gateWrites && !_heldWrite) {
      _heldWrite = true;
      waiting.complete();
      await gate.future;
    }
  }

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> get(String key) async {
    if (failReads) {
      throw StateError('the store is down');
    }
    if (blip && !_blipRead) {
      _blipRead = true;
      return null;
    }
    await _hold();
    return _inner.get(key);
  }

  @override
  Future<bool> forget(String key) async {
    await _hold();
    return _inner.forget(key);
  }

  @override
  Future<Map<String, Object?>> many(List<String> keys) => _inner.many(keys);

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async {
    await _holdWrite();
    return _inner.put(key, value, ttl: ttl);
  }

  @override
  Future<void> putMany(Map<String, Object?> values, {Duration? ttl}) =>
      _inner.putMany(values, ttl: ttl);

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) async {
    if (blip && !_blipAdd) {
      _blipAdd = true;
      throw StateError('the connection is down');
    }
    return _inner.add(key, value, ttl: ttl);
  }

  @override
  Future<int> increment(String key, [int by = 1]) async {
    await _holdWrite();
    return _inner.increment(key, by);
  }

  @override
  Future<int> decrement(String key, [int by = 1]) => _inner.decrement(key, by);

  @override
  Future<void> forever(String key, Object? value) => _inner.forever(key, value);

  @override
  Future<void> flush() => _inner.flush();

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    acquired.add(name);
    if (gateLocks && !_heldLock) {
      _heldLock = true;
      // Taken now, answered once the gate opens: a slow round trip.
      final taken = await _inner.acquireLock(name, owner, ttl);
      waiting.complete();
      await gate.future;
      return taken;
    }
    return _inner.acquireLock(name, owner, ttl);
  }

  @override
  Future<bool> releaseLock(String name, String owner) async {
    if (failReleases.contains(name)) {
      throw StateError('the store is down');
    }
    if (slowReleases.contains(name)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return holdReleases
        ? Completer<bool>().future
        : _inner.releaseLock(name, owner);
  }

  @override
  Future<void> forceReleaseLock(String name) => _inner.forceReleaseLock(name);

  @override
  Future<String?> lockOwner(String name) => _inner.lockOwner(name);
}

void main() {
  late Application app;
  final at = DateTime.utc(2026, 10, 24, 3, 0);

  setUp(() async {
    app =
        Application.configure(
          basePath: Directory.systemTemp
              .createTempSync('daravel_schedule_')
              .path,
        ).withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'sync',
        }).create();
    await app.boot();
  });

  tearDown(() async {
    Clock.restore();
    await app.shutdown();
  });

  int second() => Clock.now().toUtc().difference(at).inSeconds;

  group('the minute hand-off', () {
    test('a tick held up past its minute does not start, and does not cost '
        'the next minute its first tick', () async {
      final gate = Completer<bool>();
      var now = at.add(const Duration(seconds: 59, milliseconds: 800));
      var filters = 0;
      final ticks = <DateTime>[];
      final results = <TaskRunResult>[];
      final schedule = Schedule();
      schedule
          .call(() => ticks.add(now))
          .everyThirtySeconds()
          .when(() => ++filters == 1 ? gate.future : true)
          .named('half');
      final scheduler = Scheduler(
        schedule,
        environment: 'testing',
        clock: () => now,
        onResult: results.add,
      );
      final working = scheduler.work(tick: const Duration(milliseconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(filters, 1, reason: "the 03:00 run's tick waits on its filter");
      now = at.add(const Duration(minutes: 1, milliseconds: 300));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      gate.complete(true);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      scheduler.stop(drain: const Duration(milliseconds: 100));
      await working.timeout(const Duration(seconds: 2));
      expect(ticks, [now], reason: 'only the 03:01 run ticks in 03:01');
      expect(results.map((r) => r.skipped), unorderedEquals([null, 'late']));
    });

    test("a late tick of the minute before leaves the next minute's tick "
        'busy', () async {
      final late = Completer<bool>();
      final hung = Completer<void>();
      var now = at.add(const Duration(seconds: 59, milliseconds: 800));
      var filters = 0;
      var ran = 0;
      final results = <TaskRunResult>[];
      final schedule = Schedule();
      schedule
          .call(() {
            ran++;
            return hung.future;
          })
          .everySecond()
          .when(() => ++filters == 1 ? late.future : true)
          .named('second');
      final scheduler = Scheduler(
        schedule,
        environment: 'testing',
        clock: () => now,
        onResult: results.add,
      );
      final old = scheduler.run();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      now = at.add(const Duration(minutes: 1, milliseconds: 300));
      final next = scheduler.run();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(ran, 1, reason: "the 03:01 run's first tick runs");
      late.complete(true);
      await old;
      now = at.add(const Duration(minutes: 1, seconds: 1, milliseconds: 300));
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(ran, 1, reason: 'its next tick finds it running');
      expect(results.map((r) => r.skipped), ['late', 'overlap']);
      scheduler.stop();
      hung.complete();
      await next;
    });

    test('a tick whose filter answers after its minute ended does not '
        'start, and takes no lock', () async {
      final gate = Completer<bool>();
      final store = SharedStore();
      var now = at.add(const Duration(seconds: 59, milliseconds: 800));
      var ran = 0;
      final schedule = Schedule();
      schedule
          .call(() => ran++)
          .everySecond()
          .when(() => gate.future)
          .withoutOverlapping()
          .named('slow filter');
      final running = Scheduler(
        schedule,
        environment: 'testing',
        lockStore: CacheRepository(store),
        clock: () => now,
      ).run();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      now = at.add(const Duration(minutes: 1, milliseconds: 300));
      gate.complete(true);
      final results = await running.timeout(const Duration(seconds: 2));
      expect(ran, 0);
      expect(results.single.skipped, 'late');
      expect(store.acquired, isEmpty, reason: 'it contests no lock');
    });

    test('a tick whose lock is taken after its minute ended does not start, '
        'and gives the lock back', () async {
      final store = SharedStore(gateLocks: true);
      var now = at.add(const Duration(seconds: 59, milliseconds: 800));
      var ran = 0;
      final schedule = Schedule();
      final task = schedule
          .call(() => ran++)
          .everySecond()
          .withoutOverlapping()
          .named('slow lock');
      store.slowReleases.add(Scheduler.overlapLockName(task));
      final running = Scheduler(
        schedule,
        environment: 'testing',
        lockStore: CacheRepository(store),
        clock: () => now,
      ).run();
      await store.waiting.future;
      now = at.add(const Duration(minutes: 1, milliseconds: 300));
      store.gate.complete();
      final results = await running.timeout(const Duration(seconds: 2));
      expect(ran, 0);
      expect(results.single.skipped, 'late');
      expect(await store.lockOwner(Scheduler.overlapLockName(task)), isNull);
    });

    test('run(now) for another minute than the clock takes no sub-minute '
        'tick and does not sleep', () async {
      var minuteRuns = 0;
      var subMinute = 0;
      final schedule = Schedule();
      schedule.call(() => minuteRuns++).everyMinute().named('minute');
      schedule.call(() => subMinute++).everyTenSeconds().named('ten');
      final scheduler = Scheduler(
        schedule,
        environment: 'testing',
        clock: () => at,
      );
      final results = await scheduler
          .run(at.add(const Duration(days: 1)))
          .timeout(const Duration(seconds: 2));
      expect(minuteRuns, 1);
      expect(subMinute, 0);
      expect(results.single.task.name, 'minute');
    });

    test('a tick still running when the next minute starts skips that '
        "minute's first tick, then the cadence resumes", () async {
      final gate = Completer<void>();
      final ticks = <int>[];
      final schedule = Schedule();
      schedule
          .call(() {
            ticks.add(second());
            return ticks.length == 1 ? gate.future : null;
          })
          .everyTenSeconds()
          .named('ten');
      final scheduler = Scheduler(schedule, environment: 'testing');
      Clock.fake(at.add(const Duration(seconds: 50)));
      final first = scheduler.run();
      await Future<void>.delayed(Duration.zero);
      expect(ticks, [50]);
      Clock.fake(at.add(const Duration(minutes: 1)));
      final next = scheduler.run();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      gate.complete();
      final results = await next.timeout(const Duration(seconds: 2));
      expect((await first).single.ran, isTrue);
      expect(results.map((r) => r.skipped), [
        'overlap',
        null,
        null,
        null,
        null,
        null,
      ]);
      expect(ticks, [50, 70, 80, 90, 100, 110]);
    });
  });

  group('several servers', () {
    test('withoutOverlapping and onOneServer: a server that does not have '
        'the minute never takes the overlap lock', () async {
      final store = SharedStore();
      final schedule = Schedule();
      final task = schedule
          .call(() {})
          .everyTwentySeconds()
          .withoutOverlapping()
          .onOneServer()
          .named('both');
      final locks = CacheRepository(store);
      expect(
        await locks
            .lock(Scheduler.serverLockName(task, at), owner: 'server A')
            .acquire(),
        isTrue,
      );
      store.acquired.clear();
      Clock.fake(at);
      final results = await Scheduler(
        schedule,
        environment: 'testing',
        lockStore: locks,
      ).run();
      expect(results.single.skipped, 'another server');
      expect(
        store.acquired.where((name) => name.contains(':both:')),
        isEmpty,
        reason: 'the overlap lock of the minute owner was never contested',
      );
    });
  });

  group('stopping', () {
    test('timers end when stopped, so the process can exit', () async {
      final timers = <Timer>[];
      final schedule = Schedule();
      schedule.call(() {}).everyThirtySeconds().named('half');
      await runZoned(
        () async {
          final scheduler = Scheduler(
            schedule,
            environment: 'testing',
            clock: () => at,
          );
          final working = scheduler.work();
          await Future<void>.delayed(const Duration(milliseconds: 20));
          scheduler.stop(drain: const Duration(milliseconds: 50));
          await working;
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            if (duration >= const Duration(seconds: 1)) {
              timers.add(timer);
            }
            return timer;
          },
        ),
      );
      expect(timers, isNotEmpty);
      expect(timers.where((t) => t.isActive), isEmpty);
    });

    test('the drain reports the tasks it abandoned', () async {
      final hung = Completer<void>();
      final started = Completer<void>();
      final schedule = Schedule();
      schedule
          .call(() {
            started.complete();
            return hung.future;
          })
          .everyMinute()
          .named('hung');
      final scheduler = Scheduler(
        schedule,
        environment: 'testing',
        clock: () => at,
      );
      final working = scheduler.work(tick: const Duration(milliseconds: 5));
      await started.future;
      scheduler.stop(drain: const Duration(milliseconds: 20));
      await working;
      expect(scheduler.abandonedTasks, 1);
      hung.complete();
    });

    test('a task whose filter returns after stop() does not start', () async {
      final filter = Completer<bool>();
      var ran = 0;
      final schedule = Schedule();
      schedule
          .call(() => ran++)
          .everyMinute()
          .when(() => filter.future)
          .named('late');
      final scheduler = Scheduler(
        schedule,
        environment: 'testing',
        clock: () => at,
      );
      final running = scheduler.run();
      await Future<void>.delayed(Duration.zero);
      scheduler.stop();
      filter.complete(true);
      final results = await running;
      expect(ran, 0);
      expect(results.single.skipped, 'stopping');
    });

    test('a scheduler stopped while a filter is awaited claims no '
        'minute', () async {
      final store = SharedStore();
      final filter = Completer<bool>();
      final schedule = Schedule();
      final task = schedule
          .call(() {})
          .everyMinute()
          .onOneServer()
          .when(() => filter.future)
          .named('one');
      final scheduler = Scheduler(
        schedule,
        environment: 'testing',
        lockStore: CacheRepository(store),
        clock: () => at,
      );
      final running = scheduler.run();
      await Future<void>.delayed(Duration.zero);
      scheduler.stop();
      filter.complete(true);
      final results = await running;
      expect(results.single.skipped, 'stopping');
      expect(store.acquired, isEmpty, reason: 'another server takes it');
      expect(await store.lockOwner(Scheduler.serverLockName(task, at)), isNull);
    });

    test('a minute claimed while stopping is given back', () async {
      final store = SharedStore(gateLocks: true);
      final schedule = Schedule();
      final task = schedule
          .call(() {})
          .everyMinute()
          .onOneServer()
          .named('one');
      store.slowReleases.add(Scheduler.serverLockName(task, at));
      final scheduler = Scheduler(
        schedule,
        environment: 'testing',
        lockStore: CacheRepository(store),
        clock: () => at,
      );
      final running = scheduler.run();
      await store.waiting.future;
      scheduler.stop();
      store.gate.complete();
      final results = await running;
      expect(results.single.skipped, 'stopping');
      expect(await store.lockOwner(Scheduler.serverLockName(task, at)), isNull);
    });

    for (final stopped in [true, false]) {
      test(
        'the overlap lock is given back before a run '
        '${stopped ? 'stopped as it took it' : 'of its task'} ends',
        () async {
          final store = SharedStore(gateLocks: stopped);
          var ran = 0;
          final schedule = Schedule();
          final task = schedule
              .call(() => ran++)
              .everyMinute()
              .withoutOverlapping()
              .named('one');
          store.slowReleases.add(Scheduler.overlapLockName(task));
          final scheduler = Scheduler(
            schedule,
            environment: 'testing',
            lockStore: CacheRepository(store),
            clock: () => at,
          );
          final running = scheduler.run();
          if (stopped) {
            await store.waiting.future;
            scheduler.stop();
            store.gate.complete();
          }
          final results = await running;
          expect(results.single.skipped, stopped ? 'stopping' : isNull);
          expect(ran, stopped ? 0 : 1);
          expect(store.acquired, [Scheduler.overlapLockName(task)]);
          expect(
            await store.lockOwner(Scheduler.overlapLockName(task)),
            isNull,
          );
        },
      );
    }

    test('a minute claimed while stopping is given back when the overlap '
        'lock cannot be released', () async {
      final log = StringBuffer();
      final store = SharedStore(gateLocks: true);
      final schedule = Schedule();
      final task = schedule
          .call(() {})
          .everyMinute()
          .onOneServer()
          .withoutOverlapping()
          .named('one');
      store.failReleases.add(Scheduler.overlapLockName(task));
      final scheduler = Scheduler(
        schedule,
        environment: 'testing',
        lockStore: CacheRepository(store),
        clock: () => at,
        logger: Logger(out: log, err: log),
      );
      final running = scheduler.run();
      await store.waiting.future;
      scheduler.stop();
      store.gate.complete();
      final results = await running;
      expect(results.single.skipped, 'stopping');
      expect(await store.lockOwner(Scheduler.serverLockName(task, at)), isNull);
      expect('$log', contains('Could not release a lock of [one]'));
    });

    test(
      'a stop while the overlap lock is refused gives the minute back',
      () async {
        await app.run(() async {
          await const CreateCacheTable().up(await Schema.builder());
          final store = DatabaseStore(DB.manager, pruneLottery: (0, 1));
          final schedule = Schedule();
          final task = schedule
              .call(() {})
              .everyMinute()
              .onOneServer()
              .withoutOverlapping()
              .named('one');
          Scheduler server() => Scheduler(
            schedule,
            environment: 'testing',
            lockStore: CacheRepository(store),
            clock: () => at,
          );
          final key = Scheduler.overlapLockName(task);
          await store.acquireLock(key, 'previous', const Duration(hours: 1));
          final first = server();
          DB.listen((query) {
            if (query.bindings.contains(key)) {
              first.stop();
            }
          });
          final result = await first.runTask(task);
          expect(await store.lockOwner(key), 'previous');
          await store.releaseLock(key, 'previous');
          expect((await server().runTask(task)).ran, isTrue);
          expect(result.skipped, 'stopping');
        });
      },
    );

    test('the drain counts a run still waiting on a filter', () async {
      final schedule = Schedule();
      schedule
          .call(() {})
          .everyMinute()
          .when(() => Completer<bool>().future)
          .named('stalled filter');
      final scheduler = Scheduler(
        schedule,
        environment: 'testing',
        clock: () => at,
      );
      final working = scheduler.work(tick: const Duration(milliseconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      scheduler.stop(drain: const Duration(milliseconds: 20));
      await working.timeout(const Duration(seconds: 2));
      expect(scheduler.abandonedTasks, 1);
    });

    test('a lock release that never answers does not hold the drain '
        'forever', () async {
      final store = SharedStore(holdReleases: true);
      final started = Completer<void>();
      final schedule = Schedule();
      schedule
          .call(() {
            started.complete();
            return Completer<void>().future;
          })
          .everyMinute()
          .withoutOverlapping()
          .named('hung');
      final scheduler = Scheduler(
        schedule,
        environment: 'testing',
        lockStore: CacheRepository(store),
        clock: () => at,
      );
      final working = scheduler.work(tick: const Duration(milliseconds: 5));
      await started.future;
      scheduler.stop(drain: const Duration(milliseconds: 20));
      await working.timeout(
        Scheduler.releaseTimeout + const Duration(seconds: 2),
      );
      expect(scheduler.abandonedTasks, 1);
    });

    for (final (what, stall) in [
      (
        'foreground tick',
        (Schedule s) => s.call(() => Completer<void>().future),
      ),
      (
        'filter',
        (Schedule s) => s.call(() {}).when(() => Completer<bool>().future),
      ),
    ]) {
      test('finish() beside run() ends a stopped run whose $what never '
          'answers, and counts it', () async {
        final schedule = Schedule();
        stall(schedule).everySecond().named('stalled');
        final scheduler = Scheduler(schedule, environment: 'testing');
        unawaited(scheduler.run());
        final finished = scheduler.finish();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        scheduler.stop(drain: const Duration(milliseconds: 20));
        expect(
          await finished.timeout(const Duration(seconds: 2)),
          greaterThan(0),
        );
      });
    }

    test('finish() waits for background executions, or for the drain once '
        'stopped', () async {
      final gate = Completer<void>();
      var done = false;
      await app.run(() async {
        App.make<Schedule>()
            .call(() async {
              await gate.future;
              done = true;
            })
            .everyMinute()
            .runInBackground()
            .withoutOverlapping()
            .named('report');
        final scheduler = app.scheduler();
        Clock.fake(at);
        final results = await scheduler.run();
        expect(results.single.background, isTrue);
        var finished = false;
        final finishing = scheduler.finish().then((n) {
          finished = true;
          return n;
        });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(finished, isFalse);
        gate.complete();
        expect(await finishing, 0);
        expect(done, isTrue);

        final hung = Completer<void>();
        App.make<Schedule>()
            .call(() => hung.future)
            .everyMinute()
            .runInBackground()
            .withoutOverlapping()
            .named('hung');
        Clock.fake(at.add(const Duration(minutes: 1)));
        await scheduler.run();
        final abandoning = scheduler.finish();
        scheduler.stop(drain: const Duration(milliseconds: 20));
        expect(await abandoning, 1);
        expect(
          await Cache.store('process')
              .lock('schedule:hung:* * * * *')
              .currentOwner(),
          isNull,
        );
        hung.complete();
      });
    });
  });

  group('interrupt', () {
    test('a run that starts after the signal is not interrupted, and '
        'leaves the signal for the runs it was meant for', () async {
      await app.run(() async {
        final ticks = <int>[];
        App.make<Schedule>()
            .call(() => ticks.add(second()))
            .everyTenSeconds()
            .named('ten');
        Clock.fake(at.add(const Duration(seconds: 15)));
        await app.scheduler().interrupt();
        Clock.travel(const Duration(seconds: 1));
        await app.scheduler().run();
        expect(ticks, [16, 20, 30, 40, 50]);
        expect(await Cache.get<Object>(Scheduler.interruptKey), isNotNull);
      });
    });

    test('an interrupt written late never hides a newer one', () async {
      final store = SharedStore(gateWrites: true);
      final signals = CacheRepository(store);
      final base = at.add(const Duration(seconds: 10));
      final watch = Stopwatch()..start();
      Scheduler issuer(Duration after) => Scheduler(
        Schedule(),
        environment: 'testing',
        signalStore: signals,
        clock: () => base.add(after),
      );
      var ticks = 0;
      final schedule = Schedule();
      schedule.call(() => ticks++).everySecond().named('second');
      // Raised at :10, its write held up until after the newer one.
      final late = issuer(Duration.zero).interrupt();
      await store.waiting.future;
      final running = Scheduler(
        schedule,
        environment: 'testing',
        signalStore: signals,
        clock: () => base.add(const Duration(seconds: 2)).add(watch.elapsed),
      ).run();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await issuer(const Duration(seconds: 5)).interrupt();
      store.gate.complete();
      await late;
      await running.timeout(const Duration(seconds: 6));
      expect(ticks, lessThan(5));
    });

    test('a store that cannot be read stops nothing', () async {
      final ticks = <int>[];
      final schedule = Schedule();
      schedule.call(() => ticks.add(second())).everyThirtySeconds().named('h');
      Clock.fake(at);
      await Scheduler(
        schedule,
        environment: 'testing',
        signalStore: CacheRepository(SharedStore(failReads: true)),
      ).run();
      expect(ticks, [0, 30]);
    });

    test('a baseline the store could not read is the next count read, not '
        'an interrupt', () async {
      final store = SharedStore(blip: true);
      final signals = CacheRepository(store);
      // Interrupts counted before the run.
      await signals.increment(Scheduler.interruptKey, 3);
      final ticks = <int>[];
      late final Scheduler scheduler;
      final schedule = Schedule();
      schedule
          .call(() async {
            ticks.add(second());
            if (second() == 20) {
              await scheduler.interrupt();
            }
          })
          .everyTenSeconds()
          .named('ten');
      Clock.fake(at);
      scheduler = Scheduler(
        schedule,
        environment: 'testing',
        signalStore: signals,
        logger: Logger(out: StringBuffer(), err: StringBuffer()),
      );
      await scheduler.run();
      // The read at :10 takes 3 as the baseline; the interrupt at :20 counts.
      expect(ticks, [0, 10, 20]);
    });

    test('a run on a store that never counted an interrupt stops at the '
        'first one', () async {
      final signals = CacheRepository(SharedStore());
      final ticks = <int>[];
      late final Scheduler scheduler;
      final schedule = Schedule();
      schedule
          .call(() async {
            ticks.add(second());
            if (second() == 10) {
              await scheduler.interrupt();
            }
          })
          .everyTenSeconds()
          .named('ten');
      Clock.fake(at);
      scheduler = Scheduler(
        schedule,
        environment: 'testing',
        signalStore: signals,
      );
      await scheduler.run();
      expect(ticks, [0, 10]);
      expect(await signals.get<int>(Scheduler.interruptKey), 1);
    });

    test('a count the file store finds damaged starts over, and the first '
        'interrupt stops the run', () async {
      final dir = Directory.systemTemp.createTempSync('daravel_interrupt');
      addTearDown(() => dir.deleteSync(recursive: true));
      final signals = CacheRepository(FileStore(dir.path));
      await signals.increment(Scheduler.interruptKey, 3);
      dir
          .listSync(recursive: true)
          .whereType<File>()
          .singleWhere((file) => file.path.endsWith('.json'))
          .writeAsStringSync('');
      final ticks = <int>[];
      late final Scheduler scheduler;
      final schedule = Schedule();
      schedule
          .call(() async {
            ticks.add(second());
            if (second() == 10) {
              await scheduler.interrupt();
            }
          })
          .everyTenSeconds()
          .named('ten');
      Clock.fake(at);
      scheduler = Scheduler(
        schedule,
        environment: 'testing',
        signalStore: signals,
      );
      await scheduler.run();
      expect(ticks, [0, 10]);
    });

    test('a signal left from the minute before interrupts nothing', () async {
      await app.run(() async {
        final ticks = <int>[];
        App.make<Schedule>()
            .call(() => ticks.add(second()))
            .everyThirtySeconds()
            .named('half');
        Clock.fake(at.subtract(const Duration(milliseconds: 100)));
        await app.scheduler().interrupt();
        Clock.fake(at);
        await app.scheduler().run();
        expect(ticks, [0, 30]);
      });
    });
  });

  group('frozen time', () {
    test('a background task waiting on a later tick of another task does not '
        'hold time up; it skips its ticks while it waits', () async {
      final gate = Completer<void>();
      final slow = <int>[];
      final steady = <int>[];
      final schedule = Schedule();
      schedule
          .call(() async {
            slow.add(second());
            if (slow.length == 1) {
              await gate.future;
            }
          })
          .everyTenSeconds()
          .runInBackground()
          .named('slow');
      schedule
          .call(() {
            steady.add(second());
            if (second() == 20) {
              gate.complete();
            }
          })
          .everyTenSeconds()
          .named('steady');
      Clock.fake(at);
      final results = await Scheduler(
        schedule,
        environment: 'testing',
      ).run().timeout(const Duration(seconds: 5));
      expect(steady, [0, 10, 20, 30, 40, 50]);
      expect(slow, [0, 30, 40, 50]);
      expect(
        [
          for (final r in results)
            if (r.task.name == 'slow') r.skipped,
        ],
        [null, 'overlap', 'overlap', null, null, null],
      );
    });

    test('every tick that passed while the clock jumped is accounted '
        'for once', () async {
      final ticks = <int>[];
      final schedule = Schedule();
      schedule
          .call(() {
            ticks.add(second());
            if (ticks.length == 1) {
              Clock.travel(const Duration(seconds: 27));
            }
          })
          .everyFiveSeconds()
          .named('five');
      late final List<TaskRunResult> results;
      late final EventFake fake;
      await app.run(() async {
        fake = Event.fake();
        Clock.fake(at);
        results = await Scheduler(
          schedule,
          environment: 'testing',
          events: App.make<EventDispatcher>(),
        ).run();
        Event.restore();
      });
      expect(ticks, [0, 30, 35, 40, 45, 50, 55]);
      expect(results, hasLength(12));
      expect(results.where((r) => r.skipped == 'overlap'), hasLength(5));
      expect(fake.dispatchedTimes<ScheduledTaskSkipped>(), 5);
    });
  });

  group('a clock that jumps past the minute', () {
    test('the ticks it passed are accounted for as overlaps while the task '
        'ran', () async {
      var ran = 0;
      final schedule = Schedule();
      schedule
          .call(() {
            if (++ran == 1) {
              Clock.travel(const Duration(seconds: 65));
            }
          })
          .everyTenSeconds()
          .named('ten');
      Clock.fake(at);
      final results = await Scheduler(schedule, environment: 'testing').run();
      expect(ran, 1);
      expect(results.map((r) => r.skipped), [
        null,
        ...List.filled(5, 'overlap'),
      ]);
    });

    test('and as missed when it did not', () async {
      var ran = 0;
      var reported = 0;
      final schedule = Schedule();
      schedule.call(() => ran++).everyTenSeconds().named('ten');
      Clock.fake(at);
      final results = await Scheduler(
        schedule,
        environment: 'testing',
        onResult: (_) {
          if (++reported == 1) {
            Clock.travel(const Duration(seconds: 65));
          }
        },
      ).run();
      expect(ran, 1);
      expect(results.map((r) => r.skipped), [
        null,
        ...List.filled(5, 'missed'),
      ]);
    });
  });

  group('next run across daylight saving time', () {
    final schedule = Schedule();

    test('the shifted minute after the clocks go forward', () {
      final task = schedule
          .call(() {})
          .everyTenSeconds()
          .dailyAt('02:30')
          .timezone('America/New_York');
      // 02:30 does not exist on 2026-03-08: it runs at 03:30 EDT, 07:30 UTC.
      expect(
        task.nextRun(DateTime.utc(2026, 3, 8, 7, 29, 55)),
        DateTime.utc(2026, 3, 8, 7, 30),
      );
      expect(
        task.nextRun(DateTime.utc(2026, 3, 8, 7, 30, 5)),
        DateTime.utc(2026, 3, 8, 7, 30, 10),
      );
    });

    test('the earliest time of several across a 30-minute jump', () {
      final task = schedule
          .call(() {})
          .cronExpression('20,35 2 * * *')
          .timezone('Australia/Lord_Howe');
      // 02:00 jumps to 02:30 on 2026-10-04: 02:20 runs at 02:50, after
      // 02:35 (15:35 UTC).
      expect(
        task.nextRun(DateTime.utc(2026, 10, 3, 14, 30)),
        DateTime.utc(2026, 10, 3, 15, 35),
      );
    });

    test('the earliest time of several across a 45-minute offset', () {
      final task = schedule
          .call(() {})
          .cronExpression('0,50 3 * * *')
          .timezone('Pacific/Chatham');
      // 02:45 jumps to 03:45 on 2026-09-27: 03:00 runs at 04:00, after
      // 03:50 (14:05 UTC).
      expect(
        task.nextRun(DateTime.utc(2026, 9, 26, 13)),
        DateTime.utc(2026, 9, 26, 14, 5),
      );
    });

    test('both 01:30s when the clocks go back', () {
      final task = schedule
          .call(() {})
          .everyTenSeconds()
          .dailyAt('01:30')
          .timezone('America/New_York');
      expect(
        task.nextRun(DateTime.utc(2026, 11, 1, 5, 29, 55)),
        DateTime.utc(2026, 11, 1, 5, 30),
      );
      expect(
        task.nextRun(DateTime.utc(2026, 11, 1, 5, 30, 5)),
        DateTime.utc(2026, 11, 1, 5, 30, 10),
      );
      expect(
        task.nextRun(DateTime.utc(2026, 11, 1, 5, 30, 55)),
        DateTime.utc(2026, 11, 1, 6, 30),
      );
      expect(
        task.nextRun(DateTime.utc(2026, 11, 1, 6, 30, 50)),
        DateTime.utc(2026, 11, 2, 6, 30),
      );
    });
  });

  group('streaming', () {
    test('each result reaches onResult as it is known; a background run is '
        'reported as dispatched', () async {
      final seen = <String>[];
      final schedule = Schedule();
      schedule
          .call(() => seen.add('tick ${second()}'))
          .everyThirtySeconds()
          .named('half');
      schedule.call(() {}).everyMinute().runInBackground().named('background');
      Clock.fake(at);
      final streamed = <TaskRunResult>[];
      final results = await Scheduler(
        schedule,
        environment: 'testing',
        onResult: (result) {
          streamed.add(result);
          seen.add('result ${result.task.name}');
        },
      ).run();
      expect(streamed, unorderedEquals(results));
      expect(seen.indexOf('result half'), lessThan(seen.indexOf('tick 30')));
      final background = results.singleWhere(
        (r) => r.task.name == 'background',
      );
      expect(background.background, isTrue);
      expect(results.where((r) => r.background), hasLength(1));
    });
  });
}
