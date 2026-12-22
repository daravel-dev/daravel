import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// A cache that is gone (Redis) and that nobody caught is no fault of the
/// request, nor of the application: 503 with `Retry-After`, as for a full
/// database pool.
void main() {
  late MemoryHandler log;
  late List<Object> reported;

  setUp(() {
    log = MemoryHandler();
    reported = [];
  });

  Future<TestClient> boot({
    bool debug = false,
    void Function(ExceptionHandler exceptions)? exceptions,
  }) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_DEBUG': '$debug',
          'DB_DATABASE': ':memory:',
        })
        .withCacheStore('gone', (_) => _GoneStore())
        .withExceptions((handler) {
          handler.report<Object>((error, _, _) {
            reported.add(error);
          });
          exceptions?.call(handler);
        })
        .withRouting(
          web: (router) => router
            ..get('/put', (_) => Cache.store('gone').put('k', 1))
            ..get('/lock', (_) => Cache.store('gone').lock('l').get())
            ..get('/wrapped', (_) => throw const _Wrapped(_Gone()))
            ..get(
              '/guarded',
              (_) => ServiceUnavailableHttpException.guard(
                () => Cache.store('gone').put('k', 1),
              ),
            )
            ..get(
              '/own-503',
              (_) => throw const ServiceUnavailableHttpException('Closed'),
            )
            ..get('/mine', (_) => throw const _SearchDown())
            ..get('/bug', (_) => throw const FormatException('x')),
        )
        .create();
    await app.boot();
    app.container.make<ExceptionHandler>().logger = Logger(handlers: [log]);
    addTearDown(app.shutdown);
    return TestClient(app);
  }

  test('put, lock, one inside a transaction and one a session or a denylist '
      'met: 503 with Retry-After', () async {
    final client = await boot();
    for (final path in ['/put', '/lock', '/wrapped', '/guarded']) {
      for (final accept in ['application/json', 'text/html']) {
        final response = await client.get(path, headers: {'accept': accept});
        expect(response.status, 503, reason: path);
        expect(jsonDecode(response.body), {'message': 'Service Unavailable'});
        expect(response.headers['retry-after'], anyOf('1', '2', '3'));
        expect(response.headers['cache-control'], contains('no-store'));
      }
    }
  });

  for (final path in ['/put', '/lock', '/wrapped', '/guarded']) {
    test('APP_DEBUG shows what happened at $path, still a 503', () async {
      final client = await boot(debug: true);
      final page = await client.get(path, headers: {'accept': 'text/html'});
      expect(page.headers['content-type'], contains('text/html'));
      expect(page.body, contains('no server at cache.test'));
      final json = await client.get(path);
      final body = jsonDecode(json.body) as Map<String, Object?>;
      expect(body['message'], 'Service Unavailable');
      expect(body['error'], contains('no server at cache.test'));
      expect(body['trace'], isNotEmpty);
      for (final response in [page, json]) {
        expect(response.status, 503);
        expect(response.headers['retry-after'], anyOf('1', '2', '3'));
        expect(response.headers['cache-control'], contains('no-store'));
      }
    });
  }

  test('APP_DEBUG leaves a 503 of the application plain', () async {
    final client = await boot(debug: true);
    final own = await client.get('/own-503', headers: {'accept': 'text/html'});
    expect(own.status, 503);
    expect(jsonDecode(own.body), {'message': 'Closed'});
    expect(own.headers['retry-after'], isNull);
  });

  test('any other error stays what it was', () async {
    final client = await boot();
    expect((await client.get('/bug')).status, 500);
    expect((await client.get('/mine')).status, 500);
    final own = await client.get('/own-503');
    expect(own.status, 503);
    expect(jsonDecode(own.body), {'message': 'Closed'});
    expect(own.headers['retry-after'], isNull);
  });

  test("a renderer of the application's own still answers", () async {
    final client = await boot(
      exceptions: (handler) => handler.render<CacheUnreachableException>(
        (_, _) => Response.json({'own': true}, status: 502),
      ),
    );
    expect((await client.get('/put')).status, 502);
  });

  test('an application names errors of its own that mean the same', () async {
    final client = await boot(
      exceptions: (handler) => handler.unavailable<_SearchDown>(),
    );
    final response = await client.get('/mine');
    expect(response.status, 503);
    expect(response.headers['retry-after'], isNotNull);
  });

  test('a burst is one log line, and does not hide another error', () async {
    final client = await boot(
      exceptions: (handler) => handler.unavailable<_SearchDown>(),
    );
    for (var i = 0; i < 3; i++) {
      await client.get('/put');
      await client.get('/guarded');
    }
    await client.get('/mine');
    Iterable<LogRecord> lines() =>
        log.records.where((r) => r.level == LogLevel.error);
    expect(lines(), hasLength(2));
    expect(reported, hasLength(7));
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    await client.get('/put');
    expect(lines().last.context['suppressed'], 5);
  });
}

final class _Gone implements CacheUnreachableException {
  const _Gone();

  @override
  String toString() => 'no server at cache.test';
}

final class _SearchDown implements Exception {
  const _SearchDown();
}

final class _Wrapped implements TransactionFailure {
  const _Wrapped(this.cause);

  @override
  final Object cause;

  @override
  String toString() => 'not committed: $cause';
}

final class _GoneStore implements CacheStore {
  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async =>
      throw const _Gone();

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async =>
      throw const _Gone();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
