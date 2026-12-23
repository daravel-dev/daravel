import 'dart:async';
import 'dart:io';

import 'server_engine.dart';

/// A [ServerSocket] whose stream of connections ends only when [finish] is
/// called, while the socket under it can stop accepting earlier
/// ([stopAccepting]): what a graceful drain needs from `dart:io`.
///
/// [HttpServer] closes its idle connections as soon as the stream of the
/// socket it listens on ends, and a connection accepted a moment before,
/// whose request has not been read yet, counts as idle: closing the
/// socket, or `HttpServer.close`, closed it without a response. Here the
/// server keeps those connections while the socket accepts no new one, for
/// as long as the drain waits ([ServeOptions.drainGrace]).
///
/// It implements the interface of `dart:io` ([address], [port], [close],
/// and the stream), which a later SDK could widen: if a new member breaks
/// the build, implement it here (forwarding to [_inner]); `noSuchMethod`
/// is not to be used for that.
///
/// No TLS: the engine serves plain HTTP, TLS being ended in front of it (a
/// load balancer, a reverse proxy).
final class GracefulServerSocket extends StreamView<Socket>
    implements ServerSocket {
  GracefulServerSocket._(this._inner, this._connections)
    : super(_connections.stream);

  /// Binds [address]:[port] ([ServerSocket.bind], [shared] as there);
  /// each connection accepted is handed on through [wrap], if given.
  /// Up to [backlog] connections wait in the kernel to be accepted (it caps
  /// the number: `net.core.somaxconn` on Linux).
  static Future<GracefulServerSocket> bind(
    Object address,
    int port, {
    bool shared = false,
    int backlog = ServeOptions.listenBacklog,
    Socket Function(Socket connection)? wrap,
  }) async {
    // Bound first: nothing to leak if it fails.
    final inner = await ServerSocket.bind(
      address,
      port,
      shared: shared,
      backlog: backlog,
    );
    // Closed by finish() (or close(), which HttpServer.close calls).
    // ignore: close_sinks
    final connections = StreamController<Socket>();
    final socket = GracefulServerSocket._(inner, connections);
    socket._subscription = inner.listen(
      (connection) {
        socket._accepted++;
        connections.add(wrap == null ? connection : wrap(connection));
      },
      onError: connections.addError,
      onDone: () => socket._accepting = false,
    );
    return socket;
  }

  final ServerSocket _inner;
  final StreamController<Socket> _connections;
  StreamSubscription<Socket>? _subscription;
  bool _accepting = true;
  int _accepted = 0;

  /// How many connections it accepted.
  int get accepted => _accepted;

  /// Whether new connections are accepted.
  bool get accepting => _accepting;

  /// Stops accepting new connections; those accepted stay with the server
  /// listening on this stream. Idempotent: every caller gets the same
  /// future, which completes once the listening socket is closed.
  Future<void> stopAccepting() {
    _accepting = false;
    return _stopping ??= _inner.close().then<void>(
      (_) {},
      // Closing a listening socket that is gone already changes nothing:
      // shared by every caller, this future never fails.
      onError: (Object _) {},
    );
  }

  Future<void>? _stopping;

  /// Ends the stream of connections (after [stopAccepting]): the server
  /// then closes its idle connections. Idempotent: every caller, also one
  /// that calls while another's [finish] is under way, gets the same
  /// future, which completes once it is all done.
  Future<void> finish() => _finishing ??= _finish().then<void>(
    (_) {},
    // Shared by every caller, possibly from different error zones (a
    // stored future that fails gives its error only in the zone it was
    // made in): it never fails. What could (cancelling the listening
    // subscription, closing the stream of connections) changes nothing
    // once the listening socket is closed.
    onError: (Object _) {},
  );

  Future<void>? _finishing;

  Future<void> _finish() async {
    await stopAccepting();
    await _subscription?.cancel();
    _subscription = null;
    if (!_connections.isClosed) {
      final listening = _connections.hasListener;
      final closed = _connections.close();
      if (listening) {
        await closed;
      } else {
        unawaited(closed);
      }
    }
  }

  @override
  InternetAddress get address => _inner.address;

  @override
  int get port => _inner.port;

  /// [stopAccepting] and [finish] at once. `ServerEngine.stop` calls
  /// [finish] itself on every path, as [HttpServer.close] need not close a
  /// socket given to [HttpServer.listenOn].
  @override
  Future<ServerSocket> close() async {
    await finish();
    return this;
  }
}
