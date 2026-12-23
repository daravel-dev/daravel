import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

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

  test('a burst of uploads at a busy isolate is answered, each one', () async {
    // With its listen queue full, Linux answers with SYN cookies, which only
    // the first segment of a request can prove. A request of several was
    // reset, its client told nothing: under load that befell the uploads.
    const burst = 600;
    final ports = ReceivePort();
    final server = await Isolate.spawn(_lateServer, ports.sendPort);
    addTearDown(() {
      server.kill(priority: Isolate.immediate);
      ports.close();
    });
    final port = await ports.first as int;
    final upload = Uint8List(66 << 10);
    final ends = await Future.wait([
      for (var n = 0; n < burst; n++)
        Socket.connect('127.0.0.1', port).then((socket) async {
          socket.add(upload);
          unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
          try {
            return (await socket.first).length;
          } on Object catch (error) {
            return error;
          } finally {
            socket.destroy();
          }
        }),
    ]).timeout(const Duration(seconds: 40));
    expect(ends.where((end) => end != 1), isEmpty);
  }, testOn: 'linux');

  test('hands a burst on in portions, or all of it in a hurry', () async {
    final socket = await GracefulServerSocket.bind(
      '127.0.0.1',
      0,
      shared: true,
    );
    final taken = <Socket>[];
    socket.listen(taken.add);

    /// The most connections that were accepted and not handed on yet, of
    /// 200 that waited in the kernel.
    Future<int> mostHeld() async {
      final ports = ReceivePort();
      final clients = await Isolate.spawn(_connect, (
        ports.sendPort,
        socket.port,
      ));
      await ports.first;
      // Nothing is accepted meanwhile.
      sleep(const Duration(milliseconds: 600));
      final all = taken.length + 200;
      var held = 0;
      while (taken.length < all) {
        await Future<void>.delayed(Duration.zero);
        held = max(held, socket.accepted - taken.length);
      }
      clients.kill(priority: Isolate.immediate);
      return held;
    }

    expect(await mostHeld(), greaterThan(0));
    socket.isHurried = true;
    expect(await mostHeld(), 0);
    expect(socket.accepted, 400);
    for (final end in taken) {
      end.destroy();
    }
    await socket.finish();
  }, testOn: 'linux');

  test('what waits to be handed on when it stops is handed on', () async {
    final socket = await GracefulServerSocket.bind(
      '127.0.0.1',
      0,
      shared: true,
    );
    final taken = <Socket>[];
    socket.listen(taken.add);
    final clients = await Future.wait([
      for (var n = 0; n < 60; n++) Socket.connect('127.0.0.1', socket.port),
    ]);
    while (socket.accepted < 60) {
      await Future<void>.delayed(Duration.zero);
    }
    await socket.stopAccepting();
    await Future<void>.delayed(Duration.zero);
    expect(taken, hasLength(60));
    for (final end in [...clients, ...taken]) {
      end.destroy();
    }
    await socket.finish();
  });

  test('on the last call it takes in as many as may wait, and hands them on '
      'a few at a time', () async {
    final socket = await GracefulServerSocket.bind(
      '127.0.0.1',
      0,
      shared: true,
    );
    final taken = <Socket>[];
    var others = 0;
    var most = 0;
    var sinceLast = 0;
    socket.listen((connection) {
      taken.add(connection);
      most = max(most, ++sinceLast);
    });
    final ports = ReceivePort();
    final clients = await Isolate.spawn(_connectMany, (
      ports.sendPort,
      socket.port,
    ));
    await ports.first;
    // Nothing is accepted meanwhile.
    sleep(const Duration(milliseconds: 900));
    final turns = Timer.periodic(Duration.zero, (_) {
      others++;
      sinceLast = 0;
    });
    await socket.stopAccepting();
    turns.cancel();
    clients.kill(priority: Isolate.immediate);
    expect(socket.accepted, greaterThanOrEqualTo(400));
    expect(
      socket.accepted,
      lessThanOrEqualTo(GracefulServerSocket.mostWaiting + 64),
    );
    expect(taken, hasLength(socket.accepted));
    expect(most, lessThanOrEqualTo(4 * GracefulServerSocket.portion));
    expect(others, greaterThan(5));
    for (final end in taken) {
      end.destroy();
    }
    await socket.finish();
  }, testOn: 'linux');

  test('a shared port is free once all of its listeners have closed', () async {
    final socket = await GracefulServerSocket.bind(
      '127.0.0.1',
      0,
      shared: true,
    );
    final port = socket.port;
    final taken = <Socket>[];
    socket.listen(taken.add);
    final clients = await Future.wait([
      for (var n = 0; n < 60; n++) Socket.connect('127.0.0.1', port),
    ]);
    while (taken.length < clients.length) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(socket.accepted, clients.length);
    await socket.stopAccepting();
    expect(socket.accepting, isFalse);
    await expectLater(
      Socket.connect('127.0.0.1', port),
      throwsA(isA<SocketException>()),
    );
    final again = await ServerSocket.bind('127.0.0.1', port);
    await again.close();
    await socket.finish().timeout(const Duration(seconds: 2));
    for (final end in [...clients, ...taken]) {
      end.destroy();
    }
  });
}

/// Binds, tells its port, and does nothing else for ten seconds.
Future<void> _busyServer(SendPort ports) async {
  final socket = await GracefulServerSocket.bind('127.0.0.1', 0);
  socket.listen((connection) => connection.destroy());
  ports.send(socket.port);
  sleep(const Duration(seconds: 10));
}

/// [_busyServer] for one second; then answers what it is sent.
Future<void> _lateServer(SendPort ports) async {
  final socket = await GracefulServerSocket.bind('127.0.0.1', 0, shared: true);
  socket.listen((connection) {
    connection.listen((_) {}, onError: (Object _) {}, cancelOnError: true);
    connection.add([0x6f]);
  });
  ports.send(socket.port);
  sleep(const Duration(seconds: 1));
}

Future<void> _connect((SendPort, int) to) => _open(to, 200);

Future<void> _connectMany((SendPort, int) to) => _open(to, 1500);

/// Tells that it begins, opens [count] connections, and keeps them.
Future<void> _open((SendPort, int) to, int count) async {
  final (ports, port) = to;
  ports.send(null);
  final sockets = await Future.wait([
    for (var n = 0; n < count; n++) Socket.connect('127.0.0.1', port),
  ]);
  await Future<void>.delayed(const Duration(minutes: 1));
  for (final socket in sockets) {
    socket.destroy();
  }
}
