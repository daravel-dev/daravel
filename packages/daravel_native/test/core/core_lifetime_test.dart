// What becomes of connections when an isolate, a server or an answer ends
// in the middle.
// ignore_for_file: experimental_member_use
@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/native_core.dart';
import 'package:test/test.dart';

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
  final core = NativeCore.instance;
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
}
