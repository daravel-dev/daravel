import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// What every store that refreshes locks does (#565): the owner of a live
/// lock makes it last a time from now, in one step with the owner check;
/// anyone else, an expired lock or a free one answers false and changes
/// nothing. [make] builds the store under test, the [Clock] faked.
void lockRefreshContract(FutureOr<CacheStore> Function() make) {
  late CacheStore store;
  late LockRefreshingCacheStore locks;
  const ten = Duration(seconds: 10);

  setUp(() async {
    Clock.fake(DateTime.utc(2026, 1, 1));
    store = await make();
    locks = store as LockRefreshingCacheStore;
  });
  tearDown(Clock.restore);

  test('the owner makes its lock last the time from now', () async {
    expect(await store.acquireLock('job', 'a', ten), isTrue);
    Clock.travel(const Duration(seconds: 8));
    expect(await locks.refreshLock('job', 'a', ten), isTrue);
    // 13 s: past the first 10, within the new 18.
    Clock.travel(const Duration(seconds: 5));
    expect(await store.lockOwner('job'), 'a');
    expect(await store.acquireLock('job', 'b', ten), isFalse);
    // 19 s: past the new 18.
    Clock.travel(const Duration(seconds: 6));
    expect(await store.lockOwner('job'), isNull);
    expect(await store.acquireLock('job', 'b', ten), isTrue);
  });

  test('the time is set, not added: a shorter one ends it sooner', () async {
    expect(await store.acquireLock('job', 'a', ten), isTrue);
    expect(
      await locks.refreshLock('job', 'a', const Duration(seconds: 2)),
      isTrue,
    );
    Clock.travel(const Duration(seconds: 3));
    expect(await store.lockOwner('job'), isNull);
  });

  test('refreshing at once and again answers true each time', () async {
    // A database that counts changed rows sees nothing changed here.
    expect(await store.acquireLock('job', 'a', ten), isTrue);
    expect(await locks.refreshLock('job', 'a', ten), isTrue);
    expect(await locks.refreshLock('job', 'a', ten), isTrue);
    expect(await store.lockOwner('job'), 'a');
  });

  test('another owner cannot, and the lock ends when it would', () async {
    expect(await store.acquireLock('job', 'a', ten), isTrue);
    Clock.travel(const Duration(seconds: 5));
    expect(await locks.refreshLock('job', 'b', ten), isFalse);
    expect(await store.lockOwner('job'), 'a');
    Clock.travel(const Duration(seconds: 6));
    expect(await store.lockOwner('job'), isNull);
  });

  test('an expired lock is not refreshed, and stays free', () async {
    expect(await store.acquireLock('job', 'a', ten), isTrue);
    Clock.travel(const Duration(seconds: 11));
    expect(await locks.refreshLock('job', 'a', ten), isFalse);
    expect(await store.lockOwner('job'), isNull);
    expect(await store.acquireLock('job', 'b', ten), isTrue);
  });

  test('a free or released lock is not refreshed, nor taken', () async {
    expect(await locks.refreshLock('none', 'a', ten), isFalse);
    expect(await store.lockOwner('none'), isNull);
    expect(await store.acquireLock('job', 'a', ten), isTrue);
    expect(await store.releaseLock('job', 'a'), isTrue);
    expect(await locks.refreshLock('job', 'a', ten), isFalse);
    expect(await store.lockOwner('job'), isNull);
    expect(await store.acquireLock('job', 'b', ten), isTrue);
  });

  test('Lock.refresh refreshes for its owner, for its ttl unless given '
      'one', () async {
    final lock = Lock(store, 'job', ttl: ten);
    expect(await lock.acquire(), isTrue);
    Clock.travel(const Duration(seconds: 8));
    expect(await lock.refresh(), isTrue);
    Clock.travel(const Duration(seconds: 5));
    expect(await lock.currentOwner(), lock.owner);
    expect(await lock.refresh(const Duration(seconds: 30)), isTrue);
    Clock.travel(const Duration(seconds: 25));
    expect(await lock.currentOwner(), lock.owner);
    expect(await Lock(store, 'job', ttl: ten).refresh(), isFalse);
  });
}

/// A channel that only knows maps, as a coordinator channel that is not a
/// [TypedCoordinatorChannel].
final class _MapChannel implements CoordinatorChannel {
  _MapChannel(this._inner);

  final CoordinatorChannel _inner;

  @override
  StateScope get scope => _inner.scope;

  @override
  bool get isRemote => false;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 1),
  }) => _inner.call(service, op, args, timeout: timeout);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A store of another package, which knows nothing of refreshing.
final class _OldStore implements CacheStore {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('memory store', () => lockRefreshContract(MemoryStore.new));

  group('process store', () {
    late Coordinator coordinator;
    setUp(() => coordinator = createStandardCoordinator());
    tearDown(() => coordinator.close());
    lockRefreshContract(
      () => ProcessStore(LocalCoordinatorChannel(coordinator)),
    );
  });

  group('process store over a channel of maps', () {
    late Coordinator coordinator;
    setUp(() => coordinator = createStandardCoordinator());
    tearDown(() => coordinator.close());
    lockRefreshContract(
      () => ProcessStore(_MapChannel(LocalCoordinatorChannel(coordinator))),
    );
  });

  group('file store', () {
    late Directory temp;
    setUp(() async {
      temp = await Directory.systemTemp.createTemp('daravel_lock_refresh_');
    });
    tearDown(() => deleteTempDirectory(temp));
    lockRefreshContract(() => FileStore(temp.path, pruneInterval: null));
  });

  group('file store with the layer of the isolates', () {
    late Directory temp;
    late Coordinator coordinator;
    late ProcessStore isolates;
    setUp(() async {
      temp = await Directory.systemTemp.createTemp('daravel_lock_refresh_');
      coordinator = createStandardCoordinator();
      isolates = ProcessStore(LocalCoordinatorChannel(coordinator));
    });
    tearDown(() async {
      coordinator.close();
      await deleteTempDirectory(temp);
    });
    lockRefreshContract(
      () => FileStore(temp.path, pruneInterval: null, isolateLocks: isolates),
    );

    test('both layers last the new time', () async {
      final store = FileStore(
        temp.path,
        pruneInterval: null,
        isolateLocks: isolates,
      );
      const ten = Duration(seconds: 10);
      expect(await store.acquireLock('job', 'a', ten), isTrue);
      Clock.travel(const Duration(seconds: 8));
      expect(await store.refreshLock('job', 'a', ten), isTrue);
      Clock.travel(const Duration(seconds: 5));
      expect(await isolates.lockOwner('job'), 'a');
      expect(await store.lockOwner('job'), 'a');
    });

    test('a lock file another process took frees the layer of the isolates '
        'again', () async {
      final store = FileStore(
        temp.path,
        pruneInterval: null,
        isolateLocks: isolates,
      );
      // Another process, with a coordinator of its own: it frees the lock
      // file by force and takes it.
      final other = FileStore(temp.path, pruneInterval: null);
      const ten = Duration(seconds: 10);
      expect(await store.acquireLock('job', 'a', ten), isTrue);
      await other.forceReleaseLock('job');
      expect(await other.acquireLock('job', 'b', ten), isTrue);
      expect(await store.refreshLock('job', 'a', ten), isFalse);
      expect(await isolates.lockOwner('job'), isNull);
      expect(await store.lockOwner('job'), 'b');
    });

    test('a lock file that could not be written once leaves the lock to its '
        'owner', () async {
      final store = FileStore(
        temp.path,
        pruneInterval: null,
        isolateLocks: isolates,
      );
      const ten = Duration(seconds: 10);
      expect(await store.acquireLock('job', 'a', ten), isTrue);
      final rename = FileStore.debugRenameFile;
      addTearDown(() => FileStore.debugRenameFile = rename);
      FileStore.debugRenameFile = (_, path) async => throw FileSystemException(
        'No space left on device',
        path,
        const OSError('No space left on device', 28),
      );
      Clock.travel(const Duration(seconds: 4));
      await expectLater(
        store.refreshLock('job', 'a', ten),
        throwsA(isA<FileSystemException>()),
      );
      FileStore.debugRenameFile = rename;
      expect(await store.acquireLock('job', 'b', ten), isFalse);
      Clock.travel(const Duration(seconds: 4));
      expect(await store.refreshLock('job', 'a', ten), isTrue);
      Clock.travel(const Duration(seconds: 8));
      expect(await isolates.lockOwner('job'), 'a');
      expect(await store.lockOwner('job'), 'a');
    });

    test('a layer of the isolates that was freed is not taken again', () async {
      final store = FileStore(
        temp.path,
        pruneInterval: null,
        isolateLocks: isolates,
      );
      const ten = Duration(seconds: 10);
      expect(await store.acquireLock('job', 'a', ten), isTrue);
      await isolates.forceReleaseLock('job');
      expect(await store.refreshLock('job', 'a', ten), isFalse);
      expect(await isolates.lockOwner('job'), isNull);
    });

    test('a layer of the isolates that lost the lock leaves the lock file '
        'alone', () async {
      final store = FileStore(
        temp.path,
        pruneInterval: null,
        isolateLocks: isolates,
      );
      const ten = Duration(seconds: 10);
      expect(await store.acquireLock('job', 'a', ten), isTrue);
      await isolates.forceReleaseLock('job');
      expect(await isolates.acquireLock('job', 'b', ten), isTrue);
      Clock.travel(const Duration(seconds: 5));
      expect(await store.refreshLock('job', 'a', ten), isFalse);
      // 11 s after the acquire: the lock file kept its end and is free. A
      // file extended by the refresh above would still report `a`.
      Clock.travel(const Duration(seconds: 6));
      expect(await store.lockOwner('job'), isNull);
    });
  });

  group('tags', () {
    test('a tagged store refreshes the locks of its store', () async {
      final memory = MemoryStore();
      final tagged = memory.tags(['reports']) as LockRefreshingCacheStore;
      expect(
        await tagged.acquireLock('job', 'a', const Duration(seconds: 10)),
        isTrue,
      );
      expect(
        await tagged.refreshLock('job', 'a', const Duration(seconds: 10)),
        isTrue,
      );
      expect(
        await tagged.refreshLock('job', 'b', const Duration(seconds: 10)),
        isFalse,
      );
      Clock.fake(DateTime.now().add(const Duration(seconds: 11)));
      addTearDown(Clock.restore);
      expect(
        await tagged.refreshLock('job', 'a', const Duration(seconds: 10)),
        isFalse,
      );
      expect(await memory.lockOwner('job'), isNull);
    });

    test('over a store that cannot, it says so', () async {
      final tagged = TagSetCacheStore(_OldStore(), ['reports']);
      await expectLater(
        tagged.refreshLock('job', 'a', const Duration(seconds: 1)),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains('_OldStore'),
          ),
        ),
      );
    });
  });

  test('a refresh the caller gave up on is dropped by the coordinator, as '
      'an acquisition is; a release never is', () {
    const refresh = LockMessage('refreshLock', 'job', owner: 'a', ttlMs: 5);
    expect(refresh.expiresWithCall, isTrue);
    expect(refresh.toArgs(), {'key': 'job', 'owner': 'a', 'ttl': 5});
    expect(
      const LockMessage('releaseLock', 'job', owner: 'a').expiresWithCall,
      isFalse,
    );
  });

  test('Lock.refresh to a time of zero or less is an ArgumentError, and '
      'the lock stays as it was', () async {
    final store = MemoryStore();
    final lock = Lock(store, 'job', owner: 'a');
    expect(await lock.acquire(), isTrue);
    for (final ttl in [Duration.zero, const Duration(milliseconds: -1)]) {
      await expectLater(
        lock.refresh(ttl),
        throwsA(
          isA<ArgumentError>()
              .having((e) => e.name, 'name', 'ttl')
              .having(
                (e) => e.message,
                'message',
                'A lock is refreshed for a time longer than zero.',
              ),
        ),
      );
    }
    // A lock whose own time is zero, refreshed without one.
    await expectLater(
      Lock(store, 'job', owner: 'a', ttl: Duration.zero).refresh(),
      throwsA(isA<ArgumentError>()),
    );
    expect(await store.lockOwner('job'), 'a');
    // Before the store is asked: one that cannot refresh says so second.
    await expectLater(
      Lock(_OldStore(), 'job').refresh(Duration.zero),
      throwsA(isA<ArgumentError>()),
    );
    expect(await lock.refresh(const Duration(milliseconds: 1)), isTrue);
  });

  test('Lock.refresh on a store that cannot refresh is an '
      'UnsupportedError naming it', () async {
    await expectLater(
      Lock(_OldStore(), 'job').refresh(),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          'The _OldStore cache store cannot refresh a lock: it does not '
              'implement LockRefreshingCacheStore.',
        ),
      ),
    );
  });

  test(
    'the cache repository and the facade hand out refreshable locks',
    () async {
      final repository = CacheRepository(MemoryStore());
      final lock = repository.lock('job', ttl: const Duration(seconds: 10));
      expect(await lock.acquire(), isTrue);
      expect(await lock.refresh(), isTrue);
      expect(await repository.lock('job', owner: 'other').refresh(), isFalse);
    },
  );
}
