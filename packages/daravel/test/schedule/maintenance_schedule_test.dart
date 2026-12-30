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
}
