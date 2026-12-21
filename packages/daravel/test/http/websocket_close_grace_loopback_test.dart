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
  test('a client that reads a steady 1 MB/s past the '
      '${BufferedWebSocket.closeGrace.inSeconds} s grace gets every frame '
      'queued before the close, then the close', () async {
    const frame = 60 << 10; // A 4-byte header: under 64 KiB.
    const bytesPerSecond = 1000 * 1000;
    final check = BufferedWebSocket.closeGrace + const Duration(seconds: 1);
    // More than the client reads until [check] and the kernel's two socket
    // buffers can hold together, so frames still wait in the queue then.
    final total =
        bytesPerSecond * check.inSeconds + _kernelBuffers() + (8 << 20);
    final frames = total ~/ frame + 1;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final sinceClose = Stopwatch();
    final queued = Completer<BufferedWebSocket>();
    server.listen((request) async {
      final socket = BufferedWebSocket(
        await WebSocketTransformer.upgrade(request),
        maxBufferedBytes: frames * (frame + 4) + (1 << 20),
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
    final closed = Completer<Duration>();
    const closeFrame = [0x88, 5, 0x03, 0xE8, 0x62, 0x79, 0x65]; // 1000 bye
    var last = <int>[];
    var steady = true;
    final reading = Stopwatch()..start();
    final reader = Timer.periodic(const Duration(milliseconds: 10), (_) {
      // 1 MB/s until the check, then as fast as the socket gives.
      final allowed = steady
          ? bytesPerSecond * reading.elapsedMicroseconds ~/ 1000000 -
                received.length
          : 1 << 20;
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
        closed.complete(sinceClose.elapsed);
      }
    });
    addTearDown(reader.cancel);

    // ignore: close_sinks (closed by the server's handler above)
    final socket = await queued.future;
    // What still waits once the grace, counted from the close, is over:
    // with nothing, the drain did not outlast it and shows nothing.
    await Future<void>.delayed(check);
    final waiting = socket.bufferedBytes;
    steady = false;
    final closedAt = await closed.future.timeout(const Duration(seconds: 20));

    // The response head, then whole frames, the close frame last.
    final bytes = received.takeBytes();
    var at = 0;
    while (at + 4 <= bytes.length &&
        !(bytes[at] == 13 &&
            bytes[at + 1] == 10 &&
            bytes[at + 2] == 13 &&
            bytes[at + 3] == 10)) {
      at++;
    }
    expect(at + 4, lessThanOrEqualTo(bytes.length), reason: 'a response head');
    at += 4;
    var binary = 0;
    List<int>? close;
    while (at < bytes.length) {
      expect(close, isNull, reason: 'nothing after the close frame');
      expect(at + 2, lessThanOrEqualTo(bytes.length), reason: 'a whole header');
      final opcode = bytes[at] & 0x0F;
      var length = bytes[at + 1] & 0x7F;
      at += 2;
      if (length == 126) {
        expect(at + 2, lessThanOrEqualTo(bytes.length), reason: 'a length');
        length = bytes[at] << 8 | bytes[at + 1];
        at += 2;
      }
      expect(at + length, lessThanOrEqualTo(bytes.length), reason: 'a payload');
      if (opcode == 2) {
        expect(length, frame);
        binary++;
      } else {
        expect(opcode, 8, reason: 'binary frames, then the close');
        close = bytes.sublist(at, at + length);
      }
      at += length;
    }
    expect(binary, frames, reason: 'every frame queued before the close');
    expect(close, [0x03, 0xE8, 0x62, 0x79, 0x65], reason: '1000 bye');
    if (waiting == 0 && !Platform.isLinux) {
      markTestSkipped(
        "this platform's loopback buffers took the whole queue within "
        'the grace: the drain did not outlast it',
      );
      return;
    }
    expect(waiting, greaterThan(0), reason: 'the drain outlasted the grace');
    expect(closedAt, greaterThan(BufferedWebSocket.closeGrace));
  }, timeout: const Timeout(Duration(seconds: 60)));
}

/// The most the kernel's send and receive buffers of a TCP connection grow
/// to: Linux's `tcp_wmem` and `tcp_rmem` maxima, 16 MB elsewhere.
int _kernelBuffers() {
  if (!Platform.isLinux) {
    return 16 << 20;
  }
  int max(String name) => int.parse(
    File('/proc/sys/net/ipv4/$name')
        .readAsStringSync()
        .trim()
        .split(RegExp(r'\s+'))
        .last,
  );
  return max('tcp_rmem') + max('tcp_wmem');
}
