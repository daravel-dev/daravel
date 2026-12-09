import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// A key built from the request (`Limit.by('$email|${request.ip}')`) is
/// as long as the client makes it; the store must not keep it as it is
/// (Laravel hashes the keys of its `ThrottleRequests`).
void main() {
  const decay = Duration(minutes: 1);
  Future<Response> next(Request _) async => Response.text('ok');

  /// The login limiter of the starter, reading the email from the query.
  void defineLogin(RateLimiter limiter, int maxAttempts) => limiter.define(
    'login',
    (request) =>
        Limit.perMinute(maxAttempts)
            .by('${request.query['email']}|${request.ip}'),
  );

  test('a key from the request reaches the store as 40 characters, '
      'however long it is', () async {
    final memory = MemoryRateLimitStore();
    final store = _RecordingStore(memory);
    final limiter = RateLimiter(store: store);
    defineLogin(limiter, 5);
    final middleware = ThrottleMiddleware.fromParams([
      'login',
    ], limiter: limiter);
    final padding = 'a' * (1 << 20);
    for (var i = 0; i < 100; i++) {
      final request = Request.fake(query: {'email': '$i$padding@x.io'});
      expect((await middleware.handle(request, next)).status, 200);
    }
    expect(memory.size, 100, reason: 'a counter per email');
    expect(store.keys, hasLength(100));
    expect(store.keys.map((key) => key.length).toSet(), {40});
    expect(
      store.keys.first,
      sha1.convert(utf8.encode('login:0$padding@x.io|127.0.0.1')).toString(),
      reason: "SHA-1 of the key, as Laravel's ThrottleRequests",
    );
  });

  test('a direct call keeps its key bounded too', () async {
    final store = _RecordingStore(MemoryRateLimitStore());
    final limiter = RateLimiter(store: store);
    final long = 'k' * 100000;
    await limiter.attempt(long, 5, decay);
    await limiter.attempts(long, decay);
    await limiter.tooManyAttempts(long, 5, decay);
    await limiter.remaining(long, 5, decay);
    await limiter.availableIn(long, 5, decay);
    await limiter.clear(long);
    expect(store.keys, hasLength(1));
    expect(store.keys.single.length, 40);
  });

  final stores = <String, Future<RateLimitStore> Function()>{
    'memory': () async => MemoryRateLimitStore(),
    'process (coordinator)': () async {
      final coordinator = createStandardCoordinator();
      addTearDown(coordinator.close);
      return ProcessRateLimitStore(LocalCoordinatorChannel(coordinator));
    },
    'cache (memory)': () async {
      final memory = MemoryStore();
      return CacheRateLimitStore(() => memory);
    },
    'cache (database, SQLite)': _sqliteCache,
  };
  for (final MapEntry(key: name, value: open) in stores.entries) {
    test('$name: RateLimiter calls with the key the middleware counts '
        'read and clear its counter', () async {
      final limiter = RateLimiter(store: await open());
      defineLogin(limiter, 2);
      final middleware = ThrottleMiddleware.fromParams([
        'login',
      ], limiter: limiter);
      Request ana() => Request.fake(query: {'email': 'ana@x.io'});
      const key = 'login:ana@x.io|127.0.0.1';

      expect((await middleware.handle(ana(), next)).status, 200);
      expect(await limiter.attempts(key, decay), 1);
      expect(await limiter.remaining(key, 2, decay), 1);
      expect((await middleware.handle(ana(), next)).status, 200);
      expect(await limiter.tooManyAttempts(key, 2, decay), isTrue);
      expect(
        await limiter.availableIn(key, 2, decay),
        greaterThan(Duration.zero),
      );
      await expectLater(
        middleware.handle(ana(), next),
        throwsA(isA<ThrottleRequestsException>()),
      );

      await limiter.clear(key);
      expect(await limiter.attempts(key, decay), 0);
      expect((await middleware.handle(ana(), next)).status, 200);

      // A direct attempt counts where the middleware does.
      await limiter.attempt(key, 2, decay);
      await expectLater(
        middleware.handle(ana(), next),
        throwsA(isA<ThrottleRequestsException>()),
      );
    });
  }

  test('through the HTTP stack: 1 MiB emails in JSON bodies are counted '
      'under 40-character keys', () async {
    // The store of a worker: the counters are the coordinator's.
    final coordinator = createStandardCoordinator();
    addTearDown(coordinator.close);
    final store = _RecordingStore(
      ProcessRateLimitStore(LocalCoordinatorChannel(coordinator)),
    );
    final limiter = RateLimiter(store: store)
      ..define('login', (request) async {
        final email = (await request.all())['email'];
        return Limit.perMinute(5).by('$email|${request.ip}');
      });
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing'})
        .withRouting(
          api: (router) => router.post('/login', (_) => 'ok').middleware([
            ThrottleMiddleware(limiterName: 'login', limiter: limiter),
          ]),
          apiPrefix: '',
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final client = TestClient(app);

    final padding = 'a' * ((1 << 20) - 64);
    for (var i = 0; i < 20; i++) {
      (await client.post(
        '/login',
        json: {'email': '$i$padding@x.io'},
      )).assertOk();
    }
    expect(store.keys, hasLength(20));
    expect(store.keys.map((key) => key.length).toSet(), {40});

    for (var i = 0; i < 5; i++) {
      (await client.post('/login', json: {'email': 'ana@x.io'})).assertOk();
    }
    (await client.post(
      '/login',
      json: {'email': 'ana@x.io'},
    )).assertStatus(429);
  });
}

/// A cache table on SQLite in memory, as `CACHE_LIMITER=database` uses.
Future<RateLimitStore> _sqliteCache() async {
  final db = DatabaseManager(
    const DatabaseConfig(
      defaultConnection: 'sqlite',
      connections: {
        'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
      },
    ),
  );
  addTearDown(db.closeAll);
  final schema = SchemaBuilder(await db.executor());
  await schema.create('cache', (table) {
    table.string('key').primary();
    table.mediumText('value');
    table.integer('expiration').index();
  });
  await schema.create('cache_locks', (table) {
    table.string('key').primary();
    table.string('owner');
    table.integer('expiration').index();
  });
  final store = DatabaseStore(db, pruneLottery: (0, 1));
  return CacheRateLimitStore(() => store);
}

/// Records the keys given to [inner].
final class _RecordingStore implements RateLimitStore {
  _RecordingStore(this.inner);

  final RateLimitStore inner;

  /// Every key the store was given, once.
  final Set<String> keys = {};

  @override
  StateScope get scope => inner.scope;

  @override
  Future<RateLimitResult> attempt(String key, int maxAttempts, Duration decay) {
    keys.add(key);
    return inner.attempt(key, maxAttempts, decay);
  }

  @override
  Future<int> attempts(String key, Duration decay) {
    keys.add(key);
    return inner.attempts(key, decay);
  }

  @override
  Future<Duration> availableIn(String key, int maxAttempts, Duration decay) {
    keys.add(key);
    return inner.availableIn(key, maxAttempts, decay);
  }

  @override
  Future<void> clear(String key) {
    keys.add(key);
    return inner.clear(key);
  }

  @override
  Future<void> flush() => inner.flush();
}
