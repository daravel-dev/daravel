import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// What [Storm] does to a database and to an upstream, and that nothing of
/// it stays. Redis storms are tested in daravel_redis, which has the client.
void main() {
  late Application app;
  late TestClient client;

  setUp(() async {
    final base = Directory.systemTemp.createTempSync('daravel_storm');
    addTearDown(() => base.deleteSync(recursive: true));
    app = Application.configure(basePath: base.path)
        .withRouting(
          web: (router) {
            router
              ..get('/query', (_) => DB.select('select 1 as one'))
              ..get('/transaction', (_) => DB.transaction(() async => 'done'))
              ..get(
                '/charge',
                (_) async =>
                    (await Http.timeout(const Duration(milliseconds: 150))
                            .get('https://api.pay.test/charges'))
                        .body,
              );
          },
        )
        .withExceptions(
          (exceptions) => exceptions.render<ConnectionException>(
            (error, _) => Response.json({
              'timeout': error.isTimeout,
              'message': error.message,
            }, status: 504),
          ),
        )
        .withEnv(testEnv())
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    client = TestClient(app);
  });

  Future<Duration> took(Future<void> Function() body) async {
    final watch = Stopwatch()..start();
    await body();
    return watch.elapsed;
  }

  group('slowDatabase', () {
    const delay = Duration(milliseconds: 120);

    test('delays statements and transactions, and ends', () async {
      final storm = Storm.slowDatabase(app, delay);
      for (final path in ['/query', '/transaction']) {
        final time = await took(
          () async => (await client.get(path)).assertOk(),
        );
        expect(time, greaterThanOrEqualTo(delay), reason: path);
      }
      expect(storm.hits, 2);
      await storm.end();
      expect(
        await took(() async => (await client.get('/query')).assertOk()),
        lessThan(delay),
      );
      expect(storm.hits, 2);
    });

    test('leaves the isolate free, and DB.listen sees the time', () async {
      Storm.slowDatabase(app, delay);
      final (time, queries) = await app.run(
        () => App.make<DatabaseManager>().captureQueries(
          () => took(
            () => Future.wait([
              for (var i = 0; i < 20; i++) DB.select('select 1'),
            ]),
          ),
        ),
      );
      expect(time, lessThan(delay * 5));
      expect(queries, hasLength(20));
      expect(queries.first.time, greaterThanOrEqualTo(delay));
    });

    test('connection: leaves the others alone', () async {
      final storm = Storm.slowDatabase(app, delay, connection: 'reports');
      (await client.get('/query')).assertOk();
      expect(storm.hits, 0);
    });
  });

  group('exhaustedPool', () {
    test('statements and transactions are answered 503, and work once it '
        'ended', () async {
      final storm = Storm.exhaustedPool(app);
      for (final path in ['/query', '/transaction']) {
        (await client.get(path))
            .assertStatus(503)
            .assertJsonPath('message', 'Service Unavailable');
      }
      expect(storm.hits, 2);
      await storm.end();
      (await client.get('/query')).assertOk();
      (await client.get('/transaction')).assertOk();
    });

    test('a transaction that has its connection goes on', () async {
      await app.run(
        () => DB.transaction(() async {
          Storm.exhaustedPool(app);
          expect(await DB.select('select 1 as one'), hasLength(1));
          await DB.transaction(() async => DB.select('select 1'));
        }),
      );
    });

    test('the transaction of refreshDatabase is not one', () async {
      await app.run(
        () => App.make<DatabaseManager>().rollbackAfter(() async {
          final storm = Storm.exhaustedPool(app);
          (await client.get('/query')).assertStatus(503);
          (await client.get('/transaction')).assertStatus(503);
          await storm.end();
          (await client.get('/transaction')).assertOk();
        }),
      );
    });
  });

  group('hungUpstream', () {
    test('a request ends with its own timeout, and names its URL', () async {
      final storm = await Storm.hungUpstream(app, 'api.pay.test/*');
      final response = await client.get('/charge');
      response.assertStatus(504).assertJsonPath('timeout', true);
      expect(response.body, contains('api.pay.test'));
      expect(storm.hits, 1);
    });

    test('goes before Http.fake, which answers the rest and again after '
        'it', () async {
      app.container.make<HttpClientFactory>().fake({
        'api.pay.test/*': ClientResponse.fake('paid'),
        'other.test/*': ClientResponse.fake('other'),
      });
      final storm = await Storm.hungUpstream(app, 'api.pay.test/*');
      (await client.get('/charge')).assertStatus(504);
      expect(
        await app.run(
          () async => (await Http.get('https://other.test/a')).body,
        ),
        'other',
      );
      await storm.end();
      final response = await client.get('/charge');
      response.assertOk();
      expect(response.body, 'paid');
    });

    test('end() closes the requests still waiting', () async {
      final storm = await Storm.hungUpstream(app, 'slow.test/*');
      final waiting = expectLater(
        app.run(() => Http.get('https://slow.test/')),
        throwsA(
          isA<ConnectionException>().having(
            (e) => e.isTimeout,
            'timeout',
            false,
          ),
        ),
      );
      while (storm.hits == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await storm.end();
      await waiting;
    });
  });

  group('undone at the end of the test', () {
    late Application shared;
    setUpAll(() async {
      final base = Directory.systemTemp.createTempSync('daravel_storm_all');
      shared = Application.configure(basePath: base.path)
          .withEnv(testEnv())
          .withLogLevel(LogLevel.emergency)
          .create();
      await shared.boot();
      addTearDown(() async {
        await shared.shutdown();
        base.deleteSync(recursive: true);
      });
    });

    test('a test leaves its storms on', () async {
      Storm.exhaustedPool(shared);
      await Storm.hungUpstream(shared, '*');
      await expectLater(
        shared.run(() => DB.select('select 1')),
        throwsA(isA<PoolExhaustedException>()),
      );
    });

    test('and the next one does not meet them', () async {
      shared.container.make<HttpClientFactory>().fake({});
      await shared.run(() async {
        expect(await DB.select('select 1'), hasLength(1));
        expect((await Http.get('https://a.test')).status, 200);
      });
    });
  });
}
