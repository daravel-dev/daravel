import 'dart:io';
import 'dart:typed_data';

import 'package:daravel_mysql/src/wire/src/mysql_client/raw_socket_adapter.dart';
import 'package:test/test.dart';

import '../../../daravel/test/support/writes_in_parts.dart';

/// The socket of the driver on one that takes 64 KiB in a write, as on
/// Windows. The rest of it is in tls_security_test.dart.
void main() {
  late ServerSocket listener;
  setUp(() async {
    listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  });
  tearDown(() => listener.close());

  test('packets larger than a socket takes in one write arrive whole, in '
      'their order, and before the close', () async {
    final received = listener.first.then(
      (peer) => peer.fold(BytesBuilder(copy: false), (all, chunk) {
        return all..add(chunk);
      }),
    );
    final socket = WritesInParts(
      await RawSocket.connect(listener.address, listener.port),
    );
    final adapter = RawSocketAdapter(socket);
    final packets = [
      for (final (i, size) in [300000, 5, 65536, 65537, 0, 1000000].indexed)
        Uint8List(size)..fillRange(0, size, i + 1),
    ];
    packets.forEach(adapter.add);
    await adapter.close();
    final got = (await received.timeout(const Duration(seconds: 10)));
    expect(got.takeBytes(), packets.expand((packet) => packet));
    expect(socket.cut, greaterThan(20));
  });
}
