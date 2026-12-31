import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `Lock.block` under a cancelled [CancellationToken] (#157): the wait
/// ends promptly with [OperationCancelledException], not at its own
/// timeout, and the lock is never taken after the cancel.

/// A memory store's locks, whose acquire can be held open by [gate].
final class _GatedStore implements CacheStore {
  final MemoryStore inner = MemoryStore();
  Completer<void>? gate;
  int acquires = 0;
  bool releaseFails = false;

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    acquires++;
    final taken = await inner.acquireLock(name, owner, ttl);
    await gate?.future;
    return taken;
  }

  @override
  Future<bool> releaseLock(String name, String owner) async {
    if (releaseFails) {
      throw StateError('the store is down');
    }
    return inner.releaseLock(name, owner);
  }

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('$invocation');
}

void main() {
  const forever = Duration(seconds: 30);

  test('a wait whose token is cancelled ends promptly, not at its '
      'timeout, and never runs the callback', () async {
    final store = MemoryStore();
    expect(await Lock(store, 'slot').acquire(), isTrue);
    final token = CancellationToken();
    var ran = false;
    final waited = Stopwatch()..start();
    final blocked = token.run(
      () => Lock(
        store,
        'slot',
      ).block(forever, () => ran = true, interval: const Duration(seconds: 5)),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    token.cancel('shutting down');
    await expectLater(
      blocked,
      throwsA(
        isA<OperationCancelledException>().having(
          (e) => e.reason,
          'reason',
          'shutting down',
        ),
      ),
    );
    expect(waited.elapsed, lessThan(const Duration(seconds: 1)));
    expect(ran, isFalse);
  });

  test('a token cancelled before the wait takes nothing, even a free '
      'lock', () async {
    final store = MemoryStore();
    final token = CancellationToken()..cancel();
    var ran = false;
    await expectLater(
      token.run(() => Lock(store, 'slot').block(forever, () => ran = true)),
      throwsA(isA<OperationCancelledException>()),
    );
    expect(ran, isFalse);
    // Free: another owner takes it.
    expect(await Lock(store, 'slot').acquire(), isTrue);
  });

  test('a lock freed after the cancel is not taken', () async {
    final store = MemoryStore();
    final held = Lock(store, 'slot');
    expect(await held.acquire(), isTrue);
    final token = CancellationToken();
    final blocked = token.run(
      () => Lock(
        store,
        'slot',
      ).block(forever, () => 'ran', interval: const Duration(milliseconds: 20)),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    token.cancel();
    await held.release();
    await expectLater(blocked, throwsA(isA<OperationCancelledException>()));
    expect(await Lock(store, 'slot').acquire(), isTrue);
  });

  test('an acquire that succeeds after the cancel gives the lock back and '
      'throws', () async {
    final store = _GatedStore()..gate = Completer<void>();
    final token = CancellationToken();
    var ran = false;
    final blocked = token.run(
      () => Lock(store, 'slot').block(forever, () => ran = true),
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(store.acquires, 1);
    token.cancel();
    store.gate!.complete();
    await expectLater(blocked, throwsA(isA<OperationCancelledException>()));
    expect(ran, isFalse);
    store.gate = null;
    expect(await Lock(store, 'slot').acquire(), isTrue);
  });

  test('a release that fails after a late acquire does not replace the '
      'cancel: the lock expires with its TTL', () async {
    final store = _GatedStore()
      ..gate = Completer<void>()
      ..releaseFails = true;
    final token = CancellationToken();
    final blocked = token.run(
      () => Lock(store, 'slot').block(forever, () => 'ran'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    token.cancel('stop');
    store.gate!.complete();
    await expectLater(
      blocked,
      throwsA(
        isA<OperationCancelledException>().having(
          (e) => e.reason,
          'reason',
          'stop',
        ),
      ),
    );
  });

  test('a callback already running is left alone by a cancel', () async {
    final store = MemoryStore();
    final token = CancellationToken();
    final release = Completer<void>();
    final blocked = token.run(
      () => Lock(store, 'slot').block(forever, () async {
        await release.future;
        return 'done';
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    token.cancel();
    release.complete();
    expect(await blocked, 'done');
    expect(await Lock(store, 'slot').acquire(), isTrue);
  });

  for (final (name, token) in [
    ('', null),
    (', under a token', CancellationToken()),
  ]) {
    test(
      'no try comes after the timeout, however long the interval$name',
      () async {
        final store = MemoryStore();
        final holder = Lock(store, 'slot');
        await holder.acquire();
        // Free long after the timeout, and long before a try at the interval.
        final freed = Timer(const Duration(seconds: 2), holder.release);
        addTearDown(freed.cancel);
        var ran = false;
        Future<void> block() => Lock(store, 'slot').block(
          const Duration(milliseconds: 20),
          () => ran = true,
          interval: const Duration(seconds: 4),
        );
        await expectLater(
          token == null ? block() : token.run(block),
          throwsA(isA<LockTimeoutException>()),
        );
        expect(ran, isFalse);
      },
    );
  }

  test('a lock freed before the timeout is taken at the last try', () async {
    final store = MemoryStore();
    final holder = Lock(store, 'slot');
    await holder.acquire();
    Timer(const Duration(milliseconds: 20), holder.release);
    expect(
      await Lock(store, 'slot').block(
        const Duration(milliseconds: 200),
        () => 'ran',
        interval: const Duration(seconds: 30),
      ),
      'ran',
    );
    // No time to wait is one try.
    expect(await Lock(store, 'slot').block(Duration.zero, () => 'ran'), 'ran');
  }, timeout: const Timeout(Duration(seconds: 10)));

  test('without a token, the wait still ends at its timeout', () async {
    final store = MemoryStore();
    expect(await Lock(store, 'slot').acquire(), isTrue);
    await expectLater(
      Lock(store, 'slot').block(
        const Duration(milliseconds: 60),
        () => 'never',
        interval: const Duration(milliseconds: 20),
      ),
      throwsA(isA<LockTimeoutException>()),
    );
  });
}
