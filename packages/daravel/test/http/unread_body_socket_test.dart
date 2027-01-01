import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../http/support/engine.dart';
import '../http/support/raw_judge.dart';

/// A request whose body nothing reads (a 404, a 401 from middleware, a
/// 413 from the declared length, a handler that ignores it) is answered
/// without waiting for that body (#144). `dart:io` reads such a body in
/// full before it writes the response, with no timeout, so a client that
/// sent its body slowly, or never, held the response and the in-flight
/// slot for as long as it kept its socket open.
void main() {
  // More than the systems of both sides hold of it.
  const largeSize = 16 << 20;
  late Application app;
  late Completer<void> gate;
  late MemoryHandler log;

  setUp(() async {
    gate = Completer<void>();
    log = MemoryHandler();
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/ping', (request) => 'pong');
            router.post('/ignore', (request) => 'ignored');
            router.post(
              '/stream',
              (request) => Response.stream(
                Stream.value(utf8.encode('streamed')),
                contentType: 'text/plain',
              ),
            );
            router.post(
              '/sized',
              (request) => Response.stream(
                Stream.value(utf8.encode('streamed')),
                contentType: 'text/plain',
                contentLength: 8,
              ),
            );
            router.post(
              '/cut',
              (request) => Response.stream(() async* {
                yield utf8.encode('streamed');
                throw StateError('half way');
              }(), contentType: 'text/plain'),
            );
            // Fails once its client has the first of it.
            router.post(
              '/cut/held',
              (request) => Response.stream(() async* {
                yield utf8.encode('streamed');
                await gate.future;
                throw StateError('half way');
              }(), contentType: 'text/plain'),
            );
            router.post('/begun', (request) async {
              await for (final _ in request.bodyStream()) {
                break;
              }
              return 'enough';
            });
            router.post('/begun/stream', (request) async {
              await request.bodyStream().first;
              return Response.stream(
                Stream.value(utf8.encode('streamed')),
                contentType: 'text/plain',
              );
            });
            Stream<List<int>> large() => Stream.fromIterable([
              for (var i = 0; i < 256; i++) Uint8List(largeSize >> 8),
            ]);
            router.post('/begun/large', (request) async {
              await request.bodyStream().first;
              return Response.stream(large(), contentType: 'text/plain');
            });
            router.post('/begun/later', (request) async {
              final reading = StreamIterator(request.bodyStream());
              await reading.moveNext();
              return Response.stream(() async* {
                await reading.cancel();
                yield* large();
              }(), contentType: 'text/plain');
            });
            router.post(
              '/upstream',
              (request) => Response.stream(() async* {
                yield utf8.encode('streamed');
                throw const SocketException('upstream gone');
              }(), contentType: 'text/plain'),
            );
            // Answers 413, but not at once.
            router
                .post('/refused/held', (request) async {
                  try {
                    return '${(await request.bytes()).length}';
                  } finally {
                    await gate.future;
                  }
                })
                .bodyLimit(4);
            router.get('/block', (request) async {
              await gate.future;
              return 'released';
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    addTearDown(() {
      if (!gate.isCompleted) {
        gate.complete();
      }
    });
  });

  Future<ServerEngine> serve({int? maxInFlight}) async {
    final engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxInFlight: maxInFlight,
      ),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.warning, handlers: [log]),
    );
    await engine.start();
    addTearDown(engine.stop);
    return engine;
  }

  Future<void> waitFor(bool Function() condition, String what) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('$what within 10s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// Opens a connection, sends a `POST` declaring [declared] body bytes
  /// and sends only [sent] of them; the socket stays open.
  Future<Socket> stalledPost(
    ServerEngine engine,
    String path, {
    required int declared,
    int sent = 10,
  }) async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    socket
      ..write(
        'POST $path HTTP/1.1\r\nHost: localhost\r\n'
        'Accept: application/json\r\nContent-Length: $declared\r\n\r\n',
      )
      ..add(List<int>.filled(sent, 0x61));
    await socket.flush();
    return socket;
  }

  /// Everything the server sends until it closes the connection.
  Future<String> readUntilClosed(Socket socket) =>
      utf8.decoder.bind(socket).join().timeout(const Duration(seconds: 10));

  test('a 404 does not wait for a declared gigabyte', () async {
    final engine = await serve();
    final socket = await stalledPost(engine, '/missing', declared: 1 << 30);
    // The server answers and closes the connection while the client still
    // holds its end open, having sent 10 bytes.
    final reply = await readUntilClosed(socket);
    expect(reply, startsWith('HTTP/1.1 404'));
    await waitFor(() => engine.inFlight == 0, 'the slot is released');
  });

  test('a handler that ignores a stalled body answers at once', () async {
    if (dartIoOnly(
          'relic_native reads a body up to 1 MiB before the request reaches the route',
        )
        case final why?) {
      markTestSkipped(why);
      return;
    }
    final engine = await serve();
    final socket = await stalledPost(engine, '/ignore', declared: 1 << 20);
    final reply = await readUntilClosed(socket);
    expect(reply, startsWith('HTTP/1.1 200'));
    expect(reply, endsWith('ignored'));
    await waitFor(() => engine.inFlight == 0, 'the slot is released');
  });

  test('a streamed answer to a stalled body says that it is the last on its '
      'connection', () async {
    if (dartIoOnly(
          'relic_native reads a body up to 1 MiB before the request reaches the route',
        )
        case final why?) {
      markTestSkipped(why);
      return;
    }
    final engine = await serve();
    final socket = await stalledPost(engine, '/stream', declared: 1 << 20);
    final reply = await readUntilClosed(socket);
    expect(reply, startsWith('HTTP/1.1 200'));
    expect(reply, contains('streamed'));
    expect(reply.toLowerCase(), contains('\r\nconnection: close\r\n'));
  });

  test('a small stalled body is waited for briefly, then closed', () async {
    if (dartIoOnly(
          'relic_native reads a body up to 1 MiB before the request reaches the route',
        )
        case final why?) {
      markTestSkipped(why);
      return;
    }
    final engine = await serve();
    final socket = await stalledPost(engine, '/missing', declared: 100);
    // After ServerEngine.unreadBodyDrainTimeout (1 s); without the fix the
    // server never answers and the read times out.
    final reply = await readUntilClosed(socket);
    expect(reply, startsWith('HTTP/1.1 404'));
    await waitFor(() => engine.inFlight == 0, 'the slot is released');
  });

  test('a small body that arrives keeps the connection open', () async {
    final engine = await serve();
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    final replies = StringBuffer();
    final sawSecond = Completer<void>();
    socket.listen((data) {
      replies.write(utf8.decode(data));
      if ('HTTP/1.1'.allMatches(replies.toString()).length == 2 &&
          replies.toString().endsWith('pong') &&
          !sawSecond.isCompleted) {
        sawSecond.complete();
      }
    });
    final body = 'x' * 1024;
    socket.write(
      'POST /missing HTTP/1.1\r\nHost: localhost\r\n'
      'Accept: application/json\r\nContent-Length: ${body.length}\r\n\r\n'
      '$body',
    );
    await socket.flush();
    await waitFor(
      () =>
          replies.toString().startsWith('HTTP/1.1 404') &&
          replies.toString().contains('could not be found'),
      'the 404 arrives',
    );
    // Same connection: it was kept alive.
    socket.write('GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n');
    await socket.flush();
    await sawSecond.future.timeout(const Duration(seconds: 10));
    expect(replies.toString(), contains('HTTP/1.1 200'));
  });

  test('stalled bodies do not take the in-flight slots', () async {
    final engine = await serve(maxInFlight: 2);
    final stalled = [
      await stalledPost(engine, '/missing', declared: 1 << 30),
      await stalledPost(engine, '/missing', declared: 1 << 30),
    ];
    for (final socket in stalled) {
      expect(await readUntilClosed(socket), startsWith('HTTP/1.1 404'));
    }
    await waitFor(() => engine.inFlight == 0, 'the slots are released');
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final response = await (await client.getUrl(
      Uri.parse('http://127.0.0.1:${engine.port}/ping'),
    )).close();
    expect(response.statusCode, 200);
    await response.drain<void>();
    expect(engine.shedRequests, 0);
  });

  test('a shed POST is refused without waiting for its body', () async {
    final engine = await serve(maxInFlight: 1);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final held = client
        .getUrl(Uri.parse('http://127.0.0.1:${engine.port}/block'))
        .then((request) => request.close());
    await waitFor(() => engine.inFlight == 1, 'the slot is taken');
    final socket = await stalledPost(engine, '/ignore', declared: 1 << 30);
    final reply = await readUntilClosed(socket);
    expect(reply, startsWith('HTTP/1.1 503'));
    expect(engine.shedRequests, 1);
    gate.complete();
    await (await held).drain<void>();
  });

  /// Sends a `POST` of 8 MB to [path] as fast as the connection takes it, and
  /// gives what came back until the connection ended.
  Future<String> largePost(ServerEngine engine, String path) async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    final received = <int>[];
    final closed = Completer<void>();
    socket.listen(
      received.addAll,
      onError: (Object _) {
        if (!closed.isCompleted) {
          closed.complete();
        }
      },
      onDone: () {
        if (!closed.isCompleted) {
          closed.complete();
        }
      },
      cancelOnError: true,
    );
    const size = 8 << 20;
    socket.write(
      'POST $path HTTP/1.1\r\nHost: localhost\r\n'
      'Accept: application/json\r\nContent-Length: $size\r\n\r\n',
    );
    // The whole body, as fast as the connection takes it: the answer
    // is written while it still arrives, and the server must not reset the
    // connection before the client has read it.
    for (var sent = 0; sent < size; sent += 1 << 20) {
      socket.add(List<int>.filled(1 << 20, 0x61));
    }
    try {
      await socket.flush();
    } on SocketException {
      // The server closed its side after the response.
    }
    await closed.future.timeout(const Duration(seconds: 10));
    return utf8.decode(received, allowMalformed: true);
  }

  test('a client still sending a large body reads the response', () async {
    final engine = await serve();
    expect(await largePost(engine, '/missing'), startsWith('HTTP/1.1 404'));
    await waitFor(() => engine.inFlight == 0, 'the slot is released');
  });

  for (final (path, end) in const [
    ('/stream', '\r\n8\r\nstreamed\r\n0\r\n\r\n'),
    ('/sized', '\r\n\r\nstreamed'),
  ]) {
    test('and all of a streamed one: $path', () async {
      final engine = await serve();
      final reply = await largePost(engine, path);
      expect(reply, startsWith('HTTP/1.1 200'));
      expect(reply, endsWith(end));
      await waitFor(() => engine.inFlight == 0, 'the slot is released');
      expect(engine.writeFailures, 0);
      expect(log.records, isEmpty);
    });
  }

  test('a streamed answer that fails half way is told of, and has no orderly '
      'end, while the client still sends its body', () async {
    final engine = await serve();
    final reply = await largePost(engine, '/cut');
    expect(reply, isNot(endsWith('0\r\n\r\n')));
    await waitFor(() => engine.inFlight == 0, 'the slot is released');
    expect(engine.writeFailures, 1);
    expect(log.records.single.message, contains('half way'));
  });

  for (final (path, end) in const [
    ('/begun', 'enough'),
    ('/begun/stream', '\r\n8\r\nstreamed\r\n0\r\n\r\n'),
  ]) {
    test(
      'a handler that stops reading the body half way is heard: $path',
      () async {
        final engine = await serve();
        final reply = await largePost(engine, path);
        expect(reply, startsWith('HTTP/1.1 200'));
        expect(reply, endsWith(end));
        await waitFor(() => engine.inFlight == 0, 'the slot is released');
        expect(log.records, isEmpty);
      },
    );
  }

  for (final path in const ['/begun/large', '/begun/later']) {
    test('also by a client that reads nothing before it has sent all, where '
        'neither the body nor the answer has room: $path', () async {
      if (dartIoOnly('the library reads no body while it writes')
          case final why?) {
        markTestSkipped(why);
        return;
      }
      final engine = await serve();
      final heard = await RawPeer.run(engine.port!, [
        Send(
          utf8.encode(
            'POST $path HTTP/1.1\r\nHost: localhost\r\n'
            'Connection: close\r\nContent-Length: $largeSize\r\n\r\n',
          ),
        ),
        Send(Uint8List(largeSize)),
      ], readsLate: true);
      expect(heard.end, PeerEnd.closed);
      expect(
        Told.read(heard.bytes, 0, head: false, isOver: true),
        isA<Told>()
            .having((told) => told.isWhole, 'is whole', isTrue)
            .having((told) => told.body.length, 'length', largeSize),
      );
      await waitFor(() => engine.inFlight == 0, 'the slot is released');
      expect(log.records, isEmpty);
    });
  }

  test('a streamed answer whose own source loses a connection is told of: it '
      'is not the client that left', () async {
    final engine = await serve();
    final socket = await stalledPost(engine, '/upstream', declared: 10);
    final reply = await readUntilClosed(socket);
    expect(reply, isNot(endsWith('0\r\n\r\n')));
    await waitFor(() => engine.inFlight == 0, 'the slot is released');
    expect(engine.writeFailures, 1);
    expect(
      log.records.single.message,
      endsWith(': SocketException: upstream gone'),
    );
  });

  test('a client that leaves in the middle of a body that is refused, before '
      'its answer, is told of as that', () async {
    if (dartIoOnly('the library reads the body itself') case final why?) {
      markTestSkipped(why);
      return;
    }
    final engine = await serve();
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    socket.write(
      'POST /refused/held HTTP/1.1\r\nHost: localhost\r\n'
      'Transfer-Encoding: chunked\r\n\r\n8\r\ntoo much\r\n',
    );
    await socket.flush();
    await waitFor(() => engine.inFlight == 1, 'the handler runs');
    await socket.close();
    // dart:io ends such a connection, and only then the handler answers.
    expect(await readUntilClosed(socket), isEmpty);
    expect(engine.inFlight, 1);
    gate.complete();
    await waitFor(() => engine.inFlight == 0, 'the slot is released');
    expect(engine.writeFailures, 1);
    expect(engine.uncaughtErrors, 0);
    expect(
      log.records.single.message,
      endsWith(': SocketException: the client left before its answer'),
    );
  });

  for (final (path, end) in const [
    ('/cut/held', PeerEnd.reset),
    ('/stream', PeerEnd.closed),
  ]) {
    test('the end of the connection is that of an answer without a length to '
        'HTTP/1.0: $path', () async {
      if (Platform.isWindows && end == .reset
              ? 'Dart ends every connection in order on Windows'
              : dartIoOnly('the library closes the connection in order')
          case final why?) {
        markTestSkipped(why);
        return;
      }
      final engine = await serve();
      final heard = await RawPeer.run(
        engine.port!,
        [Send(utf8.encode('POST $path HTTP/1.0\r\nHost: localhost\r\n\r\n'))],
        isEnough: (got) {
          if (!gate.isCompleted && utf8.decode(got).endsWith('streamed')) {
            gate.complete();
          }
          return false;
        },
      );
      expect(heard.end, end);
      // Without this a connection that gave nothing at all would do.
      expect(utf8.decode(heard.bytes), endsWith('\r\n\r\nstreamed'));
    });
  }
}
