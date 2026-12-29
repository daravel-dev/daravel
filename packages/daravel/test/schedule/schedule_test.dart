import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class Ping extends Job {
  const Ping();
  static const String jobName_ = 'ping';
  @override
  String get jobName => jobName_;
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async => pings++;
  static int pings = 0;
}

void main() {
  late Application app;
  final at = DateTime.utc(2026, 10, 24, 3, 0);

  setUp(() async {
    Ping.pings = 0;
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'sync',
        })
        .withJobs([JobDefinition(Ping.jobName_, (_) => const Ping())])
        .create();
    await app.boot();
  });

  tearDown(() => app.shutdown());

  test('each call sets its own fields, as in Laravel', () {
    String cron(void Function(ScheduledTask task) calls) {
      final task = Schedule().call(() {});
      calls(task);
      return task.cron.expression;
    }

    // The example of Laravel's documentation: hourly, on weekdays alone.
    expect(cron((t) => t.weekdays().hourly()), '0 * * * 1-5');
    expect(cron((t) => t.weekly().mondays().at('13:00')), '0 13 * * 1');
    expect(cron((t) => t.weekends().everyFiveMinutes()), '*/5 * * * 0,6');
    expect(cron((t) => t.sundays().daily()), '0 0 * * 0');
    expect(cron((t) => t.monthly().at('15:30')), '30 15 1 * *');
    expect(cron((t) => t.quarterly().twiceDaily(1, 13)), '0 1,13 1 1-12/3 *');
    expect(cron((t) => t.dailyAt('08:00').everyMinute()), '* 8 * * *');
    expect(cron((t) => t.dailyAt('08:15').hourly()), '0 8 * * *');
    expect(cron((t) => t.dailyAt('08:15').hourlyAt(20)), '20 * * * *');
    expect(cron((t) => t.fridays().everyTenSeconds()), '* * * * 5');
    expect(cron((t) => t.weekdays().cronExpression('@daily')), '0 0 * * *');
  });

  test('fluent frequencies produce cron expressions', () {
    final schedule = Schedule();
    expect(schedule.call(() {}).daily().cron.expression, '0 0 * * *');
    expect(
      schedule.call(() {}).dailyAt('13:45').cron.expression,
      '45 13 * * *',
    );
    expect(
      schedule.call(() {}).everyFifteenMinutes().cron.expression,
      '*/15 * * * *',
    );
    expect(
      schedule.call(() {}).weeklyOn(DateTime.sunday, '02:00').cron.expression,
      '0 2 * * 0',
    );
    expect(
      schedule.call(() {}).weeklyOn(DateTime.monday).cron.expression,
      '0 0 * * 1',
    );
    expect(
      schedule.call(() {}).monthlyOn(15, '08:30').cron.expression,
      '30 8 15 * *',
    );
    expect(
      schedule.call(() {}).hourly().weekdays().cron.expression,
      '0 * * * 1-5',
    );
    expect(
      schedule.call(() {}).twiceDaily(1, 13).cron.expression,
      '0 1,13 * * *',
    );
    final task = schedule
        .call(() {})
        .dailyAt('10:00')
        .timezone(const Duration(hours: 8))
        .named('wib');
    // 10:00 at UTC+8 is 02:00 UTC.
    expect(task.isDue(DateTime.utc(2026, 10, 24, 2, 0)), isTrue);
    expect(task.isDue(DateTime.utc(2026, 10, 24, 10, 0)), isFalse);
    expect(
      task.nextRun(DateTime.utc(2026, 10, 24, 3)),
      DateTime.utc(2026, 10, 25, 2),
    );
    expect(task.name, 'wib');
    expect(schedule.tasks, hasLength(9));
  });

  test('every frequency of Laravel sets the fields Laravel sets', () {
    // ManagesFrequencies.php (12.75), its default arguments included.
    String cron(void Function(ScheduledTask task) calls) {
      final task = Schedule().call(() {});
      calls(task);
      return task.cron.expression;
    }

    expect(cron((t) => t.everyThreeMinutes()), '*/3 * * * *');
    expect(cron((t) => t.everyFourMinutes()), '*/4 * * * *');
    expect(cron((t) => t.everyOddHour()), '0 1-23/2 * * *');
    expect(cron((t) => t.everyOddHour(15)), '15 1-23/2 * * *');
    expect(cron((t) => t.everyTwoHours()), '0 */2 * * *');
    expect(cron((t) => t.everyTwoHours(15)), '15 */2 * * *');
    expect(cron((t) => t.everyThreeHours()), '0 */3 * * *');
    expect(cron((t) => t.everyThreeHours(15)), '15 */3 * * *');
    expect(cron((t) => t.everyFourHours()), '0 */4 * * *');
    expect(cron((t) => t.everyFourHours(15)), '15 */4 * * *');
    expect(cron((t) => t.everySixHours()), '0 */6 * * *');
    expect(cron((t) => t.everySixHours(15)), '15 */6 * * *');
    expect(cron((t) => t.twiceDailyAt()), '0 1,13 * * *');
    expect(cron((t) => t.twiceDailyAt(3, 15, 10)), '10 3,15 * * *');
    expect(cron((t) => t.tuesdays()), '* * * * 2');
    expect(cron((t) => t.wednesdays()), '* * * * 3');
    expect(cron((t) => t.thursdays()), '* * * * 4');
    expect(cron((t) => t.saturdays()), '* * * * 6');
    expect(cron((t) => t.twiceMonthly()), '0 0 1,16 * *');
    expect(cron((t) => t.twiceMonthly(5, 20, '13:30')), '30 13 5,20 * *');
    expect(cron((t) => t.daysOfMonth([1, 10, 20])), '0 0 1,10,20 * *');
    expect(cron((t) => t.quarterlyOn()), '0 0 1 1-12/3 *');
    expect(cron((t) => t.quarterlyOn(4, '14:05')), '5 14 4 1-12/3 *');
    expect(cron((t) => t.yearlyOn()), '0 0 1 1 *');
    expect(cron((t) => t.yearlyOn(6, 17, '08:15')), '15 8 17 6 *');
    expect(cron((t) => t.days([1, 3, 5])), '* * * * 1,3,5');
    expect(
      cron((t) => t.hourly().days([DateTime.sunday, DateTime.friday])),
      '0 * * * 7,5',
    );
    expect(() => cron((t) => t.days([])), throwsA(isA<CronFormatException>()));
    expect(() => cron((t) => t.days([8])), throwsA(isA<CronFormatException>()));
    expect(
      () => cron((t) => t.daysOfMonth([])),
      throwsA(isA<CronFormatException>()),
    );
  });

  test('lastDayOfMonth is the last day of the month under way', () {
    // Laravel puts the current month's last day in the expression, in a
    // process that lives for one minute; a scheduler here lives for months.
    final task = Schedule().call(() {}).lastDayOfMonth('23:30');
    expect(task.cron.expression, '30 23 L * *');
    final runs = <DateTime>[];
    var at = DateTime.utc(2027, 12, 31, 23, 30);
    for (var i = 0; i < 4; i++) {
      runs.add(at = task.nextRun(at)!);
    }
    expect(runs, [
      DateTime.utc(2028, 1, 31, 23, 30),
      DateTime.utc(2028, 2, 29, 23, 30),
      DateTime.utc(2028, 3, 31, 23, 30),
      DateTime.utc(2028, 4, 30, 23, 30),
    ]);
    expect(task.isDue(DateTime.utc(2028, 1, 30, 23, 30)), isFalse);
    expect(task.isDue(DateTime.utc(2027, 2, 28, 23, 30)), isTrue);
    expect(task.isDue(DateTime.utc(2028, 2, 28, 23, 30)), isFalse);
    expect(
      Schedule().call(() {}).lastDayOfMonth().cron.expression,
      '0 0 L * *',
    );
    // The month of the task's zone: 31 January 00:00 there is the 30th here.
    final jakarta = Schedule()
        .call(() {})
        .lastDayOfMonth()
        .timezone('Asia/Jakarta');
    expect(jakarta.isDue(DateTime.utc(2028, 1, 30, 17)), isTrue);
    expect(jakarta.isDue(DateTime.utc(2028, 1, 31)), isFalse);
  });

  test('an annual task lists the first occurrence of a repeated time', () {
    final task = Schedule()
        .call(() {})
        .cronExpression('30 1 1 11 *')
        .timezone('America/New_York');
    final first = DateTime.utc(2026, 11, 1, 5, 30);
    expect(task.nextRun(DateTime.utc(2026)), first);
    expect(task.nextRun(first), DateTime.utc(2026, 11, 1, 6, 30));
  });

  test('IANA zones follow daylight saving time', () {
    final schedule = Schedule();
    final ny = schedule
        .call(() {})
        .dailyAt('09:00')
        .timezone('America/New_York');
    expect(ny.timezoneName, 'America/New_York');
    // 09:00 is 14:00 UTC in winter (EST) and 13:00 UTC in summer (EDT).
    expect(ny.isDue(DateTime.utc(2026, 1, 15, 14)), isTrue);
    expect(ny.isDue(DateTime.utc(2026, 1, 15, 13)), isFalse);
    expect(ny.isDue(DateTime.utc(2026, 7, 15, 13)), isTrue);
    expect(ny.isDue(DateTime.utc(2026, 7, 15, 14)), isFalse);
    // Clocks go forward on 2026-03-08: the next 09:00 is already EDT.
    expect(
      ny.nextRun(DateTime.utc(2026, 3, 7, 15)),
      DateTime.utc(2026, 3, 8, 13),
    );

    // Values below were checked against Laravel 12 (dragonmantank/cron-
    // expression on PHP DateTime). 02:30 does not exist that night: it
    // runs once, at 03:30 EDT (07:30 UTC).
    final gap = schedule
        .call(() {})
        .dailyAt('02:30')
        .timezone('America/New_York');
    expect(
      [
        for (var hour = 5; hour <= 9; hour++)
          gap.isDue(DateTime.utc(2026, 3, 8, hour, 30)),
      ],
      [false, false, true, false, false],
    );
    expect(
      gap.nextRun(DateTime.utc(2026, 3, 8, 3)),
      DateTime.utc(2026, 3, 8, 7, 30),
    );
    // 01:30 happens twice when the clocks go back on 2026-11-01: it runs
    // at both (05:30 and 06:30 UTC).
    final repeated = schedule
        .call(() {})
        .dailyAt('01:30')
        .timezone('America/New_York');
    expect(
      [
        for (var hour = 4; hour <= 7; hour++)
          repeated.isDue(DateTime.utc(2026, 11, 1, hour, 30)),
      ],
      [false, true, true, false],
    );
    expect(
      repeated.nextRun(DateTime.utc(2026, 11, 1, 5, 31)),
      DateTime.utc(2026, 11, 1, 6, 30),
    );
    final every30 = schedule
        .call(() {})
        .everyThirtyMinutes()
        .timezone('America/New_York');
    expect(every30.isDue(DateTime.utc(2026, 3, 8, 6, 30)), isTrue);
    expect(every30.isDue(DateTime.utc(2026, 3, 8, 7)), isTrue);

    final jakarta = schedule
        .call(() {})
        .dailyAt('07:00')
        .timezone('Asia/Jakarta');
    expect(jakarta.isDue(DateTime.utc(2026, 10, 24)), isTrue);
    expect(jakarta.timezoneOffset, const Duration(hours: 7));

    final fixed = schedule.call(() {}).timezone(const Duration(hours: -3));
    expect(fixed.timezoneName, '-03:00');
    expect(schedule.call(() {}).timezoneName, '+00:00');

    expect(
      () => schedule.call(() {}).timezone('Mars/Olympus_Mons'),
      throwsArgumentError,
    );
    // Alias names PHP accepts (not in the canonical-only data set).
    for (final alias in ['UTC', 'GMT', 'US/Eastern', 'Asia/Saigon']) {
      expect(schedule.call(() {}).timezone(alias).timezoneName, alias);
    }
    expect(
      schedule
          .call(() {})
          .dailyAt('09:00')
          .timezone('US/Eastern')
          .isDue(DateTime.utc(2026, 1, 15, 14)),
      isTrue,
    );
    expect(() => schedule.call(() {}).timezone(7), throwsArgumentError);
  });

  test('SCHEDULE_TIMEZONE is the zone of tasks without their own '
      "(Laravel's app.schedule_timezone)", () async {
    final zoned = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'SCHEDULE_TIMEZONE': 'Asia/Jakarta',
        })
        .withSchedule((schedule) {
          schedule.call(() {}).dailyAt('08:00').named('local');
          schedule
              .call(() {})
              .dailyAt('08:00')
              .timezone(Duration.zero)
              .named('utc');
        })
        .create();
    await zoned.boot();
    addTearDown(zoned.shutdown);
    final tasks = {
      for (final t in zoned.container.make<Schedule>().tasks) t.name: t,
    };
    expect(tasks['local']!.timezoneName, 'Asia/Jakarta');
    expect(tasks['local']!.isDue(DateTime.utc(2026, 10, 24, 1)), isTrue);
    expect(tasks['utc']!.isDue(DateTime.utc(2026, 10, 24, 8)), isTrue);
    // Without it, tasks stay in UTC.
    expect(app.container.make<Schedule>().timezone, isNull);
    expect(
      ScheduledTask.wallTime(DateTime.utc(2026, 7, 1, 12), 'America/New_York'),
      DateTime.utc(2026, 7, 1, 8),
    );
  });

  test('runs due tasks with hooks, filters, jobs and events', () async {
    await app.run(() async {
      final schedule = App.make<Schedule>();
      final log = <String>[];
      schedule
          .call(() => log.add('nightly'))
          .dailyAt('03:00')
          .before(() => log.add('before'))
          .after(() => log.add('after'))
          .onSuccess(() => log.add('ok'))
          .named('nightly');
      schedule
          .call(() => log.add('skipped'))
          .dailyAt('03:00')
          .when(() => false)
          .named('filtered');
      schedule.call(() => log.add('prod-only')).dailyAt('03:00').environments([
        'production',
      ]);
      schedule.call(() => log.add('later')).dailyAt('04:00');
      schedule
          .call(() => throw StateError('boom'))
          .everyMinute()
          .onFailure((e) => log.add('failed:$e'))
          .named('broken');
      schedule.job(const Ping()).everyMinute();

      final fake = Event.fake();
      final results = await app.scheduler().run(at);
      expect(results.map((r) => r.task.name), [
        'nightly',
        'filtered',
        'Closure',
        'broken',
        'Ping',
      ]);
      expect(results[0].ran, isTrue);
      expect(results[1].skipped, 'filter');
      expect(results[2].skipped, 'filter');
      expect(results[3].error, isA<StateError>());
      expect(results[4].ran, isTrue);
      expect(log, [
        'before',
        'nightly',
        'ok',
        'after',
        'failed:Bad state: boom',
      ]);
      expect(Ping.pings, 1);
      expect(fake.dispatchedTimes<ScheduledTaskStarting>(), 3);
      expect(
        fake.of<ScheduledTaskFinished>((e) => !e.succeeded).single.task,
        'broken',
      );
      expect(fake.dispatchedTimes<ScheduledTaskSkipped>(), 2);
      Event.restore();
    });
  });

  test('between and unlessBetween look at the time the run is for', () async {
    // The clock of the process says something else: a scheduler with a clock
    // of its own, or a task that comes late, after a slow one.
    Clock.fake(DateTime.utc(2026, 12, 29, 18));
    addTearDown(Clock.restore);
    final ran = <String>[];
    final schedule = Schedule(timezone: 'Asia/Jakarta');
    void task(String name) => schedule.call(() => ran.add(name)).named(name);
    task('inside');
    schedule.tasks.last.between('08:00', '10:00');
    task('outside');
    schedule.tasks.last.unlessBetween('08:00', '10:00');

    // 09:00 in Jakarta.
    final at = DateTime.utc(2026, 12, 29, 2);
    await Scheduler(schedule, environment: 'testing').run(at);
    await Scheduler(schedule, environment: 'testing', clock: () => at).run();
    expect(ran, ['inside', 'inside']);
    // 01:00 there, by the clock.
    await Scheduler(schedule, environment: 'testing').run();
    expect(ran, ['inside', 'inside', 'outside']);
  });

  test('withoutOverlapping skips while the lock is held; onOneServer needs cluster scope', () async {
    await app.run(() async {
      final schedule = App.make<Schedule>();
      var runs = 0;
      schedule
          .call(() => runs++)
          .everyMinute()
          .withoutOverlapping()
          .named('slow');
      final scheduler = app.scheduler();
      // The overlap lock names the task and its expression.
      final lock = Cache.store('process')
          .lock('schedule:slow:* * * * *', owner: 'other');
      expect(await lock.acquire(), isTrue);
      final blocked = await scheduler.run(at);
      expect(blocked.single.skipped, 'overlap');
      expect(runs, 0);
      await lock.forceRelease();
      expect((await scheduler.run(at)).single.ran, isTrue);
      expect(runs, 1);
      // Lock is released after the run.
      expect(await lock.currentOwner(), isNull);

      schedule.call(() {}).everyMinute().onOneServer().named('single');
      final results = await scheduler.run(at);
      expect(results.last.skipped, 'error');
      expect(results.last.error, isA<ConfigException>());
      expect(results.first.ran, isTrue, reason: 'the other task still ran');
    });
  });

  test(
    'an unnamed closure with withoutOverlapping is refused at run',
    () async {
      await app.run(() async {
        // Every unnamed closure is called `Closure`: they would share one
        // lock and the second one due in a minute would always be skipped.
        App.make<Schedule>().call(() {}).everyMinute().withoutOverlapping();
        final results = await app.scheduler().run(at);
        expect(results.map((r) => r.error), everyElement(isStateError));
      });
    },
  );

  test('a task that never completes does not stop the scheduler', () async {
    await app.run(() async {
      final schedule = App.make<Schedule>();
      var ticks = 0;
      final hung = Completer<void>();
      schedule.call(() => ticks++).everyMinute().named('ticker');
      schedule.call(() => hung.future).everyMinute().named('hung');
      var now = at;
      final scheduler = Scheduler(
        schedule,
        environment: 'testing',
        clock: () => now,
      );
      final working = scheduler.work(tick: const Duration(milliseconds: 20));
      // The first minute: the ticker runs, then the hung task never returns.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(ticks, 1);
      // The next minute still ticks, although the hung task is pending.
      now = at.add(const Duration(minutes: 1));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(ticks, 2, reason: 'the scheduler did not wait on the hung task');
      scheduler.stop(drain: const Duration(milliseconds: 50));
      await working.timeout(const Duration(seconds: 2));
      hung.complete();
    });
  });

  test('commands run through the command runner', () async {
    await app.run(() async {
      final calls = <String>[];
      App.make<Schedule>().command('cache:clear', const [
        'memory',
      ]).everyMinute();
      final scheduler = app.scheduler(
        commandRunner: (command, args) async {
          calls.add('$command ${args.join(' ')}');
          return 0;
        },
      );
      final result = (await scheduler.run(at)).single;
      expect(result.error, isNull);
      expect(calls, ['cache:clear memory']);
      expect(result.task.name, 'cache:clear memory');
    });
  });

  test('a command string reaches a custom runner as written, blanks, '
      'quotes and all; the task keeps it as its name', () async {
    await app.run(() async {
      final calls = <List<String>>[];
      final schedule = App.make<Schedule>();
      schedule.command('queue:prune-batches --hours=48').everyMinute();
      // A quote left open: defining it does not throw.
      schedule.command('mail:send "Ana', ['--force']).everyMinute();
      final scheduler = app.scheduler(
        commandRunner: (command, args) async {
          calls.add([command, ...args]);
          return 0;
        },
      );
      final results = await scheduler.run(at);
      expect(results.map((r) => r.error), everyElement(isNull));
      expect(calls, [
        ['queue:prune-batches --hours=48'],
        ['mail:send "Ana', '--force'],
      ]);
      expect(
        [for (final r in results) r.task.name],
        ['queue:prune-batches --hours=48', 'mail:send "Ana --force'],
      );
      expect(
        [
          for (final task in schedule.tasks)
            (task.action as CommandAction).command,
        ],
        ['queue:prune-batches --hours=48', 'mail:send "Ana'],
      );
    });
  });
}
