import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/plain_spelling.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart';

/// Spellings of one key count together; `clear` forgets the attempts that
/// were written as its key is, and leaves those written in another way
/// counted. In every store that a limiter counts in.
void main() {
  const decay = Duration(minutes: 1);

  /// How many attempts of [key] are allowed from here on.
  Future<int> allowed(RateLimiter limiter, String key, {int max = 5}) async {
    var count = 0;
    while (count < max * 20 &&
        (await limiter.attempt(key, max, decay)).allowed) {
      count++;
    }
    return count;
  }

  void storeTests(
    String name,
    FutureOr<RateLimitStore> Function() open, {
    // How long a worker answers a refused key by itself, by its own clock.
    Duration remembers = Duration.zero,
  }) {
    group(name, () {
      late RateLimiter limiter;
      setUp(() async => limiter = RateLimiter(store: await open()));

      for (final (mine, other) in const [
        ('login:Ana@x.io|::1', 'login:ana@x.io|::1'),
        ('login:ana@x.io|::1', 'login:Ana@x.io|::1'),
        ('login:ANA@x.io|::1', 'login:Ana@x.io|::1'),
      ]) {
        test('clear of [$mine] leaves [$other] counted', () async {
          var others = 0;
          for (var round = 0; round < 6; round++) {
            for (var i = 0; i < 4; i++) {
              if ((await limiter.attempt(other, 5, decay)).allowed) {
                others++;
              }
            }
            await limiter.attempt(mine, 5, decay);
            await limiter.clear(mine);
          }
          expect(others, inInclusiveRange(4, 5));
          expect(await limiter.tooManyAttempts(other, 5, decay), isTrue);
          expect(await limiter.remaining(other, 5, decay), 0);
          expect(
            await limiter.availableIn(other, 5, decay),
            greaterThan(Duration.zero),
          );
        });
      }

      for (final key in const ['import:5', 'Import:5', 'login:Ana@x.io|::1']) {
        test('[$key], always written so, starts over when it is cleared, '
            'however often', () async {
          for (var round = 0; round < 3; round++) {
            expect(await allowed(limiter, key), 5, reason: 'round $round');
            expect(await limiter.attempts(key, decay), 5);
            expect(await limiter.remaining(key, 5, decay), 0);
            expect(
              await limiter.availableIn(key, 5, decay),
              greaterThan(Duration.zero),
            );
            await limiter.clear(key);
            expect(await limiter.attempts(key, decay), 0);
            expect(await limiter.remaining(key, 5, decay), 5);
            expect(await limiter.availableIn(key, 5, decay), Duration.zero);
          }
        });
      }

      for (final (mine, other) in [
        ('login:Ana@x.io|::1', 'login:ana@x.io|::1'),
        ('login:ANA@x.io|::1', 'login:Ana@x.io|::1'),
        ('login:ana@x.io|::1', 'login:Ana@x.io|::1'),
      ]) {
        test('[$mine] starts over beside [$other]', () async {
          for (var i = 0; i < 3; i++) {
            await limiter.attempt(other, 5, decay);
          }
          expect(await allowed(limiter, mine), 2, reason: 'counted together');
          await limiter.clear(mine);
          expect(await limiter.attempts(mine, decay), 0);
          final first = await limiter.attempt(mine, 5, decay);
          expect((first.allowed, first.remaining), (true, 4));
          expect(await allowed(limiter, mine), 4);
          expect(await limiter.attempts(mine, decay), 5);
          expect(await limiter.tooManyAttempts(mine, 5, decay), isTrue);
          expect(
            await limiter.availableIn(mine, 5, decay),
            greaterThan(Duration.zero),
          );
          expect(await allowed(limiter, other), 0);
          await limiter.clear(mine);
          expect(await allowed(limiter, mine), 5);
          expect(await allowed(limiter, other), 0);
        });
      }

      test('a key that is cleared each time is let in however often, after '
          'another spelling and in the windows that follow', () async {
        Clock.freeze();
        addTearDown(Clock.restore);
        for (var window = 0; window < 3; window++) {
          for (final (mine, other) in const [
            ('login:bo@x.io|::1', 'login:Bo@x.io|::1'),
            ('login:Cy@x.io|::1', 'login:cy@x.io|::1'),
          ]) {
            if (window == 0) {
              await limiter.attempt(other, 5, decay);
            }
            for (var i = 0; i < 12; i++) {
              expect(
                (await limiter.attempt(mine, 5, decay)).allowed,
                isTrue,
                reason: '$mine in window $window, sign-in $i',
              );
              await limiter.clear(mine);
            }
          }
          Clock.travel(const Duration(seconds: 61));
          await Future<void>.delayed(remembers);
        }
      });

      test('a limit by the day stays counted beside one by the minute on the '
          'same key', () async {
        Clock.freeze();
        addTearDown(Clock.restore);
        limiter.define(
          'login',
          (request) => [
            Limit.perDay(20).by(request.query['email']!),
            Limit.perMinute(5).by(request.query['email']!),
          ],
        );
        final middleware = ThrottleMiddleware(
          limiterName: 'login',
          limiter: limiter,
        );
        Future<bool> enters(String email) async {
          try {
            await middleware.handle(
              Request.fake(query: {'email': email}),
              (_) async => Response.text('ok'),
            );
            return true;
          } on ThrottleRequestsException {
            return false;
          }
        }

        var others = 0;
        for (var round = 0; round < 40; round++) {
          for (var i = 0; i < 3; i++) {
            others += await enters('Ana@x.io') ? 1 : 0;
          }
          Clock.travel(const Duration(minutes: 3));
          await enters('ana@x.io');
          await limiter.clear('login:ana@x.io');
        }
        expect(others, inInclusiveRange(1, 20));
      });

      test('what nobody wrote in another way is forgotten for all', () async {
        const key = 'login:ana@x.io|::1';
        for (var i = 0; i < 3; i++) {
          await limiter.attempt(key, 5, decay);
        }
        await limiter.clear(key);
        expect(await allowed(limiter, 'login:Ana@x.io|::1'), 5);
      });

      test('nor late in the window are others forgotten', () async {
        Clock.freeze();
        addTearDown(Clock.restore);
        const mine = 'login:ana@x.io|::1', other = 'login:Ana@x.io|::1';
        expect(await allowed(limiter, other), 5);
        Clock.travel(const Duration(seconds: 50));
        await limiter.clear(mine);
        expect(await limiter.tooManyAttempts(other, 5, decay), isTrue);
        expect(await allowed(limiter, other), 0);
      });

      test('all start over with the next window', () async {
        Clock.freeze();
        addTearDown(Clock.restore);
        const mine = 'login:Ana@x.io|::1', other = 'login:ana@x.io|::1';
        await allowed(limiter, other);
        await limiter.clear(mine);
        await allowed(limiter, mine);
        Clock.travel(const Duration(minutes: 3));
        await Future<void>.delayed(remembers);
        expect(await limiter.attempts(other, decay), 0);
        expect(await limiter.attempts(mine, decay), 0);
        expect(await allowed(limiter, other), 5);
        expect(await allowed(limiter, mine), 0, reason: 'counted together');
      });

      test(
        'the attempts left are those of the count with the fewest',
        () async {
          const plain = 'login:ana@x.io|::1', other = 'login:Ana@x.io|::1';
          Future<int> left() async =>
              (await limiter.attempt(other, 50, decay)).remaining;
          for (var i = 0; i < 30; i++) {
            await limiter.attempt(plain, 50, decay);
          }
          // A worker has a few more in its lease.
          expect(await left(), inInclusiveRange(10, 19));
          expect(
            await limiter.attempts(other, decay),
            inInclusiveRange(31, 40),
          );
          await limiter.clear(plain);
          for (var i = 0; i < 9; i++) {
            await limiter.attempt(other, 50, decay);
          }
          expect(await left(), inInclusiveRange(1, 39));
        },
      );

      test('what a key was cleared of does not come back while a count that '
          'had it goes on', () async {
        Clock.freeze();
        addTearDown(Clock.restore);
        void travel(int seconds) => Clock.travel(Duration(seconds: seconds));
        for (final (plain, mine, plainFirst) in const [
          ('login:ana@x.io|::1', 'login:Ana@x.io|::1', true),
          ('login:bo@x.io|::1', 'login:Bo@x.io|::1', false),
        ]) {
          if (plainFirst) {
            // The count of all goes on for 20 seconds, that of the others
            // for a minute.
            await limiter.attempt(plain, 50, decay);
            travel(40);
          } else {
            // The other way round.
            await limiter.attempt(mine, 50, decay);
            travel(20);
            await limiter.clear(plain);
            travel(20);
          }
          for (var i = 0; i < 4; i++) {
            await limiter.attempt(mine, 50, decay);
          }
          travel(5);
          await limiter.clear(mine);
          travel(20);
          await Future<void>.delayed(remembers);
          expect(await limiter.attempts(mine, decay), 0, reason: plain);
          travel(180);
        }
      });

      test('the count of the throttle middleware too', () async {
        String key(String email) => '$email|127.0.0.1';
        limiter.define(
          'login',
          (request) => Limit.perMinute(5).by(key(request.query['email']!)),
        );
        final middleware = ThrottleMiddleware(
          limiterName: 'login',
          limiter: limiter,
        );
        Future<bool> enters(String email) async {
          try {
            await middleware.handle(
              Request.fake(query: {'email': email}),
              (_) async => Response.text('ok'),
            );
            return true;
          } on ThrottleRequestsException {
            return false;
          }
        }

        expect(await enters('Ana@x.io'), isTrue);
        for (var i = 0; i < 4; i++) {
          expect(await enters('ana@x.io'), isTrue);
        }
        expect(await enters('Ana@x.io'), isFalse);
        await limiter.clear('login:${key('Ana@x.io')}');
        expect(await enters('Ana@x.io'), isTrue);
        expect(await enters('ana@x.io'), isFalse);
      });
    });
  }

  storeTests('memory', MemoryRateLimitStore.new);

  ProcessRateLimitStore worker(
    Coordinator coordinator, {
    int leaseThreshold = 32,
  }) {
    final channel = RemoteCoordinatorChannel(coordinator.listen());
    addTearDown(channel.close);
    return ProcessRateLimitStore(
      channel,
      leaseThreshold: leaseThreshold,
      timeout: const Duration(seconds: 10),
    );
  }

  Coordinator coordinator() {
    final coordinator = createStandardCoordinator();
    addTearDown(coordinator.close);
    return coordinator;
  }

  storeTests('the coordinator', () => worker(coordinator()));
  storeTests(
    'the coordinator, from leases',
    () => worker(coordinator(), leaseThreshold: 1),
    remembers: const Duration(milliseconds: 150),
  );
  storeTests('a worker whose coordinator is gone', () {
    final gone = coordinator();
    final channel = RemoteCoordinatorChannel(gone.listen());
    final store = ProcessRateLimitStore(channel);
    channel.close();
    gone.close();
    return store;
  });
  storeTests('a cache store that counts hits', () {
    final memory = MemoryStore();
    return CacheRateLimitStore(() => memory);
  });
  storeTests('a cache store that counts windows', () {
    final folder = Directory.systemTemp.createTempSync('daravel_spellings');
    addTearDown(() => folder.deleteSync(recursive: true));
    final files = FileStore(folder.path);
    return CacheRateLimitStore(() => files);
  });
  storeTests(
    'a cache store that is away',
    () => CacheRateLimitStore(() => throw const SocketException('away')),
  );

  for (final algorithm in RateLimitAlgorithm.values) {
    test('${algorithm.name}, while the cache store is away', () async {
      final limiter = RateLimiter(store: CacheRateLimitStore(_Away.new));
      Future<bool> enters(String key) async {
        final result = await limiter.attempt(
          key,
          5,
          decay,
          algorithm: algorithm,
        );
        expect(result.degraded, isTrue);
        return result.allowed;
      }

      for (final key in const ['Ana', 'ana', 'àna', 'ANA', 'anA']) {
        expect(await enters(key), isTrue, reason: key);
      }
      expect(await enters('aNa'), isFalse);
      await limiter.clear('Ana');
      expect(await enters('ana'), isFalse);
      expect(await enters('Ana'), isTrue);
    });
  }

  forEachDatabase(
    (open) => storeTests('the database', () async {
      final db = open();
      addTearDown(db.closeAll);
      // A table of its own: other files use `cache` at the same time.
      const table = 'spelled_cache';
      final schema = await freshSchema(db, [table]);
      await schema.create(table, (table) {
        table.string('key').primary();
        table.mediumText('value');
        table.integer('expiration').index();
      });
      final store = DatabaseStore(db, table: table, pruneLottery: (0, 1));
      return CacheRateLimitStore(() => store);
    }),
  );

  test('calls that come between each other forget no attempt that was '
      'written in another way', () async {
    Clock.freeze();
    addTearDown(Clock.restore);
    const mine = 'login:ana@x.io', other = 'login:Ana@x.io';
    for (var seed = 0; seed < 200; seed++) {
      final random = Random(seed);
      final limiter = RateLimiter(
        store: CacheRateLimitStore(() => _Slow(random)),
      );
      var others = 0;
      await Future.wait([
        for (var client = 0; client < 3; client++)
          Future(() async {
            for (var i = 0; i < 6; i++) {
              if ((await limiter.attempt(other, 5, decay)).allowed) {
                others++;
              }
            }
          }),
        for (var client = 0; client < 2; client++)
          Future(() async {
            for (var i = 0; i < 6; i++) {
              if ((await limiter.attempt(mine, 5, decay)).allowed) {
                await limiter.clear(mine);
              }
            }
          }),
      ]);
      expect(others, lessThanOrEqualTo(5), reason: 'seed $seed');
    }
  });

  test('hits that are given back are taken off the count that has them', () {
    final store = MemoryRateLimitStore();
    final shared = 'a' * 40;
    final mine = spelledKey(shared, 'b' * 40);
    for (var i = 0; i < 9; i++) {
      store.attemptSync(shared, 100, decay);
    }
    store
      ..attemptSync(mine, 100, decay)
      ..clear(mine);
    final grant = store.acquireSync(mine, 100, decay, 8);
    expect((grant.granted, grant.hits), (8, 8));
    expect(store.releaseSync(mine, 6, grant.resetAtMs), 2);
    expect(store.attemptsSync(mine, decay), 2);
    expect(store.attemptsSync(shared, decay), 10);
  });

  for (final beforehand in const [false, true]) {
    test('hits that a worker has leased and not spent go back when their key '
        'is cleared beside others${beforehand ? ', which another worker did '
                  'before' : ''}', () async {
      final shared = coordinator();
      final counters =
          (shared.service(RateLimitService.serviceName)! as RateLimitService)
              .store;
      int counted(String key) =>
          counters.attemptsSync(RateLimiter.storeKey(key), decay);
      final limiter = RateLimiter(store: worker(shared));
      const mine = 'api:Ana', other = 'api:ana';
      for (var i = 0; i < 10; i++) {
        expect((await limiter.attempt(mine, 100, decay)).allowed, isTrue);
      }
      // Of another worker, so that it does not end the lease of this one.
      final second = RateLimiter(store: worker(shared));
      await second.attempt(other, 100, decay);
      if (beforehand) {
        await second.clear(mine);
      }
      expect(counted(other), greaterThan(11));
      await limiter.clear(mine);
      expect(counted(other), 11);
      expect(await limiter.attempts(mine, decay), 0);
    });
  }
}

/// A store that counts windows in one step each, as one on another machine
/// does, and answers after a while.
final class _Slow implements WindowCounterStore {
  _Slow(this._random);

  final Random _random;
  final Map<String, Object?> _values = {};
  final Map<String, int> _windows = {};

  Future<T> _later<T>(T Function() answer) async {
    for (var turns = _random.nextInt(4); turns > 0; turns--) {
      await Future<void>.delayed(Duration.zero);
    }
    final value = answer();
    for (var turns = _random.nextInt(4); turns > 0; turns--) {
      await Future<void>.delayed(Duration.zero);
    }
    return value;
  }

  @override
  Future<({bool allowed, int hits, DateTime resetAt})> hitWindow(
    String key,
    int maxHits,
    Duration window,
  ) => _later(() {
    final hits = (_windows[key] ?? 0) + 1;
    final allowed = hits <= maxHits;
    if (allowed) {
      _windows[key] = hits;
    }
    return (
      allowed: allowed,
      hits: allowed ? hits : maxHits,
      resetAt: Clock.now().add(window),
    );
  });

  @override
  Future<({int hits, DateTime resetAt})?> currentWindow(String key) => _later(
    () {
      final hits = _windows[key];
      return hits == null
          ? null
          : (hits: hits, resetAt: Clock.now().add(const Duration(minutes: 1)));
    },
  );

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> get(String key) => _later(() => _values[key]);

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      _later(() => _values[key] = value);

  @override
  Future<bool> forget(String key) => _later(() {
    final value = _values.remove(key);
    return _windows.remove(key) != null || value != null;
  });

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A store with every algorithm that cannot be reached.
final class _Away implements RateCounterStore {
  @override
  StateScope get scope => StateScope.cluster;

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw const SocketException('away');
}
