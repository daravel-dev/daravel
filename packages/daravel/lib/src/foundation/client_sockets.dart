import 'dart:io';

import 'package:meta/meta.dart';

/// Opens a plain connection for [ClientSockets], as `RawSocket.connect` does:
/// [host] is a name or an [InternetAddress], and with
/// `ClientSockets.use(unixSockets: true)` also the path of a Unix socket
/// ([InternetAddressType.unix]).
@experimental
typedef RawSocketOpener = Future<RawSocket> Function(
  Object host,
  int port, {
  Duration? timeout,
});

/// Where the clients of this isolate (a database driver, Redis) get their
/// plain sockets.
///
/// `dart:io` opens them, unless an engine takes them onto its own event loop
/// (`package:daravel_native`). The client is the same either way: only
/// where its bytes come from differs. TLS always stays with `dart:io`, and so
/// do Unix sockets where the engine does not offer them.
///
/// Experimental (#762), as the native engine is.
@experimental
abstract final class ClientSockets {
  static RawSocketOpener? _opener;
  static bool _unixSockets = false;
  static void Function(String message)? _log;
  static final Set<String> _told = <String>{};

  /// Gives the plain connections opened from now on in this isolate to
  /// [opener], or back to `dart:io` with null. [unixSockets] says that it
  /// opens those as well. [log] hears once for each client whose connections
  /// stay with `dart:io`.
  static void use(
    RawSocketOpener? opener, {
    bool unixSockets = false,
    void Function(String message)? log,
  }) {
    _opener = opener;
    _unixSockets = unixSockets;
    _log = log;
    _told.clear();
  }

  /// What opens the connection of [client] (its name in the log) to [host],
  /// or null when it is `dart:io`: nothing else was given to [use], the
  /// connection is [secure], [host] is a Unix socket and the opener takes
  /// none, or the zone has [IOOverrides].
  static RawSocketOpener? openerFor(
    Object host, {
    required String client,
    bool secure = false,
  }) {
    final opener = _opener;
    // Who overrides the sockets of a zone wants those.
    if (opener == null || IOOverrides.current != null) return null;
    final unix =
        host is InternetAddress && host.type == InternetAddressType.unix;
    if (!secure && (!unix || _unixSockets)) return opener;
    if (_told.add(client)) {
      _log?.call(
        '$client connects ${unix && !secure ? 'over a Unix socket' : 'with TLS'}, which '
        'the native engine does not offer${unix ? ' here' : ''}: dart:io serves its connections.',
      );
    }
    return null;
  }

  /// A plain connection of [client] to [host], from [openerFor] or from
  /// `dart:io`; with [secure], one that the caller puts TLS on.
  ///
  /// It fails with a [SocketException]. `dart:io` itself throws a bare
  /// [OSError], which is none, when the other side resets the connection the
  /// moment it is made.
  static Future<RawSocket> connect(
    Object host,
    int port, {
    required String client,
    bool secure = false,
    Duration? timeout,
  }) async {
    final opener = openerFor(host, client: client, secure: secure);
    try {
      return await (opener == null
          ? RawSocket.connect(host, port, timeout: timeout)
          : opener(host, port, timeout: timeout));
    } on OSError catch (error, stack) {
      Error.throwWithStackTrace(
        SocketException('Connection failed', osError: error, port: port),
        stack,
      );
    }
  }
}
