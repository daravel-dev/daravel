import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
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

    test('the longer one goes on when the shorter one begins anew', () async {
      Clock.freeze();
      addTearDown(Clock.restore);
      limiter.define(
        'login',
        (_) => [Limit.perMinute(5).by('ana'), Limit.perDay(20).by('ana')],
      );

      var passed = 0;
      for (var i = 0; i < 100; i++) {
        passed += await send('login') == 200 ? 1 : 0;
        Clock.travel(const Duration(seconds: 30));
      }
      expect(passed, 20);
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

    test('a limit without a key keeps its counter whatever stands beside '
        'it', () async {
      var isExport = false;
      limiter.define(
        'orders',
        (_) => [
          Limit.perHour(2),
          isExport ? Limit.perHour(100).by('export') : const Limit.none(),
        ],
      );

      expect([await send('orders'), await send('orders')], [200, 200]);
      isExport = true;
      expect(await send('orders'), 429);
    });

    test('a limit without a key shares no counter with one whose key is what '
        'it would count under', () async {
      limiter.define(
        'orders',
        (_) => [Limit.perMinute(5), Limit.perDay(20).by('user:7')],
      );
      for (var i = 0; i < 2; i++) {
        await ThrottleMiddleware(
          limiter: limiter,
          limiterName: 'orders',
          userKeyResolver: (_) => '7',
        ).handle(Request.fake(path: '/orders'), (_) async => Response());
      }
      expect(
        await limiter.attempts('orders:user:7', const Duration(days: 1)),
        2,
      );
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
}
