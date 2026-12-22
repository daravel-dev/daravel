import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Adds [handler] to the application's logger once it is booted.
final class _SpyProvider extends ServiceProvider {
  const _SpyProvider(this.handler);

  final MemoryHandler handler;

  @override
  void boot(Container container) =>
      container.make<Logger>().addHandler(handler);
}

/// What a client and an operator see of `Http.breaker`.
void main() {
  late Application app;
  late MemoryHandler log;
  late int maxConcurrent;

  setUp(() async {
    Clock.fake(DateTime.utc(2026, 12, 22, 12));
    addTearDown(Clock.restore);
    maxConcurrent = 10;
    log = MemoryHandler();
    app =
        Application.configure(
              basePath: Directory.systemTemp
                  .createTempSync('daravel_breaker_')
                  .path,
            )
            .withEnv(const {
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'LOG_CHANNEL': 'null',
              'METRICS_ENABLED': 'true',
            })
            .withProviders([_SpyProvider(log)])
            .withRouting(
              apiPrefix: '',
              api: (router) {
                Future<ClientResponse> charge() => Http.breaker(
                  service: 'payments',
                  failures: 2,
                  maxConcurrent: maxConcurrent,
                ).get('https://api.example.com/charges');
                router
                  ..get('/charge', (_) async {
                    final response = await charge();
                    return {'status': response.status};
                  })
                  ..get('/fallback', (_) async {
                    try {
                      await charge();
                      return 'charged';
                    } on ConnectionException {
                      return 'later';
                    }
                  });
              },
            )
            .create();
    await app.boot();
    addTearDown(app.shutdown);
  });

  Future<Response> get(String path) => app.handle(Request.fake(path: path));

  void fake(Map<String, Object> stubs) =>
      app.container.make<HttpClientFactory>().fake(stubs);

  Future<String> body(Response response) async =>
      utf8.decode((response.body as BytesBody).bytes);

  Future<String> metrics() async => body(await get('/metrics'));

  List<String> lines() => [
    for (final record in log.records) '${record.level.name}: ${record.message}',
  ];

  test('open: 503 with Retry-After, two metrics, one line a change', () async {
    fake({'*': (ClientRequest _) => Http.response('', 500)});
    await get('/charge');
    await get('/charge');
    Clock.travel(const Duration(milliseconds: 9500));
    for (var i = 0; i < 3; i++) {
      final refused = await get('/charge');
      expect(refused.status, 503);
      expect(refused.headers.first('retry-after'), '21');
      expect(jsonDecode(await body(refused)), {
        'message': 'Service Unavailable',
      });
    }
    expect(await body(await get('/fallback')), 'later');
    expect(lines(), [
      'warning: HTTP service [payments] is open: it failed 2 times within '
          '60s (last: HTTP 500); not called for 30s',
    ]);
    expect(
      await metrics(),
      allOf(
        contains(
          'http_client_breaker_state{service="payments",state="open"} 1',
        ),
        contains(
          'http_client_breaker_refused_total{reason="open",service="payments"}'
          ' 4',
        ),
      ),
    );
  });

  test('closed again: a line each, and the metric back to 0', () async {
    var status = 500;
    fake({'*': (ClientRequest _) => Http.response('', status)});
    await get('/charge');
    await get('/charge');
    Clock.travel(const Duration(seconds: 30));
    status = 200;
    expect((await get('/charge')).status, 200);
    expect(lines().skip(1), [
      'info: HTTP service [payments] is half_open: one call tries it again',
      'info: HTTP service [payments] is closed: it answered',
    ]);
    expect(
      await metrics(),
      allOf(
        contains(
          'http_client_breaker_state{service="payments",state="open"} 0',
        ),
        contains(
          'http_client_breaker_state{service="payments",state="half_open"} 0',
        ),
      ),
    );
  });

  test('full: 503, one line a minute, and its own reason', () async {
    final running = StreamController<List<int>>();
    addTearDown(running.close);
    fake({'*': (ClientRequest _) => Http.response(running.stream)});
    maxConcurrent = 1;
    final first = get('/charge');
    await pumpEventQueue();
    for (var i = 0; i < 3; i++) {
      final refused = await get('/charge');
      expect(refused.status, 503);
      expect(refused.headers.first('retry-after'), '1');
    }
    await running.close();
    expect((await first).status, 200);
    expect(lines(), [
      'warning: HttpBreakerException: the HTTP service [payments] has as many '
          'calls running as it may (maxConcurrent)',
    ]);
    expect(
      await metrics(),
      contains(
        'http_client_breaker_refused_total{reason="full",service="payments"}'
        ' 3',
      ),
    );
  });
}
