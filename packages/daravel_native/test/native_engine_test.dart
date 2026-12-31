// The transport interface is experimental (#762).
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/daravel_native.dart';
import 'package:daravel_native/src/preflight.dart';
import 'package:daravel_native/src/native_transport.dart';
import 'package:relic_native/relic_native.dart' as rn;
import 'package:test/test.dart';

/// The native engine on real sockets (#762): what it answers where
/// `dart:io` and relic_native differ, each next to what `dart:io` does.
void main() {
  final unavailable = nativeUnavailableReason();
  if (unavailable != null) {
    test('the native engine', () {}, skip: 'Not on this machine: $unavailable');
    return;
  }

  late Completer<void> release;
  late Completer<void> entered;

  Future<(ServerEngine, MemoryHandler)> serve(
    String engine, {
    ServeOptions? options,
    ServerTransport? transport,
  }) async {
    release = Completer<void>();
    entered = Completer<void>();
    final configured = Application.configure(
      basePath: Directory.systemTemp.path,
    );
    // withNativeEngine(), or the transport a test made.
    final app =
        (transport == null
                ? configured.withNativeEngine()
                : configured.withHttpEngine(
                    NativeTransport.engineName,
                    (_) => transport,
                  ))
            .withEnv(const {
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'HTTP_NATIVE_BACKEND': 'relic',
            })
            .withLogLevel(LogLevel.critical)
            .withRouting(
              apiPrefix: '',
              api: (router) {
                router.get('/hello', (request) => Response.text('Hello'));
                router.get('/json', (request) => {'ok': true});
                router.get(
                  '/csv',
                  (request) => Response(
                    headers: Headers()..set('content-type', 'text/csv'),
                    body: BytesBody(utf8.encode('a,b')),
                  ),
                );
                router.get('/teapot', (request) => Response(status: 418));
                router.get('/slow', (request) async {
                  entered.complete();
                  await release.future;
                  return Response.text('slow');
                });
                router.post('/echo', (request) async {
                  return Response.text('${(await request.bytes()).length}');
                });
                router.post('/ignore', (request) => Response.text('ignored'));
                router.post(
                  '/ignore-large',
                  (request) => Response.text('x' * (32 << 20)),
                );
                router.post(
                  '/ignore-ticks',
                  (request) => Response(
                    body: StreamBody(
                      Stream.periodic(
                        const Duration(milliseconds: 250),
                        (i) => utf8.encode('tick $i\n'),
                      ).take(12),
                    ),
                  ),
                );
                router.post('/redirect', (request) => Response.redirect('/x'));
                router.post('/accepted', (request) => Response(status: 202));
                router.post(
                  '/pipe',
                  (request) => Response(body: StreamBody(request.bodyStream())),
                );
                router.get(
                  '/del',
                  (request) => Response.text('x').withHeader('x-a', 'a\x7fb'),
                );
                router.post(
                  '/del',
                  (request) => Response.text('x').withHeader('x-a', 'a\x7fb'),
                );
                // As a middleware that inspects the answer it passes on.
                router.get('/read-twice', (request) async {
                  final body = StreamController<List<int>>()
                    ..add(utf8.encode('read'));
                  unawaited(body.close());
                  final response = Response(
                    body: StreamBody(
                      body.stream,
                      contentLength: request.uri.query == 'sized' ? 4 : null,
                    ),
                  );
                  await response.bodyBytes();
                  if (request.uri.query == 'late') {
                    entered.complete();
                    await release.future;
                  }
                  return response;
                });
                router.get('/print', (request) {
                  print('printed by the route');
                  return Response.text('printed');
                });
                router.ws('/socket', (socket, request) => socket.close());
              },
            )
            .create();
    await app.boot();
    addTearDown(app.shutdown);
    final memory = MemoryHandler();
    final server = ServerEngine(
      app,
      options ??
          ServeOptions(
            host: '127.0.0.1',
            port: 0,
            handleSignals: false,
            engine: engine,
          ),
      kernel: app.kernel,
      logger: Logger(handlers: [memory]),
    );
    await server.start();
    addTearDown(() => server.stop(force: true));
    return (server, memory);
  }

  test('withNativeEngine() registers the engine DARAVEL_ENGINE=native '
      'selects, and the start says it is experimental', () async {
    final (server, memory) = await serve('native');
    expect(server.engineName, 'native');
    expect(
      memory.records.map((record) => record.message),
      contains(
        'Daravel server listening on http://127.0.0.1:${server.port} '
        '(native engine, experimental)',
      ),
    );
    final reply = await _send(server.port!, _getClose('/hello'));
    expect(reply.status, 'HTTP/1.1 200 OK');
    expect(reply.body, 'Hello');
  });

  test('where the library cannot run, one warning and dart:io', () async {
    final (server, memory) = await serve(
      'native',
      transport: NativeTransport(unavailable: () => 'glibc 2.17 is older.'),
    );
    expect(server.engineName, 'io');
    expect(
      memory.records.map((record) => record.message),
      contains(
        'DARAVEL_ENGINE=native: glibc 2.17 is older. Serving with '
        'dart:io.',
      ),
    );
    expect((await _send(server.port!, _getClose('/hello'))).body, 'Hello');
  });

  test('a library that does not load (a target relic_native ships none '
      'for: musl, 32-bit): one warning and dart:io', () async {
    final (server, memory) = await serve(
      'native',
      transport: NativeTransport(
        unavailable: () => null,
        // What relic_native throws when its hook gave no library.
        bindAdapter: (_, _, _, _) async => throw UnsupportedError(
          'relic_native has no native library for this platform: '
          'Invalid argument(s): Couldn\'t resolve native function',
        ),
      ),
    );
    expect(server.engineName, 'io');
    final warnings = [
      for (final record in memory.records)
        if (record.message.startsWith('DARAVEL_ENGINE=native: '))
          record.message,
    ];
    expect(warnings, [
      allOf(
        contains('the native library could not be loaded'),
        contains('There is one for Linux with glibc'),
        endsWith('Serving with dart:io.'),
      ),
    ]);
    expect((await _send(server.port!, _getClose('/hello'))).body, 'Hello');
  });

  test("a library whose Dart API does not initialize: dart:io", () async {
    final (server, memory) = await serve(
      'native',
      transport: NativeTransport(
        unavailable: () => null,
        bindAdapter: (_, _, _, _) async =>
            throw StateError('relic_native: Dart_InitializeApiDL failed (1)'),
      ),
    );
    expect(server.engineName, 'io');
    expect(
      memory.records.map((record) => record.message),
      contains(contains('the native library could not start')),
    );
  });

  group('what dartisan doctor asks', () {
    test('info names the package, the backend and the machine', () {
      final info = NativeTransport().info;
      expect(info.package, 'daravel_native');
      expect(info.version, daravelVersion);
      expect(info.backend, 'relic_native');
      expect(info.backendVersion, startsWith('>='));
      expect(info.platform, contains('_'));
      if (Platform.isLinux) {
        expect(info.platform, matches(RegExp(r'^linux_\w+, glibc 2\.\d+$')));
      }
    });

    test('unavailableReason loads the library, and a server starts after '
        'it as before', () async {
      final transport = NativeTransport();
      expect(await transport.unavailableReason(), isNull);
      expect(await transport.unavailableReason(), isNull);
      final (server, _) = await serve('native', transport: transport);
      expect(server.engineName, 'native');
      expect((await _send(server.port!, _getClose('/hello'))).body, 'Hello');
    });

    test('unavailableReason leaves nothing open: the isolate that asked '
        'ends', () async {
      final ended = ReceivePort();
      addTearDown(ended.close);
      final isolate = await Isolate.spawn(
        _askWhetherItLoads,
        null,
        onExit: ended.sendPort,
        onError: ended.sendPort,
      );
      addTearDown(() => isolate.kill(priority: Isolate.immediate));
      expect(
        await ended.first.timeout(const Duration(seconds: 20)),
        isNull,
        reason: 'an error, or the isolate runs on',
      );
    });

    test('unavailableReason says what the start would warn of', () async {
      expect(
        await NativeTransport(unavailable: () => 'glibc 2.17 is older.')
            .unavailableReason(),
        'glibc 2.17 is older.',
      );
      expect(
        await NativeTransport(
          unavailable: () => null,
          bindAdapter: (_, _, _, _) async =>
              throw UnsupportedError('no native library'),
        ).unavailableReason(),
        contains('the native library could not be loaded'),
      );
    });

    test('a machine without the IPv4 loopback address: the library loads '
        'and binds the IPv6 one', () async {
      try {
        await (await ServerSocket.bind(
          InternetAddress.loopbackIPv6,
          0,
        )).close();
      } on SocketException {
        markTestSkipped('This machine has no IPv6 loopback address');
        return;
      }
      final asked = <InternetAddress>[];
      expect(
        await NativeTransport(
          unavailable: () => null,
          bindAdapter: (address, port, group, options) {
            asked.add(address);
            if (address == InternetAddress.loopbackIPv4) {
              throw const SocketException('relic_native could not bind');
            }
            return rn.NativeAdapter.bind(
              address,
              port: port,
              group: group,
              options: options,
            );
          },
        ).unavailableReason(),
        isNull,
      );
      expect(asked, [
        InternetAddress.loopbackIPv4,
        InternetAddress.loopbackIPv6,
      ]);
    });

    test('a library that binds no address is not said to work', () async {
      await expectLater(
        NativeTransport(
          unavailable: () => null,
          bindAdapter: (_, _, _, _) async =>
              throw const SocketException('relic_native could not bind'),
        ).unavailableReason(),
        throwsA(isA<SocketException>()),
      );
    });
  });

  group('the wire', () {
    test('the same header fields as dart:io, plus Date; Content-Type as '
        'the response has it, without a charset added', () async {
      final (io, _) = await serve('io');
      final (native, _) = await serve('native');
      for (final path in ['/hello', '/json', '/csv', '/teapot']) {
        final a = await _send(io.port!, _getClose(path));
        final b = await _send(native.port!, _getClose(path));
        expect(b.code, a.code, reason: path);
        expect(b.body, a.body, reason: path);
        expect(b.headers.keys.toSet(), {
          ...a.headers.keys,
          'date',
        }, reason: path);
        for (final name in a.headers.keys) {
          expect(b.headers[name], a.headers[name], reason: '$path $name');
        }
      }
      expect(
        (await _send(native.port!, _getClose('/csv'))).headers['content-type'],
        'text/csv',
      );
      expect(
        (await _send(native.port!, _getClose('/json'))).headers['content-type'],
        'application/json',
      );
    });

    test('reason phrases are relic_native\'s', () async {
      final (io, _) = await serve('io');
      final (native, _) = await serve('native');
      expect(
        (await _send(io.port!, _getClose('/teapot'))).status,
        'HTTP/1.1 418 Status 418',
      );
      expect(
        (await _send(native.port!, _getClose('/teapot'))).status,
        'HTTP/1.1 418 ',
      );
    });

    test('HTTP/1.0 is answered HTTP/1.1 with Connection: close (dart:io '
        'answers HTTP/1.0)', () async {
      final (native, _) = await serve('native');
      final reply = await _send(native.port!, 'GET /hello HTTP/1.0\r\n\r\n');
      expect(reply.status, 'HTTP/1.1 200 OK');
      expect(reply.headers['connection'], 'close');
      expect(reply.body, 'Hello');
    });

    test('HTTP/1.0 that asks for keep-alive keeps its connection', () async {
      final (native, _) = await serve('native');
      final reply = await _send(
        native.port!,
        'GET /hello HTTP/1.0\r\nConnection: keep-alive\r\n\r\n'
        'GET /hello HTTP/1.0\r\n\r\n',
      );
      expect('Hello'.allMatches(reply.raw), hasLength(2));
      expect(reply.raw, contains('connection: keep-alive'));
    });

    test('a response field value with DEL is an error of the handler: a 500 '
        '(dart:io sends it)', () async {
      final (native, memory) = await serve('native');
      final reply = await _send(native.port!, _getClose('/del'));
      expect(reply.code, 500);
      expect(native.writeFailures, 0);
      expect(
        memory.records.map((record) => record.message),
        isNot(contains(startsWith('Failed to write response'))),
      );
    });
  });

  group('targets and fields relic_native refuses itself', () {
    for (final (label, raw) in [
      ('a target with a fragment', 'GET /hello#part HTTP/1.1\r\n'),
      ('OPTIONS *', 'OPTIONS * HTTP/1.1\r\n'),
      ('a target in authority form', 'CONNECT x:443 HTTP/1.1\r\n'),
      ('a Host with an empty port', 'GET /hello HTTP/1.1\r\nHost: x:\r\n'),
    ]) {
      test(
        '$label: its 400, and the connection carries the next request',
        () async {
          final (native, _) = await serve('native');
          final reply = await _send(
            native.port!,
            '${raw.contains('Host:') ? raw : '${raw}Host: x\r\n'}\r\n'
            'GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n',
          );
          expect(reply.status, 'HTTP/1.1 400 Bad Request');
          expect(reply.raw, endsWith('Hello'));
        },
      );
    }

    test('its 400 to a body it streams (over 1 MiB): the connection carries '
        'the next request', () async {
      final (native, _) = await serve('native');
      final socket = await Socket.connect('127.0.0.1', native.port!);
      addTearDown(socket.destroy);
      final replies = _Replies(socket);
      const length = 2 << 20;
      socket.write(
        'POST /echo HTTP/1.1\r\nHost: x:\r\nContent-Length: $length\r\n\r\n'
        '${'a' * length}GET /hello HTTP/1.1\r\nHost: x\r\n\r\n',
      );
      await replies.until('Hello');
      expect(replies.text, startsWith('HTTP/1.1 400 Bad Request'));
    });

    test('a transfer coding spelt Chunked is a chunked body: 411 by default, '
        'and read with HTTP_NATIVE_CHUNKED_BODIES=true', () async {
      final (native, _) = await serve('native');
      final reply = await _send(
        native.port!,
        'POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: Chunked\r\n'
        '\r\n3\r\nabc\r\n0\r\n\r\nGET /hello HTTP/1.1\r\nHost: x\r\n\r\n',
      );
      expect(reply.status, 'HTTP/1.1 411 Length Required');
      expect(reply.closed, isTrue);
      expect(reply.raw, isNot(contains('Hello')));
      final (chunked, _) = await serve(
        'native',
        transport: NativeTransport(chunkedBodies: true),
      );
      final read = await _send(
        chunked.port!,
        'POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: Chunked\r\n'
        'Connection: close\r\n\r\n3\r\nabc\r\n0\r\n\r\n',
      );
      expect(read.status, 'HTTP/1.1 200 OK');
      expect(read.body, '3');
    });

    test('an Expect other than 100-continue: its 417, and the connection '
        'closes (dart:io routes it)', () async {
      final (native, _) = await serve('native');
      final reply = await _send(
        native.port!,
        'POST /echo HTTP/1.1\r\nHost: x\r\nExpect: something\r\n'
        'Content-Length: 3\r\n\r\nabc',
      );
      expect(reply.status, 'HTTP/1.1 417 Expectation Failed');
      expect(reply.closed, isTrue);
    });
  });

  group('methods', () {
    test('the nine standard methods reach the application', () async {
      final (native, _) = await serve('native');
      for (final method in [
        'GET',
        'HEAD',
        'POST',
        'PUT',
        'DELETE',
        'PATCH',
        'OPTIONS',
        'TRACE',
        'CONNECT',
      ]) {
        final reply = await _send(
          native.port!,
          '$method /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n'
          'Content-Length: 0\r\n\r\n',
        );
        // A route answers GET and HEAD; the rest is Daravel's 405 (or
        // 200 for OPTIONS), never relic_native's empty 400.
        expect(reply.code, isNot(400), reason: method);
        expect(
          reply.headers['allow'] ?? 'GET',
          contains('GET'),
          reason: method,
        );
      }
    });

    test('any other method, and a method in lowercase, is relic_native\'s '
        '400 with no body, and the connection closes', () async {
      final (native, memory) = await serve('native');
      for (final method in ['PURGE', 'QUERY', 'get']) {
        final reply = await _send(
          native.port!,
          '$method /hello HTTP/1.1\r\nHost: x\r\n\r\n',
        );
        expect(reply.status, 'HTTP/1.1 400 Bad Request', reason: method);
        expect(reply.headers['content-length'], '0', reason: method);
        expect(reply.headers['connection'], 'close', reason: method);
        expect(reply.closed, isTrue, reason: method);
      }
      expect(_server(memory), isEmpty);
    });
  });

  group('header limits', () {
    test("under 16 KiB, Daravel's limits and its 431 apply, logged as on "
        'dart:io', () async {
      final (native, memory) = await serve(
        'native',
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'native',
          maxHeaderBytes: 4096,
        ),
      );
      final reply = await _send(
        native.port!,
        _getClose('/hello', ['X-Big: ${'a' * 5000}']),
      );
      expect(reply.status, 'HTTP/1.1 431 Request Header Fields Too Large');
      expect(jsonDecode(reply.body), {
        'message': 'Request Header Fields Too Large',
      });
      expect(reply.headers['connection'], 'close');
      expect(
        _server(memory),
        contains(startsWith('Request headers too large: ')),
      );
    });

    test("past relic_native's 16 KiB of head or 128 fields: its own 431, "
        'with no body and no log line', () async {
      final (native, memory) = await serve('native');
      final big = await _send(
        native.port!,
        _getClose('/hello', ['X-Big: ${'a' * 17000}']),
      );
      expect(big.status, 'HTTP/1.1 431 Request Header Fields Too Large');
      expect(big.body, isEmpty);
      expect(big.closed, isTrue);
      final many = await _send(
        native.port!,
        _getClose('/hello', [for (var i = 0; i < 130; i++) 'X-$i: 1']),
      );
      expect(many.code, 431);
      expect(_server(memory), isEmpty);
    });
  });

  group('request framing', () {
    const followUp = 'GET /hello HTTP/1.1\r\nHost: x\r\n\r\n';
    String post(String fields, [String body = '']) =>
        'POST /echo HTTP/1.1\r\nHost: x\r\n$fields\r\n$body';
    const chunked = '3\r\nabc\r\n0\r\n\r\n';

    for (final (label, raw) in [
      (
        'a request whose transfer coding does not end in chunked',
        post('Transfer-Encoding: chunked, gzip\r\n', chunked),
      ),
      (
        'a request whose transfer coding is identity',
        post('Transfer-Encoding: identity\r\n'),
      ),
      (
        'a request that names chunked in two fields',
        post(
          'Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n',
          chunked,
        ),
      ),
      (
        'a request that names chunked twice in one field',
        post('Transfer-Encoding: chunked, chunked\r\n', chunked),
      ),
      (
        'a request with a transfer coding and a length',
        post('Transfer-Encoding: chunked\r\nContent-Length: 3\r\n', chunked),
      ),
      ('a length with a sign', post('Content-Length: +3\r\n', 'abc')),
      ('a negative length', post('Content-Length: -1\r\n')),
      ('a length of 2^63', post('Content-Length: 9223372036854775808\r\n')),
      ('a length of 2^53', post('Content-Length: 9007199254740992\r\n')),
      (
        'two different lengths',
        post('Content-Length: 3\r\nContent-Length: 4\r\n', 'abcd'),
      ),
    ]) {
      test('$label is refused with 400, and the request after it on the '
          'connection is never served', () async {
        final (native, memory) = await serve('native');
        final reply = await _send(native.port!, raw + followUp);
        expect(reply.code, 400, reason: reply.raw);
        expect(reply.closed, isTrue);
        expect(reply.raw, isNot(contains('Hello')));
        expect(reply.raw, isNot(contains('\r\n\r\n3')));
      });
    }

    test('a chunked request body is refused with 411 by default, as '
        "Daravel's JSON, and the request after it is never served", () async {
      final (native, memory) = await serve('native');
      final reply = await _send(
        native.port!,
        post('Transfer-Encoding: chunked\r\n', chunked) + followUp,
      );
      expect(reply.status, 'HTTP/1.1 411 Length Required');
      expect(reply.body, '{"message":"Length Required"}');
      expect(reply.headers['connection'], 'close');
      expect(reply.closed, isTrue);
      expect(reply.raw, isNot(contains('Hello')));
      expect(
        memory.records.map((record) => record.message),
        contains(startsWith('Malformed request refused with 411')),
      );
    });

    test('with HTTP_NATIVE_CHUNKED_BODIES=true a chunked body is read, and '
        'the connection carries the next request', () async {
      final (native, _) = await serve(
        'native',
        transport: NativeTransport.fromEnv(
          Env.fromMap(const {'HTTP_NATIVE_CHUNKED_BODIES': 'true'}),
        ),
      );
      final socket = await Socket.connect('127.0.0.1', native.port!);
      addTearDown(socket.destroy);
      final replies = _Replies(socket);
      socket.write(post('Transfer-Encoding: chunked\r\n', chunked) + followUp);
      await replies.until('Hello');
      expect(replies.text, startsWith('HTTP/1.1 200 OK'));
      expect(replies.text, contains('\r\n\r\n3HTTP/1.1 200 OK'));
    });

    test('with HTTP_NATIVE_CHUNKED_BODIES=true a chunked body that does not '
        'decode is a 400, as dart:io reports it, and the connection '
        'closes; the request after it is never served', () async {
      final (native, _) = await serve(
        'native',
        transport: NativeTransport.fromEnv(
          Env.fromMap(const {'HTTP_NATIVE_CHUNKED_BODIES': 'true'}),
        ),
      );
      final reply = await _send(
        native.port!,
        post('Transfer-Encoding: chunked\r\n', '5\r\nhelloXX0\r\n\r\n') +
            followUp,
      );
      expect(reply.status, 'HTTP/1.1 400 Bad Request');
      expect(jsonDecode(reply.body), {'message': 'Malformed request body.'});
      expect(reply.headers['connection'], 'close');
      expect(reply.closed, isTrue);
      expect(reply.raw, isNot(contains('Hello')));
    });

    test('the settings come from the environment', () {
      final defaults = NativeTransport.fromEnv(Env.fromMap(const {}));
      expect(defaults.chunkedBodies, isFalse);
      expect(defaults.inlineBody, 1 << 20);
      expect(defaults.maxConnections, 0);
      final set = NativeTransport.fromEnv(
        Env.fromMap(const {
          'HTTP_NATIVE_CHUNKED_BODIES': 'true',
          'HTTP_NATIVE_INLINE_BODY': '0',
          'HTTP_NATIVE_MAX_CONNECTIONS': '1000',
        }),
      );
      expect(set.chunkedBodies, isTrue);
      expect(set.inlineBody, 0);
      expect(set.maxConnections, 1000);
      expect(() => NativeTransport(inlineBody: -1), throwsArgumentError);
    });

    test('more than 64 isolates share one server, each bound as a worker '
        'isolate binds it', () async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close();
      final listeners = <ServerTransportListener>[];
      addTearDown(() async {
        for (final listener in listeners) {
          await listener.forceClose();
        }
      });
      for (var i = 0; i < 70; i++) {
        listeners.add(
          await NativeTransport().bind(
            // What the supervisor gives a worker: one isolate, shared port.
            ServeOptions(
              host: '127.0.0.1',
              port: port,
              isolates: 1,
              shared: true,
              handleSignals: false,
            ),
            (_) {},
          ),
        );
      }
      expect({for (final listener in listeners) listener.port}, {port});
    });

    test("relic_native's options: a slot for every isolate, the "
        'inline body under HTTP_MAX_BODY, the connection cap, the listen '
        'queue of dart:io', () async {
      final seen = <rn.NativeOptions>[];
      Future<Never> capture(
        InternetAddress address,
        int port,
        String? group,
        rn.NativeOptions options,
      ) async {
        seen.add(options);
        throw UnsupportedError('captured');
      }

      for (final maxBody in [null, 4096]) {
        await serve(
          'native',
          transport: NativeTransport(
            maxConnections: 500,
            unavailable: () => null,
            bindAdapter: capture,
          ),
          options: ServeOptions(
            host: '127.0.0.1',
            port: 0,
            handleSignals: false,
            engine: 'native',
            maxBodyBytes: maxBody,
          ),
        );
      }
      expect(seen.map((options) => options.reactorCapacity), [1024, 1024]);
      expect(seen.map((options) => options.maxInlineBody), [1 << 20, 4096]);
      expect(seen.map((options) => options.maxConnections), [500, 500]);
      expect(seen.map((options) => options.backlog), [4096, 4096]);
    });
  });

  test("the application's print goes where it goes on dart:io; relic's own "
      'log lines, which hold the path and query, are dropped', () async {
    final printed = <String>[];
    final (native, _) = await runZoned(
      () => serve('native'),
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => printed.add(line),
      ),
    );
    final reply = await _send(native.port!, _getClose('/print'));
    expect(reply.body, 'printed');
    // A Host relic refuses itself, which it logs.
    final refused = await _send(
      native.port!,
      'GET /hello?signature=secret HTTP/1.1\r\nHost: app.example:\r\n'
      'Connection: close\r\n\r\n',
    );
    expect(refused.code, 400);
    expect(printed, ['printed by the route']);
  });

  group('bodies', () {
    test("a declared length past HTTP_MAX_BODY: Daravel's 413 at once, "
        'and the connection closes, the body never sent', () async {
      final (native, _) = await serve(
        'native',
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'native',
          maxBodyBytes: 1024,
        ),
      );
      final reply = await _send(
        native.port!,
        'POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: ${64 << 20}\r\n'
        '\r\nabc',
      );
      expect(reply.code, 413);
      expect(jsonDecode(reply.body), containsPair('message', isA<String>()));
      expect(reply.headers['connection'], 'close');
      expect(reply.closed, isTrue);
    });

    for (final expect100 in [false, true]) {
      test('a declared length past HTTP_MAX_BODY whose body has not '
          'arrived${expect100 ? ', with Expect: 100-continue,' : ''}: the 413 '
          'at once, and the connection closes', () async {
        final (native, _) = await serve(
          'native',
          options: const ServeOptions(
            host: '127.0.0.1',
            port: 0,
            handleSignals: false,
            engine: 'native',
            maxBodyBytes: 1024,
          ),
        );
        final socket = await Socket.connect('127.0.0.1', native.port!);
        addTearDown(socket.destroy);
        final replies = _Replies(socket);
        final stopwatch = Stopwatch()..start();
        socket.write(
          'POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: ${64 << 20}\r\n'
          '${expect100 ? 'Expect: 100-continue\r\n' : ''}\r\n',
        );
        await replies.until('too large."\n}');
        // The answer waits for nothing of the body.
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
        expect(replies.text, contains('HTTP/1.1 413 '));
        expect(replies.text, contains('\r\nconnection: close\r\n'));
        await replies.closed.timeout(const Duration(seconds: 5));
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 4)));
      });
    }

    for (final (label, path, status) in [
      ('a redirect', '/redirect', 302),
      ('an empty 202', '/accepted', 202),
    ]) {
      test('$label to a client still sending a body it leaves unread: the '
          'answer is read, without a reset', () async {
        final (native, _) = await serve('native');
        for (var round = 1; ; round++) {
          final socket = await Socket.connect('127.0.0.1', native.port!);
          addTearDown(socket.destroy);
          // relic_native reads on for one second behind its answer. The client
          // sends for half of that, or a busy machine might take longer.
          final watch = Stopwatch()..start();
          final ended = Stopwatch();
          final received = BytesBuilder();
          Object? readError;
          final closed = Completer<void>();
          socket.listen(
            received.add,
            onError: (Object error) {
              readError = error;
              if (!closed.isCompleted) closed.complete();
            },
            onDone: () {
              ended.start();
              if (!closed.isCompleted) closed.complete();
            },
          );
          const size = 10 << 20;
          Object? writeError;
          try {
            socket.write(
              'POST $path HTTP/1.1\r\nHost: x\r\nContent-Length: $size\r\n\r\n',
            );
            final chunk = List<int>.filled(64 << 10, 0x61);
            for (
              var sent = 0;
              sent < size && ended.elapsedMilliseconds < 500;
              sent += chunk.length
            ) {
              socket.add(chunk);
              await socket.flush();
            }
          } on SocketException catch (error) {
            writeError = error;
          }
          await closed.future.timeout(const Duration(seconds: 10));
          if ((readError ?? writeError) != null &&
              watch.elapsedMilliseconds > 1000 &&
              round < 5) {
            // The second was over: the machine held the client up.
            continue;
          }
          expect(readError, isNull, reason: 'no reset reading');
          expect(writeError, isNull, reason: 'no reset writing');
          expect(
            latin1.decode(received.takeBytes()),
            startsWith('HTTP/1.1 $status '),
          );
          break;
        }
      });
    }

    for (final engine in ['io', 'native']) {
      test('$engine: a client that sends its whole body before it reads, and '
          'a large answer that leaves the body unread: relic_native reads no '
          'more of the body while it writes the answer', () async {
        final (server, _) = await serve(engine);
        final socket = await Socket.connect('127.0.0.1', server.port!);
        addTearDown(socket.destroy);
        const size = 32 << 20;
        socket.write(
          'POST /ignore-large HTTP/1.1\r\nHost: x\r\n'
          'Content-Length: $size\r\n\r\n',
        );
        socket.add(Uint8List(size));
        // Nothing is read before the last byte is sent.
        final sent = socket.flush().then((_) => true);
        if (engine == 'native') {
          // It waits for the client to read, for 30 seconds at most.
          Object? error;
          final wasSent = await sent
              .timeout(const Duration(seconds: 2), onTimeout: () => false)
              .catchError((Object e) {
                error = e;
                return false;
              }, test: (_) => Platform.isWindows);
          sent.ignore();
          if (!Platform.isWindows) {
            expect(wasSent, isFalse);
            return;
          }
          // Seen on Windows in CI: the client got rid of its body all the
          // same, or was cut off while it sent. Whether it then gets its answer
          // is not known yet, so this only tells what came.
          var received = 0;
          await socket
              .forEach((chunk) => received += chunk.length)
              .timeout(const Duration(seconds: 10))
              .catchError((Object e) => error ??= e);
          markTestSkipped(
            'On Windows: body ${wasSent ? 'sent' : 'not sent'}, $received '
            'bytes of the answer, more than $size expected, error: $error',
          );
          return;
        }
        await sent.timeout(const Duration(seconds: 10));
        final received = await socket
            .fold(0, (length, chunk) => length + chunk.length)
            .timeout(const Duration(seconds: 10));
        expect(received, greaterThan(size));
      });

      test('$engine: a body that stalls, unread, does not cut the answer '
          'being streamed', () async {
        final (server, _) = await serve(
          engine,
          options: ServeOptions(
            host: '127.0.0.1',
            port: 0,
            handleSignals: false,
            engine: engine,
            requestTimeout: const Duration(seconds: 1),
          ),
        );
        final reply = await _send(
          server.port!,
          'POST /ignore-ticks HTTP/1.1\r\nHost: x\r\n'
          'Content-Length: ${2 << 20}\r\n\r\nabc',
        );
        expect(reply.body, contains('tick 11'));
      });
    }

    test('a header that cannot be written, on a request whose streamed body '
        "is unread: the handler's 500", () async {
      final (native, _) = await serve('native');
      const size = 2 << 20;
      final reply = await _send(
        native.port!,
        'POST /del HTTP/1.1\r\nHost: x\r\nContent-Length: $size\r\n\r\n'
        '${'a' * size}',
      );
      expect(reply.code, 500);
      expect(native.writeFailures, 0);
    });

    for (final engine in ['io', 'native']) {
      test('$engine: a streamed answer that was read already is a failed '
          'write, and the connection closes', () async {
        final (server, _) = await serve(engine);
        for (final (i, path) in ['/read-twice', '/read-twice?sized'].indexed) {
          final reply = await _send(
            server.port!,
            'GET $path HTTP/1.1\r\nHost: x\r\n\r\n',
          );
          expect(reply.closed, isTrue, reason: 'not left waiting');
          expect(server.inFlight, 0);
          expect(server.writeFailures, i + 1);
        }
      });
    }

    test('a streamed answer that was read already, after a stop gave its '
        'connection up: the request ends, without an uncaught error', () async {
      final (native, log) = await serve('native');
      final socket = await Socket.connect('127.0.0.1', native.port!);
      addTearDown(socket.destroy);
      socket.listen((_) {}, onError: (Object _) {});
      socket.write('GET /read-twice?late HTTP/1.1\r\nHost: x\r\n\r\n');
      await entered.future;
      await native.stop(force: true);
      release.complete();
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (native.inFlight != 0) {
        if (DateTime.now().isAfter(deadline)) {
          fail('the request never ended: ${log.records.map((r) => r.message)}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(log.hasLogged(LogLevel.error, 'Uncaught'), isFalse);
    });

    test('a response that streams the request body back ends, without a '
        'reset', () async {
      final (native, _) = await serve('native');
      final socket = await Socket.connect('127.0.0.1', native.port!);
      addTearDown(socket.destroy);
      final received = BytesBuilder();
      Object? readError;
      final closed = Completer<void>();
      socket.listen(
        received.add,
        onError: (Object error) {
          readError = error;
          if (!closed.isCompleted) closed.complete();
        },
        onDone: () {
          if (!closed.isCompleted) closed.complete();
        },
      );
      final stopwatch = Stopwatch()..start();
      socket.write(
        'POST /pipe HTTP/1.1\r\nHost: x\r\nContent-Length: ${2 << 20}\r\n'
        '\r\n${'p' * (2 << 20)}',
      );
      await closed.future.timeout(const Duration(seconds: 10));
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(readError, isNull, reason: 'no reset');
      expect(latin1.decode(received.takeBytes()), startsWith('HTTP/1.1 200'));
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (native.inFlight != 0) {
        if (DateTime.now().isAfter(deadline)) fail('the request never ended');
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });

    test('a body under the inline limit and a streamed one are read '
        'whole', () async {
      final (native, _) = await serve('native');
      for (final size in [10, 2 << 20]) {
        final reply = await _send(
          native.port!,
          'POST /echo HTTP/1.1\r\nHost: x\r\nConnection: close\r\n'
          'Content-Length: $size\r\n\r\n${'a' * size}',
        );
        expect(reply.body, '$size');
      }
    });

    test('a streamed body the application leaves unread closes the '
        'connection after the response, as dart:io does', () async {
      final (native, _) = await serve('native');
      final socket = await Socket.connect('127.0.0.1', native.port!);
      addTearDown(socket.destroy);
      final replies = _Replies(socket);
      socket.write(
        'POST /ignore HTTP/1.1\r\nHost: x\r\nContent-Length: ${2 << 20}\r\n'
        '\r\n${'a' * (2 << 20)}',
      );
      await replies.closed.timeout(const Duration(seconds: 5));
      expect(replies.text, contains('\r\nconnection: close\r\n'));
      expect(replies.text, endsWith('ignored'));
    });

    test('a streamed body the application reads to its end keeps the '
        'connection', () async {
      final (native, _) = await serve('native');
      final socket = await Socket.connect('127.0.0.1', native.port!);
      addTearDown(socket.destroy);
      final replies = _Replies(socket);
      // Past the 1 MiB read before the route: it streams to /echo.
      for (var i = 1; i <= 3; i++) {
        socket.write(
          'POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: ${2 << 20}\r\n'
          '\r\n${'a' * (2 << 20)}',
        );
        await replies.until('${2 << 20}', times: i);
      }
      expect(replies.text, isNot(contains('connection: close')));
      expect(replies.text.split('HTTP/1.1 200 OK').length, 4);
    });

    test(
      'a body under the inline limit, unread, keeps the connection',
      () async {
        final (native, _) = await serve('native');
        final socket = await Socket.connect('127.0.0.1', native.port!);
        addTearDown(socket.destroy);
        final replies = _Replies(socket);
        for (var i = 0; i < 20; i++) {
          socket.write(
            'POST /ignore HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n'
            '\r\n${'a' * 1000}',
          );
          await replies.until('ignored', times: i + 1);
        }
      },
    );

    test('Expect: 100-continue gets 100 Continue from relic_native before '
        'the application runs (dart:io sends none)', () async {
      final (native, _) = await serve('native');
      final socket = await Socket.connect('127.0.0.1', native.port!);
      addTearDown(socket.destroy);
      final replies = _Replies(socket);
      socket.write(
        'POST /echo HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\n'
        'Content-Length: 3\r\nConnection: close\r\n\r\n',
      );
      await replies.until('HTTP/1.1 100 Continue\r\n\r\n');
      socket.write('abc');
      await replies.until('\r\n\r\n3');
    });
  });

  test('a WebSocket handshake is answered 501 at once, with a warning that '
      'says to serve it with dart:io', () async {
    final (native, memory) = await serve('native');
    final reply = await _send(
      native.port!,
      'GET /socket HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n'
      'Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n'
      'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n',
    );
    expect(reply.status, 'HTTP/1.1 501 Not Implemented');
    expect(jsonDecode(reply.body), {'message': 'Not Implemented'});
    expect(reply.closed, isTrue);
    expect(
      _server(memory),
      contains(startsWith('The native engine does not serve WebSockets')),
    );
  });

  test('HTTP_MAX_QUEUE_DELAY: a request that was read when the loop had been '
      'behind for too long gets 503 with Retry-After, and the connection is '
      'kept', () async {
    final (native, _) = await serve(
      'native',
      options: const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: 'native',
        maxQueueDelay: Duration(milliseconds: 100),
      ),
    );
    // In flight, so the lag is measured.
    final slow = _send(native.port!, _getClose('/slow'));
    await entered.future;
    final socket = await Socket.connect('127.0.0.1', native.port!);
    addTearDown(socket.destroy);
    final replies = _Replies(socket);
    socket.write(_get('/hello', const [], false));
    await replies.until('Hello');
    // The request is sent, and the loop held before it can be read: for longer
    // than a burst may take, also if a timer comes before it, of which a late
    // one counts for a quarter.
    final raw = await RawSocket.connect('127.0.0.1', native.port!);
    addTearDown(raw.close);
    final refused = BytesBuilder();
    raw.listen((event) {
      if (event == RawSocketEvent.read) refused.add(raw.read()!);
    });
    raw.write(latin1.encode(_get('/hello', const [], false)));
    sleep(const Duration(seconds: 2));
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (refused.isEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final reply = _Reply(latin1.decode(refused.takeBytes()), closed: false);
    expect(reply.code, 503);
    expect(reply.headers['retry-after'], isIn(['1', '2', '3']));
    expect(reply.headers['connection'], isNot('close'));
    expect(reply.body, '{"message":"Service Unavailable"}');
    expect(native.shedRequests, 1);
    release.complete();
    expect((await slow).body, 'slow');
  });

  group('the drain', () {
    test('a request in flight is answered with Connection: close; one '
        'that arrives in the grace too; then the port is closed', () async {
      final (native, _) = await serve(
        'native',
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'native',
          // A machine that halts must not end it before the late request.
          drainGrace: Duration(seconds: 1),
        ),
      );
      final port = native.port!;
      final slow = _send(port, _get('/slow', const [], false));
      await entered.future;
      final stopped = native.stop();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final late = await _send(port, _get('/hello', const [], false));
      expect(late.body, 'Hello');
      expect(late.headers['connection'], 'close');
      expect(late.closed, isTrue);
      release.complete();
      final first = await slow;
      expect(first.body, 'slow');
      expect(first.headers['connection'], 'close');
      expect(first.closed, isTrue);
      await stopped.timeout(const Duration(seconds: 5));
      await expectLater(
        Socket.connect('127.0.0.1', port),
        throwsA(isA<SocketException>()),
      );
    });

    test('an idle keep-alive connection is closed by the drain', () async {
      final (native, _) = await serve(
        'native',
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'native',
          drainGrace: Duration(milliseconds: 50),
        ),
      );
      final socket = await Socket.connect('127.0.0.1', native.port!);
      addTearDown(socket.destroy);
      final replies = _Replies(socket);
      socket.write(_get('/hello', const [], false));
      await replies.until('Hello');
      await native.stop().timeout(const Duration(seconds: 5));
      await replies.closed.timeout(const Duration(seconds: 5));
    });

    test('the shutdown timeout bounds a request that never ends', () async {
      final (native, memory) = await serve(
        'native',
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'native',
          drainGrace: Duration(milliseconds: 50),
          shutdownTimeout: Duration(milliseconds: 500),
        ),
      );
      final slow = _send(native.port!, _getClose('/slow'));
      await entered.future;
      await native.stop().timeout(const Duration(seconds: 5));
      expect(
        _server(memory),
        contains('Shutdown timeout reached; closing remaining connections.'),
      );
      release.complete();
      expect((await slow).closed, isTrue);
    });
  });
}

/// The messages [memory] holds.
List<String> _server(MemoryHandler memory) => [
  for (final record in memory.records)
    if (!record.message.startsWith('Daravel server listening')) record.message,
];

String _getClose(String path, [List<String> headers = const []]) =>
    _get(path, headers, true);

String _get(String path, List<String> headers, bool close) =>
    'GET $path HTTP/1.1\r\nHost: x\r\n'
    '${[...headers, if (close) 'Connection: close'].map((h) => '$h\r\n').join()}'
    '\r\n';

final class _Reply {
  _Reply(this.raw, {required this.closed});

  final String raw;

  /// Whether the server closed the connection.
  final bool closed;

  String get _head => raw.split('\r\n\r\n').first;

  String get status => _head.split('\r\n').first;

  int get code => int.parse(status.split(' ')[1]);

  Map<String, String> get headers => {
    for (final line in _head.split('\r\n').skip(1))
      line.substring(0, line.indexOf(':')).toLowerCase(): line
          .substring(line.indexOf(':') + 1)
          .trim(),
  };

  String get body {
    final at = raw.indexOf('\r\n\r\n');
    return at < 0 ? '' : raw.substring(at + 4);
  }
}

/// Sends [raw] and reads what comes back until the server closes the
/// connection, or until nothing has come for a while.
Future<_Reply> _send(int port, String raw) async {
  final socket = await Socket.connect('127.0.0.1', port);
  socket.add(latin1.encode(raw));
  final received = BytesBuilder();
  final done = Completer<bool>();
  Timer? quiet;
  void arm() {
    quiet?.cancel();
    quiet = Timer(const Duration(seconds: 3), () {
      if (!done.isCompleted) done.complete(false);
    });
  }

  arm();
  socket.listen(
    (bytes) {
      received.add(bytes);
      arm();
    },
    onDone: () {
      if (!done.isCompleted) done.complete(true);
    },
    onError: (Object _) {
      if (!done.isCompleted) done.complete(true);
    },
  );
  final closed = await done.future;
  quiet?.cancel();
  socket.destroy();
  return _Reply(latin1.decode(received.takeBytes()), closed: closed);
}

/// What one connection receives, for tests that send more than once.
final class _Replies {
  _Replies(Socket socket) {
    socket.listen(
      (bytes) {
        _text.write(latin1.decode(bytes));
        _check();
      },
      onDone: _end,
      // A reset: the server closed under a body still being sent.
      onError: (Object _) => _end(),
    );
    // The same reset, as the write side sees it.
    socket.done.then<void>((_) {}, onError: (Object _) {});
  }

  void _end() {
    if (!_closed.isCompleted) _closed.complete();
  }

  final _text = StringBuffer();
  final _closed = Completer<void>();
  final _waiting = <(String, int, Completer<void>)>[];

  Future<void> get closed => _closed.future;

  /// What was received so far.
  String get text => _text.toString();

  /// Completes once what was received contains [text] [times] times.
  Future<void> until(String text, {int times = 1}) {
    final completer = Completer<void>();
    _waiting.add((text, times, completer));
    _check();
    return completer.future.timeout(const Duration(seconds: 5));
  }

  void _check() {
    final text = _text.toString();
    _waiting.removeWhere((entry) {
      if (entry.$1.allMatches(text).length >= entry.$2) {
        entry.$3.complete();
        return true;
      }
      return false;
    });
  }
}

Future<void> _askWhetherItLoads(void _) async {
  final reason = await NativeTransport().unavailableReason();
  if (reason != null) {
    throw StateError(reason);
  }
}
