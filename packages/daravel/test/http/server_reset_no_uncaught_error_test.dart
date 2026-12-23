import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/engine.dart';

/// Makes [socket]'s close reset the connection (`SO_LINGER` on, for 0
/// seconds), as a client that crashes or a proxy that drops it does.
void _resetOnClose(Socket socket) {
  // `struct linger` is two ints, and two unsigned shorts on Windows, where
  // `SO_LINGER` is 0x80 as on macOS; it is 13 on Linux.
  final linger = Platform.isWindows
      ? (ByteData(4)
          ..setUint16(0, 1, Endian.host)
          ..setUint16(2, 0, Endian.host))
      : (ByteData(8)
          ..setInt32(0, 1, Endian.host)
          ..setInt32(4, 0, Endian.host));
  socket.setRawOption(
    RawSocketOption(
      RawSocketOption.levelSocket,
      Platform.isLinux ? 13 : 0x80,
      linger.buffer.asUint8List(),
    ),
  );
}

/// A client that resets the connection while the server writes to it (a
/// WebSocket route, a server-sent events response) leaves no uncaught
/// error behind: a socket whose `done` future nobody hears carries the
/// reset out as one, which the server logs as an error (#893 found that
/// gap in the Redis client).
void main() {
  late Application app;
  late ServerEngine engine;
  late MemoryHandler log;

  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          web: (router) => router
            ..ws('/flood', (socket, request) async {
              socket.listen((_) {}, onError: (Object _) {});
              for (var i = 0; i < 200 && socket.closeCode == null; i++) {
                socket.add('m$i' * 100);
                await Future<void>.delayed(const Duration(milliseconds: 5));
              }
            }, compress: false)
            ..ws('/leak', (socket, request) async {
              // The positive control: an error nobody hears, as an unheard
              // `done` of a reset socket would leave.
              unawaited(
                Future<void>.error(
                  const SocketException('Connection reset by peer'),
                ),
              );
              socket.listen((_) {}, onError: (Object _) {});
              await socket.done;
            }, compress: false)
            ..get(
              '/sse',
              (request) => Response.sse(
                Stream.periodic(
                  const Duration(milliseconds: 5),
                  (i) => 'e$i',
                ).take(200),
              ),
            ),
        )
        .create();
    await app.boot();
    engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(handlers: [log = MemoryHandler()]),
    );
    await engine.start();
  });

  tearDown(() async {
    await engine.stop();
    await app.shutdown();
  });

  List<String> errors() => [
    for (final record in log.records)
      if (record.level.index >= LogLevel.error.index)
        '${record.message} ${record.context} ${record.error}',
  ];

  /// Connects to [path], waits for the server's first bytes and a few more
  /// writes, then resets the connection; [times] over.
  Future<void> resetDuring(String path, {int times = 20}) async {
    final request = path == '/sse'
        ? 'GET /sse HTTP/1.1\r\nHost: x\r\nAccept: text/event-stream\r\n\r\n'
        : 'GET $path HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n'
              'Connection: Upgrade\r\n'
              'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
              'Sec-WebSocket-Version: 13\r\n\r\n';
    for (var i = 0; i < times; i++) {
      final client = await Socket.connect(
        InternetAddress.loopbackIPv4,
        engine.port!,
      );
      client.write(request);
      final answered = Completer<void>();
      client.listen((_) {
        if (!answered.isCompleted) {
          answered.complete();
        }
      }, onError: (Object _) {});
      await answered.future.timeout(const Duration(seconds: 5));
      // The server writes on meanwhile, so its socket's sink is under way
      // when the reset comes.
      await Future<void>.delayed(const Duration(milliseconds: 30));
      _resetOnClose(client);
      client.destroy();
    }
    // What the resets leave reaches the log by now.
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }

  test('the control: an error nobody hears in a WebSocket route is logged '
      'as one, so the tests below would see a reset left unheard', () async {
    if (dartIoOnly('relic_native does not serve WebSockets') case final why?) {
      markTestSkipped(why);
      return;
    }
    await resetDuring('/leak', times: 1);
    expect(errors(), contains(contains('Connection reset by peer')));
  });

  test('a WebSocket route the client resets while it writes leaves no '
      'error', () async {
    if (dartIoOnly('relic_native does not serve WebSockets') case final why?) {
      markTestSkipped(why);
      return;
    }
    await resetDuring('/flood');
    expect(errors(), isEmpty);
  });

  test('a server-sent events response the client resets while it streams '
      'leaves no error', () async {
    await resetDuring('/sse');
    expect(errors(), isEmpty);
  });
}
