import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/in_time.dart';
import '../support/temp_directory.dart';
import 'support/engine.dart';

/// A body that goes over its limit while it is read (sent `chunked`, so no
/// `Content-Length` refuses it first) is answered with the same `413` as a
/// declared one, and the connection is closed after it. Before, the read
/// cancelled the body and dart:io closed the connection with no response.
void main() {
  const kib = 1 << 10;
  final message = const PayloadTooLargeHttpException().message;

  Future<ServerEngine> serve({
    Map<String, String> env = const {},
    List<Middleware> global = const [],
  }) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:', ...env})
        .withLogLevel(LogLevel.critical)
        .withMiddleware((m) => m.use(global))
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.post(
              '/echo',
              (request) async => {'length': (await request.bytes()).length},
            );
            router.post(
              '/input',
              (request) async => {'keys': (await request.all()).length},
            );
            router
                .post(
                  '/narrow',
                  (request) async => {'length': (await request.bytes()).length},
                )
                .bodyLimit(64 * kib);
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final engine = ServerEngine(
      app,
      ServeOptions.fromEnv(Env.fromMap(env), host: '127.0.0.1', port: 0),
      kernel: app.kernel,
      logger: Logger(minimumLevel: .critical),
    );
    await engine.start();
    addTearDown(engine.stop);
    return engine;
  }

  /// The longest a server was quiet before it answered or closed
  /// ([sendChunkedTo]), in one attempt of [timed].
  var silence = Duration.zero;

  /// Runs [body], in which no server may be quiet for three seconds.
  Future<void> timed(Future<Miss?> Function() body) => expectInTime(() async {
    silence = Duration.zero;
    return await body() ??
        late(silence, const Duration(seconds: 3), 'a quiet server');
  });

  /// What came back for [body] sent chunked to [path] on the server at
  /// [port], read until the server closes or goes quiet for 20 s, with
  /// whether it closed. A body that is [accepted] keeps its connection:
  /// there, until the answer is whole. Counted in [silence].
  Future<(String, bool)> sendChunkedTo(
    int port,
    String path,
    String type,
    List<int> body, {
    bool keepSending = false,
    bool accepted = false,
    void Function(int bytes)? onSent,
  }) async {
    final socket = await Socket.connect('127.0.0.1', port);
    final received = BytesBuilder();
    final closed = Completer<bool>();
    final since = Stopwatch()..start();
    void heard() {
      if (since.elapsed > silence) {
        silence = since.elapsed;
      }
      since.reset();
    }

    socket
        .timeout(
          const Duration(seconds: 20),
          onTimeout: (sink) {
            if (!closed.isCompleted) {
              closed.complete(false);
            }
            sink.close();
          },
        )
        .listen(
          (bytes) {
            heard();
            received.add(bytes);
            if (accepted &&
                !closed.isCompleted &&
                _isWhole(latin1.decode(received.toBytes()))) {
              closed.complete(false);
            }
          },
          onError: (Object _) {
            if (!closed.isCompleted) {
              heard();
              closed.complete(true);
            }
          },
          onDone: () {
            if (!closed.isCompleted) {
              heard();
              closed.complete(true);
            }
          },
          cancelOnError: true,
        );
    socket.write(
      'POST $path HTTP/1.1\r\nHost: localhost\r\nContent-Type: $type\r\n'
      'Transfer-Encoding: chunked\r\n\r\n',
    );
    const piece = 16 * kib;
    Future<void> chunk(List<int> bytes) async {
      socket
        ..write('${bytes.length.toRadixString(16)}\r\n')
        ..add(bytes)
        ..write('\r\n');
      // A server that stopped reading never lets the flush complete.
      await Future.any([socket.flush(), closed.future]);
      onSent?.call(bytes.length);
    }

    try {
      // Stops once the server closed (a flush may still be pending then).
      for (var at = 0; at < body.length && !closed.isCompleted; at += piece) {
        final end = at + piece < body.length ? at + piece : body.length;
        await chunk(body.sublist(at, end));
      }
      if (keepSending) {
        // A client that ignores the answer, and the server's end of the
        // connection, and streams on until the server resets it (or 5 s,
        // for a server that never does).
        final filler = Uint8List(piece);
        final gaveUp = Completer<void>();
        final timer = Timer(const Duration(seconds: 5), gaveUp.complete);
        try {
          while (!gaveUp.isCompleted) {
            socket
              ..write('${piece.toRadixString(16)}\r\n')
              ..add(filler)
              ..write('\r\n');
            await Future.any([socket.flush(), gaveUp.future]);
            if (!gaveUp.isCompleted) {
              onSent?.call(piece);
            }
          }
        } finally {
          timer.cancel();
        }
      } else if (!closed.isCompleted) {
        socket.write('0\r\n\r\n');
        await Future.any([socket.flush(), closed.future]);
      }
    } on SocketException {
      // The server closed the connection while the body was still going.
    }
    final byServer = await closed.future;
    socket.destroy();
    return (utf8.decode(received.takeBytes(), allowMalformed: true), byServer);
  }

  /// [sendChunkedTo] the server of [engine].
  Future<(String, bool)> sendChunked(
    ServerEngine engine,
    String path,
    String type,
    List<int> body, {
    bool accepted = false,
  }) => sendChunkedTo(engine.port!, path, type, body, accepted: accepted);

  void expect413(String reply, String reason) {
    expect(reply, startsWith('HTTP/1.1 413'), reason: reason);
    expect(reply.toLowerCase(), contains('connection: close'), reason: reason);
    final body = reply.substring(reply.indexOf('\r\n\r\n') + 4);
    expect(jsonDecode(body), {'message': message}, reason: reason);
  }

  test(
    'HTTP_MAX_BODY: 413, then the connection closes',
    () => timed(() async {
      final engine = await serve(env: {'HTTP_MAX_BODY': '${256 * kib}'});
      final (over, closed) = await sendChunked(
        engine,
        '/echo',
        'application/octet-stream',
        Uint8List(256 * kib + 1),
      );
      expect413(over, 'HTTP_MAX_BODY');
      expect(closed, isTrue);
      final (under, _) = await sendChunked(
        engine,
        '/echo',
        'application/octet-stream',
        Uint8List(256 * kib),
        accepted: true,
      );
      expect(under, startsWith('HTTP/1.1 200'));
      expect(under, endsWith('{"length":${256 * kib}}'));
      return null;
    }),
  );

  test(
    'BodyLimitsMiddleware: JSON, form and multipart',
    () => timed(() async {
      final engine = await serve(
        global: const [
          BodyLimitsMiddleware(json: 32 * kib, form: 32 * kib, other: 32 * kib),
        ],
      );
      final json = utf8.encode('{"pad":"${'a' * (32 * kib)}"}');
      expect413(
        (await sendChunked(engine, '/input', 'application/json', json)).$1,
        'json',
      );
      expect413(
        (await sendChunked(
          engine,
          '/input',
          'application/x-www-form-urlencoded',
          utf8.encode('pad=${'a' * (32 * kib)}'),
        )).$1,
        'form',
      );
      // Multipart is read as a stream (bodyStream), not buffered.
      const boundary = 'xyz';
      final multipart = utf8.encode(
        '--$boundary\r\nContent-Disposition: form-data; name="pad"\r\n\r\n'
        '${'a' * (32 * kib)}\r\n--$boundary--\r\n',
      );
      expect413(
        (await sendChunked(
          engine,
          '/input',
          'multipart/form-data; boundary=$boundary',
          multipart,
        )).$1,
        'multipart',
      );
      final small = utf8.encode('{"name":"x"}');
      expect(
        (await sendChunked(
          engine,
          '/input',
          'application/json',
          small,
          accepted: true,
        )).$1,
        startsWith('HTTP/1.1 200'),
      );
      return null;
    }),
  );

  test(
    "a route's bodyLimit",
    () => timed(() async {
      final engine = await serve();
      expect413(
        (await sendChunked(
          engine,
          '/narrow',
          'application/octet-stream',
          Uint8List(64 * kib + 1),
        )).$1,
        'bodyLimit',
      );
      return null;
    }),
  );

  test(
    'a body far over the limit: the client gets the 413',
    () => timed(() async {
      // Beyond what the server throws away before it answers
      // (Request.refusedBodyDiscardBytes), so the body is paused, answered,
      // and its rest read off after the answer.
      final engine = await serve(env: {'HTTP_MAX_BODY': '${64 * kib}'});
      for (var i = 0; i < 5; i++) {
        final (reply, closed) = await sendChunked(
          engine,
          '/echo',
          'application/octet-stream',
          Uint8List(2 << 20),
        );
        expect413(reply, 'round $i');
        expect(closed, isTrue, reason: 'round $i');
      }
      return null;
    }),
  );

  test('a client that keeps sending after the 413 is cut off, and the '
      'server goes on serving without growing', () async {
    if (dartIoOnly(
          'the server is a program of its own, which registers no other engine',
        )
        case final why?) {
      markTestSkipped(why);
      return;
    }
    // A server of its own (support/body_limit_server.dart), whose memory
    // only this test moves: the test process's own counts every test file
    // the runner runs beside this one.
    final lib = await Isolate.resolvePackageUri(
      Uri.parse('package:daravel/daravel.dart'),
    );
    final directory = Directory.systemTemp.createTempSync('daravel_body_');
    addTearDown(() => deleteTempDirectory(directory));
    final server = await Process.start(Platform.resolvedExecutable, [
      await compileProgram(
        File.fromUri(
          lib!.resolve('../test/http/support/body_limit_server.dart'),
        ).path,
        directory,
      ),
    ]);
    addTearDown(server.kill);
    server.stderr.drain<void>().ignore();
    final port = await server.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .firstWhere((line) => line.startsWith('PORT '))
        .then((line) => int.parse(line.substring(5)))
        .timeout(const Duration(seconds: 60));
    Future<int> rss() async {
      final client = HttpClient();
      try {
        final request = await client.get('127.0.0.1', port, '/rss');
        return int.parse(await utf8.decodeStream(await request.close()));
      } finally {
        client.close(force: true);
      }
    }

    // One request first, so the code the path needs is loaded.
    await timed(() async {
      final (first, _) = await sendChunkedTo(
        port,
        '/echo',
        'application/octet-stream',
        [1],
        accepted: true,
      );
      expect(first, startsWith('HTTP/1.1 200'));
      return null;
    });
    final before = await rss();
    var sent = 0;
    await timed(() async {
      final watch = Stopwatch()..start();
      for (var i = 0; i < 4; i++) {
        // Whether such a client still reads the 413 depends on when it reads:
        // the server stops reading after its linger and resets the
        // connection, as Go and nginx do. Not asserted here.
        final (_, closed) = await sendChunkedTo(
          port,
          '/echo',
          'application/octet-stream',
          Uint8List(64 * kib + 1),
          keepSending: true,
          onSent: (bytes) => sent += bytes,
        );
        expect(closed, isTrue, reason: 'closed by the server, round $i');
      }
      // Each connection lasts the server's linger (1 s) at most, not as long
      // as the client keeps sending.
      return late(watch.elapsed, const Duration(seconds: 10), 'four clients');
    });
    // What the clients sent after the 413 (as fast as loopback takes it,
    // for up to 1 s each) is thrown away, not kept. The server runs in a
    // process of its own, so only it moves this; the bound still follows
    // what the client sent (some 2 GB on loopback): a server that kept
    // every body grew by more than all of it.
    final grown = await rss() - before;
    // Printed always, for the distance to the bound on every system.
    print('after the 413: the server grew ${grown >> 20} MiB');
    expect(
      grown,
      lessThan((64 << 20) + sent ~/ 8),
      reason: 'RSS grew $grown bytes while the client sent $sent',
    );
    // The isolate is free: a normal request is answered at once.
    await timed(() async {
      final (ok, _) = await sendChunkedTo(
        port,
        '/echo',
        'application/octet-stream',
        Uint8List(10),
        accepted: true,
      );
      expect(ok, startsWith('HTTP/1.1 200'));
      return null;
    });
  }, timeout: const Timeout(Duration(minutes: 4)));
}

/// Whether [reply] holds all of an answer with a `Content-Length`.
bool _isWhole(String reply) {
  final end = reply.indexOf('\r\n\r\n');
  final length = RegExp(
    r'^content-length: (\d+)\r$',
    caseSensitive: false,
    multiLine: true,
  ).firstMatch(reply)?.group(1);
  return end >= 0 &&
      length != null &&
      reply.length >= end + 4 + int.parse(length);
}
