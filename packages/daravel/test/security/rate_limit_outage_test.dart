@Tags(['security'])
library;

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// While the store of the limits cannot count (Redis or the database gone, a
/// coordinator that does not answer), the server counts by itself: a login
/// limit is neither lifted nor closed to everybody.
void main() {
  const decay = Duration(minutes: 1);
  late bool down;
  late MemoryStore cache;
  late List<Object> errors;

  setUp(() {
    down = true;
    cache = MemoryStore();
    errors = [];
  });

  CacheRateLimitStore shared({RateLimitStore? fallback}) => CacheRateLimitStore(
    () => _Outage(cache, () => down),
    onError: errors.add,
    fallback: fallback,
  );

  for (final (name, make) in [
    ('the cache', () => shared()),
    (
      'the coordinator',
      () => ProcessRateLimitStore(
        _TimingOutChannel(),
        onError: (e) => errors.add(e),
      ),
    ),
  ]) {
    test('$name: the documented limit holds, per key', () async {
      final limiter = RateLimiter(store: make());
      for (var i = 0; i < 5; i++) {
        final result = await limiter.attempt('ann', 5, decay);
        expect(result.allowed, isTrue, reason: '$i');
        expect(result.degraded, isTrue);
        expect(result.remaining, 4 - i);
      }
      final refused = await limiter.attempt('ann', 5, decay);
      expect(refused.allowed, isFalse);
      expect(refused.retryAfter, greaterThan(const Duration(seconds: 50)));
      expect((await limiter.attempt('bob', 5, decay)).allowed, isTrue);
      expect(errors, hasLength(7));
    });

    test('$name: a login that asks before it counts is stopped too', () async {
      final limiter = RateLimiter(store: make());
      var checked = 0;
      for (var i = 0; i < 8; i++) {
        if (!await limiter.tooManyAttempts('ann', 5, decay)) {
          checked++;
          await limiter.attempt('ann', 5, decay); // A wrong password.
        }
      }
      expect(checked, 5);
      expect(errors, hasLength(8 + 5), reason: 'each of them is told');
      expect(await limiter.remaining('ann', 5, decay), 0);
      expect(await limiter.attempts('bob', decay), 0);
      // The same window as the one that refuses.
      final refused = await limiter.attempt('ann', 5, decay);
      expect(refused.allowed, isFalse);
      final left = await limiter.availableIn('ann', 5, decay);
      expect((refused.retryAfter! - left).inMilliseconds.abs(), lessThan(1000));
      // A limit that fails closed refuses, whatever the reads say.
      expect(await limiter.tooManyAttempts('eve', 5, decay), isFalse);
      expect(
        (await limiter.attempt('eve', 5, decay, failClosed: true)).allowed,
        isFalse,
      );
    });
  }

  test(
    'a login route: 401 five times, then 429, and 401 again for others',
    () async {
      final limiter = RateLimiter(store: shared())
        ..define(
          'login',
          (request) => Limit.perMinute(5).by('${request.query['email']}'),
        );
      Future<int> guess(String email) async {
        try {
          final response =
              await ThrottleMiddleware(
                limiterName: 'login',
                limiter: limiter,
              ).handle(
                Request.fake(path: '/login', query: {'email': email}),
                (_) async => Response.json(const {}, status: 401),
              );
          return response.status;
        } on ThrottleRequestsException catch (error) {
          return error.status;
        }
      }

      expect(
        [for (var i = 0; i < 7; i++) await guess('ann')],
        [401, 401, 401, 401, 401, 429, 429],
      );
      expect(await guess('bob'), 401);
    },
  );

  test(
    'the shared count goes on where it was once the store is back',
    () async {
      final limiter = RateLimiter(store: shared());
      down = false;
      for (var i = 0; i < 3; i++) {
        await limiter.attempt('ann', 5, decay);
      }
      down = true;
      expect((await limiter.attempt('ann', 5, decay)).allowed, isTrue);
      down = false;
      expect(await limiter.attempts('ann', decay), 3);
      expect((await limiter.attempt('ann', 5, decay)).degraded, isFalse);
    },
  );

  test('the isolates of a server count together in the coordinator', () async {
    final own = MemoryRateLimitStore();
    final one = RateLimiter(store: shared(fallback: own));
    final two = RateLimiter(store: shared(fallback: own));
    for (var i = 0; i < 4; i++) {
      await (i.isEven ? one : two).attempt('ann', 4, decay);
    }
    expect((await one.attempt('ann', 4, decay)).allowed, isFalse);
    expect((await two.attempt('ann', 4, decay)).allowed, isFalse);
  });

  test('clear() forgets what was counted during the outage too', () async {
    final limiter = RateLimiter(store: shared());
    for (var i = 0; i < 5; i++) {
      await limiter.attempt('ann', 5, decay);
    }
    down = false;
    await limiter.clear('ann');
    down = true;
    expect((await limiter.attempt('ann', 5, decay)).allowed, isTrue);
  });

  test('the coordinator: a limiter asked by hand reads what was counted '
      'without it', () async {
    final limiter = RateLimiter(
      store: ProcessRateLimitStore(_TimingOutChannel(), onError: errors.add),
    );
    expect(await limiter.tooManyAttempts('ann', 2, decay), isFalse);
    await limiter.attempt('ann', 2, decay);
    expect(await limiter.remaining('ann', 2, decay), 1);
    expect(await limiter.availableIn('ann', 2, decay), Duration.zero);
    await limiter.attempt('ann', 2, decay);
    expect(await limiter.tooManyAttempts('ann', 2, decay), isTrue);
    expect(
      await limiter.availableIn('ann', 2, decay),
      greaterThan(const Duration(seconds: 50)),
    );
    expect(await limiter.attempts('bob', decay), 0);
    expect(errors, hasLength(8), reason: 'each of them is told');
  });

  test(
    'the coordinator: failing closed, a limiter asked by hand throws',
    () async {
      final limiter = RateLimiter(
        store: ProcessRateLimitStore(_TimingOutChannel(), failClosed: true),
      );
      await expectLater(
        limiter.attempts('ann', decay),
        throwsA(isA<CoordinatorException>()),
      );
      await expectLater(
        limiter.availableIn('ann', 2, decay),
        throwsA(isA<CoordinatorException>()),
      );
    },
  );

  test('the coordinator: clear() forgets what was counted without it, and '
      'does not throw', () async {
    final limiter = RateLimiter(
      store: ProcessRateLimitStore(_TimingOutChannel(), onError: errors.add),
    );
    await limiter.attempt('ann', 1, decay);
    errors.clear();
    await limiter.clear('ann');
    expect(errors, [isA<CoordinatorTimeoutException>()]);
    expect((await limiter.attempt('ann', 1, decay)).allowed, isTrue);

    final closed = RateLimiter(
      store: ProcessRateLimitStore(_TimingOutChannel(), failClosed: true),
    );
    await expectLater(
      closed.clear('ann'),
      throwsA(isA<CoordinatorTimeoutException>()),
    );
  });

  test('the cache: clear() during the outage does not throw, and the shared '
      'count stays until its window ends', () async {
    final limiter = RateLimiter(store: shared());
    down = false;
    await limiter.attempt('ann', 2, decay);
    down = true;
    await limiter.attempt('ann', 1, decay);
    errors.clear();
    await limiter.clear('ann');
    expect(errors, [isA<CacheUnreachableException>()], reason: 'told once');
    expect((await limiter.attempt('ann', 1, decay)).allowed, isTrue);
    down = false;
    expect(await limiter.attempts('ann', decay), 1);

    down = true;
    final closed = RateLimiter(
      store: CacheRateLimitStore(
        () => _Outage(cache, () => down),
        failClosed: true,
      ),
    );
    await expectLater(
      closed.clear('ann'),
      throwsA(isA<CacheUnreachableException>()),
    );
  });

  test('the cache: failing closed, a limiter asked by hand throws', () async {
    final limiter = RateLimiter(
      store: CacheRateLimitStore(
        () => _Outage(cache, () => down),
        failClosed: true,
      ),
    );
    expect((await limiter.attempt('ann', 5, decay)).allowed, isFalse);
    for (final ask in [
      () => limiter.tooManyAttempts('ann', 5, decay),
      () => limiter.availableIn('ann', 5, decay),
    ]) {
      await expectLater(ask(), throwsA(isA<CacheUnreachableException>()));
    }
  });

  test('failsClosed() still refuses at once', () async {
    final limiter = RateLimiter(store: shared());
    final result = await limiter.attempt('ann', 5, decay, failClosed: true);
    expect(result.allowed, isFalse);
    expect(result.degraded, isTrue);
  });

  test('failsClosed() says "in a second" however many were refused', () async {
    final limiter = RateLimiter(store: shared());
    for (var i = 0; i < 4; i++) {
      final result = await limiter.attempt('ann', 2, decay, failClosed: true);
      expect(result.retryAfter, const Duration(seconds: 1), reason: '$i');
    }
  });

  test('two limits of one key with different algorithms stay two', () async {
    final limiter = RateLimiter(
      store: CacheRateLimitStore(() => _CountingOutage(cache, () => down)),
    );
    Future<bool> sliding() async => (await limiter.attempt(
      'ann',
      2,
      decay,
      algorithm: RateLimitAlgorithm.slidingWindow,
    )).allowed;
    for (var i = 0; i < 3; i++) {
      await limiter.attempt('ann', 9, const Duration(days: 1));
    }
    expect(
      [await sliding(), await sliding(), await sliding()],
      [true, true, false],
    );
    down = false;
    await limiter.clear('ann');
    down = true;
    expect(await sliding(), isTrue);
  });

  test('an application counts in its coordinator meanwhile', () async {
    final app = Application.configure(basePath: '.')
        .withEnv({'APP_ENV': 'testing', 'CACHE_LIMITER': 'file'})
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final store = app.container.make<RateLimiter>().store;
    expect(
      (store as CacheRateLimitStore).fallback,
      isA<ProcessRateLimitStore>(),
    );
  });
}

final class _CountingOutage extends _Outage implements RateCounterStore {
  _CountingOutage(super.store, super.down);

  @override
  Future<({bool allowed, int remaining, Duration resetIn, Duration retryAfter})>
  hitSlidingWindow(String key, int maxAttempts, Duration window) async =>
      throw const _Unreachable();
}

base class _Outage implements CacheStore {
  _Outage(this._store, this._down);

  final MemoryStore _store;
  final bool Function() _down;

  T _up<T>(T Function(MemoryStore store) call) =>
      _down() ? throw const _Unreachable() : call(_store);

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> get(String key) async => _up((s) => s.get(key));

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) async =>
      _up((s) => s.add(key, value, ttl: ttl));

  @override
  Future<int> increment(String key, [int by = 1]) async =>
      _up((s) => s.increment(key, by));

  @override
  Future<int> decrement(String key, [int by = 1]) async =>
      _up((s) => s.decrement(key, by));

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async =>
      _up((s) => s.put(key, value, ttl: ttl));

  @override
  Future<bool> forget(String key) async => _up((s) => s.forget(key));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Unreachable implements CacheUnreachableException {
  const _Unreachable();
}

/// A coordinator channel whose every call times out.
final class _TimingOutChannel implements CoordinatorChannel {
  @override
  StateScope get scope => StateScope.process;

  @override
  bool get isRemote => true;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 1),
  }) => Future<Object?>.error(CoordinatorTimeoutException(service, timeout));
}
