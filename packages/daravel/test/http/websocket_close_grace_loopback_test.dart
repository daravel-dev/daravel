import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/src/http/buffered_web_socket.dart';
import 'package:test/test.dart';

/// The close grace of a [BufferedWebSocket] over a real `dart:io` loopback
/// connection (#808): a client that reads late but steadily gets every
/// frame queued before the close, although draining them takes longer than
/// [BufferedWebSocket.closeGrace]. The fake clock of
/// `websocket_close_grace_test.dart` shows the rule; this shows the socket
/// keeps to it with the kernel's buffers in between.
void main() {
  test('a client that reads a steady 1 MB/s gets all of 11 MB queued before '
      'the close, past the ${BufferedWebSocket.closeGrace.inSeconds} s grace, '
      'then the close', () async {
    const frame = 60 << 10; // A 4-byte header: under 64 KiB.
    const frames = 180;
    const bytesPerSecond = 1000 * 1000;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final sinceClose = Stopwatch();
    final queued = Completer<BufferedWebSocket>();
    server.listen((request) async {
      final socket = BufferedWebSocket(
        await WebSocketTransformer.upgrade(request),
        maxBufferedBytes: 64 << 20,
      );
      for (var i = 0; i < frames; i++) {
        socket.add(Uint8List(frame));
      }
      sinceClose.start();
      queued.complete(socket);
      await socket.close(1000, 'bye');
    });

    final client = await RawSocket.connect(
      InternetAddress.loopbackIPv4,
      server.port,
    );
    addTearDown(client.close);
    // Read only when the timer below says so.
    client
      ..readEventsEnabled = false
      ..write(
        'GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n'
                'Connection: Upgrade\r\n'
                'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
                'Sec-WebSocket-Version: 13\r\n\r\n'
            .codeUnits,
      );
    final received = BytesBuilder(copy: false);
    final closed = Completer<void>();
    const closeFrame = [0x88, 5, 0x03, 0xE8, 0x62, 0x79, 0x65]; // 1000 bye
    var last = <int>[];
    final reading = Stopwatch()..start();
    final reader = Timer.periodic(const Duration(milliseconds: 10), (_) {
      final allowed =
          bytesPerSecond * reading.elapsedMicroseconds ~/ 1000000 -
          received.length;
      final data = allowed > 0 ? client.read(allowed) : null;
      if (data == null) {
        return;
      }
      received.add(data);
      last = [...last, ...data];
      last = last.sublist(last.length < 7 ? 0 : last.length - 7);
      if (!closed.isCompleted &&
          last.length == 7 &&
          [for (var i = 0; i < 7; i++) last[i] == closeFrame[i]]
              .every((same) => same)) {
        closed.complete();
      }
    });
    addTearDown(reader.cancel);

    // ignore: close_sinks (closed by the server's handler above)
    final socket = await queued.future;
    // What still waits once the grace, counted from the close, is over:
    // with nothing, the drain did not outlast it and shows nothing.
    await Future<void>.delayed(
      BufferedWebSocket.closeGrace + const Duration(seconds: 1),
    );
    final waiting = socket.bufferedBytes;
    await closed.future.timeout(const Duration(seconds: 20), onTimeout: () {});

    // The response head, then the frames and the close frame.
    final bytes = received.takeBytes();
    var at = 0;
    while (!(bytes[at] == 13 &&
        bytes[at + 1] == 10 &&
        bytes[at + 2] == 13 &&
        bytes[at + 3] == 10)) {
      at++;
    }
    at += 4;
    var binary = 0;
    int? closeCode;
    while (at + 4 <= bytes.length) {
      final opcode = bytes[at] & 0x0F;
      var length = bytes[at + 1] & 0x7F;
      at += 2;
      if (length == 126) {
        length = bytes[at] << 8 | bytes[at + 1];
        at += 2;
      }
      if (opcode == 2) {
        expect(length, frame);
        binary++;
      } else if (opcode == 8) {
        closeCode = bytes[at] << 8 | bytes[at + 1];
      }
      at += length;
    }
    expect(binary, frames, reason: 'every frame queued before the close');
    expect(closeCode, 1000);
    if (waiting == 0 && !Platform.isLinux) {
      markTestSkipped(
        "this platform's loopback buffers took the whole queue within "
        'the grace: the drain did not outlast it',
      );
      return;
    }
    expect(waiting, greaterThan(0), reason: 'the drain outlasted the grace');
    expect(sinceClose.elapsed, greaterThan(BufferedWebSocket.closeGrace));
  }, timeout: const Timeout(Duration(seconds: 40)));
}
