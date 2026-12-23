import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// A request that found no free database connection is answered like one
/// load shedding refused: the server is busy, the application did not fail.
void main() {
  late Directory base;
  late Application app;
  late MemoryHandler log;
  late List<Object> reported;

  Future<TestClient> boot({
    bool debug = false,
    void Function(ExceptionHandler exceptions)? exceptions,
  }) async {
    app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_DEBUG': '$debug',
          'DB_DATABASE': ':memory:',
        })
        .withExceptions((handler) {
          handler.report<Object>((error, trace, request) {
            reported.add(error);
          });
          exceptions?.call(handler);
        })
        .withRouting(
          web: (router) {
            router.get('/busy', (_) {
              throw PoolExhaustedException(
                'pgsql',
                const Duration(seconds: 5),
                sql: 'select * from users where email = ?',
                bindings: const ['someone@example.com'],
              );
            });
            router.get('/wrapped', (_) {
              throw _Wrapped(
                PoolExhaustedException('pgsql', const Duration(seconds: 5)),
              );
            });
            router.get('/query', (_) {
              throw QueryException('pgsql', 'select 1', const [], 'boom');
            });
          },
        )
        .create();
    await app.boot();
    app.container.make<ExceptionHandler>().logger = Logger(handlers: [log]);
    addTearDown(app.shutdown);
    return TestClient(app);
  }

  setUp(() {
    base = Directory.systemTemp.createTempSync('daravel_pool_exhausted');
    addTearDown(() => base.deleteSync(recursive: true));
    log = MemoryHandler();
    reported = [];
  });

  for (final path in ['/busy', '/wrapped']) {
    test(
      '$path is a 503 with Retry-After and the body of load shedding',
      () async {
        final client = await boot();
        final response = await client.get(path);
        expect(response.status, 503);
        expect(jsonDecode(response.body), {'message': 'Service Unavailable'});
        expect(response.headers['content-type'], contains('application/json'));
        expect(response.headers['cache-control'], contains('no-store'));
        expect(response.headers['retry-after'], anyOf('1', '2', '3'));
      },
    );
  }

  for (final path in ['/busy', '/wrapped']) {
    test('APP_DEBUG shows what happened at $path, still a 503', () async {
      final client = await boot(debug: true);
      final page = await client.get(path, headers: {'accept': 'text/html'});
      expect(page.headers['content-type'], contains('text/html'));
      expect(page.body, contains('No connection of the pool became free'));
      final json = await client.get(path);
      final body = jsonDecode(json.body) as Map<String, Object?>;
      expect(body['message'], 'Service Unavailable');
      expect(body['error'], contains('No connection of the pool became free'));
      expect(body['trace'], isNotEmpty);
      for (final response in [page, json]) {
        expect(response.status, 503);
        expect(response.headers['retry-after'], anyOf('1', '2', '3'));
        expect(response.headers['cache-control'], contains('no-store'));
      }
    });
  }

  test('any other QueryException stays a 500', () async {
    final client = await boot();
    final response = await client.get('/query');
    expect(response.status, 500);
    expect(response.headers['retry-after'], isNull);
  });

  test('a renderer for QueryException still answers it', () async {
    final client = await boot(
      exceptions: (handler) => handler.render<QueryException>(
        (error, request) => Response.json({'own': true}, status: 502),
      ),
    );
    final response = await client.get('/busy');
    expect(response.status, 502);
    expect(jsonDecode(response.body), {'own': true});
  });

  test(
    'a burst is one log line, and the next one says how many followed',
    () async {
      final client = await boot();
      for (var i = 0; i < 5; i++) {
        await client.get('/busy');
      }
      Iterable<LogRecord> lines() => log.records.where(
        (r) => '${r.message} ${r.error}'.contains('PoolExhaustedException'),
      );
      expect(lines(), hasLength(1));
      expect(lines().single.level, LogLevel.error);
      expect('${lines().single.error}', contains('pgsql'));
      // The application's own reporters hear of each, as before.
      expect(reported, hasLength(5));

      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await client.get('/busy');
      expect(lines(), hasLength(2));
      expect(lines().last.context['suppressed'], 4);
    },
  );
}

final class _Wrapped implements TransactionFailure {
  const _Wrapped(this.cause);

  @override
  final Object cause;

  @override
  String toString() => 'not committed: $cause';
}
