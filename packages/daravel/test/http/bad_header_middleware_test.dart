import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A header value that no answer can carry is an error of the handler that
/// gave it: the error page goes out through the middleware, so a page of
/// another origin may read it.
void main() {
  late Application app;
  late ServerEngine engine;
  late FutureOr<Object?> Function(Request request) handler;
  late List<Object> reported;

  setUp(() async {
    reported = [];
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withMiddleware(
          (middleware) => middleware
            ..prepend(
              CorsMiddleware(
                const CorsConfig(allowedOrigins: ['https://a.example']),
              ),
            )
            ..prepend(const SecurityHeadersMiddleware()),
        )
        .withExceptions(
          (exceptions) =>
              exceptions.report<Object>((error, _, _) => reported.add(error)),
        )
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/', (Request request) => handler(request)).middleware([
              _Adds('x-route', 'yes'),
            ]);
            router.get('/late', (_) => {'ok': true}).middleware([
              _Adds('x-late', 'a\x01b'),
            ]);
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(handlers: []),
    );
    await engine.start();
    addTearDown(engine.stop);
  });

  Future<String> head(String path) async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    socket.write(
      'GET $path HTTP/1.1\r\nhost: x\r\naccept: application/json\r\n'
      'origin: https://a.example\r\nconnection: close\r\n\r\n',
    );
    final all = BytesBuilder(copy: false);
    await socket.forEach(all.add).timeout(const Duration(seconds: 30));
    return latin1.decode(all.takeBytes()).split('\r\n\r\n').first.toLowerCase();
  }

  final outer = allOf(
    startsWith('http/1.1 500 '),
    contains('access-control-allow-origin: https://a.example'),
    contains('x-content-type-options: nosniff'),
  );

  for (final (what, answer) in <(String, FutureOr<Object?> Function(Request))>[
    ('a response', (_) => Response.text('a').withHeader('x-name', 'a\x01b')),
    (
      'one that is waited for',
      (_) async => Response.text('a').withHeader('x-name', 'a\x01b'),
    ),
    (
      'an error with headers',
      (_) => throw const HttpException(418, 'tea', headers: {'x-name': '\x02'}),
    ),
  ]) {
    test('$what: the error page has the headers of the middleware', () async {
      handler = answer;
      expect(await head('/'), outer);
      expect(reported.whereType<ArgumentError>(), hasLength(1));
    });
  }

  test('the middleware of the route has its say too', () async {
    handler = (_) => Response.text('a').withHeader('x-name', 'a\x01b');
    expect(await head('/'), contains('x-route: yes'));
    // The same without a socket.
    final response = await app.handle(Request.fake());
    expect(response.status, 500);
    expect(response.headers.first('x-route'), 'yes');
  });

  test('a value that the middleware of a route gives', () async {
    expect(await head('/late'), outer);
    expect(reported.whereType<ArgumentError>(), hasLength(1));
  });

  test('the body that is not sent is let go of', () async {
    final let = Completer<void>();
    final body = StreamController<List<int>>(onCancel: let.complete);
    handler = (_) => Response.stream(
      body.stream,
      contentType: 'text/plain',
    ).withHeader('x-name', 'a\x01b');
    expect(await head('/'), outer);
    unawaited(body.close());
  });
}

final class _Adds implements Middleware {
  _Adds(this.name, this.value);

  final String name;
  final String value;

  @override
  Future<Response> handle(Request request, Next next) async =>
      (await next(request)).withHeader(name, value);
}
