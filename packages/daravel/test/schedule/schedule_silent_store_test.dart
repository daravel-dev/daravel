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

  setUp(() {
    store = _Silent();
    ran = [];
    schedule = Schedule();
  });
  tearDown(Clock.restore);

  /// Runs the minute, with every wait of a second or more a hundred times
  /// shorter.
  Future<List<TaskRunResult>> run() {
    Clock.fake(at);
    final locks = CacheRepository(store);
    return runZoned(
      () => Scheduler(
        schedule,
        environment: 'testing',
        lockStore: locks,
        signalStore: locks,
      ).run().timeout(const Duration(minutes: 5)),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) =>
            parent.createTimer(
              zone,
              duration < const Duration(seconds: 1)
                  ? duration
                  : duration ~/ 100,
              callback,
            ),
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
    owners.add(name);
    return _inner.acquireLock(name, owner, ttl);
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
