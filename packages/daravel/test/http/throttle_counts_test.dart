import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A worker's way to the coordinator: the hop and the leases of supervisor
/// mode, with the calls counted.
final class _Remote implements CoordinatorChannel {
  _Remote(Coordinator coordinator)
    : _local = LocalCoordinatorChannel(coordinator);

  final LocalCoordinatorChannel _local;
  final List<String> ops = [];

  /// Runs when the coordinator has done [op], before the answer is here.
  Future<void> Function(String op)? beforeAnswer;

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
  }) async {
    ops.add(op);
    // Ends a store that would ask for ever.
    if (ops.length > 200) {
      throw CoordinatorException('asked 200 times');
    }
    await Future<void>.delayed(Duration.zero);
    final answer = await _local.call(service, op, args, timeout: timeout);
    await beforeAnswer?.call(op);
    return answer;
  }
}

void main() {
  const minute = Duration(minutes: 1);
  late Coordinator coordinator;
  late _Remote remote;

  setUp(() {
    coordinator = Coordinator()..register(RateLimitService());
    remote = _Remote(coordinator);
  });

  group('limits of one limiter with the same key', () {
    late RateLimiter limiter;
    setUp(() => limiter = RateLimiter());

    Future<int> send(String name) async {
      try {
        final response = await ThrottleMiddleware(
          limiter: limiter,
          limiterName: name,
        ).handle(Request.fake(path: '/orders'), (_) async => Response());
        return response.status;
      } on ThrottleRequestsException {
        return 429;
      }
    }

    test('count a request once each', () async {
      limiter.define(
        'orders',
        (_) => [
          Limit.perMinute(2).by('customer-7'),
          Limit.perHour(10).by('customer-7'),
        ],
      );

      expect(
        [for (var i = 0; i < 3; i++) await send('orders')],
        [200, 200, 429],
      );
    });

    for (final (where, store) in [
      ('in this isolate', MemoryRateLimitStore.new),
      ('in another isolate', () => ProcessRateLimitStore(remote)),
    ]) {
      test('each of several limits counted $where counts, and any of them '
          'refuses', () async {
        limiter = RateLimiter(store: store())
          ..define(
            'three',
            (_) => [
              Limit.perMinute(9).by('a'),
              Limit.perMinute(2)
                  .by('b')
                  .response((_, _) => Response.text('busy', status: 503)),
              const Limit.none(),
              Limit.perMinute(9).by('c'),
            ],
          );

        expect(
          [for (var i = 0; i < 3; i++) await send('three')],
          [200, 200, 503],
        );
        expect(await limiter.attempts('three:a', minute), 3);
        expect(await limiter.attempts('three:c', minute), 2);
      });
    }

    // All spellings of a key have one counter ([RateLimiter.storeKey]).
    test('also when the keys are two spellings of one', () async {
      limiter.define(
        'login',
        (_) => [
          Limit.perMinute(2).by('Ana@x.io'),
          Limit.perHour(10).by('ana@x.io'),
        ],
      );

      expect(
        [for (var i = 0; i < 3; i++) await send('login')],
        [200, 200, 429],
      );
    });

    test('also without a key of their own', () async {
      limiter.define('api', (_) => [Limit.perMinute(2), Limit.perHour(10)]);

      expect([for (var i = 0; i < 3; i++) await send('api')], [200, 200, 429]);
    });

    test('a limit whose key is its own keeps the counter that clear() '
        'reaches', () async {
      limiter.define(
        'login',
        (_) => [Limit.perMinute(1).by('a'), Limit.perMinute(5).by('b')],
      );

      expect(await send('login'), 200);
      expect(await send('login'), 429);
      await limiter.clear('login:a');
      expect(await send('login'), 200);
    });

    // As Laravel, where `Limit::none()` in a list has no key either.
    test('a limit keeps its counter while Limit.none() stands in for the '
        'other', () async {
      var isExpensive = false;
      limiter.define(
        'orders',
        (_) => [
          Limit.perHour(2),
          isExpensive ? Limit.perMinute(5) : const Limit.none(),
        ],
      );

      expect([await send('orders'), await send('orders')], [200, 200]);
      isExpensive = true;
      expect(await send('orders'), 429);
    });

    test('the key "null" is not the one of a limit without a key', () async {
      limiter.define(
        'orders',
        (_) => [Limit.perMinute(2), Limit.perHour(10).by('null')],
      );

      expect(await send('orders'), 200);
      expect(
        await limiter.attempts('orders:null', const Duration(hours: 1)),
        1,
      );
    });
  });

  test('a refusal that is not remembered is told all the same', () async {
    final store = ProcessRateLimitStore(
      remote,
      blockedCacheTtl: Duration.zero,
      timeout: const Duration(seconds: 2),
    );

    var refused = 0;
    for (var i = 0; i < 33; i++) {
      final result = await store.attempt('k', 32, minute);
      expect(result.degraded, isFalse);
      refused += result.allowed ? 0 : 1;
    }
    expect(refused, 1);

    final asked = remote.ops.length;
    final both = await Future.wait([
      store.attempt('k', 32, minute),
      store.attempt('k', 32, minute),
    ]);
    expect(both.map((r) => r.allowed), [false, false]);
    expect(remote.ops.length - asked, 1, reason: 'one question for both');
  });

  test('a lease that is over as it comes still serves who asked', () async {
    final store = ProcessRateLimitStore(
      remote,
      leaseTtl: const Duration(microseconds: 1),
      timeout: const Duration(seconds: 2),
    );

    final result = await store.attempt('k', 32, minute);

    expect(result.allowed, isTrue);
    expect(result.degraded, isFalse);
    expect(remote.ops.where((op) => op == 'acquire'), hasLength(1));
  });

  test('what a worker has leased and not spent is not counted as '
      'attempts', () async {
    final limiter = RateLimiter(
      store: ProcessRateLimitStore(
        remote,
        leaseTtl: const Duration(seconds: 10),
        timeout: const Duration(seconds: 2),
      ),
    );

    for (var i = 0; i < 32; i++) {
      expect((await limiter.attempt('k', 40, minute)).allowed, isTrue);
    }

    expect(await limiter.attempts('k', minute), 32);
    expect(await limiter.remaining('k', 40, minute), 8);
    expect(await limiter.tooManyAttempts('k', 40, minute), isFalse);
    expect(await limiter.availableIn('k', 40, minute), Duration.zero);

    for (var i = 0; i < 8; i++) {
      expect((await limiter.attempt('k', 40, minute)).allowed, isTrue);
    }
    expect((await limiter.attempt('k', 40, minute)).allowed, isFalse);
    expect(await limiter.attempts('k', minute), 40);
    expect(await limiter.tooManyAttempts('k', 40, minute), isTrue);
    expect(
      await limiter.availableIn('k', 40, minute),
      greaterThan(Duration.zero),
    );
  });

  group('what a worker holds is taken off', () {
    late RateLimiter limiter;
    setUp(
      () => limiter = RateLimiter(
        store: ProcessRateLimitStore(
          remote,
          leaseTtl: const Duration(seconds: 10),
          timeout: const Duration(seconds: 2),
        ),
      ),
    );

    test('a count only that has it', () async {
      // Leases of 1, 2, 4, 8 and 16: all spent.
      for (var i = 0; i < 31; i++) {
        expect((await limiter.attempt('k', 40, minute)).allowed, isTrue);
      }
      // The nine that are left are leased, and one is spent, after the
      // coordinator has counted and before its answer is here.
      remote.beforeAnswer = (op) async {
        if (op == 'attempts') {
          remote.beforeAnswer = null;
          expect((await limiter.attempt('k', 40, minute)).allowed, isTrue);
        }
      };

      expect(await limiter.attempts('k', minute), 31);
      expect(await limiter.attempts('k', minute), 32);
    });

    test('from the wait too when it came after the question', () async {
      for (var i = 0; i < 31; i++) {
        expect((await limiter.attempt('k', 40, minute)).allowed, isTrue);
      }
      // The coordinator counts the nine that are left as leased, and is asked
      // for the wait before that lease is here.
      final counted = Completer<void>();
      final arrives = Completer<void>();
      late final Future<RateLimitResult> last;
      remote.beforeAnswer = (op) async {
        if (op == 'availableIn') {
          arrives.complete();
          expect((await last).allowed, isTrue);
        } else if (!counted.isCompleted) {
          counted.complete();
          await arrives.future;
        }
      };
      last = limiter.attempt('k', 40, minute);
      await counted.future;

      expect(await limiter.availableIn('k', 40, minute), Duration.zero);
      expect((await limiter.attempt('k', 40, minute)).allowed, isTrue);
    });

    test('for the limit only that it is of', () async {
      for (var i = 0; i < 32; i++) {
        expect((await limiter.attempt('k', 40, minute)).allowed, isTrue);
      }

      expect(await limiter.availableIn('k', 40, minute), Duration.zero);
      expect(
        await limiter.availableIn('k', 32, minute),
        greaterThan(Duration.zero),
      );
      expect((await limiter.attempt('k', 32, minute)).allowed, isFalse);
    });
  });
}
