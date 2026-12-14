// The transport interface is experimental (#762); these tests are its
// first user.
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `DARAVEL_ENGINE` and the [ServerTransport] seam (#762): which engine
/// serves, the fallback to `dart:io`, and what the engine hands a
/// transport for each request, by a fake transport the test feeds.
void main() {
  late MemoryHandler memory;
  late bool reached;
  late Completer<void> release;

  Future<(ServerEngine, _FakeTransport)> serve({
    String? engine = 'fake',
    _FakeTransport? transport,
    ServeOptions? options,
  }) async {
    reached = false;
    release = Completer<void>()..complete();
    final fake = transport ?? _FakeTransport('fake');
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withHttpEngine(fake.name, (_) => fake)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/ok', (request) {
              reached = true;
              return {'ok': true};
            });
            router.get('/slow', (request) async {
              reached = true;
              await release.future;
              return {'slow': true};
            });
            router.get(
              '/stream',
              (request) => Response.stream(
                Stream.value(utf8.encode('streamed')),
                contentType: 'text/plain',
              ),
            );
            router.get('/none', (request) => Response(status: 204));
            router.post('/echo', (request) async {
              reached = true;
              return Response.text(utf8.decode(await request.bytes()));
            });
            router.ws('/socket', (socket, request) async {
              reached = true;
              await socket.close();
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    memory = MemoryHandler();
    final logger = Logger(handlers: [memory]);
    final server = ServerEngine(
      app,
      options ??
          ServeOptions(
            host: '127.0.0.1',
            port: 0,
            handleSignals: false,
            engine: engine,
            drainGrace: const Duration(milliseconds: 50),
          ),
      kernel: app.kernel,
      logger: logger,
    );
    await server.start();
    addTearDown(server.stop);
    return (server, fake);
  }

  Iterable<String> warnings() => memory.records
      .where((record) => record.level == LogLevel.warning)
      .map((record) => record.message);

  group('the engine DARAVEL_ENGINE selects', () {
    test('ServeOptions.fromEnv reads DARAVEL_ENGINE', () {
      expect(
        ServeOptions.fromEnv(Env.fromMap({'DARAVEL_ENGINE': 'relic'})).engine,
        'relic',
      );
      expect(ServeOptions.fromEnv(Env.fromMap({})).engine, isNull);
    });

    test('io is dart:io, whatever is registered', () async {
      final (engine, fake) = await serve(engine: ServeOptions.ioEngine);
      expect(engine.engineName, ServeOptions.ioEngine);
      expect(fake.bound, isFalse);
    });

    test('a registered transport serves under its name', () async {
      final (engine, fake) = await serve();
      expect(engine.engineName, 'fake');
      expect(fake.bound, isTrue);
      expect(engine.port, fake.listener.port);
      expect(
        memory.records.map((record) => record.message),
        contains(contains('(fake engine, experimental)')),
      );
    });

    test('a name nothing was registered under: dart:io, warned once', () async {
      final (engine, _) = await serve(engine: 'unregistered-a');
      expect(engine.engineName, ServeOptions.ioEngine);
      expect(engine.port, isNonZero);
      expect(warnings(), [
        contains(
          'DARAVEL_ENGINE=unregistered-a: the application registers no '
          'HTTP engine of that name',
        ),
      ]);
      final (again, _) = await serve(engine: 'unregistered-a');
      expect(again.engineName, ServeOptions.ioEngine);
      expect(warnings(), isEmpty, reason: 'once per isolate');
    });

    test('a transport that cannot serve here: dart:io, warned', () async {
      final (engine, _) = await serve(
        engine: 'fake-unavailable',
        transport: _FakeTransport(
          'fake-unavailable',
          unavailable: 'no library for this test.',
        ),
      );
      expect(engine.engineName, ServeOptions.ioEngine);
      expect(warnings(), [
        'DARAVEL_ENGINE=fake-unavailable: no library for this test. '
            'Serving with dart:io.',
      ]);
    });

    test('a transport that fails to bind fails the start', () {
      expect(
        serve(
          engine: 'fake-busy',
          transport: _FakeTransport(
            'fake-busy',
            bindError: const SocketException('port in use'),
          ),
        ),
        throwsA(isA<SocketException>()),
      );
    });

    test('the name io is reserved, and an engine has a name', () {
      for (final name in [ServeOptions.ioEngine, '', ' relic']) {
        expect(
          () =>
              Application.configure(basePath: Directory.systemTemp.path)
                  .withHttpEngine(name, (_) => _FakeTransport(name)),
          throwsArgumentError,
          reason: name,
        );
      }
    });

    test("an engine is the application's: another one in the isolate "
        'does not see it', () async {
      final (engine, fake) = await serve(engine: 'fake-own');
      expect(engine.engineName, ServeOptions.ioEngine);
      expect(fake.bound, isFalse);
      // The one registered as fake-own by an application before it.
      final (first, own) = await serve(
        engine: 'fake-own',
        transport: _FakeTransport('fake-own'),
      );
      expect(first.engineName, 'fake-own');
      expect(own.bound, isTrue);
      final (later, _) = await serve(engine: 'fake-own-b');
      expect(later.engineName, ServeOptions.ioEngine);
    });

    test('an engine registered for tests serves an application that '
        'registers none of that name', () async {
      final fake = _FakeTransport('fake-tests');
      ServerTransport.registerForTests('fake-tests', (_) => fake);
      addTearDown(() => ServerTransport.unregisterForTests('fake-tests'));
      final (engine, own) = await serve(engine: 'fake-tests');
      expect(engine.engineName, 'fake-tests');
      expect(own.bound, isFalse);
      expect(fake.bound, isTrue);
    });

    test("the factory reads the application's environment", () async {
      Env? seen;
      final fake = _FakeTransport('fake-env');
      ServerTransport.registerForTests('fake-env', (env) {
        seen = env;
        return fake;
      });
      addTearDown(() => ServerTransport.unregisterForTests('fake-env'));
      await serve(engine: 'fake-env');
      expect(seen?.string('APP_ENV'), 'testing');
    });

    test('a transport with load shedding configured is warned about', () async {
      await serve(
        transport: _FakeTransport('fake-shedding'),
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'fake-shedding',
          maxInFlight: 10,
        ),
      );
      expect(warnings(), [
        contains('The fake-shedding engine does not shed load yet'),
      ]);
    });
  });

  group('a request through the transport', () {
    test('is routed, and answered with the body and its length', () async {
      final (_, fake) = await serve();
      final exchange = _FakeExchange('GET', '/ok');
      final response = await fake.send(exchange);
      expect(reached, isTrue);
      expect(response.status, 200);
      expect(utf8.decode(response.bytes!), '{"ok":true}');
      expect(response.contentLength, response.bytes!.length);
      expect(response.headers.first('content-type'), 'application/json');
      expect(response.headers.has('content-length'), isFalse);
      expect(response.close, isFalse);
      await pumpEventQueue();
      expect(
        memory.records.map((record) => record.message),
        contains(startsWith('GET /ok 200 ')),
      );
    });

    test('Host makes its URI, as on dart:io', () {
      final exchange = _FakeExchange(
        'GET',
        '/ok?a=1',
        headers: {'host': 'example.test:8080'},
      );
      final request = Request.fromTransport(exchange, id: 'x');
      expect(request.uri.toString(), 'http://example.test:8080/ok?a=1');
    });

    test('without Host, the listener makes its URI', () {
      final exchange = _FakeExchange('GET', '/ok')..headers.remove('host');
      final request = Request.fromTransport(
        exchange,
        id: 'x',
        listenerAuthority: '127.0.0.1:4242',
      );
      expect(request.uri.toString(), 'http://127.0.0.1:4242/ok');
    });

    test('an absolute target names the authority', () {
      final exchange = _FakeExchange(
        'GET',
        'http://absolute.test/ok',
        headers: {'host': 'ignored.test'},
      );
      final request = Request.fromTransport(exchange, id: 'x');
      expect(request.uri.host, 'absolute.test');
      expect(request.uri.path, '/ok');
    });

    test('a body the transport read is the request body', () async {
      final (_, fake) = await serve();
      final response = await fake.send(
        _FakeExchange(
          'POST',
          '/echo',
          headers: {'content-length': '5'},
          body: utf8.encode('hello'),
        ),
      );
      expect(utf8.decode(response.bytes!), 'hello');
    });

    test('a body that streams is read as it arrives', () async {
      final (_, fake) = await serve();
      final response = await fake.send(
        _FakeExchange(
          'POST',
          '/echo',
          headers: {'transfer-encoding': 'chunked'},
          bodyStream: Stream.fromIterable([
            utf8.encode('hel'),
            utf8.encode('lo'),
          ]),
        ),
      );
      expect(utf8.decode(response.bytes!), 'hello');
    });

    test('HEAD keeps the length, as dart:io declares it', () async {
      final (_, fake) = await serve();
      final response = await fake.send(_FakeExchange('HEAD', '/ok'));
      expect(response.contentLength, '{"ok":true}'.length);
      expect(response.bytes, isEmpty);
      // A streamed body of unknown length: dart:io declares 0.
      final streamed = await fake.send(_FakeExchange('HEAD', '/stream'));
      expect(streamed.contentLength, 0);
      expect(streamed.bytes, isEmpty);
    });

    test('a status without a body declares no length', () async {
      final (_, fake) = await serve();
      final response = await fake.send(_FakeExchange('GET', '/none'));
      expect(response.status, 204);
      expect(response.hasBody, isFalse);
      expect(response.contentLength, isNull);
    });

    test('headers over the limit: 431, closed, logged, not routed', () async {
      final (_, fake) = await serve(
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'fake',
          maxHeaderBytes: 100,
        ),
      );
      final response = await fake.send(
        _FakeExchange('GET', '/ok', headers: {'x-pad': 'p' * 100}),
      );
      expect(response.status, 431);
      expect(response.close, isTrue);
      expect(
        utf8.decode(response.bytes!),
        '{"message":"Request Header Fields Too Large"}',
      );
      expect(response.headers.first('cache-control'), 'no-store');
      expect(reached, isFalse);
      expect(warnings(), [
        startsWith(
          'Request headers too large: request line and headers '
          'hold',
        ),
      ]);
    });

    test('the request line counts in the header limit', () async {
      final (_, fake) = await serve(
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'fake',
          maxHeaderBytes: 50,
        ),
      );
      // GET + /ok?q=... + host + x: the target alone takes it over.
      final response = await fake.send(
        _FakeExchange('GET', '/ok?q=${'q' * 50}'),
      );
      expect(response.status, 431);
    });

    test('a target or headers the transport cannot read: 400', () async {
      final (_, fake) = await serve();
      final response = await fake.send(
        _FakeExchange('GET', '/ok', unreadable: const FormatException('bad')),
      );
      expect(response.status, 400);
      expect(response.close, isTrue);
      expect(
        utf8.decode(response.bytes!),
        '{"message":"Malformed request URI or Host."}',
      );
      expect(reached, isFalse);
    });

    test('a response holds bytes or a stream, not both', () {
      expect(
        () => ServerTransportResponse(
          status: 200,
          headers: Headers(),
          bytes: const [1],
          stream: const Stream<List<int>>.empty(),
        ),
        throwsA(isA<AssertionError>()),
      );
    });

    test('a request the transport refuses with an HttpException: its '
        'status, logged, and closed', () async {
      final (_, fake) = await serve();
      final response = await fake.send(
        _FakeExchange(
          'POST',
          '/echo',
          unreadable: const HttpException(411, 'Length Required'),
        ),
      );
      expect(response.status, 411);
      expect(response.close, isTrue);
      expect(utf8.decode(response.bytes!), '{"message":"Length Required"}');
      expect(warnings(), [startsWith('Malformed request refused with 411')]);
      expect(reached, isFalse);
    });

    group('body framing a front proxy could read otherwise: 400, closed, '
        'never routed', () {
      for (final (label, headers) in [
        (
          'a transfer coding that does not end in chunked',
          {'transfer-encoding': 'chunked, gzip'},
        ),
        ('a transfer coding of identity', {'transfer-encoding': 'identity'}),
        ('an empty transfer coding', {'transfer-encoding': ' , '}),
        ('chunked named twice', {'transfer-encoding': 'chunked, chunked'}),
        (
          'a transfer coding next to a length',
          {'transfer-encoding': 'chunked', 'content-length': '3'},
        ),
        ('a length with a sign', {'content-length': '+3'}),
        ('a negative length', {'content-length': '-1'}),
        ('a length of 2^53', {'content-length': '9007199254740992'}),
        ('a length of 2^63', {'content-length': '9223372036854775808'}),
        ('a length that is no number', {'content-length': '3 3'}),
        ('two different lengths in one field', {'content-length': '3, 4'}),
        ('an empty length', {'content-length': ''}),
      ]) {
        test(label, () async {
          final (_, fake) = await serve();
          final response = await fake.send(
            _FakeExchange('POST', '/echo', headers: headers, body: const []),
          );
          expect(response.status, 400);
          expect(response.close, isTrue);
          expect(
            utf8.decode(response.bytes!),
            '{"message":"Malformed request framing."}',
          );
          expect(reached, isFalse);
        });
      }

      test('what every parser reads alike goes through', () async {
        final (_, fake) = await serve();
        for (final headers in [
          {'transfer-encoding': 'chunked'},
          {'transfer-encoding': 'gzip, CHUNKED'},
          {'content-length': '3'},
          {'content-length': '3, 3'},
          {'content-length': '9007199254740991'},
        ]) {
          reached = false;
          final response = await fake.send(
            _FakeExchange(
              'POST',
              '/echo',
              headers: headers,
              body: utf8.encode('abc'),
            ),
          );
          expect(response.status, isNot(400), reason: '$headers');
        }
      });
    });

    test('a malformed Host: 400, as on dart:io', () async {
      final (_, fake) = await serve();
      final response = await fake.send(
        _FakeExchange('GET', '/ok', headers: {'host': 'bad host'}),
      );
      expect(response.status, 400);
      expect(response.close, isTrue);
      expect(warnings(), [startsWith('Malformed request refused with 400')]);
    });

    test('a WebSocket handshake: 501 and closed, never left waiting', () async {
      final (_, fake) = await serve();
      final response = await fake.send(
        _FakeExchange(
          'GET',
          '/socket',
          headers: {
            'connection': 'Upgrade',
            'upgrade': 'websocket',
            'sec-websocket-key': 'dGhlIHNhbXBsZSBub25jZQ==',
            'sec-websocket-version': '13',
          },
        ),
      );
      expect(response.status, 501);
      expect(response.close, isTrue);
      expect(utf8.decode(response.bytes!), '{"message":"Not Implemented"}');
      expect(warnings(), [
        contains('The fake engine does not serve WebSockets yet'),
      ]);
    });

    test('a WebSocket route without a handshake: 426, as on dart:io', () async {
      final (_, fake) = await serve();
      final response = await fake.send(_FakeExchange('GET', '/socket'));
      expect(response.status, 426);
      expect(response.headers.first('upgrade'), 'websocket');
      expect(response.close, isFalse);
    });

    test(
      'a response that is not written whole is counted and dropped',
      () async {
        final (engine, fake) = await serve();
        final exchange = _FakeExchange('GET', '/ok')..failWrite = true;
        await fake.send(exchange);
        await pumpEventQueue();
        expect(engine.writeFailures, 1);
        expect(exchange.aborted, isTrue);
        expect(warnings(), [
          startsWith('Failed to write response for request'),
        ]);
      },
    );

    test('a body refused while it was read closes the connection', () async {
      final (_, fake) = await serve(
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'fake',
          maxBodyBytes: 4,
        ),
      );
      final response = await fake.send(
        _FakeExchange(
          'POST',
          '/echo',
          headers: {'transfer-encoding': 'chunked'},
          bodyStream: Stream.fromIterable([
            utf8.encode('hel'),
            utf8.encode('lo, world'),
          ]),
        ),
      );
      expect(response.status, 413);
      expect(response.close, isTrue);
    });
  });

  group('the drain', () {
    test('answers what is in flight with Connection: close, after the '
        'grace stops accepting, then drops the rest', () async {
      final (engine, fake) = await serve();
      release = Completer<void>();
      final inFlight = fake.send(_FakeExchange('GET', '/slow'));
      await pumpEventQueue();
      expect(engine.inFlight, 1);
      final stopped = engine.stop();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(
        fake.listener.closed,
        isFalse,
        reason: 'still accepting within the grace',
      );
      // A request that arrives within the grace is answered, and closed.
      final late = await fake.send(_FakeExchange('GET', '/ok'));
      expect(late.status, 200);
      expect(late.close, isTrue);
      release.complete();
      final answer = await inFlight;
      expect(answer.close, isTrue);
      await stopped;
      expect(fake.listener.closed, isTrue);
      expect(fake.listener.forced, isTrue);
    });

    test('a forced stop drops the connections at once', () async {
      final (engine, fake) = await serve();
      await engine.stop(force: true);
      expect(fake.listener.closed, isFalse);
      expect(fake.listener.forced, isTrue);
    });

    test('the shutdown timeout bounds the wait for requests', () async {
      final transport = _FakeTransport('fake-hang')..closeHangs = true;
      final (engine, fake) = await serve(
        transport: transport,
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'fake-hang',
          drainGrace: Duration.zero,
          shutdownTimeout: Duration(milliseconds: 100),
        ),
      );
      await engine.stop();
      expect(fake.listener.forced, isTrue);
      expect(
        warnings(),
        contains(
          'Shutdown timeout reached; closing '
          'remaining connections.',
        ),
      );
    });
  });
}

final class _FakeTransport implements ServerTransport {
  _FakeTransport(this.name, {this.unavailable, this.bindError});

  final String name;
  final String? unavailable;
  final Object? bindError;
  bool closeHangs = false;
  bool bound = false;
  late final _FakeListener listener;
  late void Function(ServerTransportExchange exchange) _onExchange;

  @override
  Future<ServerTransportListener> bind(
    ServeOptions options,
    void Function(ServerTransportExchange exchange) onExchange,
  ) async {
    if (unavailable case final reason?) {
      throw ServerTransportUnavailable(reason);
    }
    if (bindError case final error?) {
      throw error;
    }
    bound = true;
    _onExchange = onExchange;
    return listener = _FakeListener(closeHangs: closeHangs);
  }

  /// Hands [exchange] to the engine and waits for its response.
  Future<ServerTransportResponse> send(_FakeExchange exchange) {
    _onExchange(exchange);
    return exchange.response.future;
  }
}

final class _FakeListener implements ServerTransportListener {
  _FakeListener({required this.closeHangs});

  final bool closeHangs;
  bool closed = false;
  bool forced = false;

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  int get port => 4242;

  @override
  Future<void> close() {
    closed = true;
    return closeHangs ? Completer<void>().future : Future<void>.value();
  }

  @override
  Future<void> forceClose() async => forced = true;
}

final class _FakeExchange implements ServerTransportExchange {
  _FakeExchange(
    this.method,
    String target, {
    Map<String, String> headers = const {'host': 'localhost'},
    this.body,
    this.bodyStream,
    this.unreadable,
  }) : _target = Uri.parse(target),
       _headers = Headers({'host': 'localhost', ...headers});

  @override
  final String method;
  final Uri _target;
  final Headers _headers;
  final Object? unreadable;
  bool failWrite = false;
  bool aborted = false;
  final Completer<ServerTransportResponse> response = Completer();

  @override
  Uri get target {
    if (unreadable case final error?) {
      throw error;
    }
    return _target;
  }

  @override
  Headers get headers => _headers;

  @override
  String get remoteAddress => '127.0.0.1';

  @override
  String get protocolVersion => '1.1';

  @override
  final List<int>? body;

  @override
  final Stream<List<int>>? bodyStream;

  @override
  Future<void> respond(ServerTransportResponse answer) async {
    response.complete(answer);
    if (failWrite) {
      throw const SocketException('peer gone');
    }
  }

  @override
  void abort() => aborted = true;
}
