// What becomes of connections when an isolate, a server or an answer ends
// in the middle.
// ignore_for_file: experimental_member_use
@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/native_core.dart';
import 'package:test/test.dart';

import '../support/backend.dart';

/// Longer than the end of a connection takes, far less than a deadline.
const _soon = Duration(seconds: 2);

/// Says goodbye as a driver does, closes, and ends at once.
Future<void> _leave(int port) async {
  final socket = await CoreSocket.connect(
    NativeCore.instance!,
    '127.0.0.1',
    port,
  );
  socket.write(utf8.encode('bye'));
  unawaited(socket.close());
  Isolate.exit();
}

/// Writes until neither the system nor the socket takes more, closes, and has
/// nothing more to do. Tells how much was taken.
Future<void> _writeAndClose((int, SendPort) at) async {
  final (port, told) = at;
  final socket = await CoreSocket.connect(
    NativeCore.instance!,
    '127.0.0.1',
    port,
  );
  var taken = 0;
  for (;;) {
    final n = socket.write(Uint8List(1 << 18));
    if (n == 0) break;
    taken += n;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  await socket.close();
  told.send(taken);
}

/// Ends both sides of a socket whose read events nobody wants.
Future<void> _endBoth((int, List<SocketDirection>) of) async {
  final (port, directions) = of;
  final socket = await CoreSocket.connect(
    NativeCore.instance!,
    '127.0.0.1',
    port,
  );
  socket.listen((_) {});
  socket.readEventsEnabled = false;
  directions.forEach(socket.shutdown);
}

/// Writes until its only socket takes no more, closes it as the peer says
/// something, and is busy until there is a file at the path it is given: then
/// the peer has read what the system had. Then it says one thing more, for a
/// socket that is gone. Tells how much was taken, when the socket is closed,
/// and whether the core held the isolate then and once the next turn is over.
Future<void> _closeAndSpeak((int, SendPort, String) at) async {
  final (port, told, path) = at;
  final core = NativeCore.instance!;
  final socket = await CoreSocket.connect(core, '127.0.0.1', port);
  socket.listen((event) {
    if (event != RawSocketEvent.read) return;
    unawaited(socket.close());
    told.send('closed');
    final waited = Stopwatch()..start();
    while (!File(path).existsSync()) {
      if (waited.elapsed > const Duration(seconds: 20)) {
        return told.send('The peer did not read.');
      }
      sleep(const Duration(milliseconds: 5));
    }
    final before = core.holdsIsolate;
    core.shutdownSocket(0);
    scheduleMicrotask(() => told.send((before, core.holdsIsolate)));
  });
  var taken = 0;
  // Once is not enough: the buffers of the system grow for a while, and would
  // take what the socket has left.
  for (var refused = 0; ;) {
    final n = socket.write(Uint8List(1 << 18));
    taken += n;
    refused = n == 0 ? refused + 1 : 0;
    if (refused == 10) break;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  told.send(taken);
}

/// Opens a core for which there is no memory, and has nothing more to do.
void _openWithoutRoom(SendPort told) {
  try {
    NativeCore.open(1 << 62);
  } on OutOfMemoryError {
    told.send('no memory');
  }
}

/// Serves, holds a connection, and ends without a word when told to.
Future<void> _vanish((int, SendPort) at) async {
  final (port, told) = at;
  await CoreSocket.connect(NativeCore.instance!, '127.0.0.1', port);
  final server = await CoreTransport().bind(
    const ServeOptions(host: '127.0.0.1', port: 0),
    (_) {},
  );
  final end = RawReceivePort();
  end.handler = (Object? _) => Isolate.exit();
  told.send((server.port, end.sendPort));
}

/// Stops the second server of an isolate by force while a connection that it
/// upgraded is open and never ends; then ends without a word when told to.
Future<void> _forced(SendPort told) async {
  Future<ServerTransportListener> serve(
    void Function(ServerTransportExchange exchange) onExchange,
  ) => CoreTransport().bind(
    const ServeOptions(host: '127.0.0.1', port: 0),
    onExchange,
  );
  await serve((_) {}); // Has the isolate's core, so the next has its own.
  final upgraded = Completer<Socket>();
  final server = await serve(
    (exchange) => upgraded.complete(
      (exchange as ServerTransportUpgradable).detach(const []),
    ),
  );
  final end = RawReceivePort();
  end.handler = (Object? _) => Isolate.exit();
  told.send((server.port, end.sendPort));
  // It never ends: that is the test.
  // ignore: close_sinks
  final socket = await upgraded.future;
  socket.listen((_) {});
  await server.forceClose();
  socket.write('still here');
}

/// Serves one request, closes, and has nothing more to do.
Future<void> _serveAndClose(SendPort told) async {
  final served = Completer<void>();
  final server = await CoreTransport().bind(
    const ServeOptions(host: '127.0.0.1', port: 0),
    (exchange) {
      unawaited(_answer(exchange, utf8.encode('done')));
      served.complete();
    },
  );
  told.send(server.port);
  await served.future;
  await server.close();
}

/// Serves until it is killed.
Future<void> _serve(SendPort told) async {
  final server = await CoreTransport().bind(
    const ServeOptions(host: '127.0.0.1', port: 0),
    (exchange) => unawaited(_answer(exchange, utf8.encode('done'))),
  );
  told.send(server.port);
}

/// Asks again as soon as it is answered, until the connection ends. Every
/// answer calls [onAnswer].
Future<void> _askOn(int port, void Function() onAnswer) async {
  final socket = await Socket.connect('127.0.0.1', port);
  socket.done.ignore(); // A failed write is told here as well.
  final request = utf8.encode('GET / HTTP/1.1\r\nHost: a\r\n\r\n');
  socket.add(request);
  try {
    await for (final _ in socket) {
      onAnswer();
      socket.add(request);
    }
  } on SocketException {
    // Reset: the end that is waited for.
  } finally {
    socket.destroy();
  }
}

Future<void> _answer(ServerTransportExchange exchange, List<int> bytes) =>
    exchange.respond(
      ServerTransportResponse(status: 200, headers: Headers(), bytes: bytes),
    );

Future<String> _get(int port, String path) async {
  final socket = await Socket.connect('127.0.0.1', port);
  socket.write('GET $path HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n');
  try {
    return await utf8.decodeStream(socket);
  } on SocketException {
    return 'reset';
  } finally {
    socket.destroy();
  }
}

void main() {
  final core = testCore();
  if (core == null) {
    test('the end of a core', () {}, skip: 'No library of the core here.');
    return;
  }

  late ServerSocket database;
  late StreamIterator<Socket> connections;
  setUp(() async {
    database = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    connections = StreamIterator(database);
  });
  tearDown(() async {
    await connections.cancel();
    await database.close();
  });

  test('a close reaches the peer though the isolate ends at once', () async {
    await Isolate.spawn(_leave, database.port);
    expect(await connections.moveNext(), isTrue);
    expect(await utf8.decodeStream(connections.current).timeout(_soon), 'bye');
  });

  test('what a socket took before it closed arrives, though its isolate has '
      'nothing more to do, which ends then', () async {
    final told = ReceivePort();
    final ended = ReceivePort();
    await Isolate.spawn(_writeAndClose, (
      database.port,
      told.sendPort,
    ), onExit: ended.sendPort);
    expect(await connections.moveNext(), isTrue);
    final taken = await told.first as int;
    // Time to end in, for an isolate that nothing holds.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final got = connections.current.fold<int>(0, (n, b) => n + b.length);
    expect(await got.timeout(_soon * 5), taken);
    await ended.first.timeout(_soon);
  });

  for (final (name, directions) in [
    ('receive, then send', [SocketDirection.receive, SocketDirection.send]),
    ('send, then receive', [SocketDirection.send, SocketDirection.receive]),
  ]) {
    test('a socket that ended both sides, $name, holds no isolate, whether or '
        'not somebody reads', () async {
      final ended = ReceivePort();
      await Isolate.spawn(_endBoth, (
        database.port,
        directions,
      ), onExit: ended.sendPort);
      // The peer keeps its side open.
      expect(await connections.moveNext(), isTrue);
      await ended.first.timeout(_soon);
    });
  }

  test('a closed socket whose end comes with the turn that is taken at once '
      'holds no isolate from then on', () async {
    // Its end may come to nobody else: the helper thread says nothing of what
    // a turn has taken before it looked.
    final told = ReceivePort();
    final heard = StreamIterator(told);
    final ended = ReceivePort();
    final folder = await Directory.systemTemp.createTemp('daravel_drained_');
    addTearDown(() => folder.delete(recursive: true));
    final drained = File('${folder.path}/drained');
    await Isolate.spawn(_closeAndSpeak, (
      database.port,
      told.sendPort,
      drained.path,
    ), onExit: ended.sendPort);
    expect(await connections.moveNext(), isTrue);
    await heard.moveNext();
    final taken = heard.current as int;
    connections.current.write('x');
    await heard.moveNext();
    expect(heard.current, 'closed');
    // The rest is with the socket, which gives it to the system in a turn.
    var left = taken - (256 << 10);
    if (left <= 0) drained.createSync();
    connections.current.listen((bytes) {
      if (left > 0 && (left -= bytes.length) <= 0) drained.createSync();
    });
    await heard.moveNext();
    // On macOS the system may have taken the rest before the close: the end is
    // known at once then.
    expect(
      heard.current,
      Platform.isMacOS ? anyOf((true, false), (false, false)) : (true, false),
    );
    await ended.first.timeout(_soon);
    told.close();
  });

  test(
    'an isolate that just ends closes its connections and its server',
    () async {
      final told = ReceivePort();
      await Isolate.spawn(_vanish, (database.port, told.sendPort));
      expect(await connections.moveNext(), isTrue);
      final (port, end) = await told.first as (int, SendPort);
      final client = await Socket.connect('127.0.0.1', port);
      addTearDown(client.destroy);
      final ended = [
        connections.current.drain<void>(),
        client.drain<void>(),
      ].map((end) => end.catchError((Object _) {})).wait;
      end.send(null);
      await ended.timeout(_soon);
      await expectLater(
        Socket.connect('127.0.0.1', port),
        throwsA(isA<SocketException>()),
      );
    },
  );

  test(
    'a core that finds no memory leaves no thread behind',
    () async {
      // In a process of its own: other test files of this one have cores that
      // come and go.
      final result = await Process.run(Platform.resolvedExecutable, [
        'test/fixtures/core_without_room.dart',
      ]);
      // With one core that works, and after five that do not.
      expect(result.stdout, '1 1\n', reason: '${result.stderr}');
    },
    testOn: 'linux',
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('a core that finds no memory holds no isolate', () async {
    for (var i = 0; i < 5; i++) {
      final told = ReceivePort();
      final ended = ReceivePort();
      await Isolate.spawn(
        _openWithoutRoom,
        told.sendPort,
        onExit: ended.sendPort,
      );
      expect(await told.first.timeout(_soon), 'no memory');
      await ended.first.timeout(_soon);
    }
  }, testOn: 'linux');

  test('a server of its own core, stopped by force: a connection that it '
      'upgraded goes on, and ends with the isolate', () async {
    final told = ReceivePort();
    await Isolate.spawn(_forced, told.sendPort);
    final (port, end) = await told.first as (int, SendPort);
    final client = await Socket.connect('127.0.0.1', port);
    addTearDown(client.destroy);
    client.write('GET / HTTP/1.1\r\nHost: a\r\n\r\n');
    final got = StreamIterator(client);
    expect(await got.moveNext().timeout(_soon), isTrue);
    expect(utf8.decode(got.current), 'still here');
    end.send(null);
    expect(await got.moveNext().timeout(_soon), isFalse);
  });

  test('an isolate ends by itself once its server closed', () async {
    final told = ReceivePort();
    final ended = ReceivePort();
    await Isolate.spawn(_serveAndClose, told.sendPort, onExit: ended.sendPort);
    expect(await _get(await told.first as int, '/'), endsWith('done'));
    await ended.first.timeout(_soon);
  });

  // The VM closes the core then, on a thread that no collection can stop,
  // while the core's own thread may be telling the isolate of a request.
  test('an isolate killed while requests arrive ends, 200 times', () async {
    for (var i = 0; i < 200; i++) {
      final told = ReceivePort();
      final ended = ReceivePort();
      final isolate = await Isolate.spawn(
        _serve,
        told.sendPort,
        onExit: ended.sendPort,
      );
      final port = await told.first as int;
      final isBusy = Completer<void>();
      var answers = 0;
      final clients = [
        for (var c = 0; c < 3; c++)
          _askOn(port, () {
            if (++answers == 10 + i % 7) isBusy.complete();
          }),
      ].wait;
      await isBusy.future.timeout(_soon);
      isolate.kill(
        priority: i.isEven ? Isolate.immediate : Isolate.beforeNextEvent,
      );
      await ended.first.timeout(_soon, onTimeout: () => fail('$i hangs'));
      await clients.timeout(_soon);
    }
  });

  test('a server that closed leaves the core to the next', () async {
    Future<ServerTransportListener> serve(String text) => CoreTransport().bind(
      const ServeOptions(host: '127.0.0.1', port: 0),
      (exchange) => unawaited(_answer(exchange, utf8.encode(text))),
    );
    final first = await serve('first');
    expect(await _get(first.port, '/'), endsWith('first'));
    await first.close();
    expect(core.http, isNull);
    final second = await serve('second');
    addTearDown(second.forceClose);
    expect(core.http, isNotNull);
    // Late, and none of its business.
    await first.forceClose();
    await first.close();
    expect(await _get(second.port, '/'), endsWith('second'));
  });

  for (final how in ['close', 'forceClose']) {
    test('a server stopped by force from within its $how leaves the core to '
        'the next', () async {
      Future<ServerTransportListener> serve(String text) =>
          CoreTransport().bind(
            const ServeOptions(host: '127.0.0.1', port: 0),
            (exchange) => unawaited(_answer(exchange, utf8.encode(text))),
          );
      final first = await serve('first');
      final second = Completer<ServerTransportListener>();
      // Heard in the last turn of the first server, which its end works. A
      // close works one before that, which makes the last one hear more.
      final listener = await RawServerSocket.bind('127.0.0.1', 0);
      addTearDown(listener.close);
      final here = await CoreSocket.connect(core, '127.0.0.1', listener.port);
      final there = await listener.first;
      addTearDown(there.close);
      var turns = how == 'close' ? 2 : 1;
      here.listen((event) {
        if (event != RawSocketEvent.read) return;
        here.read();
        if (--turns > 0) {
          there.write([1]);
        } else if (turns == 0) {
          unawaited(first.forceClose());
          second.complete(serve('second'));
        }
      });
      await Future<void>.delayed(Duration.zero);
      // Nothing is waited for from here on, so it is not heard before.
      there.write([1]);
      sleep(const Duration(milliseconds: 50));
      final ended = how == 'close' ? first.close() : first.forceClose();
      await ended.timeout(_soon);
      final next = await second.future.timeout(_soon);
      addTearDown(next.forceClose);
      expect(core.http, isNotNull);
      expect(await _get(next.port, '/'), endsWith('second'));
      await here.close();
    });
  }

  test('a client may take its time without a send timeout', () async {
    // The other one shows that the time is long enough.
    const short = Duration(milliseconds: 100);
    // Its own goes before that of the server.
    for (final (timeout, ofServer, isWhole) in [
      (Duration.zero, short, true),
      (short, Duration.zero, false),
      (null, Duration.zero, true),
      (null, short, false),
    ]) {
      final long = Uint8List(24 << 20);
      final server = await CoreTransport(sendTimeout: timeout).bind(
        ServeOptions(host: '127.0.0.1', port: 0, sendTimeout: ofServer),
        (exchange) => unawaited(_answer(exchange, long)),
      );
      addTearDown(server.forceClose);
      final client = await Socket.connect('127.0.0.1', server.port);
      client.write('GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n');
      var got = 0;
      final ended = Completer<void>();
      final reads = client.listen(
        (bytes) => got += bytes.length,
        onError: (Object _) {},
        onDone: ended.complete,
      )..pause();
      await Future<void>.delayed(const Duration(milliseconds: 900));
      reads.resume();
      await ended.future.timeout(_soon * 2);
      await reads.cancel();
      expect(got > long.length, isWhole, reason: '$timeout, $ofServer: $got');
      client.destroy();
    }
  });

  test('a body that is no bytes costs its own answer only', () async {
    final logged = <String>[];
    core.log = logged.add;
    final server = await CoreTransport().bind(
      const ServeOptions(host: '127.0.0.1', port: 0),
      (exchange) async {
        try {
          await _answer(
            exchange,
            exchange.target.path == '/bad'
                ? <Object>[1, 'x'].cast<int>()
                : utf8.encode('hello'),
          );
        } on TypeError {
          exchange.abort();
        }
      },
    );
    addTearDown(server.forceClose);
    final socket = await CoreSocket.connect(core, '127.0.0.1', database.port);
    expect(await connections.moveNext(), isTrue);
    for (var i = 0; i < 5; i++) {
      expect(await _get(server.port, '/bad'), anyOf('', 'reset'));
      expect(await _get(server.port, '/'), endsWith('\r\n\r\nhello'));
    }
    socket.write(utf8.encode('still here'));
    await socket.close();
    expect(await utf8.decodeStream(connections.current), 'still here');
    expect(logged, isEmpty);
  });

  test('a server that ends while it hears of a request leaves the next one '
      'alone', () async {
    final again = Completer<ServerTransportListener>();
    late final ServerTransportListener first;
    first = await CoreTransport().bind(
      const ServeOptions(host: '127.0.0.1', port: 0),
      (_) {
        unawaited(first.forceClose());
        again.complete(
          CoreTransport().bind(
            ServeOptions(host: '127.0.0.1', port: first.port),
            (exchange) => unawaited(_answer(exchange, utf8.encode('second'))),
          ),
        );
      },
    );
    expect(await _get(first.port, '/'), anyOf('', 'reset'));
    final second = await again.future;
    addTearDown(second.forceClose);
    expect(await _get(second.port, '/'), endsWith('\r\n\r\nsecond'));
  });

  test('a client that never reads holds back what it is sent', () async {
    // Both ways out of the application: an answer that streams, and the
    // socket of a connection it upgraded.
    for (final upgraded in [false, true]) {
      final chunk = List<int>.filled(16 << 10, 1);
      var made = 0;
      Stream<List<int>> endless() async* {
        while (true) {
          made += chunk.length;
          yield chunk;
        }
      }

      final server = await CoreTransport().bind(
        const ServeOptions(host: '127.0.0.1', port: 0),
        (exchange) {
          if (upgraded) {
            (exchange as ServerTransportUpgradable)
                .detach(const [])
                .addStream(endless())
                .ignore();
          } else {
            exchange
                .respond(
                  ServerTransportResponse(
                    status: 200,
                    headers: Headers(),
                    stream: endless(),
                  ),
                )
                .ignore();
          }
        },
      );
      addTearDown(server.forceClose);
      final client = await RawSocket.connect('127.0.0.1', server.port);
      client
        ..readEventsEnabled = false
        ..write(utf8.encode('GET / HTTP/1.1\r\nHost: a\r\n\r\n'));
      var before = -1;
      while (made != before) {
        before = made;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      // What the system's buffers take on both sides, and no more.
      expect(made, inInclusiveRange(32 << 10, 16 << 20), reason: '$upgraded');
      await client.close();
    }
  });
}
