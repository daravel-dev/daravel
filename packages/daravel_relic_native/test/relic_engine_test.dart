// The transport interface is experimental (#762).
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_relic_native/daravel_relic_native.dart';
import 'package:test/test.dart';

/// The relic engine on real sockets (#762): what it answers where
/// `dart:io` and relic_native differ, each next to what `dart:io` does.
void main() {
  final unavailable = relicUnavailableReason();
  if (unavailable != null) {
    test('the relic engine', () {}, skip: 'Not on this machine: $unavailable');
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
    final registered = transport ?? RelicTransport();
    ServerTransport.register(registered);
    addTearDown(() => ServerTransport.unregister(registered.name));
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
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

  test('withRelicEngine() registers the engine DARAVEL_ENGINE=relic '
      'selects, and the start says it is experimental', () async {
    expect(RelicTransport().name, 'relic');
    final (server, memory) = await serve('relic');
    expect(server.engineName, 'relic');
    expect(
      memory.records.map((record) => record.message),
      contains(
        'Daravel server listening on http://127.0.0.1:${server.port} '
        '(relic engine, experimental)',
      ),
    );
    final reply = await _send(server.port!, _getClose('/hello'));
    expect(reply.status, 'HTTP/1.1 200 OK');
    expect(reply.body, 'Hello');
  });

  test('where the library cannot run, one warning and dart:io', () async {
    final (server, memory) = await serve(
      'relic',
      transport: RelicTransport(unavailable: () => 'glibc 2.17 is older.'),
    );
    expect(server.engineName, 'io');
    expect(
      memory.records.map((record) => record.message),
      contains(
        'DARAVEL_ENGINE=relic: glibc 2.17 is older. Serving with '
        'dart:io.',
      ),
    );
    expect((await _send(server.port!, _getClose('/hello'))).body, 'Hello');
  });

  test('a library that does not load (a build by dart compile exe, musl, '
      '32-bit): one warning and dart:io', () async {
    final (server, memory) = await serve(
      'relic',
      transport: RelicTransport(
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
        if (record.message.startsWith('DARAVEL_ENGINE=relic: ')) record.message,
    ];
    expect(warnings, [
      allOf(
        contains('relic_native could not load its library'),
        contains('dart build cli'),
        endsWith('Serving with dart:io.'),
      ),
    ]);
    expect((await _send(server.port!, _getClose('/hello'))).body, 'Hello');
  });

  test("a library whose Dart API does not initialize: dart:io", () async {
    final (server, memory) = await serve(
      'relic',
      transport: RelicTransport(
        unavailable: () => null,
        bindAdapter: (_, _, _, _) async =>
            throw StateError('relic_native: Dart_InitializeApiDL failed (1)'),
      ),
    );
    expect(server.engineName, 'io');
    expect(
      memory.records.map((record) => record.message),
      contains(contains('relic_native could not start')),
    );
  });

  group('the wire', () {
    test('the same header fields as dart:io, plus Date; Content-Type as '
        'the response has it, without a charset added', () async {
      final (io, _) = await serve('io');
      final (native, _) = await serve('relic');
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
      final (native, _) = await serve('relic');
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
      final (native, _) = await serve('relic');
      final reply = await _send(native.port!, 'GET /hello HTTP/1.0\r\n\r\n');
      expect(reply.status, 'HTTP/1.1 200 OK');
      expect(reply.headers['connection'], 'close');
      expect(reply.body, 'Hello');
    });
  });

  group('methods', () {
    test('the nine standard methods reach the application', () async {
      final (native, _) = await serve('relic');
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
      final (native, memory) = await serve('relic');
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
        'relic',
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'relic',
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
      final (native, memory) = await serve('relic');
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

  group('bodies', () {
    test("a declared length past HTTP_MAX_BODY: Daravel's 413 at once, "
        'and the connection closes, the body never sent', () async {
      final (native, _) = await serve(
        'relic',
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'relic',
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

    test('a body under the inline limit and a streamed one are read '
        'whole', () async {
      final (native, _) = await serve('relic');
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
      final (native, _) = await serve('relic');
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

    test(
      'a body under the inline limit, unread, keeps the connection',
      () async {
        final (native, _) = await serve('relic');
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
      final (native, _) = await serve('relic');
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
    final (native, memory) = await serve('relic');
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
      contains(startsWith('The relic engine does not serve WebSockets')),
    );
  });

  group('the drain', () {
    test('a request in flight is answered with Connection: close; one '
        'that arrives in the grace too; then the port is closed', () async {
      final (native, _) = await serve(
        'relic',
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'relic',
          drainGrace: Duration(milliseconds: 300),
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
        'relic',
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'relic',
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
        'relic',
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'relic',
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
