import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Counts the coordinator round trips of a channel.
final class _CountingChannel implements CoordinatorChannel {
  _CountingChannel(this._inner);

  final CoordinatorChannel _inner;
  final List<String> ops = [];

  @override
  StateScope get scope => _inner.scope;

  @override
  bool get isRemote => _inner.isRemote;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 1),
  }) {
    ops.add(op);
    return _inner.call(service, op, args, timeout: timeout);
  }
}

void main() {
  group('ProcessStore near cache (L1)', () {
    late Coordinator coordinator;
    late _CountingChannel channel;

    setUp(() {
      coordinator = createStandardCoordinator();
      channel = _CountingChannel(LocalCoordinatorChannel(coordinator));
    });
    tearDown(() => coordinator.close());

    test('off by default: every read asks the coordinator', () async {
      final store = ProcessStore(channel);
      await store.put('flag', true);
      await store.get('flag');
      await store.get('flag');
      expect(channel.ops, ['put', 'get', 'get']);
    });

    test('repeated reads are local; own writes are seen at once', () async {
      final store = ProcessStore(channel, l1Ttl: const Duration(seconds: 5));
      await store.put('flag', 'on');
      expect(await store.get('flag'), 'on');
      expect(await store.get('flag'), 'on');
      expect(channel.ops, ['put'], reason: 'put fills the near cache');

      await store.put('flag', 'off');
      expect(await store.get('flag'), 'off');
      await store.forget('flag');
      // With a near cache, a read also asks how long the value has left.
      expect(await store.get('flag'), isNull);
      expect(channel.ops, ['put', 'put', 'forget', 'getWithTtl']);
    });

    test('another isolate\'s writes show up after l1Ttl', () async {
      final mine = ProcessStore(
        channel,
        l1Ttl: const Duration(milliseconds: 60),
      );
      final theirs = ProcessStore(LocalCoordinatorChannel(coordinator));
      await theirs.put('plan', 'free');
      expect(await mine.get('plan'), 'free');
      await theirs.put('plan', 'pro');
      expect(await mine.get('plan'), 'free', reason: 'within the window');
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(await mine.get('plan'), 'pro');
    });

    test(
      'misses and counters are never cached; JSON values are copies',
      () async {
        final store = ProcessStore(
          channel,
          l1Ttl: const Duration(seconds: 5),
          l1MaxEntries: 2,
        );
        await store.get('missing');
        await store.get('missing');
        expect(channel.ops, ['getWithTtl', 'getWithTtl']);

        await store.put('hits', 1);
        await store.increment('hits');
        expect(await store.get('hits'), 2, reason: 'increment drops the entry');

        await store.put('settings', <String, dynamic>{'theme': 'dark'});
        final read = (await store.get('settings'))! as Map<Object?, Object?>;
        read['theme'] = 'changed';
        expect(await store.get('settings'), {'theme': 'dark'});

        // A typed value is kept as the object, as the memory store keeps it.
        final typed = <String, int>{'a': 1};
        await store.put('typed', typed);
        expect(await store.get('typed'), same(typed));

        // Bounded: the oldest entry goes first.
        channel.ops.clear();
        await store.put('a', 1);
        await store.put('b', 2);
        await store.put('c', 3);
        await store.get('a');
        expect(channel.ops.last, 'getWithTtl', reason: 'a was evicted');
      },
    );
  });

  group('ProcessStore near cache and calls that overlap', () {
    late Coordinator coordinator;
    late _HeldChannel channel;

    setUp(() {
      coordinator = createStandardCoordinator();
      channel = _HeldChannel(LocalCoordinatorChannel(coordinator));
    });
    tearDown(() => coordinator.close());

    test('a shorter touch that starts while a put waits is not undone by '
        'the put\'s answer', () async {
      final store = ProcessStore(channel, l1Ttl: const Duration(minutes: 5));
      final put = store.put('k', 'v', ttl: const Duration(minutes: 10));
      final touched = store.touch('k', const Duration(milliseconds: 50));
      // Answered in order: the put, then the touch.
      await channel.releaseAll();
      await put;
      expect(await touched, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      channel.hold = false;
      expect(await store.get('k'), isNull);
    });

    test('a forget that starts while a read waits is not undone by the '
        'read\'s answer', () async {
      final store = ProcessStore(channel, l1Ttl: const Duration(minutes: 5));
      channel.hold = false;
      await ProcessStore(LocalCoordinatorChannel(coordinator)).put('k', 'v');
      channel.hold = true;
      final read = store.get('k');
      final forgot = store.forget('k');
      await channel.releaseAll();
      expect(await read, 'v');
      expect(await forgot, isTrue);
      channel.hold = false;
      expect(await store.get('k'), isNull);
    });

    test('neither does a read of many keys, nor a put of many before a '
        'flush', () async {
      final store = ProcessStore(channel, l1Ttl: const Duration(minutes: 5));
      channel.hold = false;
      await ProcessStore(LocalCoordinatorChannel(coordinator))
          .putMany({'a': 1, 'b': 2});
      channel.hold = true;
      final read = store.many(['a', 'b']);
      final forgot = store.forget('a');
      await channel.releaseAll();
      expect(await read, {'a': 1, 'b': 2});
      await forgot;
      channel
        ..hold = false
        ..ops.clear();
      expect(await store.get('b'), 2);
      expect(channel.ops, isEmpty, reason: 'b kept from the read');
      expect(await store.get('a'), isNull);
      channel.hold = true;
      final put = store.putMany({'c': 3});
      final flushed = store.flush();
      await channel.releaseAll();
      await put;
      await flushed;
      channel.hold = false;
      expect(await store.get('c'), isNull);
    });

    test('a call that fails leaves the near cache usable', () async {
      final store = ProcessStore(channel, l1Ttl: const Duration(minutes: 5));
      channel.hold = false;
      channel.failNext = true;
      await expectLater(store.put('k', 'v'), throwsStateError);
      await store.put('k', 'w');
      channel.ops.clear();
      expect(await store.get('k'), 'w');
      expect(channel.ops, isEmpty, reason: 'read from the near cache');
    });
  });

  group('ProcessStore near cache: duplicate keys and late answers', () {
    late Coordinator coordinator;

    setUp(() => coordinator = createStandardCoordinator());
    tearDown(() => coordinator.close());

    test(
      'a key named twice in many or putMany leaves nothing waiting',
      () async {
        final store = ProcessStore(
          LocalCoordinatorChannel(coordinator),
          l1Ttl: const Duration(minutes: 5),
        );
        await ProcessStore(LocalCoordinatorChannel(coordinator))
            .put('customer:42', 'Ada');
        expect(await store.many(['customer:42', 'customer:42', 'other']), {
          'customer:42': 'Ada',
          'other': null,
        });
        expect(store.keysWaiting, 0);
        // Equal keys that are not identical, in a map that tells them apart.
        final a = String.fromCharCodes('key'.codeUnits);
        final b = String.fromCharCodes('key'.codeUnits);
        expect(identical(a, b), isFalse);
        final values = Map<String, Object?>.identity()
          ..[a] = 1
          ..[b] = 2;
        await store.putMany(values);
        expect(store.keysWaiting, 0);
        expect(await store.get('key'), 2);
      },
    );

    test('an answer that arrives late is kept only for what the value has '
        'left counted from when the call went', () async {
      const late = Duration(milliseconds: 150);
      const ttl = Duration(milliseconds: 100);
      final channel = _LateChannel(LocalCoordinatorChannel(coordinator));
      final store = ProcessStore(channel, l1Ttl: const Duration(minutes: 5));
      final elsewhere = ProcessStore(LocalCoordinatorChannel(coordinator));

      // get: the coordinator says 100 ms left; the answer is handled
      // 150 ms later.
      await elsewhere.put('read', 'v', ttl: ttl);
      channel.late = late;
      expect(await store.get('read'), 'v');
      channel.late = Duration.zero;
      expect(await store.get('read'), isNull, reason: 'get');

      await elsewhere.putMany({'a': 1, 'b': 2}, ttl: ttl);
      channel.late = late;
      expect(await store.many(['a', 'b']), {'a': 1, 'b': 2});
      channel.late = Duration.zero;
      expect(await store.get('a'), isNull, reason: 'many');

      channel.late = late;
      await store.put('written', 'v', ttl: ttl);
      channel.late = Duration.zero;
      expect(await store.get('written'), isNull, reason: 'put');

      channel.late = late;
      await store.putMany({'c': 3}, ttl: ttl);
      channel.late = Duration.zero;
      expect(await store.get('c'), isNull, reason: 'putMany');
    });
  });

  group('withoutNearCache', () {
    late Coordinator coordinator;

    setUp(() => coordinator = createStandardCoordinator());
    tearDown(() => coordinator.close());

    test('reads past the near copy of this isolate', () async {
      final near = CacheRepository(
        ProcessStore(
          LocalCoordinatorChannel(coordinator),
          l1Ttl: const Duration(minutes: 5),
        ),
        prefix: 'p_',
      );
      final elsewhere = CacheRepository(
        ProcessStore(LocalCoordinatorChannel(coordinator)),
        prefix: 'p_',
      );
      await near.put('session', 'logged in');
      await elsewhere.forget('session');
      expect(await near.get<String>('session'), 'logged in');
      final direct = near.withoutNearCache();
      expect(await direct.get<String>('session'), isNull);
      expect(direct.prefix, near.prefix);
      expect((direct.store as ProcessStore).l1Ttl, isNull);
    });

    test('on a tagged repository, reads tag ids and values past the near '
        'copy', () async {
      final near = CacheRepository(
        ProcessStore(
          LocalCoordinatorChannel(coordinator),
          l1Ttl: const Duration(minutes: 5),
        ),
        prefix: 'p_',
      );
      final elsewhere = CacheRepository(
        ProcessStore(LocalCoordinatorChannel(coordinator)),
        prefix: 'p_',
      );
      await near.tags(['accounts']).put('42', 'open');
      expect(await near.tags(['accounts']).get<String>('42'), 'open');
      // Another isolate flushes the tag, then writes under its new id.
      await elsewhere.tags(['accounts']).flush();
      await elsewhere.tags(['accounts']).put('42', 'closed');
      expect(
        await near.tags(['accounts']).get<String>('42'),
        'open',
        reason: 'the near copy',
      );
      final direct = near.tags(['accounts']).withoutNearCache();
      expect(await direct.get<String>('42'), 'closed');
      expect(
        await near.withoutNearCache().tags(['accounts']).get<String>('42'),
        'closed',
      );
      final tagged = direct.store as TagSetCacheStore;
      expect((tagged.store as ProcessStore).l1Ttl, isNull);
      expect(tagged.names, ['accounts']);
      expect(tagged.prefix, 'p_');
    });

    test('is the repository itself without a near cache', () {
      final plain = CacheRepository(MemoryStore());
      expect(plain.withoutNearCache(), same(plain));
      final process = CacheRepository(
        ProcessStore(LocalCoordinatorChannel(coordinator)),
      );
      expect(process.withoutNearCache(), same(process));
    });
  });

  group('CacheRateLimitStore', () {
    late CacheRateLimitStore limiter;
    const window = Duration(minutes: 1);

    setUp(() {
      Clock.freeze();
      final memory = MemoryStore();
      limiter = CacheRateLimitStore(() => memory);
    });
    tearDown(Clock.restore);

    test(
      'counts up to the limit and does not count blocked attempts',
      () async {
        final first = await limiter.attempt('login:ana', 2, window);
        expect((first.allowed, first.remaining), (true, 1));
        expect((await limiter.attempt('login:ana', 2, window)).allowed, isTrue);
        final blocked = await limiter.attempt('login:ana', 2, window);
        expect(blocked.allowed, isFalse);
        expect(blocked.retryAfter, window);
        expect(await limiter.attempts('login:ana', window), 2);
        expect(await limiter.availableIn('login:ana', 2, window), window);
        expect((await limiter.attempt('login:bo', 2, window)).allowed, isTrue);
      },
    );

    test('the window ends and clear() resets a key', () async {
      await limiter.attempt('k', 1, window);
      expect((await limiter.attempt('k', 1, window)).allowed, isFalse);
      Clock.travel(const Duration(minutes: 1, seconds: 1));
      expect((await limiter.attempt('k', 1, window)).allowed, isTrue);
      await limiter.clear('k');
      expect(await limiter.attempts('k', window), 0);
      expect(limiter.flush, throwsUnsupportedError);
    });
  });

  test('CACHE_LIMITER selects a cache-backed rate limiter', () async {
    final base = Directory.systemTemp.createTempSync('daravel_limiter');
    addTearDown(() => base.deleteSync(recursive: true));
    final app = Application.configure(basePath: base.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'CACHE_LIMITER': 'memory',
        })
        .withRateLimits(
          (limiter) =>
              limiter.define('tight', (_) => Limit.perMinute(1).by('ip')),
        )
        .withRouting(
          api: (r) =>
              r.get('/ping', (_) => 'pong').middleware(['throttle:tight']),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    expect(app.container.make<RateLimiter>().store, isA<CacheRateLimitStore>());
    final first = await app.handle(Request.fake(path: '/api/ping'));
    final second = await app.handle(Request.fake(path: '/api/ping'));
    expect((first.status, second.status), (200, 429));
  });
}

/// Holds every call until [releaseAll], then lets them through in the
/// order they were made, each answered before the next is sent, as one
/// coordinator answers the calls of an isolate.
/// Asks the coordinator at once but hands its answer over [late] later:
/// an isolate busy with other work when the reply came.
final class _LateChannel implements CoordinatorChannel {
  _LateChannel(this._inner);

  final CoordinatorChannel _inner;
  Duration late = Duration.zero;

  @override
  StateScope get scope => _inner.scope;

  @override
  bool get isRemote => true;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 1),
  }) async {
    final delay = late;
    final answer = await _inner.call(service, op, args, timeout: timeout);
    if (delay > Duration.zero) {
      await Future<void>.delayed(delay);
    }
    return answer;
  }
}

final class _HeldChannel implements CoordinatorChannel {
  _HeldChannel(this._inner);

  final CoordinatorChannel _inner;
  final List<String> ops = [];
  final List<Future<void> Function()> _held = [];
  bool hold = true;
  bool failNext = false;

  @override
  StateScope get scope => _inner.scope;

  @override
  bool get isRemote => true;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 1),
  }) {
    ops.add(op);
    if (failNext) {
      failNext = false;
      return Future<Object?>.error(StateError('unsendable'));
    }
    if (!hold) {
      return _inner.call(service, op, args, timeout: timeout);
    }
    final answer = Completer<Object?>();
    _held.add(() async {
      try {
        answer.complete(await _inner.call(service, op, args, timeout: timeout));
      } on Object catch (error, stackTrace) {
        answer.completeError(error, stackTrace);
      }
      // The caller handles this answer before the next one arrives.
      await Future<void>.delayed(Duration.zero);
    });
    return answer.future;
  }

  Future<void> releaseAll() async {
    while (_held.isNotEmpty) {
      await _held.removeAt(0)();
    }
  }
}
