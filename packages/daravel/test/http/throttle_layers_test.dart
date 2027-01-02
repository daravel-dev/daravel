import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/middleware_chain.dart';
import 'package:test/test.dart';

/// Several `throttle` around one route, and what each tells of its count: the
/// headers of the outermost, whoever answers, and each count made once.
void main() {
  late Application app;
  late RateLimiter limiter;
  final shared = Object();
  final kept = Response.text('kept');

  /// The answer to `GET [path]`: its status and the headers of the limits.
  Future<List<Object?>> get(String path) async {
    final response = await app.handle(Request.fake(path: path));
    return [
      response.status,
      {
        for (final name in const ['limit', 'remaining'])
          name: ?response.headers.first('x-ratelimit-$name'),
        'retry': ?response.headers.first('retry-after'),
      },
    ];
  }

  setUp(() async {
    var wavered = false;
    Response busy(Request request, Map<String, String> headers) =>
        Response.text('busy', status: 503, headers: headers);
    app = Application.configure()
        .withEnv(const {'APP_ENV': 'testing', 'LOG_CHANNEL': 'null'})
        .withRateLimits((limits) {
          limiter = limits
            ..define('wide', (_) => Limit.perMinute(100).by(7))
            ..define('narrow', (_) => Limit.perMinute(2).by('narrow'))
            ..define('late', (_) async {
              await Future<void>.delayed(Duration.zero);
              return Limit.perMinute(50).by('late');
            })
            ..define(
              'two',
              (_) => [
                Limit.perMinute(30).by('a'),
                Limit.perMinute(3).by('b'),
                Limit.perMinute(40).by('c'),
              ],
            )
            ..define('none', (_) => null)
            // One limit for every other time that it is asked.
            ..define(
              'wavering',
              (_) => (wavered = !wavered) ? Limit.perMinute(100).by(8) : null,
            )
            ..define('failing', (_) => throw StateError('$shared'))
            ..define(
              'busy',
              (_) => Limit.perMinute(1).by('busy').response(busy),
            );
        })
        .withRouting(
          web: (r) {
            void route(String path, List<Object> layers, [Object? answer]) => r
                .get(path, (_) => answer ?? Response.text('ok'))
                .middleware(layers);
            route('/both', ['throttle:wide', 'throttle:narrow']);
            route('/turned', ['throttle:narrow', 'throttle:wide']);
            route('/late', ['throttle:late', 'throttle:wide']);
            route('/two', ['throttle:two']);
            route('/none', ['throttle:wide', 'throttle:none']);
            route('/only-none', ['throttle:none']);
            route('/busy', ['throttle:wide', 'throttle:busy']);
            route('/inside', ['throttle:wide', 'throttle:failing']);
            const twice = ThrottleMiddleware(limiterName: 'wide');
            route('/twice', [twice, const _Again(twice)]);
            route('/kept', ['throttle:wide'], kept);
            route('/broken', ['throttle:narrow', const _Broken(twice)]);
            const wavering = ThrottleMiddleware(limiterName: 'wavering');
            route('/wavering', const [wavering, _Fresh(), _Again(wavering)]);
            route('/seen', ['throttle:narrow', const _Seen(), 'throttle:wide']);
            r
                .get('/throws', (_) => throw const HttpException(418, 'tea'))
                .middleware(['throttle:wide', 'throttle:late']);
          },
        )
        .create();
    await app.boot();
  });
  tearDown(() => app.shutdown());

  test('the outermost one tells its count', () async {
    expect(await get('/both'), [
      200,
      {'limit': '100', 'remaining': '99'},
    ]);
    expect(await get('/turned'), [
      200,
      {'limit': '2', 'remaining': '0'},
    ]);
    expect(await get('/late'), [
      200,
      {'limit': '50', 'remaining': '49'},
    ]);
    // Each has counted once for each request.
    const minute = Duration(minutes: 1);
    expect(await limiter.attempts('wide:7', minute), 3);
    expect(await limiter.attempts('narrow:narrow', minute), 2);
    expect(await limiter.attempts('late:late', minute), 1);
  });

  test('also when one inside of it refuses', () async {
    for (var i = 0; i < 2; i++) {
      await get('/both');
    }
    final [status, headers as Map<String, String>] = await get('/both');
    expect(status, 429);
    expect(headers['limit'], '100');
    expect(headers['remaining'], '97');
    expect(int.parse(headers['retry']!), inInclusiveRange(1, 60));
    // Refused in front of the other, which counts nothing.
    final [turned, own as Map<String, String>] = await get('/turned');
    expect(turned, 429);
    expect(own['limit'], '2');
    expect(own['remaining'], '0');
    expect(await limiter.attempts('wide:7', const Duration(minutes: 1)), 3);
  });

  test('or answers for itself, or fails', () async {
    expect(await get('/busy'), [
      200,
      {'limit': '100', 'remaining': '99'},
    ]);
    final [status, headers as Map<String, String>] = await get('/busy');
    expect(status, 503);
    expect(headers['limit'], '100');
    expect(headers['remaining'], '98');
    expect(await get('/inside'), [
      500,
      {'limit': '100', 'remaining': '97'},
    ]);
    expect(await get('/throws'), [
      418,
      {'limit': '100', 'remaining': '96'},
    ]);
  });

  test('of several limits the one with the fewest left', () async {
    expect(await get('/two'), [
      200,
      {'limit': '3', 'remaining': '2'},
    ]);
    expect(await get('/two'), [
      200,
      {'limit': '3', 'remaining': '1'},
    ]);
    expect(await get('/two'), [
      200,
      {'limit': '3', 'remaining': '0'},
    ]);
    expect((await get('/two')).first, 429);
    // In order: the last is not asked once one has refused.
    const minute = Duration(minutes: 1);
    expect(await limiter.attempts('two:a', minute), 4);
    expect(await limiter.attempts('two:c', minute), 3);
  });

  test('a middleware between two sees the count of the inner one', () async {
    final response = await app.handle(Request.fake(path: '/seen'));
    expect(response.headers.first('x-seen'), '99 of 100');
    expect(response.headers.first('x-ratelimit-remaining'), '1');
    expect(response.headers.first('x-ratelimit-limit'), '2');
  });

  test('no limit says nothing', () async {
    expect(await get('/none'), [
      200,
      {'limit': '100', 'remaining': '99'},
    ]);
    expect(await get('/only-none'), [200, <String, String>{}]);
  });

  test('one middleware around itself counts twice', () async {
    expect(await get('/twice'), [
      200,
      {'limit': '100', 'remaining': '99'},
    ]);
    expect(await get('/twice'), [
      200,
      {'limit': '100', 'remaining': '97'},
    ]);
  });

  test('nor does one that counted nothing tell the count of another', () async {
    expect(await get('/wavering'), [
      200,
      {'limit': '100', 'remaining': '99'},
    ]);
  });

  test('an answer that the application keeps does not keep a count', () async {
    expect(await get('/kept'), [
      200,
      {'limit': '100', 'remaining': '99'},
    ]);
    expect(kept.headers.first('x-ratelimit-limit'), isNull);
    expect(kept.headers.first('x-ratelimit-remaining'), isNull);
  });

  test('one whose way back failed leaves its count to nobody', () async {
    expect(await get('/broken'), [
      500,
      {'limit': '2', 'remaining': '1'},
    ]);
  });

  test('a count in this isolate is made without a future', () async {
    await app.run(() async {
      const layer = ThrottleMiddleware(limiterName: 'wide');
      expect((layer as MiddlewareStep).before(Request.fake()), isNull);
      const late = ThrottleMiddleware(limiterName: 'late');
      final counting = (late as MiddlewareStep).before(Request.fake());
      expect(counting, isA<Future<Response?>>());
      expect(await counting, isNull);
    });
  });

  test('so is one in the memory of a limiter without an application', () {
    final layer = ThrottleMiddleware(maxAttempts: 1, limiter: RateLimiter());
    expect((layer as MiddlewareStep).before(Request.fake()), isNull);
    expect(
      () => (layer as MiddlewareStep).before(Request.fake()),
      throwsA(isA<ThrottleRequestsException>()),
    );
  });
}

final class _Seen implements Middleware {
  const _Seen();

  @override
  Future<Response> handle(Request request, Next next) async {
    final response = await next(request);
    final headers = response.headers;
    return response.withHeader(
      'x-seen',
      '${headers.first('x-ratelimit-remaining')} of '
          '${headers.first('x-ratelimit-limit')}',
    );
  }
}

/// Answers for itself, once what stands behind it has.
final class _Fresh implements Middleware {
  const _Fresh();

  @override
  Future<Response> handle(Request request, Next next) async {
    await next(request);
    return Response.text('fresh');
  }
}

/// [layer] once more: the router takes one that is there twice for one.
final class _Again implements Middleware {
  const _Again(this.layer);

  final Middleware layer;

  @override
  Future<Response> handle(Request request, Next next) =>
      layer.handle(request, next);
}

/// [layer] around something that fails once the answer is there.
final class _Broken implements Middleware {
  const _Broken(this.layer);

  final Middleware layer;

  @override
  Future<Response> handle(Request request, Next next) =>
      layer.handle(request, (request) async {
        await next(request);
        throw StateError('on the way back');
      });
}
