import 'dart:io';
import 'dart:math';

/// A port that is free now, for a server the test starts next; with [count],
/// as many from it on (one a process).
///
/// Picked below every ephemeral range (Linux 32768+, macOS and Windows
/// 49152+). A port from `bind(0)` comes from that range, which the OS
/// also hands out to every other `bind(0)` and as the source port of
/// outgoing connections; with the test files running in parallel, one of
/// them took such a port after it was closed here and before the
/// workers bound it ("Address already in use", errno 98). The pairs in
/// process_supervisor_test.dart come from the same range.
Future<int> freePort([int count = 1]) async {
  final random = Random();
  while (true) {
    final port = 20000 + random.nextInt(12000);
    final sockets = <ServerSocket>[];
    try {
      for (var i = 0; i < count; i++) {
        sockets.add(
          await ServerSocket.bind(InternetAddress.loopbackIPv4, port + i),
        );
      }
      return port;
    } on SocketException {
      // Taken: try another.
    } finally {
      for (final socket in sockets) {
        await socket.close();
      }
    }
  }
}
