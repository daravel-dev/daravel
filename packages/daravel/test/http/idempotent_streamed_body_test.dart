import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `RouteEntry.idempotent()` behind a middleware that read the body with
/// `request.bodyStream()`: nothing is left to compare a repeat by, so it must
/// not count as the same request. On real sockets: the body of a fake request
/// is in memory and can be read again.
void main() {
  late MemoryHandler log;
  late int port;

  /// How often the handler ran.
  var runs = 0;

  setUp(() async {
    runs = 0;
    log = MemoryHandler();
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          // The native engine keeps a small body in memory otherwise, where
          // it can be read again and is compared.
          'HTTP_NATIVE_INLINE_BODY': '0',
        })
        .withRouting(
          apiPrefix: '',
          api: (router) {
            for (final (path, compares) in [
              ('/streamed', false),
              ('/compared', true),
            ]) {
              router
                  .post(path, (request) {
                    runs++;
                    return Response.text('${request.attributes['length']}');
                  })
                  .middleware([
                    FunctionalMiddleware((request, next) async {
                      final body = await request.bodyStream().fold(
                        <int>[],
                        (all, chunk) => all..addAll(chunk),
                      );
                      request.attributes['length'] = body.length;
                      if (compares) {
                        IdempotentMiddleware.compareBody(
                          request,
                          base64.encode(body),
                        );
                      }
                      return next(request);
                    }),
                  ])
                  .idempotent();
            }
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    app.container.make<Logger>().addHandler(log);
    final server = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(handlers: [log]),
    );
    await server.start();
    addTearDown(() => server.stop(force: true));
    port = server.port!;
  });

  Future<({int status, String body, bool replayed, bool retry})> post(
    String path,
    List<int> body, {
    String key = 'k1',
    String type = 'application/octet-stream',
  }) async {
    final client = HttpClient();
    try {
      final request = await client.post('127.0.0.1', port, path);
      request.headers
        ..set('idempotency-key', key)
        ..set('content-type', type);
      request
        ..contentLength = body.length
        ..add(body);
      final response = await request.close();
      return (
        status: response.statusCode,
        body: await utf8.decodeStream(response),
        replayed: response.headers.value('idempotency-replayed') == 'true',
        retry: response.headers.value('retry-after') != null,
      );
    } finally {
      client.close(force: true);
    }
  }

  const types = ['application/octet-stream', 'multipart/form-data; boundary=x'];
  for (final type in types) {
    test('another body under the key is not answered as the first, and does '
        'not run ($type)', () async {
      expect((await post('/streamed', [1], type: type)).status, 200);
      final other = await post('/streamed', [2], type: type);
      expect(other.status, 409);
      expect(other.replayed, isTrue);
      expect(other.retry, isFalse, reason: 'coming back changes nothing');
      expect(runs, 1);
      expect(log.hasLogged(LogLevel.warning, 'compareBody'), isTrue);
    });
  }

  for (final type in types) {
    test('a middleware that says what to compare gets both ($type)', () async {
      expect((await post('/compared', [1], type: type)).status, 200);
      final repeat = await post('/compared', [1], type: type);
      expect((repeat.status, repeat.replayed), (200, true));
      expect((await post('/compared', [2], type: type)).status, 422);
      expect(runs, 1);
    });
  }

  test('nor is the same body: it cannot be told from another', () async {
    await post('/streamed', [1]);
    expect((await post('/streamed', [1])).status, 409);
    expect(runs, 1);
    // Another key is another request, and the first says nothing.
    expect((await post('/streamed', [1], key: 'k2')).status, 200);
  });

  test('another query is another request, as ever', () async {
    await post('/streamed', [1]);
    expect((await post('/streamed?a=1', [1])).status, 422);
  });

  test('a request without a body has nothing to compare: its repeat gets the '
      'answer', () async {
    await post('/streamed', const []);
    final repeat = await post('/streamed', const []);
    expect((repeat.status, repeat.replayed), (200, true));
    expect((await post('/streamed', [1])).status, 422);
    expect(runs, 1);
  });
}
