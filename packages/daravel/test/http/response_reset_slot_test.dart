import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/request_framing.dart';
import 'package:test/test.dart';

/// A client that resets its connection while its request is in flight: the
/// response cannot be written, and its slot is given back at once, so
/// `stop()` does not wait the whole `shutdownTimeout` for it (#958).
void main() {
  Future<void> resetWhileHandled(Response Function() answer) async {
    final clientGone = Completer<void>();
    final answered = Completer<void>();
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          api: (r) {
            r.get('/late', (_) async {
              await clientGone.future;
              // Long enough for dart:io to see the reset.
              await Future<void>.delayed(const Duration(milliseconds: 300));
              answered.complete();
              return answer();
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final engine = ServerEngine(
      app,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        shutdownTimeout: Duration(seconds: 20),
      ),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
    var stopped = false;
    addTearDown(() => stopped ? null : engine.stop(force: true));
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    socket.add(
      latin1.encode('GET /api/late HTTP/1.1\r\nHost: localhost\r\n\r\n'),
    );
    await socket.flush();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(engine.inFlight, 1);
    // A reset, not a FIN: SO_LINGER (SOL_SOCKET 1, option 13 on Linux) on,
    // for 0 seconds.
    socket.setRawOption(
      RawSocketOption(1, 13, Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0])),
    );
    socket.destroy();
    clientGone.complete();
    await answered.future.timeout(const Duration(seconds: 10));
    final released = Stopwatch()..start();
    while (engine.inFlight > 0 &&
        released.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(engine.inFlight, 0, reason: 'the slot is given back');
    final stopping = Stopwatch()..start();
    await engine.stop();
    stopped = true;
    // Well within shutdownTimeout (20 seconds): nothing is left to wait for.
    expect(stopping.elapsed, lessThan(const Duration(seconds: 5)));
  }

  test('a body held in memory', () async {
    await resetWhileHandled(() => Response.json({'ok': true}));
  }, skip: Platform.isLinux ? false : 'SO_LINGER option numbers of Linux');

  test('an empty body', () async {
    await resetWhileHandled(Response.noContent);
  }, skip: Platform.isLinux ? false : 'SO_LINGER option numbers of Linux');

  test('a streamed body', () async {
    await resetWhileHandled(
      () => Response.stream(
        Stream<List<int>>.fromIterable([
          utf8.encode('a' * 100),
          utf8.encode('b' * 100),
        ]),
        contentType: 'text/plain',
      ),
    );
  }, skip: Platform.isLinux ? false : 'SO_LINGER option numbers of Linux');

  /// A client that is slow to read but there: its response, stalled for
  /// longer than the check of a stalled write, is written whole.
  Future<void> readSlowly({required bool halfClose}) async {
    const size = 32 << 20;
    // Set once the last chunk was taken: the write is then nearly done.
    var allTaken = false;
    Stream<List<int>> body() async* {
      for (var i = 0; i < 128; i++) {
        yield Uint8List(size ~/ 128);
      }
      allTaken = true;
    }

    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          api: (r) {
            r.get(
              '/big',
              (_) => Response.stream(
                body(),
                contentType: 'application/octet-stream',
              ),
            );
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
    addTearDown(() => engine.stop(force: true));
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    var received = 0;
    final done = Completer<void>();
    final reading = socket.listen(
      (data) => received += data.length,
      onError: done.completeError,
      onDone: done.complete,
    )..pause();
    socket.add(
      latin1.encode(
        'GET /api/big HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n',
      ),
    );
    await socket.flush();
    if (halfClose) {
      // Only the sending half: the response is still read.
      unawaited(socket.close());
    }
    // Longer than two checks of a stalled write.
    await Future<void>.delayed(
      RequestFramingSocket.defaultStallCheck * 2 +
          const Duration(milliseconds: 500),
    );
    // Far more than the socket buffers hold: the write is still under way
    // after two checks.
    expect(allTaken, isFalse, reason: 'the write stalled');
    reading.resume();
    await done.future.timeout(const Duration(seconds: 10));
    await reading.cancel();
    socket.destroy();
    expect(received, greaterThan(size), reason: 'head and the whole body');
    expect(engine.writeFailures, 0);
  }

  test('a client that reads slowly', () => readSlowly(halfClose: false));

  test(
    'a client that reads slowly after closing its side',
    () => readSlowly(halfClose: true),
  );
}
