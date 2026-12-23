import 'dart:io';
import 'dart:isolate';

import 'package:daravel/src/http/graceful_server_socket.dart';
import 'package:test/test.dart';

void main() {
  test('finish completes before listening', () async {
    final socket = await GracefulServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    await socket.finish().timeout(const Duration(seconds: 2));
    await socket.finish().timeout(const Duration(seconds: 2));
  });

  test('finish closes a listened connection stream', () async {
    final socket = await GracefulServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final done = socket.drain<void>();
    await socket.finish().timeout(const Duration(seconds: 2));
    await done.timeout(const Duration(seconds: 2));
  });

  test('a second finish, called while the first is under way, completes '
      'only once the listening socket is closed', () async {
    final socket = await GracefulServerSocket.bind('127.0.0.1', 0);
    final port = socket.port;
    final first = socket.finish();
    final second = socket.finish();
    expect(identical(first, second), isTrue);
    await second;
    // The port is free: the second caller did not finish early.
    final again = await ServerSocket.bind('127.0.0.1', port);
    await again.close();
    await Future.wait([first, second]);
  });

  test('stopAccepting called twice gives the same closing', () async {
    final socket = await GracefulServerSocket.bind('127.0.0.1', 0);
    final port = socket.port;
    final first = socket.stopAccepting();
    await socket.stopAccepting();
    final again = await ServerSocket.bind('127.0.0.1', port);
    await again.close();
    await first;
    await socket.finish();
  });

  test('keeps the connections of a burst while its isolate is busy: they wait '
      'in the kernel, which drops none', () async {
    // The kernel completes a handshake while there is room in the listen
    // queue, whatever the process does. What finds it full is dropped, and
    // its client tries again only after a second.
    const burst = 1000;
    final ports = ReceivePort();
    final server = await Isolate.spawn(_busyServer, ports.sendPort);
    addTearDown(() {
      server.kill(priority: Isolate.immediate);
      ports.close();
    });
    final port = await ports.first as int;
    var connected = 0;
    final clients = [
      for (var n = 0; n < burst; n++)
        Socket.connect(
          '127.0.0.1',
          port,
        ).timeout(const Duration(seconds: 20)).then((socket) {
          connected++;
          socket.destroy();
        }),
    ];
    // Well under the second after which a dropped one comes again, once
    // nothing more arrives: a slow machine needs longer to connect them.
    var before = -1;
    while (connected != before) {
      before = connected;
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    expect(connected, burst);
    await Future.wait(clients);
  }, testOn: 'linux');
}

/// Binds, tells its port, and does nothing else for ten seconds.
Future<void> _busyServer(SendPort ports) async {
  final socket = await GracefulServerSocket.bind('127.0.0.1', 0);
  socket.listen((connection) => connection.destroy());
  ports.send(socket.port);
  sleep(const Duration(seconds: 10));
}
