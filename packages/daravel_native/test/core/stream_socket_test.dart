import 'dart:io';
import 'dart:typed_data';

import 'package:daravel_native/src/core/stream_socket.dart';
import 'package:test/test.dart';

import '../../../daravel/test/support/writes_in_parts.dart';

/// The `Socket` of a WebSocket on one that takes 64 KiB in a write, as on
/// Windows. On the socket of the core it is in core_border_test.dart.
void main() {
  test('what is larger than a socket takes in one write arrives whole, in '
      'its order, and before the end', () async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(listener.close);
    final received = listener.first.then(
      (peer) => peer.fold(BytesBuilder(copy: false), (all, chunk) {
        return all..add(chunk);
      }),
    );
    final raw = WritesInParts(
      await RawSocket.connect(listener.address, listener.port),
    );
    final socket = StreamSocket(raw);
    final frames = [
      for (final (i, size) in [300000, 5, 65536, 65537, 1000000].indexed)
        Uint8List(size)..fillRange(0, size, i + 1),
    ];
    frames.forEach(socket.add);
    await socket.close();
    final got = await received.timeout(const Duration(seconds: 10));
    expect(got.takeBytes(), frames.expand((frame) => frame));
    expect(raw.cut, greaterThan(20));
  });
}
