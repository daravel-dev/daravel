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
  Object? noSuchMethod(Invocation invocation) =>
      Future<Never>.error(StateError('the store is down'));
}
