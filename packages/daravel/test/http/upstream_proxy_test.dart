import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/engine.dart';

/// What the "Laravel" upstream received.
final class _Seen {
  _Seen(this.method, this.uri, this.headers, this.body);
  final String method;
  final Uri uri;
  final HttpHeaders headers;
  final List<int> body;
}

/// Does something with each request before the proxy has it.
final class _Before implements Middleware {
  const _Before(this.run);

  final Future<void> Function(Request request) run;

  @override
  Future<Response> handle(Request request, Next next) async {
    await run(request);
    return next(request);
  }
}

/// A stand-in for the legacy application: echoes what it got and answers a
/// few special paths.
Future<(HttpServer, List<_Seen>)> legacyServer() async {
  final seen = <_Seen>[];
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
    ..autoCompress = false;
  server.listen((request) async {
    final body = await request.fold<List<int>>(
      <int>[],
      (all, chunk) => all..addAll(chunk),
    );
    seen.add(_Seen(request.method, request.uri, request.headers, body));
    final response = request.response;
    switch (request.uri.path) {
      case '/legacy/redirect':
        response
          ..statusCode = 302
          ..headers.set('location', '/login');
      case '/legacy/gzip':
        response.headers
          ..set('content-encoding', 'gzip')
          ..contentType = ContentType.text;
        response.add(gzip.encode(utf8.encode('compressed by Laravel')));
      case '/legacy/teapot':
        response.statusCode = 418;
      default:
        response
          ..headers.contentType = ContentType.json
          ..headers.add('set-cookie', 'XSRF-TOKEN=a; Path=/')
          ..headers.add('set-cookie', 'laravel_session=b; Path=/; HttpOnly')
          ..headers.set('x-powered-by', 'PHP/8.3')
          ..write(
            jsonEncode({
              'from': 'laravel',
              'method': request.method,
              'bytes': body.length,
            }),
          );
    }
    await response.close();
  });
  return (server, seen);
}

void main() {
  late HttpServer legacy;
  late List<_Seen> seen;
  late Application app;
  late ServerEngine engine;
  late HttpClient client;
  late Uri base;

  /// What a global middleware does with a request before the proxy.
  Future<void> Function(Request request)? before;
  final logged = <String>[];

  Future<void> start(String upstream, {bool preserveHost = false}) async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withMiddleware(
          (m) => m.use([_Before((request) async => before?.call(request))]),
        )
        .withExceptions(
          (exceptions) => exceptions.report<StateError>(
            (error, _, _) => logged.add(error.message),
          ),
        )
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'LOG_LEVEL': 'emergency',
        })
        .withRouting(
          api: (router) => router
            ..get('/orders', (_) => {'from': 'daravel'})
            ..put(
              '/orders/{id}',
              (Request request) async => {
                'from': 'daravel',
                'method': request.method,
                'name': (await request.all())['name'],
              },
            ),
        )
        .withUpstream(url: upstream, preserveHost: preserveHost)
        .create();
    await app.boot();
    engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.emergency),
    );
    await engine.start();
    base = Uri.parse('http://127.0.0.1:${engine.port}');
  }

  setUp(() async {
    before = null;
    logged.clear();
    (legacy, seen) = await legacyServer();
    client = HttpClient()..autoUncompress = false;
    await start('http://127.0.0.1:${legacy.port}');
  });

  tearDown(() async {
    client.close(force: true);
    await engine.stop();
    await legacy.close(force: true);
    Container.setRoot(null);
  });

  Future<(HttpClientResponse, List<int>)> send(
    String method,
    String path, {
    Map<String, String> headers = const {},
    List<int>? body,
  }) async {
    final request = await client.openUrl(method, base.resolve(path))
      ..followRedirects = false;
    headers.forEach(request.headers.set);
    if (body != null) {
      request.contentLength = body.length;
      request.add(body);
    }
    final response = await request.close();
    final bytes = await response.fold<List<int>>(
      <int>[],
      (all, chunk) => all..addAll(chunk),
    );
    return (response, bytes);
  }

  test(
    'a migrated route answers from Daravel; Laravel never sees it',
    () async {
      final (response, body) = await send('GET', '/api/orders');
      expect(response.statusCode, 200);
      expect(jsonDecode(utf8.decode(body)), {'from': 'daravel'});
      expect(seen, isEmpty);
    },
  );

  test(
    'the rest goes to Laravel with its query, headers and cookies',
    () async {
      final (response, body) = await send(
        'GET',
        '/legacy/reports?year=2026&q=a%20b',
        headers: {
          'authorization': 'Bearer 1|token',
          'cookie': 'laravel_session=old',
          'x-forwarded-for': '203.0.113.9',
        },
      );
      expect(response.statusCode, 200);
      expect(jsonDecode(utf8.decode(body)), containsPair('from', 'laravel'));
      expect(response.headers['set-cookie'], [
        'XSRF-TOKEN=a; Path=/',
        'laravel_session=b; Path=/; HttpOnly',
      ]);
      expect(
        response.headers.value('x-powered-by'),
        isNull,
        reason: 'stripped',
      );

      final got = seen.single;
      expect(got.uri.path, '/legacy/reports');
      expect(got.uri.queryParameters, {'year': '2026', 'q': 'a b'});
      expect(got.headers.value('authorization'), 'Bearer 1|token');
      expect(got.headers.value('cookie'), 'laravel_session=old');
      expect(got.headers.value('x-forwarded-for'), '203.0.113.9, 127.0.0.1');
      expect(got.headers.value('x-forwarded-proto'), 'http');
      expect(got.headers.value('x-forwarded-port'), '${engine.port}');
      expect(got.headers.host, '127.0.0.1');
      expect(got.headers.port, legacy.port, reason: 'the upstream host');
    },
  );

  test('a method Daravel lacks on a migrated path goes to Laravel, body '
      'intact', () async {
    // Daravel has GET /api/orders; POST is still Laravel's (not a 405).
    final payload = List<int>.generate(3 * 1024 * 1024, (i) => i % 251);
    final (response, body) = await send(
      'POST',
      '/api/orders',
      headers: {'content-type': 'application/octet-stream'},
      body: payload,
    );
    expect(response.statusCode, 200);
    expect(jsonDecode(utf8.decode(body)), {
      'from': 'laravel',
      'method': 'POST',
      'bytes': payload.length,
    });
    expect(seen.single.body, payload);
  });

  group('after a middleware has read', () {
    final form = utf8.encode(
      '--b\r\ncontent-disposition: form-data; name="a"\r\n\r\n1\r\n--b--\r\n',
    );
    const type = {'content-type': 'multipart/form-data; boundary=b'};

    test('a JSON body, it goes on as it came', () async {
      before = (request) => request.all();
      final json = utf8.encode('{ "a" : 1.0 }');
      final (response, _) = await send(
        'POST',
        '/legacy',
        headers: {'content-type': 'application/json'},
        body: json,
      );
      expect(response.statusCode, 200);
      expect(seen.single.body, json);
    });

    test('a form whose bytes it has asked for first, it does too', () async {
      before = (request) async {
        await request.bytes();
        expect((await request.all())['a'], '1');
      };
      final (response, _) = await send(
        'POST',
        '/legacy',
        headers: type,
        body: form,
      );
      expect(response.statusCode, 200);
      expect(seen.single.body, form);
    });

    /// Sends [form], the most of it once the request has come to [read]: what
    /// comes with the head is there as a whole on the native engine, and can be
    /// read as often as one likes.
    Future<HttpClientResponse> sendLate(
      Future<void> Function(Request request) read, {
      bool chunked = true,
    }) async {
      final come = Completer<void>();
      before = (request) {
        come.complete();
        return read(request);
      };
      final request = await client.postUrl(base.resolve('/legacy'));
      type.forEach(request.headers.set);
      if (!chunked) {
        request.contentLength = form.length;
      }
      request.add(form.sublist(0, 9));
      await request.flush();
      await come.future;
      request.add(form.sublist(9));
      final response = await request.close();
      await response.drain<void>();
      return response;
    }

    test('a form, the log says why also while Laravel is down', () async {
      await legacy.close(force: true);
      final response = await sendLate((request) => request.all());
      expect(response.statusCode, 500);
      expect(logged.single, contains('request.bytes()'));
    });

    test('a stream while another sends it on, it is not sent empty', () async {
      final proxy = UpstreamProxy(Uri.parse('http://127.0.0.1:${legacy.port}'));
      addTearDown(proxy.close);
      final ends = <Object>[];
      late Future<void> beside;
      final response = await sendLate((request) async {
        beside = proxy
            .forward(request)
            .then((answer) => ends.add(answer.status), onError: ends.add);
      });
      await beside;
      expect(seen.single.body, form);
      // Whichever of the two came first.
      expect([
        response.statusCode,
        ends.single,
      ], anyOf(equals([200, isA<StateError>()]), equals([500, 200])));
    });

    for (final (what, read) in <(String, Future<void> Function(Request))>[
      ('a form', (request) => request.all()),
      ('a stream', (request) => request.bodyStream().drain<void>()),
    ]) {
      for (final chunked in [false, true]) {
        test(
          '$what${chunked ? ' without a length' : ''}, Laravel gets nothing '
          'and the log says why',
          () async {
            final response = await sendLate(read, chunked: chunked);
            expect(response.statusCode, 500);
            expect(seen, isEmpty);
            expect(logged.single, contains('request.bytes()'));
          },
          skip: chunked
              ? null
              : dartIoOnly('relic_native hands such a body over as a whole'),
        );
      }
    }
  });

  // Dart's own client sends an empty body with a length of 0.
  for (final (what, read) in <(String, Future<void> Function(Request))>[
    ('a stream', (request) => request.bodyStream().drain<void>()),
    ('a form', (request) => request.all()),
  ]) {
    test('a chunked body without a byte that a middleware read as $what goes '
        'on: nothing is lost', () async {
      before = (request) async {
        try {
          await read(request);
        } on BadRequestHttpException {
          // No form at all: Laravel is to say what it makes of it.
        }
      };
      final socket = await Socket.connect('127.0.0.1', base.port);
      socket.write(
        'POST /legacy HTTP/1.1\r\nhost: a\r\nconnection: close\r\n'
        'content-type: multipart/form-data; boundary=b\r\n'
        'transfer-encoding: chunked\r\n\r\n0\r\n\r\n',
      );
      final answer = await utf8.decoder.bind(socket).join();
      socket.destroy();
      expect(answer, startsWith('HTTP/1.1 200'));
      expect(seen.single.body, isEmpty);
      expect(logged, isEmpty);
    });
  }

  test('a _method override reaches Laravel as the POST the client sent, '
      'body intact', () async {
    // PHP parses a multipart body only for a POST: forwarding the PUT that
    // Daravel's override reads would leave Laravel's input and files empty.
    const boundary = 'daravel-boundary';
    final multipart = utf8.encode(
      '--$boundary\r\n'
      'Content-Disposition: form-data; name="_method"\r\n\r\n'
      'PUT\r\n'
      '--$boundary\r\n'
      'Content-Disposition: form-data; name="avatar"; filename="a.bin"\r\n'
      'Content-Type: application/octet-stream\r\n\r\n'
      '${'x' * 4096}\r\n'
      '--$boundary--\r\n',
    );
    final (response, body) = await send(
      'POST',
      '/legacy/profile',
      headers: {'content-type': 'multipart/form-data; boundary=$boundary'},
      body: multipart,
    );
    expect(response.statusCode, 200);
    expect(jsonDecode(utf8.decode(body)), containsPair('method', 'POST'));
    expect(seen.single.method, 'POST');
    expect(seen.single.body, multipart);

    final form = utf8.encode('_method=DELETE&id=7');
    await send(
      'POST',
      '/legacy/items',
      headers: {'content-type': 'application/x-www-form-urlencoded'},
      body: form,
    );
    expect(seen.last.method, 'POST');
    expect(seen.last.body, form);

    await send(
      'POST',
      '/legacy/items',
      headers: {'x-http-method-override': 'PATCH'},
    );
    expect(seen.last.method, 'POST');
    expect(seen.last.headers.value('x-http-method-override'), 'PATCH');

    // A plain upload, no override: the bytes still arrive.
    final upload = utf8.encode(
      '--$boundary\r\n'
      'Content-Disposition: form-data; name="file"; filename="b.bin"\r\n'
      'Content-Type: application/octet-stream\r\n\r\n'
      '${'y' * 8192}\r\n'
      '--$boundary--\r\n',
    );
    await send(
      'POST',
      '/legacy/uploads',
      headers: {'content-type': 'multipart/form-data; boundary=$boundary'},
      body: upload,
    );
    expect(seen.last.method, 'POST');
    expect(seen.last.body, upload);

    final json = utf8.encode('{"name":"kept"}');
    await send(
      'PUT',
      '/legacy/items/7',
      headers: {'content-type': 'application/json'},
      body: json,
    );
    expect(seen.last.method, 'PUT');
    expect(seen.last.body, json);
  });

  test('beside the proxy, a migrated route still takes the override', () async {
    final (response, body) = await send(
      'POST',
      '/api/orders/7',
      headers: {'content-type': 'application/x-www-form-urlencoded'},
      body: utf8.encode('_method=PUT&name=local'),
    );
    expect(response.statusCode, 200);
    expect(jsonDecode(utf8.decode(body)), {
      'from': 'daravel',
      'method': 'PUT',
      'name': 'local',
    });
    expect(seen, isEmpty);
  });

  test('preserveHost sends the Host the client sent, port or none', () async {
    await engine.stop();
    Container.setRoot(null);
    await start('http://127.0.0.1:${legacy.port}', preserveHost: true);

    for (final host in ['example.test', 'example.test:8443']) {
      await send('GET', '/legacy/page', headers: {'host': host});
      expect(
        seen.last.headers.value('host'),
        host,
        reason: "not the upstream's port appended",
      );
      expect(seen.last.headers.value('x-forwarded-host'), host.split(':')[0]);
    }
  });

  test('redirects, statuses and compressed bodies pass through', () async {
    final (redirect, _) = await send('GET', '/legacy/redirect');
    expect(redirect.statusCode, 302);
    expect(redirect.headers.value('location'), '/login');

    final (teapot, _) = await send('DELETE', '/legacy/teapot');
    expect(teapot.statusCode, 418);
    expect(seen.last.method, 'DELETE');

    final (gzipped, bytes) = await send(
      'GET',
      '/legacy/gzip',
      headers: {'accept-encoding': 'gzip'},
    );
    expect(gzipped.headers.value('content-encoding'), 'gzip');
    expect(utf8.decode(gzip.decode(bytes)), 'compressed by Laravel');
  });

  test('the encodings and the user agent are those of the client, or '
      'none', () async {
    await send(
      'GET',
      '/legacy/x',
      headers: {'accept-encoding': 'identity', 'user-agent': 'Browser/1'},
    );
    expect(seen.single.headers['accept-encoding'], ['identity']);
    expect(seen.single.headers['user-agent'], ['Browser/1']);

    client.userAgent = null;
    final request = await client.getUrl(base.resolve('/legacy/y'));
    request.headers.removeAll('accept-encoding');
    await (await request.close()).drain<void>();
    expect(seen.last.uri.path, '/legacy/y');
    expect(seen.last.headers['accept-encoding'], isNull);
    expect(seen.last.headers['user-agent'], isNull);
  });

  test('Laravel down answers 502', () async {
    await legacy.close(force: true);
    final (response, body) = await send('GET', '/legacy/anything');
    expect(response.statusCode, 502);
    expect(jsonDecode(utf8.decode(body)), {'message': 'Bad Gateway'});
  });

  test("the upstream's path prefixes the request's", () {
    final proxy = UpstreamProxy(Uri.parse('http://legacy.internal/app/'));
    addTearDown(proxy.close);
    final request = Request.fake(path: '/users/7?tab=orders');
    expect(
      '${proxy.target(request)}',
      'http://legacy.internal/app/users/7?tab=orders',
    );
    expect(() => UpstreamProxy(Uri.parse('/relative')), throwsArgumentError);
  });

  test(
    'withUpstream() without a URL or UPSTREAM_URL refuses to boot',
    () async {
      final broken = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withUpstream()
          .create();
      await expectLater(broken.boot(), throwsA(isA<ConfigException>()));
    },
  );
}
