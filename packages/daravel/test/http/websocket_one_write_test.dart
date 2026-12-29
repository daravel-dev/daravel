import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/src/http/graceful_server_socket.dart';
import 'package:daravel/src/http/request_framing.dart';
import 'package:daravel/src/http/websocket_guard.dart';
import 'package:test/test.dart';

import 'support/websocket_counts.dart';
import 'support/written_socket.dart';

/// A message of a WebSocket is one write, so one packet when it fits in one:
/// `dart:io` hands on the header of a frame and its payload as two chunks, and
/// the server's sockets send without delay (`TCP_NODELAY`).
void main() {
  tearDown(expectWebSocketCountsReleased);

  late GracefulServerSocket listener;
  late HttpServer server;
  late List<int> sizes;
  late CompressionOptions compression;
  late FutureOr<void> Function(WebSocket socket) serve;

  setUp(() async {
    sizes = [];
    compression = CompressionOptions.compressionOff;
    listener = await GracefulServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      wrap: (connection) =>
          RequestFramingSocket(WrittenSocket(connection, sizes)),
    );
    server = HttpServer.listenOn(listener);
    server.listen((request) async {
      // As ServerEngine does it.
      final guard = WebSocketGuard(
        const WebSocketGuardLimits(
          maxMessageBytes: 1 << 20,
          maxBufferedBytes: 1 << 20,
        ),
      );
      final socket = await WebSocketTransformer.upgrade(
        guard.wrap(request),
        compression: compression,
      );
      guard.attach(socket);
      sizes.clear(); // The handshake is not what is counted.
      await serve(socket);
    });
  });

  tearDown(() async {
    await server.close(force: true);
    await listener.close();
  });

  /// What a client hears until the server closes.
  Future<List<Object?>> heard() async {
    final client = await WebSocket.connect(
      'ws://127.0.0.1:${listener.port}/',
      compression: compression,
    );
    try {
      return await client.toList().timeout(const Duration(seconds: 20));
    } finally {
      await client.close();
    }
  }

  test('a message is one write, whatever the length of its header', () async {
    // Two bytes of header up to 125 bytes of payload, four from 126 on.
    final messages = <Object>[
      'x',
      'a' * 125,
      'b' * 126,
      Uint8List(1200)..fillRange(0, 1200, 7),
      'c' * 9000,
    ];
    serve = (socket) async {
      messages.forEach(socket.add);
      await socket.close(WebSocketStatus.normalClosure, 'bye');
    };
    expect(await heard(), messages);
    // The last one is the close frame: a code and a reason of three letters.
    expect(sizes, [2 + 1, 2 + 125, 4 + 126, 4 + 1200, 4 + 9000, 2 + 2 + 3]);
  });

  test('a compressed message is one write', () async {
    compression = CompressionOptions.compressionDefault;
    serve = (socket) async {
      socket
        ..add('d' * 4000)
        ..add('e' * 4000);
      await socket.close();
    };
    expect(await heard(), ['d' * 4000, 'e' * 4000]);
    // Two messages and the close frame.
    expect(sizes, hasLength(3));
  });

  test('messages around the longest one that is joined arrive whole', () async {
    final random = Random(20261229);
    final messages = [
      for (final length in [
        0,
        WebSocketGuard.joinedBytes - 5,
        WebSocketGuard.joinedBytes - 4,
        WebSocketGuard.joinedBytes - 3,
        1,
        65535,
        65536,
        200000,
        0,
        3,
      ])
        Uint8List.fromList([
          for (var i = 0; i < length; i++) random.nextInt(256),
        ]),
    ];
    serve = (socket) async {
      messages.forEach(socket.add);
      await socket.close();
    };
    expect(await heard(), messages);
    // The payload of a frame that is too long for it is not copied.
    expect(sizes, [
      2,
      WebSocketGuard.joinedBytes - 1,
      WebSocketGuard.joinedBytes,
      ...[4, WebSocketGuard.joinedBytes - 3],
      3,
      ...[4, 65535],
      ...[10, 65536],
      ...[10, 200000],
      2,
      5,
      2, // The close frame.
    ]);
  });
}
