import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Whoever finds the id of the tag `odd` damaged takes a lock to give it
/// another. When the lock is there the damaged one has left the store, and
/// right after the look that says so [meanwhile] runs.
final class _Leaving implements CacheStore {
  final MemoryStore inner = MemoryStore();
  Future<void> Function()? meanwhile;

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    await inner.forget('tag:odd:key');
    return inner.acquireLock(name, owner, ttl);
  }

  @override
  Future<Object?> get(String key) async {
    final value = await inner.get(key);
    if (value == null) {
      final other = meanwhile;
      meanwhile = null;
      await other?.call();
    }
    return value;
  }

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) =>
      inner.add(key, value, ttl: ttl);
  @override
  Future<void> forever(String key, Object? value) => inner.forever(key, value);
  @override
  Future<bool> releaseLock(String name, String owner) =>
      inner.releaseLock(name, owner);
  @override
  StateScope get scope => StateScope.isolate;
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Coordinator coordinator;
  setUp(() => coordinator = createStandardCoordinator());
  tearDown(() => coordinator.close());

  final stores = <String, CacheStore Function()>{
    'memory': MemoryStore.new,
    'process': () => ProcessStore(LocalCoordinatorChannel(coordinator)),
  };

  for (final MapEntry(key: name, value: build) in stores.entries) {
    group('tags on the $name store', () {
      late CacheRepository cache;
      setUp(() => cache = CacheRepository(build(), prefix: 'app_'));

      test('entries live under their tags, in order', () async {
        await cache.tags(['people', 'artists']).put('John', 'x');
        expect(
          await cache.tags(['people', 'artists']).get<String>('John'),
          'x',
        );
        expect(
          await cache.tags(['artists', 'people']).get<String>('John'),
          isNull,
        );
        expect(await cache.get<String>('John'), isNull);
        final key = await (cache.tags(['people']).store as TaggedCacheStore)
            .itemKey('John');
        expect(key, matches(RegExp(r'^app_[0-9a-f]{40}:John$')));
      });

      test('a flush forgets what its tags hold, and nothing else', () async {
        await cache.put('plain', 1);
        await cache.tags(['a']).put('one', 1);
        await cache.tags(['a', 'b']).put('two', 2);
        await cache.tags(['b']).put('three', 3);
        await cache.tags(['a']).flush();
        expect(await cache.tags(['a']).get<int>('one'), isNull);
        expect(await cache.tags(['a', 'b']).get<int>('two'), isNull);
        expect(await cache.tags(['b']).get<int>('three'), 3);
        expect(await cache.get<int>('plain'), 1);
      });

      test('two at once that use a tag for the first time share it', () async {
        final other = CacheRepository(cache.store, prefix: 'app_');
        final added = await Future.wait([
          for (final repository in [cache, other])
            repository.tags(['orders', 'new']).add('42', 'x'),
        ]);
        expect(added.where((first) => first), hasLength(1));
        await Future.wait([
          for (var i = 0; i < 20; i++) cache.tags(['hits']).increment('n'),
        ]);
        expect(await cache.tags(['hits']).get<int>('n'), 20);
      });

      test('an id that is none is replaced', () async {
        // A lock of the application is not in its way.
        expect(await cache.lock('tag:odd:key').acquire(), isTrue);
        for (final wrong in ['', 7]) {
          await cache.put('tag:odd:key', wrong);
          await cache.tags(['odd']).put('k', 'v');
          expect(await cache.tags(['odd']).get<String>('k'), 'v');
        }
      });

      test('and by one alone, however many find it', () async {
        await cache.put('tag:odd:key', '');
        final added = await Future.wait([
          for (var i = 0; i < 5; i++) cache.tags(['odd']).add('k', i),
        ]);
        expect(added.where((won) => won), hasLength(1));
        expect(await cache.tags(['odd']).get<int>('k'), added.indexOf(true));
      });

      test('remember, increment, many and locks', () async {
        final tagged = cache.tags(['counts']);
        expect(await tagged.remember('n', null, () => 5), 5);
        expect(await tagged.remember('n', null, () => 9), 5);
        expect(await tagged.increment('hits', 2), 2);
        expect(await tagged.many(['n', 'hits', 'none']), {
          'n': 5,
          'hits': 2,
          'none': null,
        });
        // Locks are not tagged: the same lock as without tags.
        final lock = tagged.lock('job');
        expect(await lock.acquire(), isTrue);
        expect(await cache.lock('job').acquire(), isFalse);
        await lock.release();
      });
    });
  }

  test('a damaged id that is gone when its turn comes is made as a first one '
      'is', () async {
    final store = _Leaving();
    await store.forever('tag:odd:key', '');
    late final String theirs;
    store.meanwhile = () async =>
        theirs = await TagSetCacheStore(store.inner, ['odd']).itemKey('k');
    final ours = await TagSetCacheStore(store, ['odd']).itemKey('k');
    expect(ours, theirs);
  });

  test('the file store cannot tag, as in Laravel', () {
    final dir = Directory.systemTemp.createTempSync('tags_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final cache = CacheRepository(FileStore(dir.path));
    expect(
      () => cache.tags(['a']),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          'This cache store does not support tagging.',
        ),
      ),
    );
  });
}
