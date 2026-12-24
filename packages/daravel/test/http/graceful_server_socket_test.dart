import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/src/http/accept_queue.dart';
import 'package:daravel/src/http/graceful_server_socket.dart';
import 'package:daravel/src/http/open_files.dart';
import 'package:test/test.dart';

import 'support/slow_clock.dart';
import 'support/slow_to_close.dart';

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
      _untilTheyWait(socket, 200);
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

  test('who waits already when it stops counts with those of the last call, '
      'and is handed on with them', () async {
    final slow = SlowToClose()..closed.complete();
    final socket = await slow.boundBy(
      () => GracefulServerSocket.bind('127.0.0.1', 0),
    );
    // How many it had accepted as each was handed on.
    final accepted = <int>[];
    socket.listen((_) => accepted.add(socket.accepted));
    void connect(int count) {
      for (var n = 0; n < count; n++) {
        slow.connections.add(_Connection());
      }
    }

    connect(200);
    while (accepted.isEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    final before = accepted.length;
    expect(before, lessThan(200));
    final stopping = socket.stopAccepting(
      room: () => 60000,
      queue: () => 200 + 300 - socket.accepted,
    );
    connect(300);
    await stopping;
    expect(accepted, hasLength(500));
    expect(accepted.skip(before).toSet(), {500});
    await socket.finish();
  });

  test(
    'who was handed on in time is late when the request is read too late',
    () async {
      for (final (count, isLate) in [(40, true), (0, false)]) {
        final slow = SlowToClose()..closed.complete();
        final socket = await slow.boundBy(
          () => GracefulServerSocket.bind('127.0.0.1', 0),
        );
        final late = <bool>[];
        socket.listen((_) => late.add(socket.isLate));
        for (var n = 0; n < count; n++) {
          slow.connections.add(_Connection());
        }
        const within = Duration(seconds: 2);
        final watch = Stopwatch()..start();
        await socket.stopAccepting(within: within, room: () => 60000);
        expect(late, hasLength(count));
        expect(late, everyElement(isFalse));
        await Future<void>.delayed(within * 0.8 - watch.elapsed);
        expect(socket.isLate, isLate, reason: '$count had waited');
        await socket.finish();
      }
    },
  );

  test('a stop that is forced hands nobody on who still waits: they are '
      'closed', () async {
    final socket = await GracefulServerSocket.bind(
      '127.0.0.1',
      0,
      shared: true,
    );
    final taken = <Socket>[];
    socket.listen(taken.add);
    final ports = ReceivePort();
    final clients = await Isolate.spawn(_connectMany, (
      ports.sendPort,
      socket.port,
    ));
    await ports.first;
    _untilTheyWait(socket, 1500);
    Future<void>? forced;
    await socket.stopAccepting(
      room: () {
        // In the middle of the last call.
        if (socket.accepted > 700) {
          forced ??= Future(socket.finish);
        }
        return 60000;
      },
    );
    await forced!;
    final handedOn = taken.length;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    clients.kill(priority: Isolate.immediate);
    expect(socket.accepted, greaterThan(700));
    expect(handedOn, lessThan(200));
    expect(taken, hasLength(handedOn));
    for (final end in taken) {
      end.destroy();
    }
  }, testOn: 'linux');

  // How many files there is room for, as the system says it while others take
  // from it as well, and how many of 1,500 connections are taken in.
  for (final (name, room, least, most) in [
    (
      'all of them where files are free',
      (int taken) => 60000 - taken,
      1500,
      1500,
    ),
    ('as many as there is room for', (int taken) => 600 - taken, 500, 664),
    (
      'fewer when another worker takes as many',
      (int taken) => 600 - 2 * taken,
      200,
      364,
    ),
    ('a few where the system does not say', (int taken) => null, 448, 576),
  ]) {
    test('on the last call it takes in $name, and hands them on a few at a '
        'time', () async {
      await _lastCall(room, least: least, most: most);
    }, testOn: 'linux');
  }

  test('on the last call it hands nobody on, also when it starts to hurry: '
      'to serve them takes the time in which others connect', () async {
    final socket = await GracefulServerSocket.bind(
      '127.0.0.1',
      0,
      shared: true,
    );
    // How many it had accepted as each was handed on.
    final accepted = <int>[];
    socket.listen((connection) {
      accepted.add(socket.accepted);
      connection.destroy();
    });
    final ports = ReceivePort();
    final clients = await Isolate.spawn(_connectMany, (
      ports.sendPort,
      socket.port,
    ));
    await ports.first;
    _untilTheyWait(socket, 1500);
    var looks = 0;
    await socket.stopAccepting(
      room: () {
        looks++;
        // As the engine does, whose timer runs meanwhile.
        Timer.run(() => socket.isHurried = true);
        return 60000;
      },
    );
    clients.kill(priority: Isolate.immediate);
    expect(looks, greaterThan(1));
    expect(accepted, hasLength(1500));
    expect(accepted.toSet(), {1500});
    await socket.finish();
  }, testOn: 'linux');

  test('a quarter of the files stays free for the application, however often '
      'it looks', () async {
    // The soft limit of a systemd service.
    var taken = 0;
    final files = OpenFiles(limit: () => 1024, open: () => 100 + taken);
    await _lastCall(
      (accepted) {
        taken = accepted;
        return files.room();
      },
      least: 600,
      most: 1024 - 100 - 256,
    );
  }, testOn: 'linux');

  test('no room is left when the look itself finds no file', () {
    Never none() => throw const FileSystemException('', '', OSError('', 24));
    expect(OpenFiles(limit: none).room(), 0);
    var open = 100;
    final files = OpenFiles(
      limit: () => 1024,
      open: () => open < 900 ? open : none(),
    );
    expect(files.room(), 668);
    open = 900;
    expect(files.room(), 0);
    expect(
      OpenFiles(
        limit: () => throw const FileSystemException('', '', OSError('', 2)),
      ).room(),
      isNull,
      reason: 'no /proc',
    );
  });

  test('with the time running out who is handed on is late, also while the '
      'server hurries', () async {
    final socket = await GracefulServerSocket.bind(
      '127.0.0.1',
      0,
      shared: true,
    );
    final late = <bool>[];
    socket.listen((connection) {
      late.add(socket.isLate);
      if (!socket.isLate) {
        sleep(const Duration(milliseconds: 2)); // It is served.
      }
      connection.destroy();
    });
    final ports = ReceivePort();
    final clients = await Isolate.spawn(_connectMany, (
      ports.sendPort,
      socket.port,
    ));
    await ports.first;
    _untilTheyWait(socket, 1500);
    final hurry = Timer.periodic(
      const Duration(milliseconds: 5),
      (_) => socket.isHurried = true,
    );
    await socket.stopAccepting(
      within: const Duration(milliseconds: 1500),
      room: () => 60000,
    );
    hurry.cancel();
    clients.kill(priority: Isolate.immediate);
    expect(late, hasLength(1500));
    expect(late.first, isFalse);
    expect(late.last, isTrue);
    expect(late.where((late) => !late).length, greaterThan(150));
    await socket.finish();
  }, testOn: 'linux');

  for (final (name, forced) in [
    ('waits no longer than it is given', false),
    ('ends at once when it is forced', true),
  ]) {
    test('a listener that closes slowly: the stop $name, and who waits is '
        'served or let go', () async {
      final slow = SlowToClose();
      final socket = await slow.boundBy(
        () => GracefulServerSocket.bind('127.0.0.1', 0),
      );
      final taken = <Socket>[];
      socket.listen(taken.add);
      final connections = [for (var n = 0; n < 40; n++) _Connection()];
      connections.forEach(slow.connections.add);
      final watch = Stopwatch()..start();
      final within = Duration(milliseconds: forced ? 20000 : 300);
      final stopping = socket.stopAccepting(within: within, room: () => 60000);
      while (!slow.isClosing) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      if (forced) {
        unawaited(socket.finish());
      }
      await stopping;
      if (forced) {
        expect(watch.elapsedMilliseconds, lessThan(5000));
      } else {
        expect(watch.elapsedMilliseconds, inInclusiveRange(299, 5000));
      }
      expect(
        connections.where((one) => !taken.contains(one) && !one.isDestroyed),
        isEmpty,
      );
      slow.closed.complete();
      await socket.finish();
    });
  }

  test('several workers that stop at once take no more files than there '
      'are', () async {
    final sockets = [
      for (var n = 0; n < 5; n++)
        await GracefulServerSocket.bind('127.0.0.1', 0, shared: true),
    ];
    for (final socket in sockets) {
      socket.listen((connection) => connection.destroy());
    }
    int taken() => sockets.fold(0, (all, socket) => all + socket.accepted);
    final ports = ReceivePort();
    final clients = await Isolate.spawn(_connectEach, (
      ports.sendPort,
      [for (final socket in sockets) socket.port],
    ));
    await ports.first;
    for (final socket in sockets) {
      _untilTheyWait(socket, 100);
    }
    // Of 64 that are free half is kept, and each looks before any other took
    // one of them.
    await Future.wait([
      for (final socket in sockets)
        socket.stopAccepting(room: () => max(0, 32 - taken())),
    ]);
    clients.kill(priority: Isolate.immediate);
    expect(taken(), inInclusiveRange(5, 32));
    for (final socket in sockets) {
      await socket.finish();
    }
  }, testOn: 'linux');

  test('on Windows, where a timer of 1 ms takes a tick of its clock or two, '
      'the last call ends as well once nobody waits', () async {
    final socket = await GracefulServerSocket.bind('127.0.0.1', 0);
    socket.listen((connection) => connection.destroy());
    final watch = Stopwatch()..start();
    await onSlowClock(() => socket.stopAccepting(isWindows: true));
    expect(watch.elapsedMilliseconds, lessThan(1000));
    await socket.finish();
  });

  test('on a machine that is late with every timer the last call ends as well '
      'once nobody waits', () async {
    for (final queue in [null, () => null]) {
      final socket = await GracefulServerSocket.bind('127.0.0.1', 0);
      socket.listen((connection) => connection.destroy());
      final watch = Stopwatch()..start();
      await onSlowClock(
        () => socket.stopAccepting(queue: queue, isWindows: false),
      );
      expect(watch.elapsedMilliseconds, lessThan(1000));
      await socket.finish();
    }
  });

  // What a system reports late, or a few at a time, is played here: how many
  // come at once, how far apart, and what is said of those who wait.
  for (final (name, each, apart, queue) in [
    (
      'who is reported one at a time is taken in where nothing tells how many '
          'wait',
      1,
      1,
      (int left) => null,
    ),
    (
      'who is reported after some time is taken in where the system says that '
          'they wait',
      1,
      8,
      (int left) => left,
    ),
  ]) {
    test(name, () async {
      final slow = SlowToClose()..closed.complete();
      final socket = await slow.boundBy(
        () => GracefulServerSocket.bind('127.0.0.1', 0),
      );
      final taken = <Socket>[];
      socket.listen(taken.add);
      var left = 60;
      final reports = Timer.periodic(Duration(milliseconds: apart), (timer) {
        for (var n = 0; n < each && left > 0; n++) {
          left--;
          slow.connections.add(_Connection());
        }
      });
      final watch = Stopwatch()..start();
      await socket.stopAccepting(
        room: () => 60000,
        queue: () => queue(left),
        isWindows: false,
      );
      reports.cancel();
      expect(taken, hasLength(60));
      expect(watch.elapsedMilliseconds, lessThan(1500));
      await socket.finish();
    });
  }

  test('while others come all the time the last call ends as soon as nobody '
      'waits', () async {
    final slow = SlowToClose()..closed.complete();
    final socket = await slow.boundBy(
      () => GracefulServerSocket.bind('127.0.0.1', 0),
    );
    socket.listen((connection) => connection.destroy());
    final storm = Timer.periodic(const Duration(milliseconds: 1), (_) {
      for (var n = 0; n < 20; n++) {
        slow.connections.add(_Connection());
      }
    });
    var looks = 0;
    final watch = Stopwatch()..start();
    await socket.stopAccepting(
      room: () => 60000,
      queue: () => ++looks % 10 == 0 ? 0 : 3,
      isWindows: false,
    );
    storm.cancel();
    expect(looks, 10);
    expect(watch.elapsedMilliseconds, lessThan(1500));
    await socket.finish();
  });

  test(
    'Linux says how many wait to be accepted, on each kind of address',
    () async {
      for (final (address, to) in [
        (InternetAddress.loopbackIPv4, InternetAddress.loopbackIPv4),
        (InternetAddress.anyIPv4, InternetAddress.loopbackIPv4),
        (InternetAddress.loopbackIPv6, InternetAddress.loopbackIPv6),
        (InternetAddress.anyIPv6, InternetAddress.loopbackIPv4),
      ]) {
        // Many of them, so that this one is not among the first of the table.
        final others = [
          for (var n = 0; n < 40; n++) await ServerSocket.bind(address, 0),
        ];
        final socket = await ServerSocket.bind(address, 0);
        final queue = AcceptQueue(socket.address, socket.port);
        expect(queue.length(), 0, reason: '$address');
        final clients = [
          for (var n = 0; n < 20; n++) await Socket.connect(to, socket.port),
        ];
        expect(queue.length(), 20, reason: '$address');
        for (final end in clients) {
          end.destroy();
        }
        for (final each in [socket, ...others]) {
          await each.close();
        }
        expect(queue.length(), isNull, reason: '$address');
      }
    },
    testOn: 'linux',
  );

  test('and it takes in who waits', () async {
    await onSlowClock(
      () => _lastCall(
        (taken) => 60000 - taken,
        least: 1500,
        most: 1500,
        isWindows: true,
      ),
    );
  }, testOn: 'linux');

  test('with no file left it takes nobody in', () async {
    final slow = SlowToClose()..closed.complete();
    final socket = await slow.boundBy(
      () => GracefulServerSocket.bind('127.0.0.1', 0),
    );
    socket.listen((_) {});
    final stopping = socket.stopAccepting(room: () => 0);
    expect(slow.isClosing, isTrue, reason: 'before another can come');
    await stopping;
    await socket.finish();
  });

  test('who is handed on is late already when it would be by the time those '
      'before it are served', () async {
    final socket = await GracefulServerSocket.bind(
      '127.0.0.1',
      0,
      shared: true,
    );
    var served = 0;
    var refused = 0;
    socket.listen((connection) {
      if (socket.isLate) {
        refused++;
      } else {
        served++;
        sleep(const Duration(milliseconds: 25)); // 400 ms for a portion.
      }
      connection.destroy();
    });
    final ports = ReceivePort();
    final clients = await Isolate.spawn(_connectMany, (
      ports.sendPort,
      socket.port,
    ));
    await ports.first;
    _untilTheyWait(socket, 1500);
    // Late after a second and a half: the fourth portion would not be done.
    await socket.stopAccepting(
      within: const Duration(seconds: 2),
      room: () => 60000,
    );
    clients.kill(priority: Isolate.immediate);
    expect(served, inInclusiveRange(1, 3 * GracefulServerSocket.portion));
    expect(served + refused, 1500);
    await socket.finish();
  }, testOn: 'linux');

  test('says how many files there is room for: less than are free, and less '
      'with each that is open', () async {
    // The other tests in this process open and close files as well: it takes
    // a moment in which they do not.
    final seen = <int>[];
    while (seen.length < 100) {
      final before = OpenFiles().room()!;
      expect(before, greaterThan(0));
      final open = [
        for (var n = 0; n < 40; n++) File('/proc/self/limits').openSync(),
      ];
      final less = before - OpenFiles().room()!;
      for (final file in open) {
        file.closeSync();
      }
      // One each, or half of one where few are left.
      if (less == 40 || less == 20) {
        return;
      }
      seen.add(less);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fail('40 files more took from the room: $seen');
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

/// Does nothing else until [count] wait to be accepted by [socket]: nothing
/// is accepted meanwhile. How long they take to connect is the machine's.
void _untilTheyWait(GracefulServerSocket socket, int count) {
  final queue = AcceptQueue(socket.address, socket.port);
  final watch = Stopwatch()..start();
  while (queue.length()! < count) {
    if (watch.elapsed > const Duration(seconds: 20)) {
      fail('${queue.length()} of $count have connected');
    }
    sleep(const Duration(milliseconds: 5));
  }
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

/// The same for 100 connections to each of several ports.
Future<void> _connectEach((SendPort, List<int>) to) async {
  final (ports, each) = to;
  ports.send(null);
  final sockets = await Future.wait([
    for (final port in each)
      for (var n = 0; n < 100; n++) Socket.connect('127.0.0.1', port),
  ]);
  await Future<void>.delayed(const Duration(minutes: 1));
  for (final socket in sockets) {
    socket.destroy();
  }
}

/// A connection of which only its end matters.
final class _Connection extends Stream<Uint8List> implements Socket {
  bool isDestroyed = false;

  @override
  void destroy() => isDestroyed = true;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => const Stream<Uint8List>.empty().listen(onData);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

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

/// 1,500 connections wait in the kernel when it stops: how many it takes in.
Future<void> _lastCall(
  int? Function(int taken) room, {
  required int least,
  required int most,
  bool? isWindows,
}) async {
  final socket = await GracefulServerSocket.bind('127.0.0.1', 0, shared: true);
  final taken = <Socket>[];
  var others = 0;
  var atOnce = 0;
  var sinceLast = 0;
  socket.listen((connection) {
    taken.add(connection);
    atOnce = max(atOnce, ++sinceLast);
  });
  final ports = ReceivePort();
  final clients = await Isolate.spawn(_connectMany, (
    ports.sendPort,
    socket.port,
  ));
  await ports.first;
  _untilTheyWait(socket, 1500);
  final turns = Timer.periodic(Duration.zero, (_) {
    others++;
    sinceLast = 0;
  });
  await socket.stopAccepting(
    room: () => room(socket.accepted),
    isWindows: isWindows,
  );
  turns.cancel();
  clients.kill(priority: Isolate.immediate);
  expect(socket.accepted, inInclusiveRange(least, most));
  expect(taken, hasLength(socket.accepted));
  expect(atOnce, lessThanOrEqualTo(4 * GracefulServerSocket.portion));
  expect(others, greaterThan(5));
  for (final end in taken) {
    end.destroy();
  }
  await socket.finish();
}
