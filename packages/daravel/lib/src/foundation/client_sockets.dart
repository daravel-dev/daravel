import 'dart:io';

import 'package:meta/meta.dart';

import 'safe_directories.dart';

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
    if (opener == null || overridden) return null;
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

  /// Whether somebody has [IOOverrides] here, and so wants the sockets of
  /// `dart:io`. Those that Daravel gives its own isolates do not count.
  static bool get overridden => overridesIo;

  /// A plain connection of [client] to [host], from [openerFor] or from
  /// `dart:io`; with [secure], one that the caller puts TLS on. The system
  /// watches it ([keepAlive]).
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
      final socket = await (opener == null
          ? RawSocket.connect(host, port, timeout: timeout)
          : opener(host, port, timeout: timeout));
      keepAlive(socket);
      return socket;
    } on OSError catch (error, stack) {
      Error.throwWithStackTrace(
        SocketException('Connection failed', osError: error, port: port),
        stack,
      );
    }
  }

  /// Has the operating system find out that the other side of [socket] is
  /// gone, which nothing says when its host or the network between has
  /// vanished: the connection then ends after about a minute, with an error.
  ///
  /// After half a minute without a word it asks for a sign of life, three
  /// times, ten seconds apart. The system of the other side answers, so a
  /// server that is busy with a long statement is not given up, and a firewall
  /// between the two sees that the connection is in use. What was sent is sent
  /// again for a minute; Windows gives up sooner by itself. On Linux that
  /// minute is also all the time a server has that is there but takes nothing
  /// of what still waits to be sent. Left alone, Linux first asks after two
  /// hours, and sends again for a quarter of one.
  ///
  /// [connect] does this. A socket that does not take the options (a Unix
  /// socket, one of the native engine) works as it does without them.
  static void keepAlive(RawSocket socket) {
    final tcp = RawSocketOption.levelTcp;
    final options = switch (Platform.operatingSystem) {
      // SO_KEEPALIVE; TCP_KEEPIDLE, _KEEPINTVL, _KEEPCNT and _USER_TIMEOUT.
      'linux' || 'android' => const [(4, 30), (5, 10), (6, 3), (18, 60000)],
      // TCP_KEEPALIVE, _KEEPINTVL, _KEEPCNT and _RXT_CONNDROPTIME.
      'macos' ||
      'ios' => const [(0x10, 30), (0x101, 10), (0x102, 3), (0x80, 60)],
      // TCP_KEEPIDLE, _KEEPINTVL and _KEEPCNT, from Windows 10 on.
      'windows' => const [(3, 30), (17, 10), (16, 3)],
      _ => null,
    };
    if (options == null) return;
    final on = Platform.isLinux || Platform.isAndroid ? 9 : 8;
    try {
      socket.setRawOption(
        RawSocketOption.fromInt(RawSocketOption.levelSocket, on, 1),
      );
      for (final (option, value) in options) {
        socket.setRawOption(RawSocketOption.fromInt(tcp, option, value));
      }
    } on Object {
      // Not offered here, or the other side has reset the connection already,
      // which whoever reads from it hears.
    }
  }
}
