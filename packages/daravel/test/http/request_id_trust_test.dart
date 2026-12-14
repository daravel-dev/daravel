@Tags(['security'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// `REQUEST_ID_TRUST_HEADER` (#690): the request id a trusted proxy sends
/// replaces the server's, everywhere the id is read; from any other peer,
/// or when it is not a valid id, the server's own id stays. In process and
/// with `DARAVEL_TEST_TRANSPORT=socket` (the peer is 127.0.0.1 in both).
/// And W3C `traceparent`, which is read from any caller.
void main() {
  const proxyId = 'nginx-5f0c3b2a9d8e4f1a';
  const traceparent = '00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01';
  // The engine's id, or the test client's in process (`Request.fake`).
  final serverId = RegExp(r'^(?:[0-9a-f]{24}|fake-[0-9]+)$');

  late Application app;
  late MemoryHandler spy;

  Future<TestClient> boot({
    String? header = 'X-Request-Id',
    List<String>? proxies = const ['127.0.0.1', '::1'],
    bool trustAll = false,
    List<Middleware> before = const <Middleware>[],
  }) async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(<String, String>{
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'REQUEST_ID_TRUST_HEADER': ?header,
        })
        .withLogLevel(LogLevel.warning)
        .withRouting(
          web: (router) {
            router.get('/id', (q) {
              Log.warning('handled');
              final trace = q.traceContext;
              return <String, Object?>{
                'id': q.id,
                'current': Request.current?.id,
                'trace_id': trace?.traceId,
                'parent_id': trace?.parentId,
                'span_id': trace?.spanId,
                'tracestate': trace?.traceState,
              };
            });
          },
        )
        .withMiddleware(
          (middleware) => middleware.use(<Middleware>[
            const RequestIdMiddleware(),
            ...before,
            if (proxies != null)
              TrustProxiesMiddleware(proxies: proxies, trustAll: trustAll),
          ]),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    spy = await app.run(() async => Log.spy());
    return TestClient(app);
  }

  /// The id of the response header, the handler, `Request.current` and
  /// the log context of the handler's line, which must all be one.
  Future<String> idOf(TestResponse response) async {
    expect(response.status, 200);
    final body = response.json as Map<String, Object?>;
    final logged = spy.matching(LogLevel.warning, 'handled').last;
    final header = response.headers.first('x-request-id');
    expect(body['current'], body['id']);
    expect(header, body['id']);
    expect(logged.context['request_id'], body['id']);
    return header!;
  }

  group('REQUEST_ID_TRUST_HEADER', () {
    test('a trusted proxy\'s valid id is the request id: response header, '
        'handler, Request.current and the log context', () async {
      final client = await boot();
      final response = await client.get(
        '/id',
        headers: {'x-request-id': proxyId},
      );
      expect(await idOf(response), proxyId);
    });

    test('the header named, in any case', () async {
      final client = await boot(header: 'X-Amzn-Trace-Id-Short');
      final response = await client.get(
        '/id',
        headers: {'X-AMZN-TRACE-ID-SHORT': proxyId, 'x-request-id': 'other-id'},
      );
      expect(await idOf(response), proxyId);
    });

    test('trustAll trusts every peer, for the id too', () async {
      final client = await boot(proxies: const [], trustAll: true);
      final response = await client.get(
        '/id',
        headers: {'x-request-id': proxyId},
      );
      expect(await idOf(response), proxyId);
    });

    test('8 and 128 characters are accepted', () async {
      final client = await boot();
      for (final value in ['abcdefgh', 'A._-' * 32]) {
        final response = await client.get(
          '/id',
          headers: {'x-request-id': value},
        );
        expect(await idOf(response), value);
      }
    });

    test('an untrusted peer\'s header is ignored', () async {
      final client = await boot(proxies: const ['10.0.0.0/8']);
      final response = await client.get(
        '/id',
        headers: {'x-request-id': proxyId},
      );
      expect(await idOf(response), matches(serverId));
    });

    test('without TrustProxiesMiddleware the header is ignored', () async {
      final client = await boot(proxies: null);
      final response = await client.get(
        '/id',
        headers: {'x-request-id': proxyId},
      );
      expect(await idOf(response), matches(serverId));
    });

    test('off by default: a trusted proxy\'s header is ignored', () async {
      final client = await boot(header: null);
      final response = await client.get(
        '/id',
        headers: {'x-request-id': proxyId},
      );
      expect(await idOf(response), matches(serverId));
    });

    test('an empty REQUEST_ID_TRUST_HEADER is off', () async {
      final client = await boot(header: '');
      final response = await client.get(
        '/id',
        headers: {'x-request-id': proxyId},
      );
      expect(await idOf(response), matches(serverId));
    });

    test(
      'an invalid id from a trusted proxy is ignored, and not logged',
      () async {
        final client = await boot();
        for (final value in <String>[
          'short7c',
          'a' * 129,
          'abc def12',
          'abcd/efgh',
          'abcd;efgh',
          'abcdéfgh',
          'abcdefgh1,abcdefgh2',
          'abcdefgh1, abcdefgh2',
        ]) {
          final response = await client.get(
            '/id',
            headers: {'x-request-id': value},
          );
          expect(await idOf(response), matches(serverId), reason: value);
          for (final record in spy.records) {
            expect(
              '${record.message} ${record.context}',
              isNot(contains(value)),
            );
          }
        }
      },
    );

    test('a request_id the application put in the log context before '
        'TrustProxiesMiddleware ran is kept', () async {
      final client = await boot(
        before: [
          FunctionalMiddleware((request, next) {
            Log.withContext({'request_id': 'app-chosen'});
            return next(request);
          }),
        ],
      );
      final response = await client.get(
        '/id',
        headers: {'x-request-id': proxyId},
      );
      expect(response.status, 200);
      final body = response.json as Map<String, Object?>;
      expect(body['id'], proxyId);
      expect(response.headers.first('x-request-id'), proxyId);
      final logged = spy.matching(LogLevel.warning, 'handled').last;
      expect(logged.context['request_id'], 'app-chosen');
    });

    test(
      'applyForwardedId called directly keeps the log context in step',
      () async {
        final client = await boot(
          proxies: null,
          before: [
            FunctionalMiddleware((request, next) {
              expect(request.applyForwardedId(), isTrue);
              return next(request);
            }),
          ],
        );
        final response = await client.get(
          '/id',
          headers: {'x-request-id': proxyId},
        );
        expect(await idOf(response), proxyId);
      },
    );

    test('a header sent twice is ignored', () async {
      await boot();
      final request = Request.fake(path: '/id')
        ..headers.add('x-request-id', proxyId)
        ..headers.add('x-request-id', proxyId);
      final response = await app.handle(request);
      expect(response.status, 200);
      expect(response.headers.first('x-request-id'), matches(serverId));
    });

    test('a name that is not a header name is an error at boot', () async {
      expect(() => boot(header: 'X Request Id'), throwsA(isA<ArgumentError>()));
    });
  });

  group('through the server engine', () {
    Future<(ServerEngine, MemoryHandler)> serve() async {
      await boot();
      final log = MemoryHandler();
      final engine = ServerEngine(
        app,
        const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
        kernel: app.kernel,
        logger: Logger(handlers: [log]),
      );
      await engine.start();
      addTearDown(engine.stop);
      return (engine, log);
    }

    Future<String> send(ServerEngine engine, List<String> headers) async {
      final socket = await Socket.connect('127.0.0.1', engine.port!);
      socket.add(
        latin1.encode(
          'GET /id HTTP/1.1\r\n'
          '${[...headers, 'Host: localhost', 'Connection: close'].join('\r\n')}'
          '\r\n\r\n',
        ),
      );
      await socket.flush();
      final reply = await utf8.decoder
          .bind(socket)
          .join()
          .timeout(const Duration(seconds: 5));
      socket.destroy();
      return reply;
    }

    String? idHeader(String reply) => RegExp(
      r'^x-request-id: (.*)\r$',
      multiLine: true,
      caseSensitive: false,
    ).firstMatch(reply)?.group(1);

    test('the access log carries the accepted id', () async {
      final (engine, log) = await serve();
      final reply = await send(engine, ['X-Request-Id: $proxyId']);
      expect(reply, startsWith('HTTP/1.1 200'));
      expect(idHeader(reply), proxyId);
      final access = log.records.singleWhere(
        (r) => r.message.startsWith('GET /id 200'),
      );
      expect(access.context['request_id'], proxyId);
    });

    test('the header sent twice on the wire is ignored', () async {
      final (engine, log) = await serve();
      final reply = await send(engine, [
        'X-Request-Id: $proxyId',
        'X-Request-Id: $proxyId',
      ]);
      expect(reply, startsWith('HTTP/1.1 200'));
      expect(idHeader(reply), matches(serverId));
      final access = log.records.singleWhere(
        (r) => r.message.startsWith('GET /id 200'),
      );
      expect(access.context['request_id'], idHeader(reply));
    });
  });

  group('traceparent', () {
    test('the log context carries trace_id, span_id and parent_span_id, '
        'never the tracestate', () async {
      final client = await boot();
      final response = await client.get(
        '/id',
        headers: {
          'traceparent': traceparent,
          'tracestate': 'congo=t61rcWkgMzE',
        },
      );
      expect(response.status, 200);
      final body = response.json as Map<String, Object?>;
      expect(body['trace_id'], '4bf92f3577b34da6a3ce929d0e0e4736');
      expect(body['parent_id'], '00f067aa0ba902b7');
      expect(body['tracestate'], 'congo=t61rcWkgMzE');
      final context = spy.matching(LogLevel.warning, 'handled').last.context;
      expect(context['trace_id'], '4bf92f3577b34da6a3ce929d0e0e4736');
      expect(context['parent_span_id'], '00f067aa0ba902b7');
      expect(context['span_id'], body['span_id']);
      expect(context['span_id'], matches(RegExp(r'^[0-9a-f]{16}$')));
      expect('$context', isNot(contains('congo')));
      // The request id stays the server's.
      expect(context['request_id'], matches(serverId));
    });

    test('read from any caller, a trusted proxy or not', () async {
      final client = await boot(proxies: const ['10.0.0.0/8']);
      final response = await client.get(
        '/id',
        headers: {'traceparent': traceparent},
      );
      final body = response.json as Map<String, Object?>;
      expect(body['trace_id'], '4bf92f3577b34da6a3ce929d0e0e4736');
      final context = spy.matching(LogLevel.warning, 'handled').last.context;
      expect(context['trace_id'], '4bf92f3577b34da6a3ce929d0e0e4736');
    });

    test(
      'an invalid or missing traceparent adds nothing to the log context',
      () async {
        final client = await boot();
        for (final headers in <Map<String, String>>[
          {},
          {'traceparent': traceparent.toUpperCase()},
          {'traceparent': '$traceparent\u0001'},
          {'traceparent': '00-${'0' * 32}-00f067aa0ba902b7-01'},
          {'tracestate': 'congo=t61rcWkgMzE'},
        ]) {
          final response = await client.get('/id', headers: headers);
          final body = response.json as Map<String, Object?>;
          expect(body['trace_id'], isNull, reason: '$headers');
          final context = spy
              .matching(LogLevel.warning, 'handled')
              .last
              .context;
          expect(
            context.keys,
            isNot(anyOf(contains('trace_id'), contains('span_id'))),
            reason: '$headers',
          );
          expect(context.keys, isNot(contains('parent_span_id')));
        }
      },
    );
  });
}
