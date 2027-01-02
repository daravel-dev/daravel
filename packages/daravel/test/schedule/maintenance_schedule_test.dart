import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `dartisan down` holds the scheduled tasks, as Laravel's `Event::isDue`
/// and its `schedule:run` do.
void main() {
  late Directory base;
  late Application app;
  final ran = <String>[];
  final skipped = <String>[];

  setUp(() async {
    ran.clear();
    skipped.clear();
    base = Directory.systemTemp.createTempSync('daravel_down_schedule');
    app = Application.configure(basePath: base.path).withEnv({
      'APP_ENV': 'testing',
      'LOG_CHANNEL': 'null',
      'DB_DATABASE': ':memory:',
      'QUEUE_CONNECTION': 'sync',
    }).create();
    await app.boot();
    app.container.make<EventDispatcher>().listen<ScheduledTaskSkipped>(
      (event) => skipped.add('${event.task}: ${event.reason}'),
    );
  });
  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  Schedule schedule() => app.container.make<Schedule>();
  Future<void> down() =>
      app.maintenanceMode.activate(MaintenanceModeDriver.payload());

  test('a due task is skipped while the application is down', () async {
    var filters = 0;
    schedule().call(() => ran.add('report')).named('report').when(() {
      filters++;
      return true;
    });
    await down();
    final results = await app.scheduler().run();
    expect(ran, isEmpty);
    expect(results.single.skipped, 'maintenance');
    expect(skipped, ['report: maintenance']);
    expect(filters, 0, reason: 'a filter may read the tables too');

    await app.maintenanceMode.deactivate();
    await app.scheduler().run();
    expect(ran, ['report']);
  });

  test('`down` in the middle of a minute holds the next task and the next '
      'tick', () async {
    schedule()
        .call(() async {
          ran.add('first');
          await down();
        })
        .named('first');
    schedule().call(() => ran.add('second')).named('second');
    await app.scheduler().run();
    expect(ran, ['first']);
  });

  test('a sub-minute task is skipped tick by tick', () async {
    Clock.fake(DateTime.utc(2026, 12, 31, 8));
    addTearDown(Clock.restore);
    schedule()
        .call(() async {
          ran.add('tick');
          if (ran.length == 2) {
            await down();
          }
        })
        .named('tick')
        .everyTenSeconds();
    await app.scheduler().run();
    expect(ran, hasLength(2));
    expect(skipped, List.filled(4, 'tick: maintenance'));
  });

  test('evenInMaintenanceMode runs a task all the same, tick by tick '
      'too', () async {
    Clock.fake(DateTime.utc(2026, 12, 31, 8));
    addTearDown(Clock.restore);
    final task = schedule()
        .call(() => ran.add('beat'))
        .named('beat')
        .evenInMaintenanceMode();
    expect(task.runsInMaintenanceMode, isTrue);
    schedule()
        .call(() => ran.add('tick'))
        .named('tick')
        .everyThirtySeconds()
        .evenInMaintenanceMode();
    await down();
    await app.scheduler().run();
    expect(ran..sort(), ['beat', 'tick', 'tick']);
  });

  test('schedule:test runs a task all the same', () async {
    final task = schedule().call(() => ran.add('report')).named('report');
    await down();
    expect((await app.scheduler().runTask(task)).ran, isTrue);
  });

  group('a maintenance mode that', () {
    /// A minute in which a wait of a second or more takes milliseconds.
    Future<List<String?>> minute(Scheduler scheduler) async {
      final results = await runZoned(
        scheduler.run,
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
      ).timeout(const Duration(seconds: 5));
      return [for (final result in results) result.skipped];
    }

    for (final (fails, looksEach, failing)
        in <(String, int, Future<bool> Function())>[
          ('fails', 3, () => Future.error(StateError('the store is gone'))),
          ('never answers', 1, () => Completer<bool>().future),
        ]) {
      test('$fails leaves the tasks as they were', () async {
        final tasks = Schedule();
        for (final name in ['one', 'two', 'three']) {
          tasks.call(() => ran.add(name)).named(name);
        }
        tasks.call(() => ran.add('beat')).named('beat').evenInMaintenanceMode();
        var looks = 0;
        var look = failing;
        final log = MemoryHandler();
        final scheduler = Scheduler(
          tasks,
          environment: 'testing',
          logger: Logger(minimumLevel: LogLevel.error, handlers: [log]),
          isDownForMaintenance: () {
            looks++;
            return look();
          },
        );
        const held = ['maintenance', 'maintenance', 'maintenance', null];

        // Nobody knows: it may be in the middle of a migration.
        expect(await minute(scheduler), held);
        expect(ran, ['beat']);
        expect((looks, log.records.length), (looksEach, looksEach));

        for (final down in [false, true]) {
          look = () async => down;
          await minute(scheduler);
          ran.clear();
          look = failing;
          expect(
            await minute(scheduler),
            down ? held : List.filled(4, null),
            reason: 'what it said last holds',
          );
          expect(ran, down ? ['beat'] : ['one', 'two', 'three', 'beat']);
        }
      });
    }

    test('does not answer one run is asked again by the next, which began '
        'meanwhile', () async {
      final working = Completer<void>();
      final begun = Completer<void>();
      final tasks = Schedule()
        ..call(() {
          if (!begun.isCompleted) begun.complete();
          return working.future;
        }).named('one')
        ..call(() => ran.add('two')).named('two');
      Future<bool> Function() look = () => Completer<bool>().future;
      final scheduler = Scheduler(
        tasks,
        environment: 'testing',
        isDownForMaintenance: () => look(),
      );
      // The time that the first run gives its look is over when this is called.
      late void Function() isOver;
      final first = runZoned(
        scheduler.run,
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            isOver = callback;
            return parent.createTimer(zone, const Duration(minutes: 5), () {});
          },
        ),
      );
      await pumpEventQueue();
      look = () async => false;
      final second = scheduler.run();
      await begun.future;
      isOver();
      await pumpEventQueue();
      look = () async => true;
      working.complete();
      expect(
        [for (final result in await second) result.skipped],
        [null, 'maintenance'],
      );
      await first;
    });
  });
}
