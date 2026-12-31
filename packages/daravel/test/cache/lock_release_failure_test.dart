import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A store in memory whose next [failures] releases fail, as those of a
/// database that is gone do.
final class _FailingRelease implements CacheStore {
  final MemoryStore _inner = MemoryStore();
  int failures = 0;
  Object failure = const FormatException('the database is gone');

  @override
  Future<bool> releaseLock(String name, String owner) {
    if (failures > 0) {
      failures--;
      // ignore: only_throw_errors
      throw failure;
    }
    return _inner.releaseLock(name, owner);
  }

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) =>
      _inner.acquireLock(name, owner, ttl);
  @override
  Future<String?> lockOwner(String name) => _inner.lockOwner(name);
  @override
  Future<Object?> get(String key) => _inner.get(key);
  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      _inner.put(key, value, ttl: ttl);
  @override
  Future<void> forever(String key, Object? value) => _inner.forever(key, value);
  @override
  StateScope get scope => StateScope.cluster;
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _FailingRelease store;
  late CacheRepository cache;
  setUp(() {
    store = _FailingRelease();
    cache = CacheRepository(store);
  });

  const second = Duration(seconds: 1);
  Never work() => throw StateError('the work failed');

  test(
    'the error of the work is told, not that of the release after it',
    () async {
      store.failures = 2;
      await expectLater(cache.lock('a').get(work), throwsStateError);
      await expectLater(cache.lock('b').block(second, work), throwsStateError);
      expect(store.failures, 0);
    },
  );

  test('a release that fails after work that did not is told', () async {
    store.failures = 2;
    await expectLater(cache.lock('a').get(() {}), throwsFormatException);
    await expectLater(
      cache.lock('b').block(second, () => 1),
      throwsFormatException,
    );
  });

  test('remember gives the value it stored, and the lock back later', () async {
    store.failures = 1;
    expect(await cache.remember('k', null, () => 5), 5);
    expect(await cache.get<int>('k'), 5);
    expect(await store.lockOwner('remember:k'), isNotNull);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(await store.lockOwner('remember:k'), isNull);

    store.failures = 1;
    await expectLater(cache.remember<int>('x', null, work), throwsStateError);
  });

  test('also when the release fails with an error, as that of a store that '
      'was closed', () async {
    store
      ..failure = StateError('closed')
      ..failures = 1;
    expect(await cache.remember('k', null, () => 5), 5);
    store.failures = 1;
    await expectLater(
      cache.remember<int>('x', null, () => throw const FormatException('bad')),
      throwsFormatException,
    );
  });
}
