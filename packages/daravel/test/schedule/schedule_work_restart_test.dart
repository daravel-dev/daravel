import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `schedule:work` started again within a minute (a deploy, a restart after
/// a crash): the minute's tasks run once, and none is lost.
void main() {
  late DateTime now;
  late CacheRepository cache;
  late List<String> ran;
  late Schedule schedule;

  setUp(() {
    now = DateTime.utc(2027, 1, 4, 7, 30, 10);
    cache = CacheRepository(MemoryStore());
    ran = [];
    schedule = Schedule();
  });

  void minutely(String name, [Future<void> Function()? body]) => schedule
      .call(() async {
        ran.add(name);
        await body?.call();
      })
      .everyMinute()
      .named(name);

  Scheduler scheduler({CacheRepository? store}) => Scheduler(
    schedule,
    environment: 'testing',
    signalStore: store ?? cache,
    clock: () => now,
  );

  /// One process: works until [until] holds, is stopped, and drains.
  Future<void> process(bool Function() until, {CacheRepository? store}) async {
    final worker = scheduler(store: store);
    final working = worker.work(tick: const Duration(milliseconds: 5));
    final watch = Stopwatch()..start();
    while (!until() && watch.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    // Long enough for a second run, if there is one, to show.
    await Future<void>.delayed(const Duration(milliseconds: 30));
    worker.stop();
    await working.timeout(const Duration(seconds: 5));
  }

  test('the tasks of a minute do not run again after a restart within it, and '
      'run in the next one', () async {
    minutely('a');
    minutely('b');
    await process(() => ran.length == 2);
    now = now.add(const Duration(seconds: 20));
    await process(() => false == ran.isEmpty);
    expect(ran, ['a', 'b']);

    // Up again only in the next minute, late in it: that one is not lost.
    now = DateTime.utc(2027, 1, 4, 7, 31, 45);
    await process(() => ran.length == 4);
    expect(ran, ['a', 'b', 'a', 'b']);
  });

  test('a task that the scheduler before it has begun is told as skipped, '
      'like any other', () async {
    minutely('a');
    await process(() => ran.length == 1);
    final told = <String>[];
    final events = EventDispatcher()
      ..listen<ScheduledTaskSkipped>(
        (event) => told.add('${event.task}: ${event.reason}'),
      );
    final results = <TaskRunResult>[];
    final again = Scheduler(
      schedule,
      environment: 'testing',
      signalStore: cache,
      clock: () => now,
      events: events,
      onResult: results.add,
    );
    final working = again.work(tick: const Duration(milliseconds: 5));
    final watch = Stopwatch()..start();
    while (results.isEmpty && watch.elapsed < const Duration(seconds: 2)) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    again.stop();
    await working.timeout(const Duration(seconds: 5));
    expect(ran, ['a']);
    expect(told, ['a: another scheduler']);
    expect(results.single.ran, isFalse);
    expect(results.single.skipped, 'another scheduler');
  });

  test('a start in the middle of a minute nobody worked runs its tasks, also '
      'when the store cannot be read', () async {
    minutely('a');
    await process(() => ran.isNotEmpty);
    expect(ran, ['a']);
    await process(() => ran.length == 2, store: CacheRepository(_DownStore()));
    expect(ran, ['a', 'a']);
  });

  test('the tasks a stopped scheduler had not begun run after the restart, '
      'the others do not', () async {
    final first = Completer<void>();
    minutely('a', () => first.future);
    minutely('b');
    minutely('c');
    final worker = scheduler();
    final working = worker.work(tick: const Duration(milliseconds: 5));
    while (ran.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    worker.stop();
    first.complete();
    await working.timeout(const Duration(seconds: 5));
    expect(ran, ['a']);

    await process(() => ran.length == 3);
    expect(ran, ['a', 'b', 'c']);
    await process(() => true);
    expect(ran, ['a', 'b', 'c']);
  });

  /// Waits until [n] tasks have run.
  Future<void> until(int n) async {
    final watch = Stopwatch()..start();
    while (ran.length < n && watch.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(ran, hasLength(n));
  }

  test('a scheduler that starts beside the old one (a blue/green deploy) runs '
      'what the old one has not begun', () async {
    final slow = Completer<void>();
    minutely('a', () => slow.future);
    minutely('b');
    final old = scheduler();
    final oldWorks = old.work(tick: const Duration(milliseconds: 5));
    await until(1);
    // The new one is up before the old one is asked to stop.
    final next = scheduler();
    final nextWorks = next.work(tick: const Duration(milliseconds: 5));
    await until(2);
    old.stop();
    slow.complete();
    await oldWorks.timeout(const Duration(seconds: 5));
    next.stop();
    await nextWorks.timeout(const Duration(seconds: 5));
    expect(ran, ['a', 'b']);
  });

  test('nor does the old one, in a later minute of its own, run what the new '
      'one has begun', () async {
    var slow = Future<void>.value();
    minutely('a', () => slow);
    minutely('b');
    final old = scheduler();
    final oldWorks = old.work(tick: const Duration(milliseconds: 5));
    await until(2);
    // The next minute: the old one is held up on its first task.
    final held = Completer<void>();
    slow = held.future;
    now = DateTime.utc(2027, 1, 4, 7, 31);
    await until(3);
    final next = scheduler();
    final nextWorks = next.work(tick: const Duration(milliseconds: 5));
    await until(4);
    held.complete();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    old.stop();
    next.stop();
    await [oldWorks, nextWorks].wait.timeout(const Duration(seconds: 5));
    expect(ran, ['a', 'b', 'a', 'b']);
  });

  test('also when it comes to them hours later', () async {
    cache = CacheRepository(_SharedStore());
    Clock.fake(now = DateTime.utc(2027, 1, 4, 7, 31));
    addTearDown(Clock.restore);
    final held = Completer<void>();
    minutely('a', () => held.future);
    minutely('b');
    for (final task in schedule.tasks) {
      task.cronExpression('31 7 * * *');
    }
    final old = scheduler();
    final oldWorks = old.work(tick: const Duration(milliseconds: 5));
    await until(1);
    final next = scheduler();
    final nextWorks = next.work(tick: const Duration(milliseconds: 5));
    await until(2);
    const late = Duration(hours: 22);
    now = now.add(late);
    Clock.travel(late);
    held.complete();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    old.stop();
    next.stop();
    await [oldWorks, nextWorks].wait.timeout(const Duration(seconds: 5));
    expect(ran, ['a', 'b']);
  });

  test('in the store of one process the notes do not push out what the '
      'application keeps there', () async {
    final lost = <String>[];
    cache = CacheRepository(
      MemoryStore(maxEntries: 30, clock: () => now, onLiveEviction: lost.add),
    );
    await cache.forever('app', 'kept');
    minutely('a');
    final worker = scheduler();
    final working = worker.work(tick: const Duration(milliseconds: 2));
    for (var minutes = 1; minutes <= 40; minutes++) {
      await until(minutes);
      now = now.add(const Duration(minutes: 1));
    }
    worker.stop();
    await working.timeout(const Duration(seconds: 5));
    expect(lost, isEmpty);
    expect(await cache.get<String>('app'), 'kept');
  });

  test('a task whose overlap lock ended while the notes were read does not '
      'run: another server may have the lock by now', () async {
    final skipped = <String>[];
    final events = EventDispatcher()
      ..listen<ScheduledTaskSkipped>((event) => skipped.add(event.reason));
    schedule
        .call(() async => ran.add('a'))
        .everyMinute()
        .named('a')
        .withoutOverlapping(expiresAfter: const Duration(seconds: 1));
    schedule
        .call(() async => ran.add('b'))
        .everyMinute()
        .named('b')
        .withoutOverlapping(expiresAfter: Duration.zero);
    final slow = _SlowStore(
      () => now = now.add(const Duration(milliseconds: 1800)),
    );
    final worker = Scheduler(
      schedule,
      environment: 'testing',
      lockStore: CacheRepository(MemoryStore()),
      signalStore: CacheRepository(slow),
      events: events,
      clock: () => now,
    );
    final working = worker.work(tick: const Duration(milliseconds: 5));
    await until(1);
    worker.stop();
    await working.timeout(const Duration(seconds: 5));
    expect(ran, ['b'], reason: 'a lock without an end has not ended');
    expect(skipped, ['overlap']);
  });

  test('a store that cannot be read is said once, not each minute', () async {
    minutely('a');
    final log = MemoryHandler();
    final worker = Scheduler(
      schedule,
      environment: 'testing',
      signalStore: CacheRepository(_DownStore()),
      logger: Logger(handlers: [log]),
      clock: () => now,
    );
    final working = worker.work(tick: const Duration(milliseconds: 5));
    for (var minutes = 1; minutes <= 3; minutes++) {
      await until(minutes);
      now = now.add(const Duration(minutes: 1));
    }
    await until(4);
    worker.stop();
    await working.timeout(const Duration(seconds: 5));
    expect(
      log.matching(LogLevel.warning, 'Could not read which'),
      hasLength(1),
    );
  });

  test('a drain that runs out, and a scheduler that is killed, lose no task '
      'they had not begun', () async {
    final hangs = Completer<void>();
    minutely('a', () => hangs.future);
    minutely('b');
    final worker = scheduler();
    final working = worker.work(tick: const Duration(milliseconds: 5));
    await until(1);
    worker.stop(drain: const Duration(milliseconds: 20));
    await working.timeout(const Duration(seconds: 5));
    await process(() => ran.length == 2);
    expect(ran, ['a', 'b']);
    hangs.complete();
  });

  test('a task whose filter was awaited when the stop came runs after the '
      'restart', () async {
    final filter = Completer<bool>();
    var asked = 0;
    schedule
        .call(() => ran.add('a'))
        .everyMinute()
        .named('a')
        .when(() => asked++ == 0 ? filter.future : true);
    final worker = scheduler();
    final working = worker.work(tick: const Duration(milliseconds: 5));
    while (asked == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    worker.stop();
    filter.complete(true);
    await working.timeout(const Duration(seconds: 5));
    expect(ran, isEmpty);
    await process(() => ran.isNotEmpty);
    expect(ran, ['a']);
  });

  test('closures without a name cannot be told apart: a restart runs them '
      'again rather than losing one', () async {
    final slow = Completer<void>();
    schedule.call(() {
      ran.add('first');
      return ran.length == 1 ? slow.future : Future<void>.value();
    }).everyMinute();
    schedule.call(() => ran.add('second')).everyMinute();
    final worker = scheduler();
    final working = worker.work(tick: const Duration(milliseconds: 5));
    await until(1);
    worker.stop();
    slow.complete();
    await working.timeout(const Duration(seconds: 5));
    await process(() => ran.length == 3);
    expect(ran, ['first', 'first', 'second']);
  });

  test('a store that never answers holds up neither the tasks nor the '
      'stop for long', () async {
    minutely('a');
    minutely('b');
    // Each question to the store and each note in it waits two seconds. The
    // order in which they do tells how often that is, on a busy machine too.
    final waits = <String>[];
    await runZoned(
      () => process(
        () => ran.length == 2,
        store: CacheRepository(_SilentStore()),
      ),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          if (duration != const Duration(seconds: 2)) {
            return parent.createTimer(zone, duration, callback);
          }
          waits.add('begins');
          return parent.createTimer(zone, duration, () {
            waits.add('ends');
            callback();
          });
        },
      ),
    );
    expect(ran, ['a', 'b']);
    // One for the first question, and one for the notes of both.
    expect(waits, ['begins', 'ends', 'begins', 'begins', 'ends', 'ends']);
  });

  test('a test with a frozen clock starts as many schedulers in a minute as '
      'it wants', () async {
    minutely('a');
    Clock.travelTo(DateTime.utc(2027, 1, 4, 7, 30));
    addTearDown(Clock.restore);
    for (var i = 1; i <= 2; i++) {
      final worker = Scheduler(
        schedule,
        environment: 'testing',
        signalStore: cache,
      );
      final working = worker.work(tick: const Duration(milliseconds: 5));
      await until(i);
      worker.stop();
      await working.timeout(const Duration(seconds: 5));
    }
  });

  test('what an older minute left does not bring back the tasks of this '
      'one', () async {
    final slow = Completer<void>();
    var minutes = 0;
    minutely('a', () => minutes++ == 0 ? slow.future : Future.value());
    minutely('b');
    final worker = scheduler();
    final working = worker.work(tick: const Duration(milliseconds: 5));
    while (ran.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    now = now.add(const Duration(minutes: 1));
    while (ran.length < 3) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(ran, ['a', 'a', 'b']);
    worker.stop();
    slow.complete();
    await working.timeout(const Duration(seconds: 5));
    await process(() => true);
    expect(ran, ['a', 'a', 'b']);
  });

  test('a task whose filter took long does not run after the new scheduler '
      'ran it', () async {
    final filter = Completer<void>();
    var asked = 0;
    minutely('charge');
    schedule.tasks.last.when(() async {
      if (asked++ == 0) {
        await filter.future;
      }
      return true;
    });
    minutely('last');
    final old = scheduler();
    final oldWorks = old.work(tick: const Duration(milliseconds: 5));
    await process(() => ran.length == 2);
    expect(ran, ['charge', 'last']);
    filter.complete();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    old.stop();
    await oldWorks.timeout(const Duration(seconds: 5));
    expect(asked, 2);
    expect(ran, ['charge', 'last']);
  });

  test('sub-minute tasks go on after a restart within the minute', () async {
    schedule.call(() => ran.add('tick')).everyTenSeconds().named('t');
    await process(() => ran.isNotEmpty);
    now = now.add(const Duration(seconds: 20));
    await process(() => ran.length == 2);
    expect(ran, ['tick', 'tick']);
  });
}

/// A store that is down.
final class _DownStore implements CacheStore {
  @override
  StateScope get scope => StateScope.cluster;
  @override
  Object? noSuchMethod(Invocation invocation) =>
      Future<Never>.error(StateError('the store is down'));
}

/// A store that never answers.
final class _SilentStore implements CacheStore {
  @override
  StateScope get scope => StateScope.cluster;
  @override
  Object? noSuchMethod(Invocation invocation) => invocation.memberName == #get
      ? Completer<Object?>().future
      : Completer<void>().future;
}

/// A store that outlives the process, as `file`, `database` and `redis` do.
final class _SharedStore implements CacheStore {
  final MemoryStore _inner = MemoryStore();

  @override
  StateScope get scope => StateScope.cluster;
  @override
  Future<Object?> get(String key) => _inner.get(key);
  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      _inner.put(key, value, ttl: ttl);
  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

/// A store whose readings take time: [_onRead] moves the clock.
final class _SlowStore implements CacheStore {
  _SlowStore(this._onRead);
  final void Function() _onRead;

  @override
  StateScope get scope => StateScope.cluster;
  @override
  Future<Object?> get(String key) async {
    _onRead();
    return null;
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async {}
  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
