// Issue #530: sub-minute frequencies (everySecond ... everyThirtySeconds), as
// in Laravel 10.x+. The minute's run repeats them until the minute ends; with
// the clock frozen (`Clock.fake`), the scheduler travels it from tick to tick
// instead of sleeping, so these tests run a whole minute at once.
import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  late Application app;
  // A Saturday.
  final at = DateTime.utc(2026, 10, 24, 3, 0);

  setUp(() async {
    app =
        Application.configure(
              basePath: Directory.systemTemp
                  .createTempSync('daravel_schedule_')
                  .path,
            )
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'QUEUE_CONNECTION': 'sync',
              'QUEUE_UNIQUE_LOCK_STORE': 'database',
            })
            .withMigrations(const [CreateCacheTable()])
            .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });

  tearDown(() async {
    Clock.restore();
    await app.shutdown();
  });

  /// Seconds past [at]'s minute of the frozen clock.
  int second() => Clock.now().toUtc().difference(at).inSeconds;

  group('frequencies', () {
    test('as Laravel: every minute, repeated every N seconds', () {
      final schedule = Schedule();
      final cases = <ScheduledTask Function(ScheduledTask), int>{
        (t) => t.everySecond(): 1,
        (t) => t.everyTwoSeconds(): 2,
        (t) => t.everyFiveSeconds(): 5,
        (t) => t.everyTenSeconds(): 10,
        (t) => t.everyFifteenSeconds(): 15,
        (t) => t.everyTwentySeconds(): 20,
        (t) => t.everyThirtySeconds(): 30,
        (t) => t.everySeconds(12): 12,
      };
      for (final MapEntry(key: set, value: seconds) in cases.entries) {
        final task = set(schedule.call(() {}).hourly());
        expect(task.repeatSeconds, seconds);
        expect(task.isRepeatable, isTrue);
        expect(task.cron.expression, '* * * * *');
      }
      final minutely = schedule.call(() {}).everyMinute();
      expect(minutely.isRepeatable, isFalse);
      expect(minutely.repeatSeconds, isNull);
    });

    test('the seconds must divide 60', () {
      final task = Schedule().call(() {});
      for (final seconds in [0, 7, 45, 60, -5]) {
        expect(() => task.everySeconds(seconds), throwsArgumentError);
      }
      expect(task.isRepeatable, isFalse);
    });

    test('a later cron expression keeps the repeat, as in Laravel', () {
      final task = Schedule()
          .call(() {})
          .everyFifteenSeconds()
          .cronExpression('0 * * * *');
      expect(task.repeatSeconds, 15);
      expect(task.isDue(DateTime.utc(2026, 10, 24, 3, 0, 45)), isTrue);
      expect(task.isDue(DateTime.utc(2026, 10, 24, 3, 1)), isFalse);
    });

    test('nextRun is the next tick within a due minute', () {
      final task = Schedule().call(() {}).everyTenSeconds();
      expect(
        task.nextRun(DateTime.utc(2026, 10, 24, 3, 0, 7)),
        DateTime.utc(2026, 10, 24, 3, 0, 10),
      );
      expect(
        task.nextRun(DateTime.utc(2026, 10, 24, 3, 0, 10)),
        DateTime.utc(2026, 10, 24, 3, 0, 20),
      );
      expect(
        task.nextRun(DateTime.utc(2026, 10, 24, 3, 0, 55)),
        DateTime.utc(2026, 10, 24, 3, 1),
      );
      final hourly = Schedule()
          .call(() {})
          .everyThirtySeconds()
          .cronExpression('0 * * * *');
      expect(
        hourly.nextRun(DateTime.utc(2026, 10, 24, 3, 0, 31)),
        DateTime.utc(2026, 10, 24, 4),
      );
    });
  });

  group('run', () {
    test('repeats the task until the minute ends; minute tasks run '
        'once', () async {
      await app.run(() async {
        final schedule = App.make<Schedule>();
        final ten = <int>[];
        final fifteen = <int>[];
        var minute = 0;
        schedule.call(() => ten.add(second())).everyTenSeconds().named('ten');
        schedule
            .call(() => fifteen.add(second()))
            .everyFifteenSeconds()
            .named('fifteen');
        schedule.call(() => minute++).everyMinute().named('minute');
        Clock.fake(at);
        final results = await app.scheduler().run();
        expect(ten, [0, 10, 20, 30, 40, 50]);
        expect(fifteen, [0, 15, 30, 45]);
        expect(minute, 1);
        expect(results, hasLength(11));
        expect(results.every((r) => r.ran && r.error == null), isTrue);
        expect(second(), 50, reason: 'it ends after the last tick');
      });
    });

    test('a run that starts late takes the current tick, then the next '
        'ones', () async {
      await app.run(() async {
        final ticks = <int>[];
        App.make<Schedule>()
            .call(() => ticks.add(second()))
            .everyThirtySeconds()
            .named('half');
        Clock.fake(at.add(const Duration(seconds: 7)));
        await app.scheduler().run();
        expect(ticks, [7, 30]);
      });
    });

    test('without sub-minute tasks, run returns at once', () async {
      await app.run(() async {
        App.make<Schedule>().call(() {}).everyMinute().named('minute');
        App.make<Schedule>()
            .call(() {})
            .everySecond()
            .weekdays()
            .named('weekdays only');
        Clock.fake(at);
        final results = await app.scheduler().run();
        expect(results.single.task.name, 'minute');
        expect(Clock.now(), at, reason: 'the clock did not move');
      });
    });

    test('filters are checked at every tick', () async {
      await app.run(() async {
        final ticks = <int>[];
        App.make<Schedule>()
            .call(() => ticks.add(second()))
            .everyTenSeconds()
            .when(() => second() >= 30)
            .named('late');
        Clock.fake(at);
        final results = await app.scheduler().run();
        expect(ticks, [30, 40, 50]);
        expect(results.map((r) => r.skipped), [
          'filter',
          'filter',
          'filter',
          null,
          null,
          null,
        ]);
      });
    });
  });

  group('a slow run skips the next ticks rather than queueing them', () {
    test('a run that takes 25 seconds skips two ticks', () async {
      await app.run(() async {
        final ticks = <int>[];
        App.make<Schedule>()
            .call(() {
              ticks.add(second());
              if (ticks.length == 1) {
                Clock.travel(const Duration(seconds: 25));
              }
            })
            .everyTenSeconds()
            .named('slow');
        final fake = Event.fake();
        Clock.fake(at);
        await app.scheduler().run();
        expect(ticks, [0, 30, 40, 50]);
        expect(
          fake.of<ScheduledTaskSkipped>().map((e) => e.reason),
          everyElement('overlap'),
        );
        expect(fake.dispatchedTimes<ScheduledTaskSkipped>(), greaterThan(0));
        Event.restore();
      });
    });

    test('in the background too', () async {
      await app.run(() async {
        final ticks = <int>[];
        App.make<Schedule>()
            .call(() {
              ticks.add(second());
              Clock.travel(const Duration(seconds: 15));
            })
            .everyTenSeconds()
            .runInBackground()
            .named('background');
        Clock.fake(at);
        await app.scheduler().run();
        expect(ticks, [0, 20, 40]);
      });
    });

    test('the next minute skips a tick still running from the one '
        'before', () async {
      await app.run(() async {
        final gate = Completer<void>();
        var runs = 0;
        App.make<Schedule>()
            .call(() {
              runs++;
              return gate.future;
            })
            .everyFiveSeconds()
            .named('hung');
        // A clock outside the runs' minutes: each run takes its first tick
        // only, without sleeping.
        final scheduler = Scheduler(
          App.make<Schedule>(),
          environment: 'testing',
          clock: () => at.add(const Duration(hours: 1)),
        );
        final first = scheduler.run(at);
        await Future<void>.delayed(Duration.zero);
        expect(runs, 1);
        final second = await scheduler.run(at.add(const Duration(minutes: 1)));
        expect(second.single.skipped, 'overlap');
        expect(runs, 1);
        gate.complete();
        expect((await first).single.ran, isTrue);
        final third = await scheduler.run(at.add(const Duration(minutes: 2)));
        expect(third.single.ran, isTrue);
        expect(runs, 2);
      });
    });
  });

  group('locks', () {
    Lock overlapLock(String name) =>
        Cache.store('database').lock('schedule:$name:* * * * *');

    test('withoutOverlapping still skips while another holds the lock, '
        'and releases it after each tick', () async {
      await app.run(() async {
        var runs = 0;
        App.make<Schedule>()
            .call(() => runs++)
            .everyTwentySeconds()
            .withoutOverlapping()
            .named('guarded');
        final held = Cache.store('database')
            .lock('schedule:guarded:* * * * *', owner: 'other');
        expect(await held.acquire(), isTrue);
        Clock.fake(at);
        final blocked = await app.scheduler().run();
        expect(blocked.map((r) => r.skipped), [
          'overlap',
          'overlap',
          'overlap',
        ]);
        expect(runs, 0);
        await held.forceRelease();
        Clock.fake(at.add(const Duration(minutes: 1)));
        final free = await app.scheduler().run();
        expect(free.map((r) => r.ran), [true, true, true]);
        expect(runs, 3);
        expect(await overlapLock('guarded').currentOwner(), isNull);
      });
    });

    test('onOneServer: the server that takes the minute runs its ticks; '
        'the other one stops trying', () async {
      await app.run(() async {
        final schedule = App.make<Schedule>();
        final ticks = <String>[];
        schedule
            .call(() => ticks.add('${second()}'))
            .everyFifteenSeconds()
            .onOneServer()
            .named('single');
        Scheduler server() => Scheduler(
          schedule,
          environment: 'testing',
          lockStore: Cache.store('database'),
        );
        Clock.fake(at);
        final one = await server().run();
        expect(ticks, ['0', '15', '30', '45']);
        Clock.fake(at);
        final two = await server().run();
        expect(one.map((r) => r.ran), everyElement(isTrue));
        expect(two.single.skipped, 'another server');
        expect(Clock.now(), at, reason: 'nothing left to wait for');
        expect(ticks, hasLength(4));
        // One lock for the minute, not one per tick.
        expect(await DB.table('cache_locks').count(), 1);
      });
    });
  });

  group('stopping', () {
    test('schedule:interrupt ends the repeats before the next tick', () async {
      await app.run(() async {
        final ticks = <int>[];
        var interruptAt = 10;
        late final Scheduler scheduler;
        App.make<Schedule>()
            .call(() async {
              ticks.add(second());
              if (second() == interruptAt) {
                await scheduler.interrupt();
              }
            })
            .everyTenSeconds()
            .named('deploy');
        scheduler = app.scheduler();
        Clock.fake(at);
        await scheduler.run();
        expect(ticks, [0, 10]);

        // The next run clears the signal, as Laravel's does.
        ticks.clear();
        interruptAt = -1;
        Clock.fake(at.add(const Duration(minutes: 1)));
        await app.scheduler().interrupt();
        await scheduler.run();
        expect(ticks, hasLength(6));
      });
    });

    test('the interrupt lasts until the end of the minute', () async {
      await app.run(() async {
        final store = Cache.store();
        Clock.fake(at.add(const Duration(seconds: 50)));
        await app.scheduler().interrupt();
        expect(await store.get<bool>(Scheduler.interruptKey), isTrue);
        Clock.travel(const Duration(seconds: 9));
        expect(await store.get<bool>(Scheduler.interruptKey), isTrue);
        Clock.travel(const Duration(seconds: 2));
        expect(await store.get<bool>(Scheduler.interruptKey), isNull);
      });
    });

    test('stop() wakes a run sleeping until its next tick', () async {
      await app.run(() async {
        var runs = 0;
        App.make<Schedule>()
            .call(() => runs++)
            .everyThirtySeconds()
            .named('half');
        // A clock of its own: the scheduler sleeps for real, 30 seconds.
        final scheduler = Scheduler(
          App.make<Schedule>(),
          environment: 'testing',
          clock: () => at,
        );
        final running = scheduler.run();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(runs, 1);
        scheduler.stop();
        final results = await running.timeout(const Duration(seconds: 2));
        expect(results, hasLength(1));
      });
    });

    test('stopping work() does not wait for the sub-minute loop', () async {
      await app.run(() async {
        final started = Completer<void>();
        App.make<Schedule>()
            .call(() {
              if (!started.isCompleted) {
                started.complete();
              }
            })
            .everyThirtySeconds()
            .named('half');
        final scheduler = Scheduler(
          App.make<Schedule>(),
          environment: 'testing',
          clock: () => at,
        );
        final working = scheduler.work();
        await started.future;
        scheduler.stop(drain: const Duration(minutes: 1));
        await working.timeout(const Duration(seconds: 2));
      });
    });
  });
}
