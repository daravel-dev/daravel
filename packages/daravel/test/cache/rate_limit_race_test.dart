import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Forces the interleaving that let a shared limit through one request too
/// many (seen on MariaDB in CI): A adds the counter, B finds it and
/// increments to 1, A increments to 2, then B "repairs" the counter it
/// thinks expired. Laravel's RateLimiter::hit() resets it to 1 there,
/// losing A's hit; a TouchableCacheStore only gives it a lifetime.
class _Scripted implements CacheStore {
  _Scripted(this.inner);

  final CacheStore inner;
  final Completer<void> bIncremented = Completer<void>();
  final Completer<void> aIncremented = Completer<void>();
  int _increments = 0;

  @override
  Future<int> increment(String key, [int by = 1]) async {
    if (_increments++ == 0) {
      // A: wait until B has incremented first.
      await bIncremented.future;
      final value = await inner.increment(key, by);
      aIncremented.complete();
      return value;
    }
    final value = await inner.increment(key, by);
    bIncremented.complete();
    return value;
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async {
    if (!key.endsWith(':timer')) {
      await aIncremented.future;
    }
    return inner.put(key, value, ttl: ttl);
  }

  @override
  Future<Object?> get(String key) => inner.get(key);
  @override
  Future<Map<String, Object?>> many(List<String> keys) => inner.many(keys);
  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) =>
      inner.add(key, value, ttl: ttl);
  @override
  Future<int> decrement(String key, [int by = 1]) => inner.decrement(key, by);
  @override
  Future<void> forever(String key, Object? value) => inner.forever(key, value);
  @override
  Future<bool> forget(String key) => inner.forget(key);
  @override
  Future<void> flush() => inner.flush();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _ScriptedTouchable extends _Scripted
    implements TouchableCacheStore {
  _ScriptedTouchable(TouchableCacheStore super.inner);

  @override
  Future<bool> touch(String key, Duration ttl) async {
    await aIncremented.future;
    return (inner as TouchableCacheStore).touch(key, ttl);
  }
}

/// Runs [atIncrement] before the first increment and [afterIncrement] behind
/// it, before its answer is given: what others do while an attempt is on its
/// way.
class _Slow extends _Scripted {
  _Slow(super.inner);

  Future<void> Function()? atIncrement;
  Future<void> Function()? afterIncrement;

  @override
  Future<int> increment(String key, [int by = 1]) async {
    final before = atIncrement;
    atIncrement = null;
    await before?.call();
    final value = await inner.increment(key, by);
    final after = before == null ? null : afterIncrement;
    await after?.call();
    return value;
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      inner.put(key, value, ttl: ttl);
}

void main() {
  const window = Duration(minutes: 1);

  test(
    'a touchable store keeps both hits when the counter is repaired',
    () async {
      final store = _ScriptedTouchable(MemoryStore());
      final limiter = CacheRateLimitStore(() => store);
      final [a, b] = await Future.wait([
        limiter.attempt('login', 10, window),
        limiter.attempt('login', 10, window),
      ]);
      expect([a.allowed, b.allowed], [true, true]);
      expect(await limiter.attempts('login', window), 2);
    },
  );

  test("other stores keep Laravel's reset, which can lose that hit", () async {
    final store = _Scripted(MemoryStore());
    final limiter = CacheRateLimitStore(() => store);
    await Future.wait([
      limiter.attempt('login', 10, window),
      limiter.attempt('login', 10, window),
    ]);
    expect(await limiter.attempts('login', window), 1);
  });

  test('touch changes the lifetime, not the value', () async {
    final dir = Directory.systemTemp.createTempSync('touch_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final stores = <TouchableCacheStore>[MemoryStore(), FileStore(dir.path)];
    Clock.freeze();
    addTearDown(Clock.restore);
    for (final store in stores) {
      final start = Clock.now();
      await store.put('k', 5, ttl: const Duration(minutes: 1));
      expect(await store.touch('k', const Duration(hours: 1)), isTrue);
      // Past the original TTL: only the touched expiration keeps it.
      Clock.travel(const Duration(minutes: 2));
      expect(await store.get('k'), 5);
      Clock.travelTo(start);
      expect(await store.touch('missing', const Duration(hours: 1)), isFalse);
    }
  });

  test(
    'an attempt refused as its window ends leaves the next as it is',
    () async {
      final dir = Directory.systemTemp.createTempSync('window_');
      addTearDown(() => dir.deleteSync(recursive: true));
      addTearDown(Clock.restore);
      for (final inner in [MemoryStore(), FileStore(dir.path)]) {
        Clock.freeze();
        final store = _Slow(inner);
        final limiter = CacheRateLimitStore(() => store);
        Future<bool> attempt() async =>
            (await limiter.attempt('login', 3, window)).allowed;

        expect([await attempt(), await attempt()], [true, true]);
        // Another takes the last place while this one is on its way, and the
        // window ends before it hears that it is refused.
        var inNext = 0;
        store
          ..atIncrement = () async {
            expect(await attempt(), isTrue);
          }
          ..afterIncrement = () async {
            Clock.travel(window + const Duration(seconds: 1));
            expect(await attempt(), isTrue);
            inNext++;
          };
        expect(await attempt(), isFalse);
        while (await attempt()) {
          inNext++;
        }
        expect(inNext, 3, reason: '${inner.runtimeType}');
        // Refused ones are not counted.
        expect(await limiter.attempts('login', window), 3);
      }
    },
  );
}
