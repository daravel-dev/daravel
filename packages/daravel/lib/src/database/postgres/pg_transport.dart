import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:postgres/postgres.dart' as pg;

import '../../foundation/client_sockets.dart';

/// Opens the socket to [endpoint], with TLS as [sslMode] asks, without a
/// listener. [opened] is told of the raw socket as soon as there is one:
/// closing that ends whatever is under way, a TLS handshake too.
///
/// Follows `openTransport` of `package:postgres` 3.8.0 (BSD-3-Clause, see
/// THIRD_PARTY_NOTICES.md).
Future<RawSocket> openPgSocket(
  pg.Endpoint endpoint, {
  required pg.SslMode sslMode,
  required SecurityContext? securityContext,
  required Duration timeout,
  required void Function(RawSocket socket) opened,
}) async {
  final raw = await ClientSockets.connect(
    endpoint.isUnixSocket
        ? InternetAddress(endpoint.host, type: InternetAddressType.unix)
        : endpoint.host,
    endpoint.port,
    client: 'PostgreSQL',
    secure: sslMode != pg.SslMode.disable,
    timeout: timeout,
  );
  opened(raw);
  if (!endpoint.isUnixSocket) {
    raw.setOption(SocketOption.tcpNoDelay, true);
    _keepAlive(raw);
  }
  return sslMode == pg.SslMode.disable
      ? raw
      : await _secured(raw, sslMode, securityContext);
}

Future<RawSocket> _secured(
  RawSocket raw,
  pg.SslMode sslMode,
  SecurityContext? context,
) async {
  final answer = Completer<int>();
  void fail(Object error, [StackTrace? stack]) {
    if (!answer.isCompleted) {
      answer.completeError(error, stack);
    }
  }

  final events = raw.listen(
    (event) {
      if (event != RawSocketEvent.read || answer.isCompleted) {
        return;
      }
      final data = raw.read();
      if (data == null) {
        return;
      }
      // One byte and no more: what else came with it was not protected, and
      // would be read as if it were (CVE-2021-23222).
      if (data.length == 1) {
        answer.complete(data.first);
      } else {
        fail(
          pg.PgException(
            'Could not initialize SSL connection, received unknown byte '
            'stream.',
          ),
        );
      }
    },
    onDone: () => fail(
      pg.PgException(
        'Could not initialize SSL connection, connection closed during '
        'handshake.',
      ),
    ),
    onError: fail,
  );
  try {
    // SSLRequest: its length and the code 80877103.
    final request = Uint8List(8);
    ByteData.sublistView(request)
      ..setUint32(0, 8)
      ..setUint32(4, 80877103);
    if (raw.write(request) != request.length) {
      throw pg.PgException('Could not send the SSL request.');
    }
    if (await answer.future != 0x53) {
      throw pg.PgException('Server does not support SSL, but it was required.');
    }
    return await RawSecureSocket.secure(
      raw,
      subscription: events,
      context: context,
      onBadCertificate: sslMode == pg.SslMode.require
          ? (_) => true
          : (certificate) => throw pg.BadCertificateException(certificate),
    );
  } catch (_) {
    // The TLS socket has not taken it over.
    unawaited(events.cancel());
    rethrow;
  }
}

/// Turns TCP keep-alive on, with the timings of the operating system, so that
/// a connection whose server vanished ends some day.
void _keepAlive(RawSocket socket) {
  final option = switch (Platform.operatingSystem) {
    'linux' || 'android' => 9,
    'macos' || 'ios' || 'windows' => 8,
    _ => null,
  };
  if (option == null) {
    return;
  }
  try {
    socket.setRawOption(
      RawSocketOption.fromInt(RawSocketOption.levelSocket, option, 1),
    );
  } on Object {
    // Not supported here: the connection works without it.
  }
}
