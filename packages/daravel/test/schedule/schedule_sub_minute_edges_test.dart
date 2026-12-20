// Issue #530, second round: the edges of sub-minute scheduling (minute
// hand-off, locks of several servers, stopping, interrupts, frozen time and
// streaming).
import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A store shared "between servers" in one test: a memory store that says
/// it is cluster-wide, counts the locks taken, and can hold its first
/// value read or removal until [gate] completes.
final class SharedStore implements CacheStore {
  SharedStore({this.gated = false});

  final MemoryStore _inner = MemoryStore();
  final bool gated;
  final Completer<void> gate = Completer<void>();
  bool _held = false;
  final List<String> acquired = <String>[];

  Future<void> _hold() async {
    if (gated && !_held) {
      _held = true;
      await gate.future;
    }
  }

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> get(String key) async {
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
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      _inner.put(key, value, ttl: ttl);

  @override
  Future<void> putMany(Map<String, Object?> values, {Duration? ttl}) =>
      _inner.putMany(values, ttl: ttl);

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) =>
      _inner.add(key, value, ttl: ttl);

  @override
  Future<int> increment(String key, [int by = 1]) => _inner.increment(key, by);

  @override
  Future<int> decrement(String key, [int by = 1]) => _inner.decrement(key, by);

  @override
  Future<void> forever(String key, Object? value) => _inner.forever(key, value);

  @override
  Future<void> flush() => _inner.flush();

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) {
    acquired.add(name);
    return _inner.acquireLock(name, owner, ttl);
  }

  @override
  Future<bool> releaseLock(String name, String owner) =>
      _inner.releaseLock(name, owner);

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
    test('a run held up past its minute takes no tick in the next '
        'one', () async {
      final store = SharedStore(gated: true);
      var now = at.add(const Duration(seconds: 59, milliseconds: 800));
      final ticks = <DateTime>[];
      final schedule = Schedule();
      schedule.call(() => ticks.add(now)).everyThirtySeconds().named('half');
      final scheduler = Scheduler(
        schedule,
        environment: 'testing',
        signalStore: CacheRepository(store),
        clock: () => now,
      );
      final working = scheduler.work(tick: const Duration(milliseconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      now = at.add(const Duration(minutes: 1, milliseconds: 300));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      store.gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      scheduler.stop(drain: const Duration(milliseconds: 100));
      await working.timeout(const Duration(seconds: 2));
      expect(
        ticks.where((t) => t.minute == 1),
        hasLength(1),
        reason: 'only the 03:01 run ticks in 03:01',
      );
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
