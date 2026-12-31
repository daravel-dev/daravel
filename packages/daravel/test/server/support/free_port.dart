import 'dart:io';
import 'dart:math';

import 'package:test/test.dart';

/// A port for a server the test starts next, free now; with [count], as many
/// from it on (one a process, and one more for each that a swap starts).
///
/// It stays the caller's until the test ends (in a `setUpAll`, until the last
/// of its tests does): nobody listens on the ports of a swap before it
/// begins, and a test beside this one that looked for free ports meanwhile
/// took them. What looks here holds the UDP port of the same number as well,
/// which no server of a test wants, and the system gives that to one process
/// only.
///
/// Picked below every ephemeral range (Linux 32768+, macOS and Windows
/// 49152+). A port from `bind(0)` comes from that range, which the OS
/// also hands out to every other `bind(0)` and as the source port of
/// outgoing connections; with the test files running in parallel, one of
/// them took such a port after it was closed here and before the
/// workers bound it ("Address already in use", errno 98).
///
/// Each port of [range] is tried once: where none will do, as one reserved by
/// the system, that is the error, with what the system said last.
Future<int> freePort([
  int count = 1,
  ({int from, int to}) range = (from: 20000, to: 32000),
]) async {
  final candidates = [
    for (var port = range.from; port <= range.to - count; port++) port,
  ]..shuffle(Random());
  SocketException? last;
  for (final port in candidates) {
    final sockets = <ServerSocket>[];
    final held = <RawDatagramSocket>[];
    var isFree = false;
    try {
      for (var i = port; i < port + count; i++) {
        held.add(
          await RawDatagramSocket.bind(
            InternetAddress.loopbackIPv4,
            i,
            reuseAddress: false,
          ),
        );
        sockets.add(await ServerSocket.bind(InternetAddress.loopbackIPv4, i));
      }
      isFree = true;
    } on SocketException catch (error) {
      // Taken: try another.
      last = error;
    } finally {
      for (final socket in sockets) {
        await socket.close();
      }
      if (!isFree) {
        for (final socket in held) {
          socket.close();
        }
      }
    }
    if (isFree) {
      addTearDown(() {
        for (final socket in held) {
          socket.close();
        }
      });
      return port;
    }
  }
  throw StateError(
    'No $count free ports in a row from ${range.from} to ${range.to}, for TCP '
    'and UDP: $last',
  );
}
