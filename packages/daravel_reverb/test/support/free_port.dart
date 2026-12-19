import 'dart:io';
import 'dart:math';

/// A port that is free now, for a server the test starts next.
///
/// Picked below every ephemeral range (Linux 32768+, macOS and Windows
/// 49152+). A port from `bind(0)` comes from that range, which the OS
/// also hands out to every other `bind(0)` and as the source port of
/// outgoing connections; with the test files running in parallel, one of
/// them can take such a port after it was closed here and before the
/// workers bind it ("Address already in use", errno 98). A copy of
/// packages/daravel/test/server/support/free_port.dart, since a `package:`
/// import reaches only another package's lib directory.
Future<int> freePort() async {
  final random = Random();
  while (true) {
    final port = 20000 + random.nextInt(12000);
    try {
      final socket = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        port,
      );
      await socket.close();
      return port;
    } on SocketException {
      // Taken: try another.
    }
  }
}
