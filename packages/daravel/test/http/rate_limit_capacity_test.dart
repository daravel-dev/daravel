import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What a [MemoryRateLimitStore] keeps once it holds as many keys as it may.
void main() {
  const hour = Duration(hours: 1);
  late DateTime now;
  setUp(() => now = DateTime.utc(2026, 12, 24));

  MemoryRateLimitStore storeOf(
    int maxKeys, {
    void Function()? onLiveEviction,
  }) => MemoryRateLimitStore(
    clock: () => now,
    maxKeys: maxKeys,
    onLiveEviction: onLiveEviction,
  );

  /// Counts [hits] attempts of [key] with a limit of [limit].
  void count(
    MemoryRateLimitStore store,
    String key,
    int hits, {
    int limit = 5,
    Duration decay = hour,
  }) {
    for (var i = 0; i < hits; i++) {
      store.attemptSync(key, limit, decay);
    }
  }

  test('keys with one hit each never drive out one with several', () {
    final store = storeOf(100);
    count(store, 'full', 5);
    count(store, 'two', 2, limit: 1000);
    count(store, 'half', 50, limit: 100);
    for (var i = 0; i < 5000; i++) {
      // Also when one hit is the whole limit.
      count(store, 'new-$i', 1, limit: i.isEven ? 1 : 60);
    }
    expect(store.attemptSync('full', 5, hour).allowed, isFalse);
    expect(store.attemptsSync('two', hour), 2);
    expect(store.attemptsSync('half', hour), 50);
  });

  test('a window without hits goes first, whatever its limit', () {
    final store = storeOf(4);
    count(store, 'one', 1);
    count(store, 'none', 1, limit: 0);
    for (final key in ['b', 'c', 'd']) {
      count(store, key, 1);
    }
    expect(store.size, 4);
    for (final key in ['one', 'b', 'c', 'd']) {
      expect(store.attemptsSync(key, hour), 1, reason: key);
    }
  });

  test('of windows with about as many hits the oldest goes', () {
    final store = storeOf(4);
    for (final key in ['a', 'b', 'c', 'd']) {
      count(store, key, 3, limit: 10);
    }
    // Asked for again: no longer the oldest, though 4 is a step more.
    count(store, 'a', 1, limit: 10);
    // Fewer than b and c have, and of the same step: 2 to 3.
    count(store, 'e', 2);
    count(store, 'f', 2);
    expect(store.attemptsSync('b', hour), 0);
    expect(store.attemptsSync('c', hour), 0);
    expect(store.attemptsSync('a', hour), 4);
    expect(store.attemptsSync('d', hour), 3);
    expect(store.attemptsSync('e', hour), 2);
  });

  test('when all have reached their limit, the oldest goes and the new one '
      'is counted', () {
    final store = storeOf(4);
    for (final key in ['a', 'b', 'c', 'd']) {
      count(store, key, 5);
    }
    count(store, 'e', 3);
    expect(store.size, 4);
    expect(store.attemptsSync('a', hour), 0);
    expect(store.attemptsSync('e', hour), 3);
    expect(store.attemptSync('b', 5, hour).allowed, isFalse);
  });

  test('a key has as many hits as all its spellings', () async {
    final store = storeOf(4);
    final limiter = RateLimiter(store: store);
    await limiter.attempt('ana', 5, hour);
    await limiter.attempt('Ana', 5, hour);
    await limiter.clear('Ana');
    for (var i = 0; i < 5; i++) {
      await limiter.attempt('Ana', 5, hour);
    }
    for (var i = 0; i < 20; i++) {
      // More than the two that `ana` shares.
      count(store, 'new-$i', 3);
    }
    expect((await limiter.attempt('Ana', 5, hour)).allowed, isFalse);
  });

  test('hits leased in batches count as used', () {
    final store = storeOf(4);
    store.acquireSync('leased', 64, hour, 64);
    for (var i = 0; i < 20; i++) {
      count(store, 'new-$i', 1);
    }
    expect(store.acquireSync('leased', 64, hour, 1).granted, 0);
  });

  test('windows that are over go first, also full ones', () {
    var told = 0;
    final store = storeOf(4, onLiveEviction: () => told++);
    count(store, 'over', 5, decay: const Duration(seconds: 1));
    count(store, 'a', 1);
    count(store, 'b', 1);
    count(store, 'c', 1);
    now = now.add(const Duration(seconds: 2));
    count(store, 'd', 1);
    for (final key in ['a', 'b', 'c', 'd']) {
      expect(store.attemptsSync(key, hour), 1, reason: key);
    }
    expect(told, 0);
  });

  test('open windows go only when more than maxKeys are left without those '
      'that are over', () {
    var told = 0;
    final store = storeOf(1600, onLiveEviction: () => told++);
    for (var i = 0; i < 1500; i++) {
      count(store, 'live-$i', 1);
    }
    for (var i = 0; i < 200; i++) {
      count(store, 'short-$i', 5, decay: const Duration(seconds: 1));
    }
    now = now.add(const Duration(seconds: 2));
    for (var i = 0; i < 100; i++) {
      count(store, 'new-$i', 1);
    }
    expect(store.size, 1600);
    expect(told, 0);
    expect(store.attemptsSync('live-0', hour), 1);
    // As many again and one: now there are too many that are open.
    for (var i = 100; i < 201; i++) {
      count(store, 'new-$i', 1);
    }
    expect(store.size, 1600);
    expect(told, 1);
    expect(store.attemptsSync('live-100', hour), 0);
    expect(store.attemptsSync('live-101', hour), 1);
  });

  test('one look at all windows is paid for by a sixteenth of new keys', () {
    // Each look that takes something away leaves maxKeys at most, so it can
    // be seen: the store got smaller.
    var looks = 0;
    final random = Random(1);
    final store = storeOf(1600);
    for (var i = 0; i < 20000; i++) {
      final before = store.size;
      count(
        store,
        'key-$i',
        1,
        // All, some or one of them over at the next look.
        decay: Duration(seconds: 1 + random.nextInt(i < 10000 ? 3000 : 90000)),
      );
      now = now.add(const Duration(seconds: 1));
      if (store.size <= before) {
        looks++;
        expect(store.size, lessThanOrEqualTo(1600));
      }
      expect(store.size, lessThanOrEqualTo(1700));
    }
    expect(looks, inInclusiveRange(10, 20000 ~/ 100));
  });

  test('the first window that goes before its end is told, once', () {
    var told = 0;
    final store = storeOf(2, onLiveEviction: () => told++);
    count(store, 'a', 1);
    count(store, 'b', 1);
    expect(told, 0);
    count(store, 'c', 1);
    expect(told, 1);
    count(store, 'd', 1);
    expect(told, 1);
  });

  test('the coordinator of a server warns of it once', () {
    final warnings = <String>[];
    final limits =
        createStandardCoordinator(onWarning: warnings.add)
                .service(RateLimitService.serviceName)!
            as RateLimitService;
    for (var i = 0; i < limits.store.maxKeys; i++) {
      limits.store.attemptSync('key-$i', 5, hour);
    }
    expect(warnings, isEmpty);
    for (var i = 0; i < 10000; i++) {
      limits.store.attemptSync('more-$i', 5, hour);
    }
    expect(warnings.single, contains('CACHE_LIMITER'));
  });
}
