// Issue #160: stopping the scheduler, failing filters and listeners, and
// onOneServer keys.
import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<String> ran = <String>[];

final class Greet extends Job {
  const Greet(this.name);
  final String name;
  @override
  String get jobName => 'greet';
  @override
  Map<String, Object?> toJson() => {'name': name};
  @override
  Future<void> handle(JobContext ctx) async => ran.add('greet:$name');
}

void main() {
  late Application app;
  final at = DateTime.utc(2026, 10, 24, 3, 0);

  setUp(() async {
    ran.clear();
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
            .withJobs([
              JobDefinition('greet', (j) => Greet(j['name']! as String)),
            ])
            .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });

  tearDown(() => app.shutdown());

  Lock overlapLock(String name) =>
      Cache.store('database').lock('schedule:$name:* * * * *');

  group('stopping', () {
    test('releases the overlap lock of a task still running after the '
        'drain', () async {
      await app.run(() async {
        final gate = Completer<void>();
        final started = Completer<void>();
        App.make<Schedule>()
            .call(() {
              started.complete();
              return gate.future;
            })
            .everyMinute()
            .withoutOverlapping()
            .named('long');
        final scheduler = Scheduler(
          App.make<Schedule>(),
          environment: 'testing',
          lockStore: Cache.store('database'),
          clock: () => at,
        );
        final working = scheduler.work(tick: const Duration(milliseconds: 5));
        await started.future;
        expect(await overlapLock('long').currentOwner(), isNotNull);

        scheduler.stop(drain: const Duration(milliseconds: 20));
        await working;
        expect(await overlapLock('long').currentOwner(), isNull);
        expect(scheduler.runningTasks, 0);
        gate.complete();
      });
    });

    /// A scheduler that may be restarted, with the clock [now] and commands
    /// that [run].
    Scheduler restartable(
      DateTime Function() now,
      Future<int> Function(String command) run,
    ) => Scheduler(
      App.make<Schedule>(),
      environment: 'testing',
      lockStore: Cache.store('database'),
      clock: now,
      commandRunner: (command, _) => run(command),
    )..afterRestart = 'it ends';

    test('a restart ends it with the minute: the rest of the tasks run, once, '
        'also those that begin after the minute', () async {
      await app.run(() async {
        final ran = <String>[];
        var now = at;
        App.make<Schedule>()
          ..command('releases').everyMinute()
          ..command('later').everyMinute()
          ..command('last').everyMinute();
        final scheduler = restartable(() => now, (command) async {
          ran.add(command);
          final scheduler = Scheduler.current!;
          switch (command) {
            case 'releases':
              scheduler.onRestart(() => ran.add('forgotten'))();
              scheduler
                ..onRestart(() => ran.add('told'))
                ..restart()
                ..restart();
              return 1;
            case 'later':
              expect(scheduler.restarting, isTrue);
              now = now.add(const Duration(minutes: 1));
              await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          return 0;
        });
        expect(Scheduler.current, isNull);
        await scheduler
            .work(tick: const Duration(milliseconds: 5))
            .timeout(const Duration(seconds: 10));
        expect(ran, ['releases', 'told', 'later', 'last']);
        expect(scheduler.abandonedTasks, 0);
        expect(scheduler.restarting, isTrue);
      });
    });

    /// How long [work] goes on after a restart asked for 28 seconds into
    /// the next minute, which it has not begun, with a task that never ends.
    Future<Duration> cutOff({
      void Function(Scheduler scheduler)? before,
      void Function(Scheduler scheduler)? after,
    }) => app.run(() async {
      var now = at;
      App.make<Schedule>()
        ..call(() => Completer<void>().future)
            .everyMinute()
            .runInBackground()
            .named('long')
        ..command('releases').everyMinute();
      final watch = Stopwatch();
      final scheduler = restartable(() => now, (_) async {
        final scheduler = Scheduler.current!;
        now = at.add(const Duration(seconds: 88));
        watch.start();
        before?.call(scheduler);
        await Future<void>.delayed(Duration.zero);
        scheduler.restart();
        after?.call(scheduler);
        return 1;
      });
      await scheduler.work().timeout(const Duration(seconds: 20));
      // The task that never ends.
      expect(scheduler.abandonedTasks, isPositive);
      return watch.elapsed;
    });

    const twoSeconds = Duration(milliseconds: 1500);

    test('a restart gives a task thirty seconds after the minute that was '
        'begun, so the next one is there for the minute after', () async {
      expect(await cutOff(), greaterThan(twoSeconds));
    });

    for (final (moment, before) in [('before', true), ('after', false)]) {
      test('a stop asked for $moment it, with a longer drain, does not make it '
          'longer', () async {
        void stop(Scheduler scheduler) =>
            scheduler.stop(drain: const Duration(minutes: 5));
        expect(
          await cutOff(
            before: before ? stop : null,
            after: before ? null : stop,
          ),
          greaterThan(twoSeconds),
        );
      });
    }

    test('a restart that cannot wait ends it at once', () async {
      expect(
        await cutOff(after: (scheduler) => scheduler.restartNow()),
        lessThan(twoSeconds),
      );
    });

    test('a command of a scheduler nobody would start again has none to '
        'restart', () async {
      await app.run(() async {
        final seen = <Scheduler?>[];
        App.make<Schedule>().command('looks').everyMinute();
        final scheduler = restartable(() => at, (_) async {
          seen.add(Scheduler.current);
          return 0;
        });
        await scheduler.run();
        scheduler.afterRestart = null;
        await scheduler.run();
        expect(seen, [scheduler, null]);
      });
    });

    test('waits for a task that finishes within the drain', () async {
      await app.run(() async {
        final gate = Completer<void>();
        final started = Completer<void>();
        var finished = false;
        App.make<Schedule>()
            .call(() async {
              started.complete();
              await gate.future;
              finished = true;
            })
            .everyMinute()
            .runInBackground()
            .withoutOverlapping()
            .named('report');
        final scheduler = Scheduler(
          App.make<Schedule>(),
          environment: 'testing',
          lockStore: Cache.store('database'),
          clock: () => at,
        );
        final working = scheduler.work(tick: const Duration(milliseconds: 5));
        await started.future;
        scheduler.stop(drain: const Duration(minutes: 1));
        var returned = false;
        unawaited(working.then((_) => returned = true));
        await Future<void>.delayed(Duration.zero);
        expect(returned, isFalse, reason: 'work() waits for the task');
        gate.complete();
        await working;
        expect(finished, isTrue);
        expect(await overlapLock('report').currentOwner(), isNull);
      });
    });

    test('schedule:clear-cache releases left-behind overlap locks', () async {
      await app.run(() async {
        App.make<Schedule>()
            .call(() {})
            .everyMinute()
            .withoutOverlapping()
            .named('nightly');
        App.make<Schedule>().call(() {}).everyMinute().named('plain');
        App.make<Schedule>()
            .call(() {})
            .hourly()
            .withoutOverlapping()
            .named('after a plain one');
        final held = Cache.store('database')
            .lock('schedule:nightly:* * * * *', owner: 'killed');
        expect(await held.acquire(), isTrue);
        expect(await app.scheduler().clearCache(), [
          'nightly',
          'after a plain one',
        ]);
        expect(await held.currentOwner(), isNull);
      });
    });
  });

  group('a task that throws before it runs', () {
    test('a throwing filter skips only its own task', () async {
      await app.run(() async {
        final schedule = App.make<Schedule>();
        schedule
            .call(() => ran.add('filtered'))
            .everyMinute()
            .when(() => throw StateError('query failed'))
            .named('filtered');
        schedule.call(() => ran.add('other')).everyMinute().named('other');
        final fake = Event.fake();
        final results = await app.scheduler().run(at);
        expect(results.first.skipped, 'error');
        expect(results.first.error, isStateError);
        expect(results.last.ran, isTrue);
        expect(ran, ['other']);
        expect(fake.dispatchedTimes<ScheduledTaskSkipped>(), 1);
        Event.restore();
      });
    });

    test('a throwing ScheduledTaskStarting listener does not leak the '
        'overlap lock', () async {
      await app.run(() async {
        Event.listen<ScheduledTaskStarting>((_) => throw StateError('no'));
        App.make<Schedule>()
            .call(() => ran.add('leaky'))
            .everyMinute()
            .withoutOverlapping()
            .named('leaky');
        final results = await app.scheduler().run(at);
        expect(results.single.ran, isTrue);
        expect(ran, ['leaky']);
        expect(await overlapLock('leaky').currentOwner(), isNull);
      });
    });
  });

  group('onOneServer', () {
    test(
      'keys on the run start: a slow server cannot drift a minute',
      () async {
        await app.run(() async {
          final schedule = App.make<Schedule>();
          schedule
              .call(() => ran.add('b'))
              .everyMinute()
              .onOneServer()
              .named('b');
          Scheduler server(DateTime now) => Scheduler(
            schedule,
            environment: 'testing',
            lockStore: Cache.store('database'),
            clock: () => now,
          );
          // Server 1 reaches B after a slow task carried it into 03:01.
          final one = server(at.add(const Duration(minutes: 1, seconds: 5)));
          final two = server(at);
          expect((await one.run(at)).single.ran, isTrue);
          expect((await two.run(at)).single.skipped, 'another server');
          expect(ran, ['b']);
        });
      },
    );

    test('a minute ends for each server at the same time, and a run for '
        'another minute is not in the way of that one', () async {
      await app.run(() async {
        var now = at;
        Scheduler server({Future<void>? held}) {
          final schedule = Schedule();
          schedule.call(() => held).everyMinute().named('before');
          schedule
              .call(() => ran.add('charge'))
              .everyMinute()
              .named('charge')
              .onOneServer();
          return Scheduler(
            schedule,
            environment: 'testing',
            lockStore: Cache.store('database'),
            clock: () => now,
          );
        }

        void later(Duration time) => Clock.fake(now = now.add(time));
        addTearDown(Clock.restore);
        later(Duration.zero);
        expect((await server().run()).last.ran, isTrue);
        later(const Duration(seconds: 45));
        final gate = Completer<void>();
        final slow = server(held: gate.future).run();
        later(const Duration(hours: 23, seconds: -30));
        gate.complete();
        expect((await slow).last.skipped, 'late');
        expect(ran, ['charge']);

        // Asked half an hour before for that minute, which is then its own.
        later(const Duration(minutes: 29, seconds: 45));
        final next = at.add(const Duration(days: 1));
        expect((await server().run(at)).last.ran, isTrue);
        later(next.difference(now));
        expect((await server().run()).last.ran, isTrue);
        expect(ran, ['charge', 'charge', 'charge']);
      });
    });

    test('a run for a time that this server\'s clock has not reached runs once '
        'for all servers', () async {
      await app.run(() async {
        for (final behind in const [
          Duration(seconds: 2),
          Duration(milliseconds: 500),
        ]) {
          ran.clear();
          await DB.table('cache_locks').delete();
          var now = at.subtract(behind);
          void later(Duration time) => Clock.fake(now = now.add(time));
          addTearDown(Clock.restore);
          later(Duration.zero);
          Future<TaskRunResult> server() async {
            final schedule = Schedule();
            schedule
                .call(() => ran.add('charge'))
                .everyMinute()
                .named('charge')
                .onOneServer();
            final results = await Scheduler(
              schedule,
              environment: 'testing',
              lockStore: Cache.store('database'),
              clock: () => now,
            ).run(at);
            return results.single;
          }

          expect((await server()).skipped, isNull);
          later(const Duration(seconds: 5));
          expect((await server()).skipped, 'another server');
          expect(ran, ['charge']);
        }
      });
    });

    test('a server that is hours late leaves what another one ran, and the '
        'next day is nobody\'s yet', () async {
      await app.run(() async {
        var now = at;
        final log = MemoryHandler();
        // Two servers with the same tasks; the first one is held up on one.
        Scheduler server({Future<void>? held}) {
          final schedule = Schedule();
          schedule.call(() => held).everyMinute().named('before');
          schedule
              .call(() => ran.add('charge'))
              .dailyAt('03:00')
              .onOneServer()
              .named('charge');
          return Scheduler(
            schedule,
            environment: 'testing',
            lockStore: Cache.store('database'),
            logger: Logger(handlers: [log]),
            clock: () => now,
          );
        }

        Clock.fake(at);
        addTearDown(Clock.restore);
        void later(Duration time) {
          Clock.travel(time);
          now = now.add(time);
        }

        for (final late in const [Duration(minutes: 61), Duration(hours: 9)]) {
          ran.clear();
          final day = now;
          final gate = Completer<void>();
          final slow = server(held: gate.future).run(day);
          expect((await server().run(day)).last.ran, isTrue);
          later(late);
          gate.complete();
          expect((await slow).last.skipped, 'another server');
          expect(ran, ['charge']);
          later(const Duration(days: 1) - late);
        }

        // One that comes when that lock has expired, and the next day's would
        // be in its way, leaves both alone.
        ran.clear();
        var gate = Completer<void>();
        var slow = server(held: gate.future).run(now);
        expect((await server().run(now)).last.ran, isTrue);
        later(const Duration(hours: 23, minutes: 30));
        gate.complete();
        expect((await slow).last.skipped, 'late');
        expect(log.matching(LogLevel.warning, '[charge]'), hasLength(1));
        later(const Duration(minutes: 30));
        expect((await server().run(now)).last.ran, isTrue);
        expect(ran, ['charge', 'charge']);
        later(const Duration(days: 1));

        // One that comes first, but late, holds the minute no longer.
        ran.clear();
        gate = Completer<void>();
        slow = server(held: gate.future).run(now);
        later(const Duration(hours: 9));
        gate.complete();
        expect((await slow).last.ran, isTrue);
        later(const Duration(hours: 15));
        expect((await server().run(now)).last.ran, isTrue);
        expect(ran, ['charge', 'charge']);
      });
    });

    test('unnamed jobs of one class are told apart', () async {
      await app.run(() async {
        final schedule = App.make<Schedule>();
        schedule.job(const Greet('a')).everyMinute().onOneServer();
        schedule.job(const Greet('b')).everyMinute().onOneServer();
        final results = await app.scheduler().run(at);
        expect(results.map((r) => r.ran), [true, true]);
        expect(ran, ['greet:a', 'greet:b']);
      });
    });

    test('an unnamed closure is refused', () async {
      await app.run(() async {
        App.make<Schedule>().call(() {}).everyMinute().onOneServer();
        final results = await app.scheduler().run(at);
        expect(results.single.error, isStateError);
      });
    });

    test('lock rows are reused from one day to the next', () async {
      await app.run(() async {
        App.make<Schedule>()
            .call(() {})
            .everyMinute()
            .onOneServer()
            .named('daily');
        final scheduler = app.scheduler();
        await scheduler.run(at);
        final rows = await DB.table('cache_locks').count();
        expect(rows, 1);
        for (var day = 1; day <= 3; day++) {
          await scheduler.run(at.add(Duration(days: day)));
        }
        expect(await DB.table('cache_locks').count(), rows);
      });
    });
  });
}
