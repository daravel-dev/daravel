import 'dart:async';
import 'dart:io';

/// A listener that is closed when the test says so.
final class SlowToClose extends StreamView<Socket> implements ServerSocket {
  SlowToClose() : this._(StreamController<Socket>());

  SlowToClose._(this.connections) : super(connections.stream);

  /// Those that connect.
  final StreamController<Socket> connections;

  /// Completes when it is closed.
  final Completer<void> closed = Completer<void>();
  bool isClosing = false;

  /// Runs [bind], which gets this one from the system.
  Future<T> boundBy<T>(Future<T> Function() bind) => IOOverrides.runZoned(
    bind,
    serverSocketBind: (
      address,
      port, {
      backlog = 0,
      v6Only = false,
      shared = false,
    }) => Future.value(this),
  );

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  int get port => 4242;

  @override
  Future<ServerSocket> close() async {
    isClosing = true;
    await closed.future;
    return this;
  }
}
