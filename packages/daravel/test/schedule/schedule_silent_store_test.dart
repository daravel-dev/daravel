import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A cache store that takes a question and never answers it: the task it is
/// about waits for a while, the others run.
void main() {
  final at = DateTime.utc(2026, 10, 24, 3);
  late _Silent store;
  late List<String> ran;
  late Schedule schedule;
  late List<Duration> waits;

  setUp(() {
    store = _Silent();
    ran = [];
    waits = [];
    schedule = Schedule();
  });
  tearDown(Clock.restore);

  /// Runs the minute, with every wait of a second or more a hundred times
  /// shorter.
  Future<List<TaskRunResult>> run({
    void Function(Scheduler)? beside,
    Logger? logger,
  }) {
    Clock.fake(at);
    final locks = CacheRepository(store);
    final scheduler = Scheduler(
      schedule,
      environment: 'testing',
      lockStore: locks,
      signalStore: locks,
      logger: logger,
    );
    return runZoned(
      () {
        final results = scheduler.run().timeout(const Duration(minutes: 5));
        beside?.call(scheduler);
        return results;
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          if (duration < const Duration(seconds: 1)) {
            return parent.createTimer(zone, duration, callback);
          }
          waits.add(duration);
          return parent.createTimer(zone, duration ~/ 100, callback);
        },
      ),
    );
  }

  void task(String name) => schedule
      .call(() => ran.add(name))
      .everyMinute()
      .named(name)
      .withoutOverlapping();

  test('a lock that is not answered costs its own task only, and is given '
      'back when it comes after all', () async {
    task('first');
    task('second');
    final answer = Completer<void>();
    store.acquiring['first'] = answer.future;

    final results = await run();

    expect(ran, ['second']);
    expect(results.first.error, isA<TimeoutException>());
    answer.complete();
    await pumpEventQueue();
    expect(store.owners, isEmpty);
  });

  for (final (how, release) in [
    ('fails', () => Future<void>.error(StateError('store is down'))),
    ('is not answered', () => Completer<void>().future),
  ]) {
    test('the log says when the release of a late lock $how', () async {
      final log = StringBuffer();
      task('first');
      final answer = Completer<void>();
      store.acquiring['first'] = answer.future;
      await run(
        logger: Logger(out: log, err: log),
        beside: (_) => Timer(const Duration(milliseconds: 400), () {
          store.releases = release()..ignore();
          answer.complete();
        }),
      );
      // The release has five seconds, here a hundredth of them.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect('$log', contains('Could not release a lock of [first]'));
    });
  }

  test('a single-server lock that is not answered costs its own task '
      'only', () async {
    schedule
        .call(() => ran.add('first'))
        .everyMinute()
        .named('first')
        .onOneServer();
    task('second');
    store.neverAcquired = 1;
    final results = await run();
    expect(ran, ['second']);
    expect(results.first.error, isA<TimeoutException>());
  });

  test('a release that is not answered holds up no other task', () async {
    task('first');
    task('second');
    store.releases = Completer<void>().future;
    final results = await run();
    expect(ran, ['first', 'second']);
    expect(results.map((r) => r.error), [null, null]);
  });

  test('an interrupt signal that cannot be read holds up no tick', () async {
    schedule.call(() => ran.add('half')).everyThirtySeconds().named('half');
    store.reads = Completer<void>().future;
    await run();
    expect(ran, ['half', 'half']);
    // One for the count the run starts from, and one before the second tick.
    expect(waits.where((wait) => wait == const Duration(seconds: 2)), [
      const Duration(seconds: 2),
      const Duration(seconds: 2),
    ]);
  });

  for (final stopped in [true, false]) {
    test('a task whose overlap lock is not answered gives its minute back, '
        '${stopped ? 'when stopped' : 'when not stopped'}', () async {
      task('both');
      schedule.tasks.last.onOneServer();
      store.acquiring['both'] = Completer<void>().future;
      final results = await run(
        beside: (scheduler) {
          if (stopped) {
            Timer(const Duration(milliseconds: 50), scheduler.stop);
          }
        },
      );
      expect(ran, isEmpty);
      expect(results.single.error, isA<TimeoutException>());
      expect(store.owners, isEmpty, reason: 'another server may run it');
    });
  }

  test('the next tick of that minute takes it again', () async {
    task('both');
    schedule.tasks.last
      ..everyThirtySeconds()
      ..onOneServer();
    store.acquiring['both'] = Completer<void>().future;
    await run(
      beside: (_) => Timer(
        const Duration(milliseconds: 50),
        () => store.acquiring.clear(),
      ),
    );
    expect(ran, ['both'], reason: 'the second tick');
    expect(store.owners, hasLength(1), reason: 'the minute');
  });

  test('a minute in which no tick started is given back', () async {
    task('both');
    schedule.tasks.last
      ..everyThirtySeconds()
      ..onOneServer();
    store.acquiring['both'] = Completer<void>().future;
    await run();
    expect(ran, isEmpty);
    expect(store.owners, isEmpty);
  });

  test('a minute that ends while the overlap lock is awaited is given '
      'back', () async {
    task('both');
    schedule.tasks.last
      ..everyThirtySeconds()
      ..onOneServer();
    final answer = Completer<void>();
    store.acquiring['both'] = answer.future;
    final results = await run(
      beside: (_) => Timer(const Duration(milliseconds: 50), () {
        Clock.fake(at.add(const Duration(minutes: 1)));
        answer.complete();
      }),
    );
    expect(results.first.skipped, 'late');
    expect(ran, isEmpty);
    expect(store.owners, isEmpty);
  });

  test('a minute that is another day\'s when the locks are there starts '
      'nothing', () async {
    task('both');
    schedule.tasks.last.onOneServer();
    final answer = Completer<void>();
    store.acquiring['both'] = answer.future;
    final results = await run(
      beside: (_) => Timer(const Duration(milliseconds: 50), () {
        Clock.fake(at.add(const Duration(hours: 23)));
        answer.complete();
      }),
    );
    expect(results.single.skipped, 'late');
    expect(ran, isEmpty);
    expect(store.owners, isEmpty);
  });

  test('a task that still runs elsewhere gives its minute back', () async {
    task('both');
    schedule.tasks.last.onOneServer();
    final overlap = Scheduler.overlapLockName(schedule.tasks.last);
    await store.acquireLock(overlap, 'another', const Duration(hours: 1));
    final results = await run();
    expect(results.single.skipped, 'overlap');
    expect(store.owners, {overlap});
  });
}

/// Answers a question once what it waits for has completed.
final class _Silent implements CacheStore {
  final MemoryStore _inner = MemoryStore();
  final Map<String, Future<void>> acquiring = {};
  int neverAcquired = 0;
  Future<void> releases = Future.value();
  Future<void> reads = Future.value();
  final Set<String> owners = {};

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    if (neverAcquired-- > 0) {
      await Completer<void>().future;
    }
    for (final MapEntry(:key, :value) in acquiring.entries) {
      if (name.contains(':$key:')) {
        await value;
      }
    }
    final owned = await _inner.acquireLock(name, owner, ttl);
    if (owned) {
      owners.add(name);
    }
    return owned;
  }

  @override
  Future<bool> releaseLock(String name, String owner) async {
    await releases;
    owners.remove(name);
    return _inner.releaseLock(name, owner);
  }

  @override
  Future<Object?> get(String key) async {
    await reads;
    return _inner.get(key);
  }

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) async {
    await reads;
    return _inner.add(key, value, ttl: ttl);
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
