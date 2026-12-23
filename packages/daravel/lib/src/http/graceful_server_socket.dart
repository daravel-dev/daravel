import 'dart:async';
import 'dart:collection';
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
  GracefulServerSocket._(this._inner, this._more, this._connections)
    : super(_connections.stream);

  /// How many times one isolate listens on a port it binds shared.
  ///
  /// `dart:io` accepts at most 16 connections for a listener before the
  /// isolate has been through everything else that waits for it. With a
  /// burst of requests to read that is a long way round, and the connections
  /// arrive faster: the kernel's queue filled up and stayed full, where a
  /// connection waits for seconds and nothing can refuse it, or is dropped.
  /// Each listener adds 16. More of them than this accept connections
  /// faster than the isolate can read their requests.
  static const int listeners = 4;

  /// How many connections are handed on in one [_pace], unless [isHurried].
  ///
  /// Their requests are read, and served, before the next come. Handed on
  /// all at once, a burst at a quiet worker puts its event loop behind by
  /// all the work it brings, and [ServeOptions.maxQueueDelay] refuses the
  /// end of it.
  static const int portion = 16;

  /// The least time between two [portion]s. A timer runs after what waits
  /// for the event loop already, so it is as long as the requests of the
  /// last one take, if that is longer.
  static const Duration _pace = Duration(milliseconds: 1);

  /// How many connections wait at most to be handed on: with more, it is no
  /// burst, and all are, for the server to refuse what it cannot do.
  static const int mostWaiting = 512;

  /// Binds [address]:[port] ([ServerSocket.bind], [shared] as there, and
  /// then [listeners] times); each connection accepted is handed on through
  /// [wrap], if given.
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
    final more = <ServerSocket>[];
    if (shared) {
      try {
        while (more.length + 1 < listeners) {
          more.add(
            await ServerSocket.bind(
              address,
              inner.port,
              shared: true,
              backlog: backlog,
            ),
          );
        }
      } on Object {
        for (final socket in [inner, ...more]) {
          await socket.close();
        }
        rethrow;
      }
    }
    // Closed by finish() (or close(), which HttpServer.close calls).
    // ignore: close_sinks
    final connections = StreamController<Socket>();
    final socket = GracefulServerSocket._(inner, more, connections);
    for (final listener in [inner, ...more]) {
      socket._subscriptions.add(
        listener.listen(
          (connection) {
            socket._accepted++;
            socket._arrived(wrap == null ? connection : wrap(connection));
          },
          onError: connections.addError,
          onDone: () => socket._accepting = false,
        ),
      );
    }
    return socket;
  }

  final ServerSocket _inner;

  /// The other [listeners] on the port of [_inner].
  final List<ServerSocket> _more;
  final StreamController<Socket> _connections;
  final List<StreamSubscription<Socket>> _subscriptions = [];
  bool _accepting = true;
  int _accepted = 0;

  /// Accepted and not handed on yet, in the order they came.
  final Queue<Socket> _waiting = ListQueue<Socket>();

  /// Runs while a [portion] is being handed on, and [_handed] is how many
  /// of it were.
  Timer? _portion;
  int _handed = 0;

  /// Whether connections are handed on as they come and not in [portion]s:
  /// for a server that is refusing requests, so that whoever is refused
  /// hears it soon.
  bool get isHurried => _isHurried;
  bool _isHurried = false;
  set isHurried(bool value) {
    _isHurried = value;
    if (value) {
      _handOnAll();
    }
  }

  void _arrived(Socket connection) {
    if (_isHurried || !_accepting) {
      _connections.add(connection);
      return;
    }
    _portion ??= Timer(_pace, _nextPortion);
    if (_handed < portion && _waiting.isEmpty) {
      _handed++;
      _connections.add(connection);
      return;
    }
    _waiting.add(connection);
    if (_waiting.length > mostWaiting) {
      _handOnAll();
    }
  }

  void _nextPortion() {
    _portion = null;
    _handed = 0;
    if (_waiting.isEmpty) {
      return;
    }
    _portion = Timer(_pace, _nextPortion);
    while (_handed < portion && _waiting.isNotEmpty) {
      _handed++;
      _connections.add(_waiting.removeFirst());
    }
  }

  void _handOnAll() {
    while (_waiting.isNotEmpty) {
      _connections.add(_waiting.removeFirst());
    }
  }

  /// How many connections it accepted.
  int get accepted => _accepted;

  /// Whether new connections are accepted.
  bool get accepting => _accepting;

  /// Stops accepting new connections; those accepted stay with the server
  /// listening on this stream. Idempotent: every caller gets the same
  /// future, which completes once the listening sockets are closed.
  Future<void> stopAccepting() {
    _accepting = false;
    _handOnAll();
    return _stopping ??=
        Future.wait([
          _inner.close(),
          for (final socket in _more) socket.close(),
        ]).then<void>(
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
    _portion?.cancel();
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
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
