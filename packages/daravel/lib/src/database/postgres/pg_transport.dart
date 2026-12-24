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
    _noDelay(raw);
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
    // Cancelled with the socket.
    // ignore: cancel_subscriptions
    final beneath = _Beneath(raw, events);
    final secured = await RawSecureSocket.secure(
      raw,
      subscription: beneath,
      context: context,
      onBadCertificate: sslMode == pg.SslMode.require
          ? (_) => true
          : (certificate) => throw pg.BadCertificateException(certificate),
    );
    beneath.isOpen = true;
    _beneath[secured] = beneath;
    return secured;
  } catch (_) {
    // The TLS socket has not taken it over.
    unawaited(events.cancel());
    rethrow;
  }
}

/// Closes [socket], one of [openPgSocket].
Future<void> closePgSocket(RawSocket socket) {
  final closed = _ended(socket);
  return _beneath[socket]?.close(closed) ?? closed;
}

Future<void> _ended(RawSocket socket) =>
    socket.close().then<void>((_) {}, onError: (_) {});

/// What ended [socket], when TLS does not tell it: a reset, a network that is
/// gone.
Object? pgSocketError(RawSocket? socket) =>
    socket == null ? null : _beneath[socket]?.error;

final Expando<_Beneath> _beneath = Expando();

/// The events of the socket beneath TLS.
///
/// A connection that is reset may still hold what the server said before. The
/// socket closes as soon as its error was told, and TLS drops what it has not
/// given out by then. So an open one is told to read, and then that the other
/// side has ended: that it gives out after what it has read. The error follows
/// when it is closed: with something left to send, it would wait for ever.
final class _Beneath implements StreamSubscription<RawSocketEvent> {
  _Beneath(this._socket, this._events);

  final RawSocket _socket;
  final StreamSubscription<RawSocketEvent> _events;
  void Function(RawSocketEvent event)? _tell;

  /// Whether the handshake is done, and it is not closed. An error before is
  /// the error of that.
  bool isOpen = false;
  void Function()? _heldBack;

  /// The one held back.
  Object? error;

  /// Half of how long the last words to the server may take to leave.
  static const Duration _goodbye = Duration(milliseconds: 500);

  /// Told when TLS closes; over with [closed], when it has.
  ///
  /// It closes this socket once that has taken all it was given: never, when
  /// it is full and the network is gone. An isolate that was busy finds the
  /// first half over, and TLS has the second to itself.
  Future<void> close(Future<void> closed) {
    isOpen = false;
    _heldBack?.call();
    return Zone.root.run(
      () => closed.timeout(
        _goodbye,
        onTimeout: () =>
            closed.timeout(_goodbye, onTimeout: () => _ended(_socket)),
      ),
    );
  }

  @override
  void onData(void Function(RawSocketEvent event)? handleData) {
    _tell = handleData;
    _events.onData(handleData);
  }

  @override
  void onError(Function? handleError) =>
      _events.onError((Object error, StackTrace stack) {
        void tell() {
          if (handleError is void Function(Object, StackTrace)) {
            handleError(error, stack);
          } else if (handleError is void Function(Object)) {
            handleError(error);
          }
        }

        if (!isOpen) {
          tell();
        } else if (_heldBack == null) {
          _heldBack = tell;
          this.error = error;
          _tell
            ?..call(RawSocketEvent.read)
            ..call(RawSocketEvent.readClosed);
        }
      });

  @override
  void onDone(void Function()? handleDone) => _events.onDone(handleDone);

  @override
  void pause([Future<void>? resumeSignal]) => _events.pause(resumeSignal);

  @override
  void resume() => _events.resume();

  @override
  bool get isPaused => _events.isPaused;

  @override
  Future<void> cancel() => _events.cancel();

  @override
  Future<E> asFuture<E>([E? futureValue]) => _events.asFuture(futureValue);
}

void _noDelay(RawSocket socket) {
  try {
    socket.setOption(SocketOption.tcpNoDelay, true);
  } on OSError {
    // macOS says so of a connection that was reset. What the server sent
    // before, and the reset, are heard by whoever reads.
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
