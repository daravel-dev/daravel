import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `Cache.flexible` whose background refresh is overtaken: what it computed
/// is older than what happened to the key meanwhile.
void main() {
  late CacheRepository cache;
  late Completer<int> refresh;

  const window = (Duration(seconds: 10), Duration(seconds: 60));
  setUp(() {
    Clock.freeze();
    cache = CacheRepository(MemoryStore());
    refresh = Completer<int>();
  });
  tearDown(Clock.restore);

  /// Leaves `prices` stale at 1, one second before its end, and a refresh of
  /// it that waits for [refresh].
  Future<void> refreshing() async {
    expect(await cache.flexible('prices', window, () => 1), 1);
    Clock.travel(const Duration(seconds: 59));
    final started = Completer<void>();
    expect(
      await cache.flexible('prices', window, () {
        started.complete();
        return refresh.future;
      }),
      1,
    );
    await started.future;
  }

  Future<void> refreshed(int value) async {
    refresh.complete(value);
    // Its lock is free again once it has ended.
    await cache
        .lock('flexible:prices')
        .block(const Duration(seconds: 5), () {}, interval: Duration.zero);
  }

  test('a value computed after it stays', () async {
    await refreshing();
    Clock.travel(const Duration(seconds: 2));
    expect(await cache.flexible('prices', window, () => 3), 3);
    await refreshed(2);
    expect(await cache.flexible('prices', window, () => 4), 3);
  });

  test('a key that was forgotten stays so', () async {
    await refreshing();
    await cache.forget('prices');
    await refreshed(2);
    expect(await cache.has('prices'), isFalse);
  });

  test('a value put there by hand stays', () async {
    await refreshing();
    await cache.put('prices', 'closed');
    await refreshed(2);
    expect(await cache.get<String>('prices'), 'closed');
  });

  test('its value is stored where the one before it stands, or has only '
      'run out', () async {
    await refreshing();
    await refreshed(2);
    expect(await cache.flexible('prices', window, () => 4), 2);

    refresh = Completer<int>();
    await cache.forget('prices');
    await refreshing();
    Clock.travel(const Duration(seconds: 2));
    await refreshed(5);
    expect(await cache.flexible('prices', window, () => 6), 5);
  });
}
