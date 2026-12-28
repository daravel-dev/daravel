import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Many callers that miss one key at once: `flexible` with nothing stored
/// computes once, as `remember` does, and a computation longer than its lock
/// is not started a second time.
void main() {
  tearDown(Clock.restore);

  const window = (Duration(minutes: 1), Duration(minutes: 10));

  /// Two caches over one coordinator, as two isolates have.
  (CacheRepository, CacheRepository) twoIsolates() {
    final channel = LocalCoordinatorChannel(createStandardCoordinator());
    return (
      CacheRepository(ProcessStore(channel)),
      CacheRepository(ProcessStore(channel)),
    );
  }

  Future<void> ms(int milliseconds) =>
      Future<void>.delayed(Duration(milliseconds: milliseconds));

  group('flexible with nothing stored', () {
    test('computes once for the callers of one isolate', () async {
      final cache = CacheRepository(MemoryStore());
      var computed = 0;
      final values = await Future.wait([
        for (var i = 0; i < 50; i++)
          cache.flexible<int>('k', window, () async {
            computed++;
            await ms(30);
            return 42;
          }),
      ]);
      expect(values, everyElement(42));
      expect(computed, 1);
      expect(cache.stats.writes, 1);
    });

    test('computes once for the callers of two isolates', () async {
      final (one, two) = twoIsolates();
      var computed = 0;
      Future<int> compute() async {
        computed++;
        await ms(50);
        return 42;
      }

      final values = await Future.wait([
        one.flexible<int>('k', window, compute),
        two.flexible<int>('k', window, compute),
      ]);
      expect(values, [42, 42]);
      expect(computed, 1);
    });

    test('an error reaches every caller, and the next one computes', () async {
      final cache = CacheRepository(MemoryStore());
      var computed = 0;
      Future<int> fail() async {
        computed++;
        await ms(10);
        throw StateError('loader down');
      }

      final errors = await Future.wait([
        for (var i = 0; i < 5; i++)
          cache
              .flexible<int>('k', window, fail)
              .then<Object>((v) => v, onError: (Object e) => e),
      ]);
      expect(errors, everyElement(isA<StateError>()));
      expect(computed, 1);
      expect(await cache.flexible<int>('k', window, () => 7), 7);
    });

    test('a null is stored and served, as before', () async {
      final (one, two) = twoIsolates();
      var computed = 0;
      Future<String?> compute() async {
        computed++;
        await ms(30);
        return null;
      }

      final values = await Future.wait([
        one.flexible<String?>('k', window, compute),
        one.flexible<String?>('k', window, compute),
        two.flexible<String?>('k', window, compute),
      ]);
      expect(values, [null, null, null]);
      expect(await two.flexible<String?>('k', window, compute), isNull);
      expect(computed, 1);
    });

    test('a waiter elsewhere gives up after lockTimeout', () async {
      final (one, two) = twoIsolates();
      final gate = Completer<int>();
      final holding = one.flexible<int>('k', window, () => gate.future);
      await ms(20);
      await expectLater(
        two.flexible<int>(
          'k',
          window,
          () => 1,
          lockTimeout: const Duration(milliseconds: 100),
        ),
        throwsA(isA<LockTimeoutException>()),
      );
      gate.complete(5);
      expect(await holding, 5);
      expect(await two.flexible<int>('k', window, () => 1), 5);
    });

    test('a value past its stale window, and one another call stored under '
        'the key, are computed again', () async {
      Clock.freeze();
      // Without a TTL in the store, so that only its age says it is over.
      final cache = CacheRepository(MemoryStore());
      final made = Clock.now().toUtc().millisecondsSinceEpoch;
      await cache.put('k', <String, Object?>{'v': 1, 'c': made});
      Clock.travel(const Duration(minutes: 11));
      expect(await cache.flexible<int>('k', window, () => 2), 2);
      await cache.put('k', 'of remember');
      expect(await cache.flexible<int>('k', window, () => 3), 3);
    });

    test('remember and flexible at once on one key do not share', () async {
      final cache = CacheRepository(MemoryStore());
      final values = await Future.wait<Object?>([
        cache.remember<Object>('k', null, () async {
          await ms(20);
          return 'remembered';
        }),
        cache.flexible<Object>('k', window, () async => 'flexible'),
      ]);
      expect(values, ['remembered', 'flexible']);
    });
  });

  group('flexible with a type its store does not give back', () {
    test('computes in every caller, without waiting, and says so', () async {
      final dir = Directory.systemTemp.createTempSync('daravel_flexible_type');
      addTearDown(() => dir.deleteSync(recursive: true));
      final told = <Object>[];
      // A store of its own each, as isolates have. The file holds JSON.
      final locks = MemoryStore();
      final caches = [
        for (var i = 0; i < 5; i++)
          CacheRepository(
            FileStore(dir.path),
            lockStore: locks,
            onRefreshError: (key, error, _) => told.add(error),
          ),
      ];
      var computed = 0;
      Future<List<Map<String, Object?>>> rows() async {
        computed++;
        await ms(200);
        return [
          {'id': 1},
        ];
      }

      // Nothing stored first, then what the first round stored. In turn the
      // five need a second, and may wait for half of one.
      for (var round = 0; round < 2; round++) {
        final values = await Future.wait([
          for (final cache in caches)
            cache.flexible(
              'rows',
              window,
              rows,
              lockTimeout: const Duration(milliseconds: 500),
            ),
        ]);
        expect(
          values,
          everyElement([
            {'id': 1},
          ]),
        );
      }
      expect(computed, 10);
      expect('${told.single}', contains('List<Map<String, Object?>>'));
      expect('${told.single}', contains('rows'));
      // What the message says to do.
      final untyped = await caches.first.flexible<List<Object?>>(
        'rows',
        window,
        rows,
      );
      expect(untyped.cast<Map<String, Object?>>().single['id'], 1);
      expect(computed, 10);
    });
  });

  group('a computation longer than its lock', () {
    // Extended three times in it: a busy machine may stop the test for less.
    const lockTimeout = Duration(milliseconds: 900);

    for (final flexible in [false, true]) {
      final name = flexible ? 'flexible' : 'remember';
      Future<int> read(CacheRepository cache, Future<int> Function() compute) =>
          flexible
          ? cache.flexible<int>('k', window, compute, lockTimeout: lockTimeout)
          : cache.remember<int>('k', null, compute, lockTimeout: lockTimeout);

      test('$name does not start it a second time', () async {
        final (one, two) = twoIsolates();
        var computed = 0;
        Future<int> compute() async {
          computed++;
          await ms(2250);
          return computed;
        }

        final first = read(one, compute);
        await ms(450);
        // Waits past the 900 ms the lock was taken for: gives up.
        final early = expectLater(
          read(two, compute),
          throwsA(isA<LockTimeoutException>()),
        );
        await ms(1200);
        // Its lockTimeout ends after the computation does: gets the value.
        final late = read(two, compute);
        expect(await first, 1);
        expect(await late, 1);
        await early;
        expect(computed, 1);
      });
    }

    test('a computation that never ends gives its lock up', () async {
      final (one, two) = twoIsolates();
      const short = Duration(milliseconds: 20);
      unawaited(
        one.remember<int>(
          'k',
          null,
          () => Completer<int>().future,
          lockTimeout: short,
        ),
      );
      await ms(20 * 32);
      expect(
        await two.remember<int>(
          'k',
          null,
          () => 2,
          lockTimeout: const Duration(seconds: 1),
        ),
        2,
      );
    });

    for (final flexible in [false, true]) {
      final name = flexible ? 'flexible' : 'remember';
      test('one that never ends does not hold up its own isolate for good: '
          '$name', () async {
        final cache = CacheRepository(MemoryStore());
        const short = Duration(milliseconds: 20);
        Future<int> read(FutureOr<int> Function() compute) => flexible
            ? cache.flexible<int>('k', window, compute, lockTimeout: short)
            : cache.remember<int>('k', null, compute, lockTimeout: short);
        unawaited(read(() => Completer<int>().future));
        await ms(20 * 33);
        expect(await read(() => 2).timeout(const Duration(seconds: 2)), 2);
      });
    }

    test(
      'a caller with a shorter lockTimeout shares the one under way',
      () async {
        final cache = CacheRepository(MemoryStore());
        final first = cache.remember<int>('k', null, () async {
          await ms(300);
          return 1;
        });
        // Past 30 times its own lockTimeout, not the running one's.
        await ms(100);
        for (final short in const [Duration(milliseconds: 1), Duration.zero]) {
          expect(
            await cache.remember<int>('k', null, () => 2, lockTimeout: short),
            1,
          );
        }
        expect(await first, 1);
      },
    );

    test('a background refresh longer than its lock is not started a second '
        'time', () async {
      Clock.freeze();
      final (one, two) = twoIsolates();
      await one.flexible<int>('k', window, () => 1);
      Clock.travel(const Duration(minutes: 2));
      final timers = <(Duration, void Function())>[];
      final gate = Completer<int>();
      var computed = 0;
      Future<int> refresh() {
        computed++;
        return gate.future;
      }

      await runZoned(
        () async {
          expect(await one.flexible<int>('k', window, refresh), 1);
          await ms(20);
          expect(computed, 1);
          // 40 seconds go by, and the timers that would have fired do.
          for (var second = 1; second <= 40; second++) {
            Clock.travel(const Duration(seconds: 1));
            for (final (every, fire) in [...timers]) {
              if (second % every.inSeconds == 0) {
                fire();
                await ms(1);
              }
            }
          }
          expect(await two.flexible<int>('k', window, refresh), 1);
          await ms(20);
          expect(computed, 1);
          gate.complete(2);
          await ms(20);
        },
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer: (self, parent, zone, every, callback) {
            final timer = parent.createPeriodicTimer(
              zone,
              const Duration(days: 1),
              callback,
            );
            timers.add((every, () => timer.isActive ? callback(timer) : null));
            return timer;
          },
        ),
      );
      expect(await two.flexible<int>('k', window, () => 3), 2);
    });

    test('a background refresh that never ends does not keep its isolate from '
        'the key for good', () async {
      CacheRepository.debugRefreshLimit = const Duration(milliseconds: 600);
      addTearDown(() => CacheRepository.debugRefreshLimit = null);
      Clock.freeze();
      final cache = CacheRepository(MemoryStore());
      Future<int> read(FutureOr<int> Function() compute) =>
          cache.flexible<int>('k', window, compute);
      await read(() => 1);
      Clock.travel(const Duration(minutes: 2));
      final never = Completer<int>();
      expect(await read(() => never.future), 1);
      await ms(10);
      // Its lock, no longer extended, has ended too.
      Clock.travel(const Duration(seconds: 31));
      expect(await read(() => 2), 1);
      await ms(10);
      expect(await read(() => 3), 1, reason: 'it may still end');
      await ms(600);
      expect(await read(() => 4), 1);
      await ms(10);
      expect(await read(() => 5), 4);
    });

    test('a refresh that finds the value refreshed does not run', () async {
      Clock.freeze();
      final channel = LocalCoordinatorChannel(createStandardCoordinator());
      final one = CacheRepository(ProcessStore(channel));
      final locks = _SlowLocks(ProcessStore(channel));
      final two = CacheRepository(ProcessStore(channel), lockStore: locks);
      await one.flexible<int>('k', window, () => 1);
      Clock.travel(const Duration(minutes: 2));
      var computed = 0;
      int compute() => ++computed + 1;
      // Both read the old value; the second gets the lock after the first.
      expect(await two.flexible<int>('k', window, compute), 1);
      expect(await one.flexible<int>('k', window, compute), 1);
      await ms(20);
      expect(computed, 1);
      locks.gate.complete();
      await ms(20);
      expect(computed, 1);
      expect(await two.flexible<int>('k', window, compute), 2);
    });

    test('a lock another owner took meanwhile is not extended', () async {
      final (one, two) = twoIsolates();
      final gate = Completer<int>();
      final holding = one.remember<int>(
        'k',
        null,
        () => gate.future,
        lockTimeout: const Duration(milliseconds: 90),
      );
      await ms(10);
      final other = two.lock('remember:k', ttl: const Duration(seconds: 30));
      await other.forceRelease();
      expect(await other.acquire(), isTrue);
      await ms(150);
      expect(await other.currentOwner(), other.owner);
      gate.complete(1);
      await holding;
      expect(await other.currentOwner(), other.owner);
    });
  });
}

/// Locks that wait for [gate] before they are taken.
final class _SlowLocks implements CacheStore {
  _SlowLocks(this._store);

  final CacheStore _store;
  final Completer<void> gate = Completer<void>();

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    await gate.future;
    return _store.acquireLock(name, owner, ttl);
  }

  @override
  Future<bool> releaseLock(String name, String owner) =>
      _store.releaseLock(name, owner);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
