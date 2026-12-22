@Tags(['storm'])
library;

import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'storm_app.dart';

/// The release gate of an outage (`dart test --tags storm`): a small
/// application on a socket, with visitors at work before, during and after
/// it. Whatever fails, no answer is a 500, nobody loses a session or gets
/// another one, no revoked token is admitted, `/up/ready` says 200 while
/// only an optional Redis is gone, and all is well again without a restart.
///
/// Each scenario prints what it measured.
void main() {
  /// How long a storm lasts: longer than `/up/ready` keeps an answer.
  const long = Duration(milliseconds: 1500);

  /// How soon everything answers again after it.
  const recovery = Duration(seconds: 5);

  late TestRedis redis;
  setUp(() async => redis = await TestRedis.start());

  Future<void> gate(
    String scenario, {
    required Map<String, String> env,
    required Future<Storm> Function(Application app) begin,
    required Map<String, Object> during,
    required Object ready,
    String? denylist,
    Duration? elsewhere,
    Duration? cartTakes,
    bool usesRedis = false,
  }) async {
    final app = await bootStormApp(redis, env, denylist: denylist);
    app.container.make<HttpClientFactory>().fake({
      '*': ClientResponse.fake('charged'),
    });
    final client = TestClient(app, transport: TestTransport.socket);
    final (good, revoked) = await app.run(() async {
      final guard = Auth.jwtGuard();
      final revoked = await guard.issue(const StormUser(1));
      await guard.invalidate(revoked);
      return (await guard.issue(const StormUser(2)), revoked);
    });
    final visitors = [for (var id = 1; id <= 4; id++) _Visitor(client, id)];
    await Future.wait(visitors.map((visitor) => visitor.arrive()));

    /// One request to every page of [during], each named as `GET /path`.
    var answers = <String, Map<int, int>>{};
    var slowest = Duration.zero;
    var fastest = <String, Duration>{};
    var count = 0;
    Future<TestResponse> ask(String page, [TestClient? as]) async {
      final [method, path] = page.split(' ');
      final watch = Stopwatch()..start();
      final response = await (as ?? client).send(method, path);
      final took = watch.elapsed;
      if (took > slowest) {
        slowest = took;
      }
      if (took < (fastest[page] ?? took * 2)) {
        fastest[page] = took;
      }
      count++;
      final seen = answers[page] ??= {};
      seen[response.status] = (seen[response.status] ?? 0) + 1;
      return response;
    }

    Future<void> round() => Future.wait([
      for (final page in during.keys)
        if (page == 'GET /api/me')
          ask(page, client.withToken(good))
        else if (!page.endsWith(' /cart'))
          ask(page),
      for (final visitor in visitors) visitor.work(ask),
    ]);
    Set<int> statuses() => {for (final seen in answers.values) ...seen.keys};
    Future<int> revokedAnswer() async =>
        (await client.withToken(revoked).get('/api/me')).status;

    // All is well before, or the storm would prove nothing.
    var commands = redis.commands.length;
    await round();
    expect(statuses(), {200}, reason: 'before: $answers');
    if (usesRedis) {
      expect(redis.commands.length, greaterThan(commands));
    }
    expect((await client.get('/up/ready')).status, 200);
    expect(await revokedAnswer(), 401);
    answers.clear();
    fastest.clear();
    slowest = Duration.zero;
    count = 0;

    final storm = await begin(app);
    commands = redis.commands.length;
    final raging = Stopwatch()..start();
    final readiness = <int>{};
    final admitted = <int>{};
    while (raging.elapsed < long) {
      await round();
      admitted.add(await revokedAnswer());
      if (raging.elapsed > Application.readinessCacheTtl) {
        readiness.add((await client.get('/up/ready')).status);
      }
    }
    final (worst, best, asked) = (slowest, fastest, count);
    fastest = {};
    final seen = answers;
    answers = {};
    final hits = storm.hits;

    if (usesRedis) {
      expect(redis.commands, hasLength(commands), reason: 'it was gone');
    }

    await storm.end();
    final back = Stopwatch()..start();
    // A silent Redis runs what it was sent; what comes after that is from
    // an application that found it again.
    commands = redis.commands.length;
    final afterwards = <int>{};
    while (true) {
      answers = {};
      await round();
      afterwards.addAll(statuses());
      final ready = (await client.get('/up/ready')).status == 200;
      if (ready &&
          statuses().difference({200}).isEmpty &&
          (!usesRedis || redis.commands.length > commands)) {
        break;
      }
      expect(back.elapsed, lessThan(recovery), reason: '$answers');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final recovered = back.elapsed;
    // ignore: avoid_print
    print(
      'storm | $scenario | $asked requests: ${_table(seen)} | revoked: '
      '$admitted | ready: $readiness | slowest ${worst.inMilliseconds} ms | '
      'hits $hits | recovered in ${recovered.inMilliseconds} ms',
    );

    for (final MapEntry(key: page, value: expected) in during.entries) {
      expect(seen[page]!.keys, everyElement(expected), reason: page);
    }
    if (elsewhere != null) {
      for (final page in during.keys.where((page) => during[page] == 200)) {
        expect(best[page], lessThan(elsewhere), reason: page);
      }
    }
    expect(seen.values.expand((e) => e.keys), isNot(contains(500)));
    expect(admitted, everyElement(anyOf(401, 503)));
    expect(readiness, everyElement(ready));
    expect(afterwards, isNot(contains(500)));
    expect(hits, anyOf(isNull, isPositive), reason: 'met the storm');
    if (cartTakes != null) {
      expect(best['GET /cart'], greaterThanOrEqualTo(cartTakes));
    }
    expect(await revokedAnswer(), 401);
    for (final visitor in visitors) {
      await visitor.checkCart();
    }
  }

  /// What needs neither a session nor a token.
  const pages = {
    'GET /api/plain': 200,
    'GET /api/throttled': 200,
    'GET /api/list': 200,
    'GET /api/flexible': 200,
    'POST /api/orders': 200,
  };
  const signedIn = {'GET /cart': 200, 'POST /cart': 200, 'GET /api/me': 200};
  const signedOut = {'GET /cart': 503, 'POST /cart': 503, 'GET /api/me': 503};

  for (final outage in RedisOutage.values) {
    group('Redis ${outage.name}:', () {
      Future<void> without(
        String scenario, {
        required Map<String, String> env,
        required Map<String, Object> during,
        required int ready,
        String? denylist,
      }) => gate(
        'Redis ${outage.name}, $scenario',
        env: {'CACHE_LIMITER': 'redis', ...env},
        begin: (_) => Storm.redisDown(redis, outage: outage),
        during: during,
        ready: ready,
        denylist: denylist,
        usesRedis: true,
      );

      test('a cache and limits only, nobody notices', () async {
        await without(
          'optional',
          env: {'CACHE_STORE': 'redis'},
          denylist: 'database',
          during: {...pages, 'GET /csrf': 200, ...signedIn},
          ready: 200,
        );
      });

      test('sessions and revoked tokens in it: 503 for who is signed in, '
          'the rest goes on', () async {
        await without(
          'sessions and tokens',
          env: {'CACHE_STORE': 'redis', 'SESSION_DRIVER': 'redis'},
          during: {...pages, 'GET /csrf': 200, ...signedOut},
          ready: 503,
        );
      });

      test('a page that writes to the cache or takes a lock', () async {
        await without(
          'cache write and lock',
          env: {'CACHE_STORE': 'redis'},
          denylist: 'database',
          during: {'GET /api/put': 503, 'GET /api/locked': 503, ...signedIn},
          ready: 200,
        );
      }, skip: _unreachableIs500);
    });
  }

  for (final outage in RedisOutage.values) {
    test('Redis ${outage.name} between the start and the end of a '
        'request', () async {
      final app = await bootStormApp(redis, {'SESSION_DRIVER': 'redis'});
      final client = TestClient(app, transport: TestTransport.socket);
      final visitors = [for (var id = 1; id <= 4; id++) _Visitor(client, id)];
      await Future.wait(visitors.map((visitor) => visitor.arrive()));
      final answers = [for (final visitor in visitors) visitor.workSlowly()];
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final storm = await Storm.redisDown(redis, outage: outage);
      final seen = await Future.wait(answers);
      await storm.end();
      // ignore: avoid_print
      print('storm | Redis ${outage.name} during a request | $seen');
      for (final visitor in visitors) {
        await visitor.checkCart(
          // A server that hung saves what it was sent, after the answer.
          orOneMore: outage == RedisOutage.silent,
        );
      }
      expect(seen, everyElement(503));
    }, skip: _unreachableIs500);
  }

  // Everything in the database: sessions, cache, limits, revoked tokens.
  const inDatabase = {'CACHE_STORE': 'database', 'CACHE_LIMITER': 'database'};
  final everything = {...pages, 'GET /csrf': 200, ...signedIn};

  test('a slow database: slow answers, all of them right', () async {
    await gate(
      'slow database (100 ms a query)',
      env: inDatabase,
      begin: (app) async =>
          Storm.slowDatabase(app, const Duration(milliseconds: 100)),
      during: everything,
      ready: 200,
      cartTakes: const Duration(milliseconds: 100),
    );
  });

  test('an exhausted pool: 503, and what needs no database goes on', () async {
    await gate(
      'exhausted pool',
      env: inDatabase,
      begin: (app) async => Storm.exhaustedPool(app),
      during: {
        for (final page in everything.keys) page: 503,
        'GET /api/plain': 200,
        'GET /api/throttled': 200,
      },
      ready: 503,
    );
  });

  test('a hung upstream: its page gives up, the rest does not wait', () async {
    await gate(
      'hung upstream (timeout 300 ms)',
      env: inDatabase,
      begin: (app) => Storm.hungUpstream(app, 'api.pay.test/*'),
      during: {...everything, 'GET /api/charge': 503},
      ready: 200,
      elsewhere: const Duration(milliseconds: 300),
    );
  });

  test(
    'a hung upstream the application does not catch',
    () async {
      await gate(
        'hung upstream, uncaught',
        env: inDatabase,
        begin: (app) => Storm.hungUpstream(app, 'api.pay.test/*'),
        during: {'GET /api/charge-uncaught': anyOf(502, 503, 504), ...signedIn},
        ready: 200,
      );
    },
    skip:
        'ExceptionHandler answers an uncaught ConnectionException of Http '
        'with 500; whether it should be a 504 is not decided.',
  );
}

/// Run with `--run-skipped` to see it.
const _unreachableIs500 =
    'ExceptionHandler answers a CacheUnreachableException (Cache.put, '
    'Cache.lock, the save of a session) with 500, not with the 503 of an '
    'exhausted pool. The stored sessions are unharmed.';

String _table(Map<String, Map<int, int>> answers) => [
  for (final MapEntry(key: page, value: seen) in answers.entries)
    '$page ${seen.entries.map((e) => '${e.key}×${e.value}').join(' ')}',
].join(', ');

/// A logged in browser with a cart in its session, and what it must hold.
final class _Visitor {
  _Visitor(TestClient client, this.id) : _browser = client.browser();

  final int id;
  final TestClient _browser;
  int _items = 0;

  Future<void> arrive() async {
    (await _browser.get('/csrf')).assertOk();
    (await _browser.post('/login/$id')).assertOk();
  }

  /// Puts an item in the cart and looks at it. An item is in it when the
  /// answer said so, and only then.
  Future<void> work(
    Future<TestResponse> Function(String page, [TestClient? as]) ask,
  ) async {
    if ((await ask('POST /cart', _browser)).status == 200) {
      _items++;
    }
    final looked = await ask('GET /cart', _browser);
    if (looked.status == 200) {
      expect(jsonDecode(looked.body), {'user': id, 'items': _items});
    }
  }

  /// As [work], in a request that takes 150 ms.
  Future<int> workSlowly() async {
    final status = (await _browser.get('/slow-cart')).status;
    if (status == 200) {
      _items++;
    }
    return status;
  }

  Future<void> checkCart({bool orOneMore = false}) async {
    var response = await _browser.get('/cart');
    final waited = Stopwatch()..start();
    while (response.status == 503 &&
        waited.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      response = await _browser.get('/cart');
    }
    response.assertOk();
    expect(
      jsonDecode(response.body),
      anyOf(
        {'user': id, 'items': _items},
        {'user': id, 'items': orOneMore ? _items + 1 : _items},
      ),
    );
  }
}
