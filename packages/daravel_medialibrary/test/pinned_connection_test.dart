import 'dart:async';
import 'dart:io';

import 'package:daravel_medialibrary/src/url_download.dart';
import 'package:test/test.dart';

/// The connection of a download to an address that was checked (#1034), to
/// a listener that takes it and never answers the TLS handshake.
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

  ConnectionTask<Socket> open(String scheme) => connectPinned(
    [InternetAddress.loopbackIPv4],
    Uri.parse('$scheme://localhost:${listener.port}'),
    connectTimeout: const Duration(minutes: 5),
  );

  test('cancelled during a stalled TLS handshake, it ends at once with a '
      'SocketException', () async {
    final task = open('https');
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

  for (final scheme in ['http', 'https']) {
    test('cancelled before the $scheme connection is made, it is a '
        'SocketException too', () async {
      final task = open(scheme);
      final ended = expectLater(
        task.socket.timeout(const Duration(seconds: 20)),
        throwsA(isA<SocketException>()),
      );
      task.cancel();
      await ended;
    });
  }

  test(
    'cancelled once it is made, the socket stays the one of its owner',
    () async {
      final task = open('http');
      final socket = await task.socket;
      addTearDown(socket.destroy);
      task.cancel();
      socket.add([1]);
      await socket.flush();
      await greeted.future.timeout(const Duration(seconds: 20));
    },
  );
}
