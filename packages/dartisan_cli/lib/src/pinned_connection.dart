import 'dart:async';
import 'dart:io';

import 'pinned_socket.dart';

/// A connection to [uri]'s port at the first of [addresses] that takes
/// it, with TLS over it for https (the certificate checked against
/// [uri]'s host): `localhost` is not looked up again, so the token goes
/// only to an address that was checked.
///
/// One deadline of [timeout] covers all TCP attempts and the TLS handshake;
/// the socket then ends with a [TimeoutException]. Cancelled, it ends with a
/// [SocketException] at once, as [ConnectionTask.cancel] promises.
Future<ConnectionTask<Socket>> pinnedConnection(
  Uri uri,
  List<InternetAddress> addresses, {
  required Duration timeout,
}) async {
  var cancelled = false;
  // Closing a socket does not end a TLS handshake on it: its future stays
  // pending. The connection ends with this one, at once.
  final cancellation = Completer<Never>();
  void Function()? cancelTcp;
  RawSocket? handshaking;

  void cancel() {
    if (cancelled) {
      return;
    }
    cancelled = true;
    cancelTcp?.call();
    handshaking?.close().ignore();
    cancellation.completeError(const SocketException('Connection cancelled'));
  }

  Future<T> connect<T>(
    Future<ConnectionTask<T>> Function(InternetAddress, int) open,
  ) async {
    SocketException? failure;
    for (final address in addresses) {
      if (cancelled) {
        break;
      }
      try {
        final task = await open(address, uri.port);
        cancelTcp = task.cancel;
        if (cancelled) {
          task.cancel();
        }
        return await task.socket;
      } on SocketException catch (error) {
        failure = error;
      } on OSError catch (error) {
        // As `dart:io` tells of a connection that is reset the moment it is
        // made.
        failure = SocketException('Connection failed', osError: error);
      } finally {
        cancelTcp = null;
      }
    }
    throw failure ?? const SocketException('Connection cancelled');
  }

  Future<Socket> start() async {
    if (!uri.isScheme('https')) {
      final socket = await connect(Socket.startConnect);
      if (cancelled) {
        socket.destroy();
        throw const SocketException('Connection cancelled');
      }
      return socket;
    }

    // SecureSocket.secure detaches the transport. Keep the raw socket
    // reachable until TLS finishes so cancellation can close it.
    final raw = await connect(RawSocket.startConnect);
    handshaking = raw;
    try {
      if (cancelled) {
        throw const SocketException('Connection cancelled');
      }
      final secure = await RawSecureSocket.secure(raw, host: uri.host);
      if (cancelled) {
        secure.close().ignore();
        throw const SocketException('Connection cancelled');
      }
      return PinnedSecureSocket(secure);
    } on Object {
      raw.close().ignore();
      rethrow;
    } finally {
      handshaking = null;
    }
  }

  final socket = Future.any([start(), cancellation.future]).timeout(
    timeout,
    onTimeout: () {
      cancel();
      throw TimeoutException('Connection timed out', timeout);
    },
  );
  return ConnectionTask.fromSocket(socket, cancel);
}
