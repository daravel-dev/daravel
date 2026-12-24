import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/daravel_native.dart';
import 'package:test/test.dart';

import 'support/backend.dart';

/// Clients that go away in the middle, many at once, on the native engine
/// (#762): in the head, in a body read before the route, in one the route
/// streams, before the answer, and while the answer streams. Nothing of
/// them stays behind, and the other clients are answered throughout.
void main() {
  final unavailable = backendUnavailable();
  if (unavailable != null) {
    test('disconnects', () {}, skip: 'Not on this machine: $unavailable');
    return;
  }

  test('clients that go away in the middle leave no request, stream or '
      'connection behind, and the others are answered', () async {
    var streaming = 0;
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withNativeEngine()
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'HTTP_NATIVE_BACKEND': testBackend,
        })
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/hello', (request) => 'Hello');
            router.post(
              '/read',
              (request) async => '${(await request.bytes()).length}',
            );
            router.get('/slow', (request) async {
              await Future<void>.delayed(const Duration(milliseconds: 60));
              return 'slow';
            });
            // Without an end: only the client going ends it.
            router.get('/endless', (request) {
              late final Timer timer;
              // Never closed: the client going cancels it.
              // ignore: close_sinks
              final controller = StreamController<List<int>>();
              controller
                ..onListen = () {
                  streaming++;
                  timer = Timer.periodic(
                    const Duration(milliseconds: 2),
                    (_) => controller.add(Uint8List(4096)),
                  );
                }
                ..onCancel = () {
                  streaming--;
                  timer.cancel();
                };
              return Response(body: StreamBody(controller.stream));
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final log = MemoryHandler();
    final server = ServerEngine(
      app,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: 'native',
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [log]),
    );
    await server.start();
    addTearDown(() => server.stop(force: true));
    final port = server.port!;

    Future<String> hello() async {
      final socket = await Socket.connect('127.0.0.1', port);
      socket.write(
        'GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n',
      );
      final text = await utf8.decoder
          .bind(socket)
          .join()
          .timeout(const Duration(seconds: 10));
      socket.destroy();
      return text.split('\r\n\r\n').last;
    }

    /// Sends [raw], waits [time] and goes: with a reset, or with an
    /// orderly close.
    Future<void> leave(String raw, Duration time, {required bool reset}) async {
      final socket = await Socket.connect('127.0.0.1', port);
      final received = socket.listen((_) {}, onError: (Object _) {});
      socket.done.then<void>((_) {}, onError: (Object _) {}).ignore();
      if (reset && Platform.isLinux) {
        // SOL_SOCKET, SO_LINGER: on, 0 seconds.
        socket.setRawOption(
          RawSocketOption(
            1,
            13,
            Uint8List(8)..buffer.asByteData().setInt32(0, 1, Endian.host),
          ),
        );
      }
      socket.write(raw);
      await Future<void>.delayed(time);
      socket.destroy();
      await received.cancel();
    }

    String post(int length, int sent) =>
        'POST /read HTTP/1.1\r\nHost: x\r\nContent-Length: $length\r\n\r\n'
        '${'a' * sent}';
    final stages = [
      'GET /hello HTTP/1.1\r\nHos',
      post(1000, 10),
      // Past the 1 MiB read before the route: /read has it in hand.
      post(4 << 20, 200000),
      'GET /slow HTTP/1.1\r\nHost: x\r\n\r\n',
      'GET /endless HTTP/1.1\r\nHost: x\r\n\r\n',
    ];

    expect(await hello(), 'Hello');
    final open = _openConnections(server.port!);
    if (Platform.isLinux) {
      final held = await Socket.connect('127.0.0.1', server.port!);
      expect(_openConnections(server.port!), greaterThan(open));
      held.destroy();
    }
    for (var round = 0; round < 6; round++) {
      final leaving = [
        for (final raw in stages)
          for (final reset in [true, false])
            for (var i = 0; i < 4; i++)
              leave(raw, Duration(milliseconds: 10 + 5 * i), reset: reset),
      ];
      for (var i = 0; i < 5; i++) {
        expect(await hello(), 'Hello');
      }
      await Future.wait(leaving);
    }

    // relic_native reads on for a second after a refused request.
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while ((server.inFlight != 0 ||
            streaming != 0 ||
            _openConnections(server.port!) > open) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(server.inFlight, 0);
    expect(streaming, 0, reason: 'streamed answers still produced');
    expect(
      _openConnections(server.port!),
      lessThanOrEqualTo(open),
      reason: 'connections open',
    );
    expect(await hello(), 'Hello');
    expect([
      for (final record in log.records)
        if (record.level.index >= LogLevel.error.index) record.message,
    ], isEmpty);
    await server.stop().timeout(const Duration(seconds: 5));
  });
}

/// The connections to or from [port] a descriptor of this process holds;
/// 0 where `/proc` is not, so that check holds on Linux only. Of this port
/// alone: the test files beside this one open sockets in the same process.
int _openConnections(int port) {
  final table = File('/proc/self/net/tcp');
  if (!table.existsSync()) {
    return 0;
  }
  final hex = ':${port.toRadixString(16).toUpperCase().padLeft(4, '0')}';
  return table.readAsLinesSync().skip(1).where((line) {
    final fields = line.trim().split(RegExp(r'\s+'));
    // Not the listener (0A), nor one without a descriptor (inode 0).
    return (fields[1].endsWith(hex) || fields[2].endsWith(hex)) &&
        fields[3] != '0A' &&
        fields[9] != '0';
  }).length;
}
