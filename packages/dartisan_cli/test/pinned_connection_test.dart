import 'dart:async';
import 'dart:io';

import 'package:dartisan_cli/src/pinned_connection.dart';
import 'package:test/test.dart';

/// The connection of `doctor --live` to an address that was checked
/// (#1000): a listener that takes the TCP connection and never answers the
/// TLS handshake.
void main() {
  late ServerSocket listener;
  late Completer<void> greeted;
  late Completer<void> closed;

  setUp(() async {
    listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(listener.close);
    greeted = Completer<void>();
    closed = Completer<void>();
    listener.listen((socket) {
      addTearDown(socket.destroy);
      socket.listen(
        (_) {
          if (!greeted.isCompleted) {
            greeted.complete();
          }
        },
        onError: (Object _) {},
        onDone: closed.complete,
      );
    });
  });

  Future<ConnectionTask<Socket>> open(Duration timeout) => pinnedConnection(
    Uri.parse('https://localhost:${listener.port}'),
    [InternetAddress.loopbackIPv4],
    timeout: timeout,
  );

  test('cancelled during a stalled TLS handshake, it ends at once with a '
      'SocketException', () async {
    final task = await open(const Duration(minutes: 5));
    final ended = expectLater(
      task.socket.timeout(const Duration(seconds: 20)),
      throwsA(isA<SocketException>()),
    );
    await greeted.future;
    task.cancel();
    await ended;
    await closed.future.timeout(const Duration(seconds: 20));
    task.cancel(); // a second time changes nothing
  });

  test('a handshake that outlasts the deadline still ends with a '
      'TimeoutException', () async {
    final task = await open(const Duration(milliseconds: 300));
    await expectLater(task.socket, throwsA(isA<TimeoutException>()));
    await closed.future.timeout(const Duration(seconds: 20));
  });

  test('cancelled before the connection is made, it is a SocketException '
      'too', () async {
    final task = await open(const Duration(minutes: 5));
    final ended = expectLater(
      task.socket.timeout(const Duration(seconds: 20)),
      throwsA(isA<SocketException>()),
    );
    task.cancel();
    await ended;
  });

  test('an address that resets the connect at once is not the last one '
      'tried', () async {
    var asked = 0;
    final task = await IOOverrides.runZoned(
      () => pinnedConnection(Uri.parse('http://localhost:${listener.port}'), [
        InternetAddress.loopbackIPv6,
        InternetAddress.loopbackIPv4,
      ], timeout: const Duration(seconds: 20)),
      socketStartConnect: (host, port, {sourceAddress, sourcePort = 0}) async {
        if (asked++ > 0) {
          return Zone.root.run(() => Socket.startConnect(host, port));
        }
        // As `dart:io` tells it: no SocketException.
        return ConnectionTask.fromSocket(
          Future(() => throw const OSError('Connection reset by peer', 104)),
          () {},
        );
      },
    );
    final socket = await task.socket;
    addTearDown(socket.destroy);
    expect(asked, 2);
  });
}
