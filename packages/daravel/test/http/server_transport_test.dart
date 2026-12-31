// The transport interface is experimental (#762); these tests are its
// first user.
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/serve_clock.dart';
import 'package:test/test.dart';

/// An application asked for an engine nothing registers, for
/// `Application.serveWith`.
Application _unknownEngine() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'DARAVEL_ENGINE': 'relic',
          'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
        })
        .withLogLevel(LogLevel.critical)
        .create();

/// `DARAVEL_ENGINE` and the [ServerTransport] seam (#762): which engine
/// serves, the fallback to `dart:io`, and what the engine hands a
/// transport for each request, by a fake transport the test feeds.
void main() {
  late MemoryHandler memory;
  late bool reached;
  late Completer<void> release;
  late Stream<List<int>> streamed;

  /// The `n` of each request of `/turn`, as its handler began.
  final turns = <String>[];
  setUp(turns.clear);

  /// Whether the transport tells of a request before it reads it.
  var tellsFirst = false;
  tearDown(() => tellsFirst = false);

  Future<(ServerEngine, _FakeTransport)> serve({
    String? engine = 'fake',
    _FakeTransport? transport,
    ServeOptions? options,
  }) async {
    reached = false;
    release = Completer<void>()..complete();
    streamed = Stream.value(utf8.encode('streamed'));
    final fake =
        transport ??
        (tellsFirst ? _FakeArrivals('fake') : _FakeTransport('fake'));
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
            // As a query of SQLite, which is there when it is awaited.
            router.get('/turn', (request) async {
              if (request.query['n'] case final n?) {
                turns.add(n);
              }
              for (var n = 0; n < 5; n++) {
                await null;
              }
              return {'turn': true};
            });
            // Ten milliseconds of the worker's time, on a clock the test
            // holds, once all have come that come together. And more than a
            // tick of the lag timer by the real one: that has its turn between
            // two of these then, and sees that the loop is not late.
            router.get('/work', (request) async {
              await null;
              ServeClock.heldAt = ServeClock.heldAt! + 10000;
              sleep(const Duration(milliseconds: 6));
              return {'work': true};
            });
            router.get('/hold', (request) {
              sleep(const Duration(milliseconds: 400));
              return {'held': true};
            });
            router.get(
              '/stream',
              (request) => Response.stream(streamed, contentType: 'text/plain'),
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
    fake.engine = server;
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
        ServeOptions.fromEnv(Env.fromMap({'DARAVEL_ENGINE': 'native'})).engine,
        'native',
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

    test('the start says why the library behind it was chosen, after the '
        'line of the port', () async {
      await serve(transport: _FakeTransport('fake', note: 'It was there.'));
      final said = [for (final record in memory.records) record.message];
      final at = said.indexOf('It was there.');
      expect(at, isPositive);
      expect(said[at - 1], contains('(fake engine, experimental)'));
      expect(said.lastIndexOf('It was there.'), at);
    });

    test('a name nothing was registered under fails the start, and the '
        'error names the engines there are', () async {
      Matcher refused(String message) => throwsA(
        isA<ConfigException>().having(
          (error) => error.message,
          'message',
          message,
        ),
      );
      for (final name in ['relic', 'nativ', 'IO']) {
        await expectLater(
          serve(engine: name),
          refused(
            'DARAVEL_ENGINE "$name" is not an HTTP engine: use io (dart:io, '
            'the default), fake or native (package:daravel_native, '
            'registered with withNativeEngine()).',
          ),
        );
      }
      // In package:daravel_native's run of this file it is registered for
      // every application of the isolate.
      final registered = ServerTransport.forTests('native');
      ServerTransport.unregisterForTests('native');
      addTearDown(() {
        if (registered != null) {
          ServerTransport.registerForTests('native', registered);
        }
      });
      await expectLater(
        serve(engine: 'native'),
        refused(
          'DARAVEL_ENGINE=native, but this application does not register the '
          'native engine: run `dartisan install native` '
          '(package:daravel_native and .withNativeEngine() on the '
          'application builder), or use DARAVEL_ENGINE=io (dart:io, the '
          'default).',
        ),
      );
    });

    test('serveWith refuses it before a worker isolate or a child process '
        'is started', () async {
      for (final sizing in [
        (isolates: 1, processes: 1),
        (isolates: 2, processes: 1),
        (isolates: 1, processes: 2),
      ]) {
        await expectLater(
          Application.serveWith(
            _unknownEngine,
            host: '127.0.0.1',
            port: 0,
            isolates: sizing.isolates,
            processes: sizing.processes,
          ),
          throwsA(
            isA<ConfigException>().having(
              (error) => error.message,
              'message',
              startsWith('DARAVEL_ENGINE "relic" is not an HTTP engine: use '),
            ),
          ),
          reason: '$sizing',
        );
      }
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
      final unknown = throwsA(isA<ConfigException>());
      await expectLater(serve(engine: 'fake-own'), unknown);
      // The one registered as fake-own by an application before it.
      final (first, own) = await serve(
        engine: 'fake-own',
        transport: _FakeTransport('fake-own'),
      );
      expect(first.engineName, 'fake-own');
      expect(own.bound, isTrue);
      await expectLater(serve(engine: 'fake-own-b'), unknown);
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

    test('HEAD: what the engine answers itself has no body either', () async {
      final (_, fake) = await serve(
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'fake',
          maxInFlight: 1,
          maxHeaders: 5,
          drainGrace: Duration.zero,
        ),
      );
      release = Completer<void>();
      final busy = fake.send(_FakeExchange('GET', '/slow'));
      final shed = await fake.send(_FakeExchange('HEAD', '/ok'));
      release.complete();
      await busy;
      await pumpEventQueue();
      final large = await fake.send(
        _FakeExchange(
          'HEAD',
          '/ok',
          headers: {for (var i = 0; i < 6; i++) 'x-$i': 'a'},
        ),
      );
      for (final (response, status, message) in [
        (shed, 503, 'Service Unavailable'),
        (large, 431, 'Request Header Fields Too Large'),
      ]) {
        expect(response.status, status);
        expect(response.contentLength, '{"message":"$message"}'.length);
        expect(response.bytes, isEmpty);
      }
    });

    test('an answer of the engine itself that cannot be written ends the '
        'connection', () async {
      final (engine, fake) = await serve();
      final exchange = _FakeExchange(
        'GET',
        '/ok',
        headers: {'content-length': 'x'},
      )..failWrite = true;
      expect((await fake.send(exchange)).status, 400);
      await pumpEventQueue();
      expect(exchange.aborted, isTrue);
    });

    test('an answer that cannot be written, on a connection that cannot be '
        'ended either, is no uncaught error', () async {
      final uncaught = <Object>[];
      late final ServerEngine engine;
      await runZonedGuarded(() async {
        final (serving, fake) = await serve();
        engine = serving;
        for (final (headers, status) in [
          (const {'content-length': 'x'}, 400),
          (const <String, String>{}, 200),
        ]) {
          final exchange = _FakeExchange('GET', '/ok', headers: headers)
            ..failWrite = true
            ..failAbort = true;
          expect((await fake.send(exchange)).status, status);
          await pumpEventQueue();
          expect(exchange.aborted, isTrue);
        }
      }, (error, _) => uncaught.add(error));
      expect(uncaught, isEmpty);
      expect(engine.uncaughtErrors, 0);
      expect(engine.inFlight, 0);
      expect(
        memory.records.where((it) => it.message.contains('Request scope')),
        isEmpty,
      );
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
        ('a length of 17 digits', {'content-length': '00000000000000003'}),
        ('a digit that is not ASCII', {'content-length': '٣'}),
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
          {'content-length': '999999999999999'},
          {'content-length': '1000000000000000'},
          {'content-length': ' 3 '},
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

  void limits() {
    ServeOptions limited({
      int? maxInFlight,
      Duration? maxQueueDelay,
      int? maxConcurrency,
      HandlerConcurrency? concurrency,
      Duration shutdownTimeout = const Duration(seconds: 30),
    }) => ServeOptions(
      host: '127.0.0.1',
      port: 0,
      handleSignals: false,
      engine: 'fake',
      maxInFlight: maxInFlight,
      maxQueueDelay: maxQueueDelay,
      maxConcurrency: maxConcurrency,
      concurrency: concurrency,
      shutdownTimeout: shutdownTimeout,
    );

    test('HTTP_MAX_IN_FLIGHT: 503 with Retry-After, the connection kept, '
        'counted and logged; the health probes are answered', () async {
      final (engine, fake) = await serve(options: limited(maxInFlight: 1));
      release = Completer<void>();
      final held = fake.send(_FakeExchange('GET', '/slow'));
      await pumpEventQueue();
      reached = false;
      final refused = await fake.send(_FakeExchange('GET', '/ok?token=x'));
      expect(refused.status, 503);
      expect(refused.close, isFalse);
      expect(refused.headers.first('retry-after'), isIn(['1', '2', '3']));
      expect(refused.headers.first('cache-control'), 'no-store');
      expect(utf8.decode(refused.bytes!), '{"message":"Service Unavailable"}');
      expect(reached, isFalse);
      expect(engine.shedRequests, 1);
      expect(warnings(), [
        'Load shedding: 1 requests in flight (HTTP_MAX_IN_FLIGHT=1); '
            'refused GET /ok with 503 (1 refused so far).',
      ]);
      for (final path in ['/up', '/up/ready']) {
        final probe = await fake.send(_FakeExchange('GET', path));
        expect(probe.status, 200, reason: path);
      }
      release.complete();
      expect((await held).status, 200);
      await pumpEventQueue();
      expect((await fake.send(_FakeExchange('GET', '/ok'))).status, 200);
      expect(engine.shedRequests, 1);
    });

    for (final path in ['/ok', '/turn']) {
      test('HTTP_MAX_IN_FLIGHT: requests that came together and finish '
          'without waiting for anything are never in flight next to each '
          'other: $path', () async {
        final (engine, fake) = await serve(options: limited(maxInFlight: 2));
        // As a transport hands over what it has read in one turn.
        final answers = [
          for (var n = 0; n < 10; n++) fake.send(_FakeExchange('GET', path)),
        ];
        expect([
          for (final response in await Future.wait(answers)) response.status,
        ], List.filled(10, 200));
        expect(engine.shedRequests, 0);
      });
    }

    test('HTTP_MAX_IN_FLIGHT: those that wait for something are in flight, '
        'and who came with them is refused', () async {
      final (engine, fake) = await serve(options: limited(maxInFlight: 2));
      release = Completer<void>();
      final statuses = <int>[];
      final came = [for (var n = 0; n < 5; n++) _FakeExchange('GET', '/slow')];
      for (final exchange in came) {
        unawaited(
          fake.send(exchange).then((response) => statuses.add(response.status)),
        );
      }
      // Not before those that were taken have had their turn.
      expect(came.where((one) => one.response.isCompleted), isEmpty);
      expect(engine.shedRequests, 0);
      await pumpEventQueue();
      expect(statuses, [503, 503, 503]);
      expect(engine.inFlight, 2);
      expect(engine.shedRequests, 3);
      expect(
        warnings().single,
        'Load shedding: 2 requests in flight (HTTP_MAX_IN_FLIGHT=2); '
        'refused GET /slow with 503 (1 refused so far).',
      );
      release.complete();
      await pumpEventQueue();
      expect(statuses, [503, 503, 503, 200, 200]);
    });

    test('HTTP_MAX_IN_FLIGHT: who comes in a later turn is refused at once '
        'while those are in flight', () async {
      // There is time to tell all of them, however slow this machine is.
      ServeClock.heldAt = ServeClock.read();
      addTearDown(() => ServeClock.heldAt = null);
      final (engine, fake) = await serve(options: limited(maxInFlight: 2));
      release = Completer<void>();
      final slow = [
        for (var n = 0; n < 2; n++) fake.send(_FakeExchange('GET', '/slow')),
      ];
      await pumpEventQueue();
      final late = [for (var n = 0; n < 20; n++) _FakeExchange('GET', '/turn')];
      for (final exchange in late) {
        unawaited(fake.send(exchange));
      }
      expect(late.where((one) => !one.response.isCompleted), isEmpty);
      expect(engine.shedRequests, 20);
      release.complete();
      expect(
        [for (final response in await Future.wait(slow)) response.status],
        [200, 200],
      );
      await pumpEventQueue();
      expect((await fake.send(_FakeExchange('GET', '/turn'))).status, 200);
    });

    test('HTTP_MAX_IN_FLIGHT: requests are taken in the order they came, '
        'also those of a later turn', () async {
      final (_, fake) = await serve(options: limited(maxInFlight: 2));
      final answers = <Future<ServerTransportResponse>>[
        for (var n = 0; n < 7; n++)
          fake.send(_FakeExchange('GET', '/turn?n=$n')),
      ];
      // Those that are left have their turn after this event: what comes in
      // it is behind them, although nothing is in flight in it.
      await Future<void>.delayed(Duration.zero);
      for (var n = 7; n < 10; n++) {
        answers.add(fake.send(_FakeExchange('GET', '/turn?n=$n')));
      }
      expect([
        for (final response in await Future.wait(answers)) response.status,
      ], List.filled(10, 200));
      expect(turns, [for (var n = 0; n < 10; n++) '$n']);
    });

    test('HTTP_MAX_IN_FLIGHT: who follows a health probe in the same turn is '
        'not refused for that', () async {
      final (engine, fake) = await serve(options: limited(maxInFlight: 1));
      final answers = [
        for (final path in ['/up', '/turn', '/up/ready', '/turn'])
          fake.send(_FakeExchange('GET', path)),
      ];
      expect([
        for (final response in await Future.wait(answers)) response.status,
      ], List.filled(4, 200));
      expect(engine.shedRequests, 0);
    });

    test('HTTP_MAX_IN_FLIGHT: the health probes are answered before those '
        'that have to wait for a turn', () async {
      final (_, fake) = await serve(options: limited(maxInFlight: 1));
      final order = <String>[];
      final answers = [
        for (final path in ['/turn?n=1', '/turn?n=2', '/turn?n=3', '/up'])
          fake.send(_FakeExchange('GET', path)).then((response) {
            order.add('$path ${response.status}');
          }),
      ];
      await Future.wait(answers);
      expect(order.where((answer) => answer != '/turn?n=1 200'), [
        '/up 200',
        '/turn?n=2 200',
        '/turn?n=3 200',
      ]);
      expect(turns, ['1', '2', '3']);
    });

    test(
      'a request that waited for a turn is read once, as any other',
      () async {
        final (_, fake) = await serve(options: limited(maxInFlight: 1));
        final exchanges = [
          for (var n = 0; n < 3; n++) _FakeExchange('GET', '/turn'),
        ];
        await Future.wait([for (final one in exchanges) fake.send(one)]);
        expect([
          for (final one in exchanges) one.reads,
        ], List.filled(3, exchanges.first.reads));
      },
    );

    test('headers over the limit are not kept until the turn of their '
        'request', () async {
      final (engine, fake) = await serve(
        options: ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'fake',
          maxHeaderBytes: 100,
        ),
      );
      release = Completer<void>();
      // More than a handful: the last four wait for a turn.
      final came = [
        for (var n = 0; n < 12; n++)
          _FakeExchange(
            'GET',
            '/slow',
            headers: {if (n > 9) 'x-large': 'x' * 100},
          ),
      ];
      final answers = [for (final one in came) fake.send(one)];
      expect(
        [for (final one in came) one.response.isCompleted],
        [...List.filled(10, false), true, true],
      );
      expect(engine.queueDelay, isNotNull);
      release.complete();
      expect(
        [for (final response in await Future.wait(answers)) response.status],
        [...List.filled(10, 200), 431, 431],
      );
    });

    test('the log tells how long one has waited for a handler, without what it '
        'waited for the event loop', () async {
      ServeClock.heldAt = ServeClock.read();
      addTearDown(() => ServeClock.heldAt = null);
      void wait(int ms) => ServeClock.heldAt = ServeClock.heldAt! + ms * 1000;
      final (engine, fake) = await serve(
        options: limited(
          maxConcurrency: 8,
          maxQueueDelay: const Duration(milliseconds: 100),
        ),
      );
      release = Completer<void>();
      // The ninth waits for a turn, and then for a handler.
      final answers = [
        for (var n = 0; n < 9; n++) fake.send(_FakeExchange('GET', '/slow')),
      ];
      wait(80);
      await pumpEventQueue();
      expect(engine.waitingRequests, 1);
      wait(110);
      // Until the line is no longer one of its own length.
      for (var n = 0; n < 2; n++) {
        expect((await fake.send(_FakeExchange('GET', '/slow'))).status, 503);
      }
      // The log says once a second why.
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      wait(45);
      expect((await answers.last).status, 503);
      expect(warnings().last, contains('has waited 155ms for a handler'));
      release.complete();
      expect([
        for (final response in await Future.wait(answers.take(8)))
          response.status,
      ], List.filled(8, 200));
    });

    test('HTTP_MAX_QUEUE_DELAY also counts the turns a request has waited '
        'for', () async {
      ServeClock.heldAt = ServeClock.read();
      addTearDown(() => ServeClock.heldAt = null);
      final (_, fake) = await serve(
        options: limited(
          maxInFlight: 1,
          maxQueueDelay: const Duration(milliseconds: 60),
        ),
      );
      final statuses = [
        for (final response in await Future.wait([
          for (var n = 0; n < 30; n++) fake.send(_FakeExchange('GET', '/work')),
        ]))
          response.status,
      ];
      // The nineteenth had its turn when the line had stood for exactly as
      // long as a burst may: three times what is allowed.
      expect(statuses, [...List.filled(19, 200), ...List.filled(11, 503)]);
      expect(
        warnings().first,
        startsWith(
          'Load shedding: a request has waited 190ms for the event loop '
          '(HTTP_MAX_QUEUE_DELAY=60ms); refused GET /work with 503',
        ),
      );
    });

    test('HTTP_MAX_QUEUE_DELAY counts what one has waited before it was handed '
        'over', () async {
      ServeClock.heldAt = ServeClock.read();
      addTearDown(() => ServeClock.heldAt = null);
      final (_, fake) = await serve(
        options: limited(
          maxInFlight: 1,
          maxQueueDelay: const Duration(milliseconds: 60),
        ),
      );
      expect((await fake.send(_FakeExchange('GET', '/ok'))).status, 200);
      await pumpEventQueue();
      ServeClock.heldAt = ServeClock.heldAt! + 100000;
      final statuses = [
        for (final response in await Future.wait([
          for (var n = 0; n < 30; n++) fake.send(_FakeExchange('GET', '/work')),
        ]))
          response.status,
      ];
      // 95 of them: a tick of the lag timer is due after five.
      expect(statuses, [...List.filled(9, 200), ...List.filled(21, 503)]);
    });

    test('HTTP_MAX_QUEUE_DELAY: who comes when the worker was held up once '
        'is of a burst, not of a storm', () async {
      final (engine, fake) = await serve(
        options: limited(maxQueueDelay: const Duration(milliseconds: 200)),
      );
      release = Completer<void>();
      final slow = fake.send(_FakeExchange('GET', '/slow'));
      await pumpEventQueue();
      final heldUp = Stopwatch()..start();
      sleep(const Duration(milliseconds: 300));
      final answers = [
        for (var n = 0; n < 5; n++) fake.send(_FakeExchange('GET', '/turn')),
      ];
      // Unless the machine did so too, for as long as a burst may take.
      if (heldUp.elapsedMilliseconds < 550) {
        expect([
          for (final response in await Future.wait(answers)) response.status,
        ], List.filled(5, 200));
        expect(engine.shedRequests, 0);
      }
      release.complete();
      expect((await slow).status, 200);
    });

    test('HTTP_MAX_IN_FLIGHT: refused at once where the server is behind as '
        'well', () async {
      final (engine, fake) = await serve(
        options: limited(
          maxInFlight: 1,
          maxQueueDelay: const Duration(milliseconds: 60),
        ),
      );
      release = Completer<void>();
      final slow = fake.send(_FakeExchange('GET', '/slow'));
      expect(engine.lagTimerActive, isTrue);
      await pumpEventQueue();
      final watch = Stopwatch()..start();
      while (watch.elapsedMilliseconds < 300) {}
      final refused = _FakeExchange('GET', '/ok');
      unawaited(fake.send(refused));
      expect(refused.response.isCompleted, isTrue);
      expect((await refused.response.future).status, 503);
      release.complete();
      expect((await slow).status, 200);
    });

    test('a stop answers those that wait for a turn', () async {
      final (engine, fake) = await serve(options: limited(maxInFlight: 1));
      fake.closeUntilAnswered = true;
      final answers = [
        for (var n = 0; n < 5; n++) fake.send(_FakeExchange('GET', '/turn')),
      ];
      final stopping = engine.stop();
      expect([
        for (final response in await Future.wait(answers)) response.status,
      ], List.filled(5, 200));
      await stopping;
    });

    test('a stop refuses all others once one has waited for too long for a '
        'turn', () async {
      ServeClock.heldAt = ServeClock.read();
      addTearDown(() => ServeClock.heldAt = null);
      final (engine, fake) = await serve(
        options: limited(maxQueueDelay: const Duration(milliseconds: 60)),
      );
      release = Completer<void>();
      final slow = fake.send(_FakeExchange('GET', '/slow'));
      final stopping = engine.stop();
      while (!fake.listener.closed) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await pumpEventQueue();
      // They all came before the listener closed. The last one, when the
      // sixteenth was done, has waited for 30 ms by then.
      final answers = [
        for (var n = 0; n < 25; n++) fake.send(_FakeExchange('GET', '/work')),
      ];
      final last = answers[15].then(
        (_) => fake.send(_FakeExchange('GET', '/work')),
      );
      expect(
        [for (final response in await Future.wait(answers)) response.status],
        [...List.filled(19, 200), ...List.filled(6, 503)],
      );
      expect((await last).status, 503);
      release.complete();
      expect((await slow).status, 200);
      await stopping;
      expect(warnings(), [contains('has waited 190ms for the event loop')]);
    });

    test('a stop refuses who comes behind too many others, and none of '
        'those', () async {
      ServeClock.heldAt = ServeClock.read();
      addTearDown(() => ServeClock.heldAt = null);
      final (engine, fake) = await serve(
        options: limited(maxQueueDelay: const Duration(milliseconds: 60)),
      );
      // It learns from these to begin one in a turn.
      await Future.wait([
        for (var n = 0; n < 9; n++) fake.send(_FakeExchange('GET', '/work')),
      ]);
      release = Completer<void>();
      final slow = fake.send(_FakeExchange('GET', '/slow'));
      final stopping = engine.stop();
      while (!fake.listener.closed) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await pumpEventQueue();
      // They all came before the listener closed: six while five are served,
      // until one is refused.
      final answers = <Future<ServerTransportResponse>>[];
      final statuses = <int>[];
      var due = 4;
      void read() {
        for (
          ;
          due > 0 && !statuses.contains(503) && answers.length < 200;
          due--
        ) {
          final answer = fake.send(_FakeExchange('GET', '/work'));
          answers.add(answer);
          unawaited(
            answer.then((response) {
              statuses.add(response.status);
              if (due == 0) {
                Timer.run(read);
              }
              due += statuses.length % 5 == 0 ? 2 : 1;
            }),
          );
        }
      }

      read();
      while (!statuses.contains(503) && answers.length < 200) {
        await pumpEventQueue();
      }
      await Future.wait(answers);
      expect(statuses, contains(503));
      // Those in line by then take longer than the limit.
      final last = statuses.sublist(statuses.indexOf(503));
      expect(last.where((status) => status == 200).length, greaterThan(5));
      expect(last.where((status) => status == 503).length, lessThan(3));
      expect(warnings(), [
        matches(
          r'would wait \d\dms for the event loop, behind \d others '
          r'\(HTTP_MAX_QUEUE_DELAY=60ms\)',
        ),
      ]);
      release.complete();
      expect((await slow).status, 200);
      await stopping;
    });

    test('a stop refuses those that wait for a turn once half of its time is '
        'over', () async {
      final (engine, fake) = await serve(
        options: limited(
          maxInFlight: 1,
          shutdownTimeout: const Duration(seconds: 2),
        ),
      );
      fake.closeUntilAnswered = true;
      release = Completer<void>();
      final slow = fake.send(_FakeExchange('GET', '/slow'));
      final answers = [
        for (var n = 0; n < 5; n++) fake.send(_FakeExchange('GET', '/hold')),
      ];
      final stopping = engine.stop();
      release.complete();
      expect((await slow).status, 200);
      // Each holds up the loop for 400 ms.
      expect(
        [for (final response in await Future.wait(answers)) response.status],
        [200, 200, 200, 503, 503],
      );
      await stopping;
      expect(warnings(), [
        startsWith(
          'Load shedding: more had connected before the stop than it has time '
          'for; refused GET /hold with 503',
        ),
      ]);
    });

    test('a stop is over once the last that waited for a turn is '
        'refused', () async {
      ServeClock.heldAt = ServeClock.read();
      addTearDown(() => ServeClock.heldAt = null);
      final (engine, fake) = await serve(
        options: limited(
          maxInFlight: 2,
          maxQueueDelay: const Duration(milliseconds: 100),
        ),
      );
      release = Completer<void>();
      final slow = fake.send(_FakeExchange('GET', '/slow'));
      final stopping = engine.stop();
      while (!fake.listener.closed) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await pumpEventQueue();
      // They all came before the listener closed: two are done before the
      // third has its turn, and the stop is waiting for those in flight.
      release.complete();
      final watch = Stopwatch()..start();
      final next = fake.send(_FakeExchange('GET', '/turn'));
      final refused = fake.send(_FakeExchange('GET', '/turn'));
      // That comes after ten seconds.
      ServeClock.heldAt = ServeClock.heldAt! + 10000000;
      expect((await slow).status, 200);
      expect((await next).status, 200);
      expect((await refused).status, 503);
      expect(engine.inFlight, 0);
      await stopping;
      expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
      expect(warnings(), [
        contains('a request has waited 10000ms for the event loop'),
      ]);
    });

    test('a stop waits for those in line, also of a transport that has closed '
        'before they are answered', () async {
      final (engine, fake) = await serve(
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'fake',
          maxInFlight: 1,
          drainGrace: Duration.zero,
        ),
      );
      final came = [for (var n = 0; n < 5; n++) _FakeExchange('GET', '/turn')];
      final answers = [for (final exchange in came) fake.send(exchange)];
      await engine.stop();
      expect(came.where((one) => !one.response.isCompleted), isEmpty);
      expect([
        for (final response in await Future.wait(answers)) response.status,
      ], List.filled(5, 200));
    });

    test('a stop with force refuses those that wait for a turn', () async {
      final (engine, fake) = await serve(options: limited(maxInFlight: 1));
      final answers = [
        for (var n = 0; n < 3; n++) fake.send(_FakeExchange('GET', '/turn')),
      ];
      await engine.stop(force: true);
      expect(
        [for (final response in await Future.wait(answers)) response.status],
        [200, 503, 503],
      );
      await pumpEventQueue();
      expect(engine.inFlight, 0);
    });

    test(
      'one that fails in its turn is ended, and the others have theirs',
      () async {
        final (engine, fake) = await serve(options: limited(maxInFlight: 1));
        release = Completer<void>();
        final failed = _FakeExchange('GET', '/ok');
        final answers = [
          fake.send(_FakeExchange('GET', '/slow')),
          fake.send(failed),
          fake.send(_FakeExchange('GET', '/turn')),
        ];
        // As its refusal is counted.
        failed.failMethod = true;
        expect((await answers.last).status, 503);
        expect(failed.aborted, isTrue);
        expect(failed.response.isCompleted, isFalse);
        expect(engine.uncaughtErrors, 1);
        release.complete();
        expect((await answers.first).status, 200);
      },
    );

    test('HTTP_MAX_IN_FLIGHT: once a stop is forced nobody waits for a turn, '
        'which may not come', () async {
      final (engine, fake) = await serve(options: limited(maxInFlight: 1));
      release = Completer<void>();
      final slow = fake.send(_FakeExchange('GET', '/slow'));
      await pumpEventQueue();
      final stopping = engine.stop(force: true);
      final late = _FakeExchange('GET', '/ok');
      unawaited(fake.send(late));
      expect(late.response.isCompleted, isTrue);
      expect((await late.response.future).status, 503);
      release.complete();
      await slow;
      await stopping;
    });

    test('a WebSocket handshake that comes in a stop does not wait behind '
        'those that wait for a turn', () async {
      final (engine, fake) = await serve(options: limited(maxInFlight: 1));
      release = Completer<void>();
      final slow = fake.send(_FakeExchange('GET', '/slow'));
      final waits = fake.send(_FakeExchange('GET', '/ok'));
      final stopping = engine.stop();
      expect(engine.inFlight, 1);
      final handshake = fake.send(
        _FakeExchange(
          'GET',
          '/slow',
          headers: {
            'connection': 'Upgrade',
            'upgrade': 'websocket',
            'sec-websocket-key': 'dGhlIHNhbXBsZSBub25jZQ==',
            'sec-websocket-version': '13',
          },
        ),
      );
      expect(engine.inFlight, 2);
      expect((await waits).status, 503);
      release.complete();
      expect((await slow).status, 200);
      expect((await handshake).status, 200);
      await stopping;
    });

    test('during the drain WebSocket handshakes are let in beyond '
        'HTTP_MAX_IN_FLIGHT, 256 of them, and nothing that only looks like '
        'one', () async {
      final (engine, fake) = await serve(options: limited(maxInFlight: 1));
      release = Completer<void>();
      final statuses = <int>[];
      void ask([Map<String, String> without = const {}]) => unawaited(
        fake
            .send(
              _FakeExchange(
                'GET',
                '/slow',
                headers: {
                  'connection': 'Upgrade',
                  'upgrade': 'websocket',
                  'sec-websocket-key': 'dGhlIHNhbXBsZSBub25jZQ==',
                  'sec-websocket-version': '13',
                  ...without,
                }..removeWhere((_, value) => value.isEmpty),
              ),
            )
            .then((response) => statuses.add(response.status)),
      );
      ask();
      await pumpEventQueue();
      final stopping = engine.stop();
      await pumpEventQueue();
      ask({'sec-websocket-key': ''});
      ask({'sec-websocket-version': ''});
      ask({'sec-websocket-version': '8'});
      await pumpEventQueue();
      expect(statuses, [503, 503, 503]);
      expect(engine.inFlight, 1);
      for (var n = 0; n < 300; n++) {
        ask();
      }
      await pumpEventQueue();
      expect(engine.inFlight, 1 + 256);
      expect(statuses, List.filled(3 + 300 - 256, 503));
      release.complete();
      await stopping;
    });

    test('HTTP_MAX_QUEUE_DELAY: a stream that writes nothing keeps no timer '
        'running, a write starts it', () async {
      final (engine, fake) = await serve(
        options: limited(maxQueueDelay: const Duration(seconds: 2)),
      );
      final events = StreamController<List<int>>();
      streamed = events.stream;
      final exchange = _FakeExchange('GET', '/stream')..readsBody = true;
      expect((await fake.send(exchange)).status, 200);
      Future<void> rests() async {
        final waited = Stopwatch()..start();
        while (engine.lagTimerActive) {
          expect(waited.elapsed, lessThan(const Duration(seconds: 5)));
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }

      await rests();
      expect(engine.inFlight, 1);
      events.add(utf8.encode('one'));
      await pumpEventQueue(times: 1);
      expect(engine.lagTimerActive, isTrue);
      await rests();
      expect(engine.inFlight, 1);
      await events.close();
      await pumpEventQueue();
      expect(engine.inFlight, 0);
      // Nor does it count any more once it has ended.
      expect((await fake.send(_FakeExchange('GET', '/ok'))).status, 200);
      expect(engine.lagTimerActive, isTrue);
      await rests();
    });

    test('streams that write nothing are not at work: nobody waits for a turn '
        'because of them', () async {
      final (engine, fake) = await serve(options: limited());
      final events = StreamController<List<int>>.broadcast();
      addTearDown(events.close);
      streamed = events.stream;
      for (var n = 0; n < 20; n++) {
        await fake.send(_FakeExchange('GET', '/stream')..readsBody = true);
      }
      await pumpEventQueue();
      expect(engine.inFlight, 20);
      final answer = fake.send(_FakeExchange('GET', '/turn?n=1'));
      for (var n = 0; n < 200; n++) {
        await null; // Within this turn.
      }
      expect(turns, ['1']);
      expect((await answer).status, 200);
    });

    test('HTTP_MAX_QUEUE_DELAY: refused once the loop is behind, served '
        'once it has caught up', () async {
      final (engine, fake) = await serve(
        options: limited(maxQueueDelay: const Duration(milliseconds: 50)),
      );
      expect(engine.lagTimerActive, isFalse);
      release = Completer<void>();
      final held = fake.send(_FakeExchange('GET', '/slow'));
      expect(engine.lagTimerActive, isTrue);
      await pumpEventQueue();
      final blocked = Stopwatch()..start();
      while (blocked.elapsed < const Duration(milliseconds: 300)) {}
      final refused = await fake.send(_FakeExchange('GET', '/ok'));
      expect(refused.status, 503);
      expect(warnings(), [contains('event loop')]);
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (engine.queueDelay > const Duration(milliseconds: 20) &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect((await fake.send(_FakeExchange('GET', '/ok'))).status, 200);
      release.complete();
      expect((await held).status, 200);
    });

    for (final (label, options) in [
      ('a number', limited(maxConcurrency: 1)),
      (
        'auto',
        limited(concurrency: const HandlerConcurrency.auto(min: 1, max: 1)),
      ),
    ]) {
      test('HTTP_MAX_CONCURRENCY, $label: the second handler waits for the '
          "first's turn, a health probe does not", () async {
        final (engine, fake) = await serve(options: options);
        expect(engine.handlerLimit, 1);
        release = Completer<void>();
        final first = fake.send(_FakeExchange('GET', '/slow'));
        await pumpEventQueue();
        reached = false;
        var answered = false;
        final second = fake.send(_FakeExchange('GET', '/ok'))
          ..then((_) => answered = true).ignore();
        await pumpEventQueue();
        expect(reached, isFalse);
        expect(answered, isFalse);
        expect(engine.waitingRequests, 1);
        expect(engine.inFlight, 2);
        expect((await fake.send(_FakeExchange('GET', '/up'))).status, 200);
        release.complete();
        expect((await first).status, 200);
        expect((await second).status, 200);
        expect(engine.waitingRequests, 0);
      });
    }
  }

  group('the limits, as on dart:io', limits);

  group('a transport that tells of a request before it reads it:', () {
    setUp(() => tellsFirst = true);

    group('the limits, as on dart:io', limits);

    ServeOptions limited({Duration? maxQueueDelay}) => ServeOptions(
      host: '127.0.0.1',
      port: 0,
      handleSignals: false,
      engine: 'fake',
      maxInFlight: 1,
      maxQueueDelay: maxQueueDelay,
    );

    test('who waits for a turn is read when it has it', () async {
      final (_, fake) = await serve(options: limited());
      final came = [
        for (var n = 0; n < 4; n++) _FakeExchange('GET', '/turn?n=$n'),
      ];
      final answers = [for (final one in came) fake.send(one)];
      expect([for (final one in came) one.isMade], [true, false, false, false]);
      expect([for (final one in came) one.isKept], [false, true, true, true]);
      expect([
        for (final response in await Future.wait(answers)) response.status,
      ], List.filled(4, 200));
      expect(turns, ['0', '1', '2', '3']);
    });

    test('who is known only by reading it waits as what was read', () async {
      final (_, fake) = await serve(options: limited());
      final came = [
        _FakeExchange('GET', '/turn'),
        _FakeExchange('GET', '/t%75rn'),
        _FakeExchange(
          'POST',
          '/echo',
          headers: {'transfer-encoding': 'chunked'},
          bodyStream: Stream.value(utf8.encode('body')),
        ),
      ];
      final answers = [for (final one in came) fake.send(one)];
      expect([for (final one in came) one.isMade], [true, true, true]);
      expect([for (final one in came) one.isKept], [false, false, false]);
      expect(came.last.response.isCompleted, isFalse);
      expect([
        for (final response in await Future.wait(answers)) response.status,
      ], List.filled(3, 200));
    });

    test('who does not wait is read as it comes', () async {
      final (_, fake) = await serve(options: limited());
      final came = [
        for (final path in ['/turn', '/turn', '/up', '/up/ready'])
          _FakeExchange('GET', path),
      ];
      final answers = [for (final one in came) fake.send(one)];
      expect([for (final one in came) one.isMade], [true, false, true, true]);
      await Future.wait(answers);
    });

    test('one that is none, by the transport, is over with that', () async {
      final (engine, fake) = await serve(options: limited());
      final came = [
        for (var n = 0; n < 5; n++)
          _FakeExchange('GET', '/turn')..isNone = n.isEven,
      ];
      final answers = [for (final one in came) fake.send(one)];
      expect(
        [for (final response in await Future.wait(answers)) response.status],
        [400, 200, 400, 200, 400],
      );
      await pumpEventQueue();
      expect(engine.inFlight, 0);
      expect(engine.shedRequests, 0);
      await engine.stop();
    });

    test('in a stop everyone is read as it comes', () async {
      final (engine, fake) = await serve(options: limited());
      release = Completer<void>();
      final slow = fake.send(_FakeExchange('GET', '/slow'));
      final waits = _FakeExchange('GET', '/ok');
      final before = fake.send(waits);
      final stopping = engine.stop();
      final late = _FakeExchange('GET', '/ok');
      final after = fake.send(late);
      expect((waits.isMade, late.isMade), (false, true));
      release.complete();
      expect((await slow).status, 200);
      await (before, after).wait;
      await stopping;
    });

    test('at the door of a storm it is refused as it came, and read to be '
        'told: 400 for a framing that is not plain', () async {
      ServeClock.heldAt = ServeClock.read();
      addTearDown(() => ServeClock.heldAt = null);
      final (engine, fake) = await serve(
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'fake',
          maxQueueDelay: Duration(milliseconds: 100),
        ),
      );
      // Each takes 10 ms: the line stands for more than three times the limit,
      // and its last ones wait for more than the limit.
      final answers = <Future<ServerTransportResponse>>[];
      while (engine.shedRequests == 0 && answers.length < 400) {
        answers.add(fake.send(_FakeExchange('GET', '/work')));
        if (answers.length % 12 == 0) {
          await Future<void>.delayed(Duration.zero);
        }
      }
      expect(engine.shedRequests, greaterThan(0));
      final before = engine.shedRequests;
      final plain = _FakeExchange('GET', '/work');
      final odd = _FakeExchange(
        'POST',
        '/work',
        headers: {'transfer-encoding': 'chunked', 'content-length': '3'},
        body: utf8.encode('abc'),
      );
      final told = [fake.send(plain), fake.send(odd)];
      expect(engine.shedRequests, before + 2);
      expect((plain.isKept, odd.isKept), (true, true));
      ServeClock.heldAt = ServeClock.heldAt! + 2000000;
      final [first, second] = await Future.wait(told);
      expect((first.status, first.close), (503, false));
      expect((second.status, second.close), (400, true));
      await Future.wait(answers);
    });
  });

  group('the drain', () {
    test('SHUTDOWN_DRAIN_DELAY comes before the grace, still accepting; a '
        'forced stop ends it at once', () async {
      const options = ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: 'fake',
        drainGrace: Duration.zero,
        drainDelay: Duration(milliseconds: 300),
      );
      final (engine, fake) = await serve(options: options);
      final watch = Stopwatch()..start();
      final stopped = engine.stop();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(fake.listener.closed, isFalse);
      final ready = await fake.send(_FakeExchange('GET', '/up/ready'));
      expect(ready.status, 503);
      expect(ready.close, isTrue);
      await stopped;
      expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(290));
      expect(fake.listener.closed, isTrue);

      final (other, _) = await serve(
        transport: _FakeTransport('fake'),
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'fake',
          drainDelay: Duration(seconds: 10),
        ),
      );
      unawaited(other.stop());
      await other.stop(force: true).timeout(const Duration(seconds: 5));
    });

    test('a stop asked from a request ends once nothing new is accepted, '
        'and done waits for that request', () async {
      final fake = _FakeTransport('fake-self');
      late ServerEngine engine;
      final order = <String>[];
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withHttpEngine('fake-self', (_) => fake)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withLogLevel(LogLevel.critical)
          .withRouting(
            apiPrefix: '',
            api: (router) => router.get('/stop', (request) async {
              await engine.stop();
              order.add('stopped');
              expect(fake.listener.closed, isTrue);
              return 'stopping';
            }),
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      fake.closeUntilAnswered = true;
      engine = ServerEngine(
        app,
        const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'fake-self',
          drainGrace: Duration.zero,
          shutdownTimeout: Duration(seconds: 20),
        ),
        kernel: app.kernel,
        logger: Logger(handlers: [memory]),
      );
      await engine.start();
      unawaited(engine.done.then((_) => order.add('done')));
      final answer = await fake
          .send(_FakeExchange('GET', '/stop'))
          .timeout(const Duration(seconds: 10));
      expect(answer.status, 200);
      await engine.done.timeout(const Duration(seconds: 10));
      expect(order, ['stopped', 'done']);
    });

    test('a stop while the transport binds leaves nothing listening', () async {
      final binding = Completer<void>();
      final fake = _FakeTransport('fake-late')..binding = binding.future;
      final starting = serve(engine: 'fake-late', transport: fake);
      await fake.asked.future;
      final engine = fake.engine!;
      await engine.stop();
      binding.complete();
      await starting;
      expect(engine.port, isNull);
      expect(fake.listener.forced, isTrue);
    });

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

    for (final (what, force) in [
      ('a forced stop', true),
      ('SHUTDOWN_TIMEOUT', false),
    ]) {
      test('$what: who waits for a handler is not started any more', () async {
        final (engine, fake) = await serve(
          options: const ServeOptions(
            host: '127.0.0.1',
            port: 0,
            handleSignals: false,
            engine: 'fake',
            maxConcurrency: 1,
            drainGrace: Duration.zero,
            shutdownTimeout: Duration(milliseconds: 100),
          ),
        );
        release = Completer<void>();
        final first = fake.send(_FakeExchange('GET', '/slow'));
        await pumpEventQueue();
        reached = false;
        final second = fake.send(_FakeExchange('GET', '/ok'));
        await pumpEventQueue();
        expect(engine.waitingRequests, 1);
        await engine.stop(force: force);
        release.complete();
        expect((await first).status, 200);
        // Its connection is dropped: nobody reads that.
        expect((await second).status, 503);
        expect(reached, isFalse);
        await pumpEventQueue();
        expect(engine.waitingRequests, 0);
        expect(engine.inFlight, 0);
        expect(engine.shedRequests, 0);
      });
    }

    test('a transport whose forced close hangs is given up, and counts as '
        'held', () async {
      final transport = _FakeTransport('fake-stuck')..forceCloseHangs = true;
      final (engine, fake) = await serve(
        transport: transport,
        engine: 'fake-stuck',
      );
      await engine.stop(force: true).timeout(const Duration(seconds: 10));
      expect(fake.listener.forced, isTrue);
      expect(engine.transportHeld, isTrue);
    });

    test(
      'a transport whose close fails at once is logged and dropped',
      () async {
        final transport = _FakeTransport('fake-broken')
          ..closeError = StateError('no such listener');
        final (engine, fake) = await serve(
          transport: transport,
          engine: 'fake-broken',
        );
        final stopped = Completer<void>();
        final uncaught = <Object>[];
        runZonedGuarded(
          () => unawaited(engine.stop().whenComplete(stopped.complete)),
          (error, _) => uncaught.add(error),
        );
        await stopped.future;
        expect(uncaught, isEmpty);
        expect(fake.listener.forced, isTrue);
        expect(
          memory.records.where(
            (record) => record.message == 'Error while closing server',
          ),
          hasLength(1),
        );
      },
    );

    test('a transport whose close fails: who waits for a handler is not '
        'started any more', () async {
      final transport = _FakeTransport('fake-broken-line')
        ..closeError = StateError('no such listener')
        ..forceCloseHangs = true;
      final (engine, fake) = await serve(
        transport: transport,
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'fake-broken-line',
          maxConcurrency: 1,
          drainGrace: Duration.zero,
        ),
      );
      release = Completer<void>();
      final first = fake.send(_FakeExchange('GET', '/slow'));
      await pumpEventQueue();
      reached = false;
      final second = fake.send(_FakeExchange('GET', '/ok'));
      await pumpEventQueue();
      expect(engine.waitingRequests, 1);
      final stopping = engine.stop();
      while (!fake.listener.forced) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      release.complete();
      expect((await first).status, 200);
      expect((await second).status, 503);
      expect(reached, isFalse);
      expect(engine.shedRequests, 0);
      await stopping;
      expect(engine.stopCensus!.isTimedOut, isFalse);
      // It cannot say how many it dropped.
      expect(engine.stopCensus!.hasLosses, isTrue);
    });

    test('a transport whose close fails: nor when the handler in front ends '
        'at that moment', () async {
      final transport = _FakeTransport('fake-broken-at-once')
        ..closeError = StateError('no such listener');
      final (engine, fake) = await serve(
        transport: transport,
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'fake-broken-at-once',
          maxConcurrency: 1,
          drainGrace: Duration.zero,
        ),
      );
      release = Completer<void>();
      final first = fake.send(_FakeExchange('GET', '/slow'));
      await pumpEventQueue();
      reached = false;
      final second = fake.send(_FakeExchange('GET', '/ok'));
      await pumpEventQueue();
      expect(engine.waitingRequests, 1);
      transport.onClose = release.complete;
      await engine.stop();
      expect((await first).status, 200);
      expect((await second).status, 503);
      expect(reached, isFalse);
      expect(engine.shedRequests, 0);
    });

    test('a transport whose close ends with a time that was over: its own, '
        'and not that of the stop', () async {
      final transport = _FakeTransport('fake-own-timeout')
        ..closeError = TimeoutException('the backend did not close');
      final (engine, fake) = await serve(
        transport: transport,
        engine: 'fake-own-timeout',
      );
      await engine.stop();
      expect(fake.listener.forced, isTrue);
      expect(engine.stopCensus!.isTimedOut, isFalse);
      final said = [for (final it in memory.records) it.message];
      expect(said, contains('Error while closing server'));
      expect(said, isNot(contains(startsWith('Shutdown timeout reached'))));
    });

    test('who waits for a handler when the time of the stop is over is not '
        'shed, also before the timer has said so', () async {
      final transport = _FakeTransport('fake-late-turn')..closeHangs = true;
      final (engine, fake) = await serve(
        transport: transport,
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'fake-late-turn',
          maxConcurrency: 1,
          drainGrace: Duration.zero,
          shutdownTimeout: Duration(milliseconds: 100),
        ),
      );
      release = Completer<void>();
      final first = fake.send(_FakeExchange('GET', '/slow'));
      await pumpEventQueue();
      reached = false;
      final second = fake.send(_FakeExchange('GET', '/ok'));
      await pumpEventQueue();
      expect(engine.waitingRequests, 1);
      final stopping = engine.stop();
      while (!fake.listener.closed) {
        await Future<void>.delayed(Duration.zero);
      }
      sleep(const Duration(milliseconds: 150));
      release.complete();
      expect((await first).status, 200);
      expect((await second).status, 503);
      expect(reached, isFalse);
      expect(engine.shedRequests, 0);
      await stopping;
    });

    test('a transport that tells of its failed close where it was bound ends '
        'the stop at once', () async {
      final transport = _FakeTransport('fake-zone')..closesWithBound = true;
      final (engine, fake) = await serve(
        transport: transport,
        engine: 'fake-zone',
      );
      final stopped = engine.stop();
      while (!fake.listener.closed) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      transport.closing.completeError(const SocketException('close failed'));
      await stopped.timeout(const Duration(seconds: 10));
      expect(engine.stopCensus!.isTimedOut, isFalse);
      expect(fake.listener.forced, isTrue);
      expect(engine.uncaughtErrors, 0);
    });

    test('a transport that binds after the stop, and whose forced close '
        'hangs, is given up as well', () async {
      final binding = Completer<void>();
      final fake = _FakeTransport('fake-late-stuck')
        ..binding = binding.future
        ..forceCloseHangs = true;
      final starting = serve(engine: 'fake-late-stuck', transport: fake);
      await fake.asked.future;
      final engine = fake.engine!;
      await engine.stop();
      binding.complete();
      await starting.timeout(const Duration(seconds: 10));
      expect(engine.port, isNull);
      expect(engine.transportHeld, isTrue);
    });

    test('a second start while the transport binds is refused', () async {
      final binding = Completer<void>();
      final fake = _FakeTransport('fake-twice')..binding = binding.future;
      final starting = serve(engine: 'fake-twice', transport: fake);
      await fake.asked.future;
      final second = expectLater(fake.engine!.start(), throwsStateError);
      await pumpEventQueue();
      binding.complete();
      await second;
      await starting;
      expect(fake.bindings, 1);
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
  _FakeTransport(this.name, {this.unavailable, this.bindError, this.note});

  final String name;
  final String? unavailable;
  final Object? bindError;
  final String? note;
  bool closeHangs = false;

  /// What the listener's close waits for, made while it is bound: of the zone
  /// of the server, as a transport's own state is.
  bool closesWithBound = false;
  late final Completer<void> closing;
  Object? closeError;

  /// Called as the listener is asked to close.
  void Function()? onClose;
  bool forceCloseHangs = false;

  /// Whether the listener's close waits for the exchanges handed over, as
  /// a real one does.
  bool closeUntilAnswered = false;

  /// What [bind] waits for once it was [asked].
  Future<void> binding = Future<void>.value();
  final Completer<void> asked = Completer<void>();

  /// The engine served, for a test that stops it before it has started.
  ServerEngine? engine;
  final List<Future<void>> _answers = [];
  bool bound = false;
  int bindings = 0;
  late final _FakeListener listener;
  late void Function(ServerTransportExchange exchange) _onExchange;

  @override
  ServerTransportInfo get info => ServerTransportInfo(
    package: 'fake',
    version: '1.0.0',
    backend: 'none',
    backendVersion: '0',
    platform: 'test',
    note: note,
  );

  @override
  Future<String?> unavailableReason() async => null;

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
    if (!asked.isCompleted) {
      asked.complete();
    }
    await binding;
    bound = true;
    bindings++;
    if (closesWithBound) {
      closing = Completer<void>();
    }
    _onExchange = onExchange;
    return listener = _FakeListener(
      closing: () {
        onClose?.call();
        return closesWithBound
            ? closing.future
            : closeHangs
            ? Completer<void>().future
            : closeError != null
            ? Future<void>.error(closeError!)
            : closeUntilAnswered
            ? Future.wait(_answers)
            : Future<void>.value();
      },
      forceCloseHangs: forceCloseHangs,
    );
  }

  /// Hands [exchange] to the engine and waits for its response.
  Future<ServerTransportResponse> send(_FakeExchange exchange) {
    _answers.add(exchange.response.future);
    _hand(exchange);
    return exchange.response.future;
  }

  void _hand(_FakeExchange exchange) => _onExchange(exchange);
}

/// One that tells of a request before it reads it.
final class _FakeArrivals extends _FakeTransport
    implements ServerTransportArrivals {
  _FakeArrivals(super.name);

  late void Function(ServerTransportArrival arrival) _onArrival;
  late int _headBytes;

  @override
  Future<ServerTransportListener> bindArrivals(
    ServeOptions options,
    void Function(ServerTransportArrival arrival) onArrival,
  ) {
    _onArrival = onArrival;
    _headBytes = options.maxHeaderBytes!;
    return bind(options, (_) => throw StateError('Not by its exchange'));
  }

  @override
  void _hand(_FakeExchange exchange) {
    final arrival = _FakeArrival(exchange, _headBytes);
    _onArrival(arrival);
    // The next batch is written over it.
    arrival._exchange = null;
  }
}

final class _FakeArrival implements ServerTransportArrival {
  _FakeArrival(this._exchange, this._headBytes);

  _FakeExchange? _exchange;
  final int _headBytes;

  @override
  String get method => _exchange!._method;

  @override
  String? get path {
    final exchange = _exchange!;
    final path = exchange._text.split('?').first;
    var headBytes = exchange._text.length;
    exchange._headers.forEachList((name, values) {
      headBytes += name.length + values.join().length;
    });
    return exchange.bodyStream != null ||
            exchange.isNone ||
            headBytes > _headBytes ||
            path.contains('%')
        ? null
        : path;
  }

  @override
  ServerTransportKept keep() {
    expect(path, isNotNull);
    return _exchange!..isKept = true;
  }

  @override
  ServerTransportExchange? read() {
    final exchange = _exchange!.read();
    if (!exchange.isNone) {
      return exchange;
    }
    exchange.response.complete(
      ServerTransportResponse(status: 400, headers: Headers(), close: true),
    );
    return null;
  }
}

final class _FakeListener implements ServerTransportListener {
  _FakeListener({required this.closing, required this.forceCloseHangs});

  final bool forceCloseHangs;

  final Future<void> Function() closing;
  bool closed = false;
  bool forced = false;

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  int get port => 4242;

  @override
  Future<void> close() {
    closed = true;
    return closing();
  }

  @override
  Future<void> forceClose() async {
    forced = true;
    if (forceCloseHangs) {
      await Completer<void>().future;
    }
  }
}

final class _FakeExchange
    implements ServerTransportExchange, ServerTransportKept {
  _FakeExchange(
    this._method,
    String target, {
    Map<String, String> headers = const {'host': 'localhost'},
    this.body,
    this.bodyStream,
    this.unreadable,
  }) : _text = target,
       _target = Uri.parse(target),
       _headers = Headers({'host': 'localhost', ...headers});

  /// Whether a [_FakeArrival] of it was read, whether it was kept until then,
  /// and whether there is nothing to read.
  bool isMade = false;
  bool isKept = false;
  bool isNone = false;

  @override
  _FakeExchange read() {
    expect(isMade, isFalse, reason: 'read once');
    isMade = true;
    return this;
  }

  final String _text;
  final String _method;
  bool failMethod = false;
  final Uri _target;
  final Headers _headers;
  final Object? unreadable;
  bool failWrite = false;
  bool failAbort = false;

  /// Whether a streamed body is written, to its end.
  bool readsBody = false;
  bool aborted = false;
  final Completer<ServerTransportResponse> response = Completer();

  @override
  String get method => failMethod ? throw StateError('no method') : _method;

  /// How often the server asked for the target or the headers.
  int reads = 0;

  @override
  Uri get target {
    reads++;
    if (unreadable case final error?) {
      throw error;
    }
    return _target;
  }

  @override
  Headers get headers {
    reads++;
    return _headers;
  }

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
    if (readsBody) {
      await answer.stream!.drain<void>();
    }
  }

  @override
  void abort() {
    aborted = true;
    if (failAbort) {
      throw const SocketException('gone already');
    }
  }
}
