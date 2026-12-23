import 'dart:io';

import 'package:meta/meta.dart';

/// Opens a plain TCP connection for [ClientSockets], as `RawSocket.connect` does: [host] is a
/// name or an [InternetAddress].
@experimental
typedef RawSocketOpener = Future<RawSocket> Function(
  Object host,
  int port, {
  Duration? timeout,
});

/// Where the clients of this isolate (a database driver, Redis) get their
/// plain TCP sockets.
///
/// `dart:io` opens them, unless an engine takes them onto its own event loop
/// (`package:daravel_native`). The client is the same either way: only
/// where its bytes come from differs. TLS and unix sockets always stay with
/// `dart:io`.
///
/// Experimental (#762), as the native engine is.
@experimental
abstract final class ClientSockets {
  static RawSocketOpener? _opener;
  static void Function(String message)? _log;
  static final Set<String> _told = <String>{};

  /// Gives the plain connections opened from now on in this isolate to
  /// [opener], or back to `dart:io` with null. [log] hears once for each
  /// client whose connections stay with `dart:io`.
  static void use(
    RawSocketOpener? opener, {
    void Function(String message)? log,
  }) {
    _opener = opener;
    _log = log;
    _told.clear();
  }

  /// What opens the connection of [client] (its name in the log) to [host],
  /// or null when it is `dart:io`: nothing else was given to [use], the
  /// connection is [secure], [host] is a unix socket, or the zone has
  /// [IOOverrides].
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
    if (!secure && !unix) return opener;
    if (_told.add(client)) {
      _log?.call(
        '$client connects ${unix ? 'over a unix socket' : 'with TLS'}, which '
        'the native engine does not offer: dart:io serves its connections.',
      );
    }
    return null;
  }

  /// A plain connection of [client] to [host], from [openerFor] or from
  /// `dart:io`; with [secure], one that the caller puts TLS on.
  static Future<RawSocket> connect(
    Object host,
    int port, {
    required String client,
    bool secure = false,
    Duration? timeout,
  }) {
    final opener = openerFor(host, client: client, secure: secure);
    return opener == null
        ? RawSocket.connect(host, port, timeout: timeout)
        : opener(host, port, timeout: timeout);
  }
}
