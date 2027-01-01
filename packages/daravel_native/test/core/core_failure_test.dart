// A fault inside the native core that it could catch: this isolate loses the
// connections it had, and goes on.
// ignore_for_file: experimental_member_use
@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/native_core.dart';
import 'package:daravel_native/src/core/core.dart'
    show CoreHttpEvents, CoreSocketEvents;
import 'package:test/test.dart';

import '../support/backend.dart';
import '../support/without_stderr.dart';

/// An error that fails as it is written.
final class _Mute implements Exception {
  @override
  String toString() => throw StateError('no words');
}

/// A server that counts how often it is told that it is lost.
final class _Listening implements CoreHttpEvents {
  _Listening(NativeCore core) {
    core
      ..http = this
      ..listen(
        InternetAddress.loopbackIPv4,
        0,
        shared: false,
        headBytes: 1 << 16,
        headFields: 100,
        inlineBody: 0,
        maxConnections: 10,
        idle: const Duration(seconds: 5),
        head: const Duration(seconds: 5),
        body: const Duration(seconds: 5),
        stall: const Duration(seconds: 5),
      );
  }

  int losses = 0;

  @override
  void lost() => losses++;
  @override
  void request(Uint8List batch, ByteData data, int at) {}
  @override
  void body(int id, int end, Uint8List bytes) {}
  @override
  void gone(int id) {}
  @override
  void flushed(int id) {}
}

void main() {
  final core = testCore();
  if (core == null) {
    test('a core that fails', () {}, skip: 'No library of the core here.');
    return;
  }

  late List<String> logged;
  setUp(() {
    logged = [];
    core.log = logged.add;
  });

  Future<(ServerTransportListener, List<ServerTransportExchange>)>
  serve() async {
    final exchanges = <ServerTransportExchange>[];
    final server = await CoreTransport().bind(
      const ServeOptions(host: '127.0.0.1', port: 0),
      (exchange) {
        if (exchange.target.path == '/held') {
          exchanges.add(exchange);
          return;
        }
        unawaited(
          exchange.respond(
            ServerTransportResponse(
              status: 200,
              headers: Headers(),
              bytes: utf8.encode('hello'),
            ),
          ),
        );
      },
    );
    return (server, exchanges);
  }

  Future<String> get(int port, String path) async {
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

  test('requests and client sockets end, and the server serves on', () async {
    final (server, held) = await serve();
    final port = server.port;
    final echo = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final peers = <Socket>[];
    echo.listen((peer) {
      peers.add(peer);
      peer.listen(peer.add, onError: (Object _) {});
    });
    final client = await CoreSocket.connect(core, '127.0.0.1', echo.port);
    final heard = <String>[];
    client.listen(
      (event) => heard.add('$event'.split('.').last),
      onError: (Object error) => heard.add('${error.runtimeType}'),
      onDone: () => heard.add('done'),
    );
    final cut = get(port, '/held');
    while (held.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }

    core.fail();
    expect(await cut, anyOf('', 'reset'));
    expect(await get(port, '/'), endsWith('\r\n\r\nhello'));
    expect(heard, ['write', 'SocketException', 'closed', 'done']);
    expect(logged.single, contains('lost 1 requests and 1 connections'));

    // The answer to a request that is gone reaches no request that came
    // after it, and a new client socket works.
    final later = get(port, '/held');
    while (held.length < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    for (final (i, body) in ['of the old one', 'of the new one'].indexed) {
      await held[i].respond(
        ServerTransportResponse(
          status: 200,
          headers: Headers(),
          bytes: utf8.encode(body),
        ),
      );
    }
    expect(await later, endsWith('\r\n\r\nof the new one'));
    final again = await CoreSocket.connect(core, '127.0.0.1', echo.port);
    again.write([7]);
    expect(await again.firstWhere((e) => e == RawSocketEvent.read), isNotNull);

    await server.close();
    await server.forceClose();
    for (final peer in peers) {
      peer.destroy();
    }
    await echo.close();
    expect(core.openRequests, 0);
  });

  test('a log that throws holds up nothing of it', () async {
    core.log = (_) => throw StateError('no log');
    final (server, _) = await serve();
    final echo = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(echo.close);
    echo.listen((peer) => peer.listen(null, onError: (Object _) {}));
    final client = await CoreSocket.connect(core, '127.0.0.1', echo.port);
    final heard = client.drain<void>().then<Object?>(
      (_) => null,
      onError: (Object error) => error,
    );
    core.fail();
    expect(
      await heard.timeout(const Duration(seconds: 2)),
      isA<SocketException>(),
    );
    expect(await get(server.port, '/'), endsWith('\r\n\r\nhello'));
    await server.forceClose();
  });

  // On a core of its own: the fourth failure of one in a minute ends the
  // process.
  for (final (what, error, isClosed) in [
    ('and an stderr that is closed', StateError('no log'), true),
    ('an error without words', _Mute(), false),
  ]) {
    test('a log that throws, $what: it recovers', () async {
      final own = NativeCore.open()!..log = (_) => throw error;
      addTearDown(own.close);
      if (isClosed) {
        IOOverrides.global = WithoutStderr();
        addTearDown(() => IOOverrides.global = null);
      }
      final echo = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(echo.close);
      echo.listen((peer) => peer.listen(null, onError: (Object _) {}));
      final client = await CoreSocket.connect(own, '127.0.0.1', echo.port);
      final heard = client.drain<void>().then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      own.fail();
      expect(
        await heard.timeout(const Duration(seconds: 10)),
        isA<SocketException>(),
      );
      final next = await CoreSocket.connect(own, '127.0.0.1', echo.port);
      await next.close();
    });
  }

  group('what is called as a failure is told', () {
    late NativeCore own;
    late ServerSocket echo;
    late List<String> said;
    setUp(() async {
      said = [];
      own = NativeCore.open()!..log = said.add;
      addTearDown(own.close);
      echo = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(echo.close);
      echo.listen((peer) => peer.listen(peer.add, onError: (Object _) {}));
    });

    /// [opened] hears of the connect, and of its end if that comes first.
    void connect(void Function() opened) => own.connectSocket(
      InternetAddress.loopbackIPv4,
      echo.port,
      const Duration(seconds: 5),
      CoreSocketEvents(
        opened: (_, _) => opened(),
        data: (_) {},
        ended: (_) {},
        written: () {},
      ),
    );

    test('a log that connects hears of it once, and keeps its '
        'connection', () async {
      final told = <Future<RawSocket>>[];
      own.log = (message) {
        said.add(message);
        // A fourth failure would end the process.
        if (said.length < 3) {
          told.add(CoreSocket.connect(own, '127.0.0.1', echo.port));
        }
      };
      final isHeld = Completer<bool>();
      connect(() {
        // Fetched at once after this batch, and told in a turn of its own.
        own.fail();
        scheduleMicrotask(() => isHeld.complete(own.holdsBatch));
      });
      expect(await isHeld.future, isTrue);
      // Before that turn: it has to be on the new core.
      final next = await CoreSocket.connect(own, '127.0.0.1', echo.port);
      addTearDown(next.close);

      expect(said, [contains('lost 0 requests and 1 connections')]);
      final logs = await told.single;
      addTearDown(logs.close);
      logs.write([7]);
      await logs
          .firstWhere((event) => event == RawSocketEvent.read)
          .timeout(const Duration(seconds: 5));
    });

    test('a server that a socket begins is not one that was lost', () {
      _Listening? begun;
      connect(() => begun = _Listening(own));
      own
        ..fail()
        ..handOver();
      expect(begun?.losses, 0);
      expect(said, hasLength(1));

      // The next one is its own.
      own
        ..fail()
        ..handOver();
      expect(begun?.losses, 1);
    });

    test('a server hears of two failures at once one time', () {
      final server = _Listening(own);
      connect(
        () => own
          ..fail()
          ..handOver(),
      );
      own
        ..fail()
        ..handOver();
      expect(said, hasLength(2));
      expect(server.losses, 1);
    });
  });

  test('a stopping server does not listen again', () async {
    final (server, held) = await serve();
    final cut = get(server.port, '/held');
    while (held.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final closed = server.close();
    core.fail();
    // It waits for the handler, whose client is gone.
    await held.single.respond(
      ServerTransportResponse(status: 200, headers: Headers(), bytes: const []),
    );
    await closed;
    await cut;
    await expectLater(
      Socket.connect('127.0.0.1', server.port),
      throwsA(isA<SocketException>()),
    );
    await server.forceClose();
  });

  test('a core that keeps failing ends the process', () async {
    final result = await Process.run(Platform.resolvedExecutable, [
      'test/fixtures/failing_core.dart',
    ]);
    expect(result.exitCode, 70, reason: '${result.stderr}');
    expect('${result.stderr}', contains('failed 4 times in a minute'));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
