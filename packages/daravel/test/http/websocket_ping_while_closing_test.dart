// ignore_for_file: close_sinks (the test closes what the connection leaves)
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/src/http/websocket_guard.dart';
import 'package:test/test.dart';

import 'support/raw_ws_client.dart';
import 'support/websocket_counts.dart';

/// A PING that arrives once the last frame has been handed to the system,
/// while the connection is still on its way to be closed: its PONG has
/// nowhere to go any more, and that is no error.
void main() {
  tearDown(expectWebSocketCountsReleased);

  test('a PING while the CLOSE goes out', () async {
    final uncaught = <Object>[];
    final socket = _SlowToFinish();
    final guard = WebSocketGuard(
      const WebSocketGuardLimits(maxMessageBytes: 1024, maxBufferedBytes: 1024),
    );
    late final WebSocket webSocket;
    final closed = Completer<void>();
    // An error of a zone's own future does not come out of the zone.
    final isUp = Completer<void>();
    unawaited(
      runZonedGuarded(() async {
        try {
          final upgraded = await guard
              .wrap(_Upgrade(socket))
              .response
              .detachSocket();
          webSocket = WebSocket.fromUpgradedSocket(upgraded, serverSide: true);
          guard.attach(webSocket);
          webSocket.listen((_) {}, onDone: closed.complete);
          isUp.complete();
        } catch (error, stackTrace) {
          isUp.completeError(error, stackTrace);
        }
      }, (error, _) => uncaught.add(error)),
    );
    await isUp.future;

    unawaited(webSocket.close(4001));
    await pumpEventQueue();
    expect(socket.written, [0x88, 0x02, 0x0F, 0xA1]);

    socket.client.add(RawWsClient.frame(0x9, utf8.encode('hi')));
    await pumpEventQueue();
    // The rest of what the client sends is still read: its answer.
    socket.client.add(RawWsClient.frame(0x8, const [0x0F, 0xA1]));
    await pumpEventQueue();
    socket.finish.complete();
    await closed.future.timeout(const Duration(seconds: 5));
    expect(uncaught, isEmpty);
    expect(socket.written, [0x88, 0x02, 0x0F, 0xA1]);
    await socket.client.close();
    socket.destroy();
  });
}

/// A TCP socket whose last bytes take their time: `addStream` completes when
/// the test says so.
final class _SlowToFinish extends Stream<Uint8List> implements Socket {
  final client = StreamController<Uint8List>(sync: true);
  final finish = Completer<void>();
  final written = <int>[];

  @override
  final InternetAddress remoteAddress = InternetAddress.loopbackIPv4;

  @override
  final int remotePort = 4242;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => client.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    stream.listen(written.addAll);
    await finish.future;
  }

  @override
  Future<void> close() async {}

  @override
  void destroy() {}

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Upgrade extends Stream<Uint8List> implements HttpRequest {
  _Upgrade(Socket socket) : response = _Answer(socket);

  @override
  final HttpResponse response;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Answer implements HttpResponse {
  _Answer(this._socket);

  final Socket _socket;

  @override
  final HttpHeaders headers = _NoHeaders();

  @override
  Future<Socket> detachSocket({bool writeHeaders = true}) async => _socket;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _NoHeaders implements HttpHeaders {
  @override
  List<String>? operator [](String name) => null;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
