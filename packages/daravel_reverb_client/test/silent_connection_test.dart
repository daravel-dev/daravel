@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel_reverb_client/daravel_reverb_client.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'fake_pusher.dart';

/// A server, or a network, that opens a connection and then does not do
/// what the protocol says: the client tries again instead of waiting for
/// ever, as pusher-js does.
void main() {
  late FakePusher server;
  final clients = <Echo>[];

  setUp(() async => server = await FakePusher.start());

  tearDown(() async {
    for (final echo in clients) {
      await echo.disconnect();
    }
    clients.clear();
    await server.close();
  });

  Echo echo({
    String? host,
    EchoAuth? auth,
    Duration connect = const Duration(seconds: 1),
    Duration activity = const Duration(seconds: 120),
    Duration pong = const Duration(seconds: 30),
    EchoConnector? connector,
  }) {
    final client = Echo.reverb(
      key: 'app-key',
      host: host ?? server.host,
      auth: auth,
      connectTimeout: connect,
      activityTimeout: activity,
      pongTimeout: pong,
      connector: connector,
      reconnectBase: const Duration(milliseconds: 20),
      reconnectMax: const Duration(milliseconds: 200),
      autoConnect: false,
    );
    clients.add(client);
    return client;
  }

  Future<void> until(bool Function() done, String what) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!done()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('Never: $what');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Map<String, Object?> established(Object? socketId) => {
    'event': 'pusher:connection_established',
    'data': {'socket_id': socketId, 'activity_timeout': 30},
  };

  group('a connection that opens and stays silent', () {
    test('is given up after connectTimeout, and the next one subscribes what '
        'was asked for meanwhile', () async {
      server.greeting = (n) => n == 1 ? null : established('$n.1');
      final client = echo();
      final states = <EchoConnectionState>[];
      client.onConnectionStateChange.listen(states.add);
      client
        ..connect()
        ..channel('news');
      await until(() => client.channels['news']!.subscribed, 'subscribed');
      expect(states, [
        EchoConnectionState.connecting,
        EchoConnectionState.unavailable,
        EchoConnectionState.connecting,
        EchoConnectionState.connected,
      ]);
      expect(server.connections, hasLength(2));
    });

    test('so is one whose upgrade is never answered', () async {
      final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      var asked = 0;
      final sockets = <Socket>[];
      var ended = 0;
      silent.listen((socket) {
        asked++;
        sockets.add(socket);
        socket.listen(
          (_) {},
          onError: (Object _) {},
          onDone: () {
            ended++;
            socket.destroy();
          },
        );
      });
      addTearDown(() async {
        for (final socket in sockets) {
          socket.destroy();
        }
        await silent.close();
      });
      final client = echo(host: 'ws://127.0.0.1:${silent.port}')..connect();
      await until(() => asked > 1, 'a second try');
      // The one before does not stay open for ever.
      await until(() => ended == 1, 'the first connection closed');
      await client.disconnect();
      await until(() => ended == 2, 'the second one closed');
    });

    test('a WebSocket that fails as it is given up is no error of '
        'nobody', () async {
      final thrown = <Object>[];
      await runZonedGuarded(() async {
        final client = echo(
          connect: const Duration(milliseconds: 50),
          connector: (_) => _Unclosable(),
        )..connect();
        await until(
          () => client.connectionState == EchoConnectionState.unavailable,
          'given up',
        );
        await client.disconnect();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }, (error, _) => thrown.add(error));
      expect(thrown, isEmpty);
    });

    test('each try that ran out gives the next one twice the time', () async {
      server.greeting = (_) => null;
      final client = echo(connect: const Duration(milliseconds: 100));
      final waited = <int>[];
      final watch = Stopwatch();
      client.onConnectionStateChange.listen((state) {
        if (state == EchoConnectionState.connecting) {
          watch
            ..reset()
            ..start();
        } else if (state == EchoConnectionState.unavailable) {
          waited.add(watch.elapsedMilliseconds);
        }
      });
      client.connect();
      await until(() => waited.length == 4, 'four tries');
      expect(waited[1], greaterThanOrEqualTo(195));
      expect(waited[2], greaterThanOrEqualTo(395));
      // Four times is the most.
      expect(waited[3], inInclusiveRange(395, 750));
    });

    test('a connection that was greeted in time is not touched', () async {
      final client = echo()..connect();
      await until(() => client.socketId != null, 'connected');
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expect(client.connectionState, EchoConnectionState.connected);
      expect(server.connections, hasLength(1));
    });

    test('disconnect() during it is the end', () async {
      server.greeting = (_) => null;
      final client = echo()..connect();
      await until(() => server.connections.isNotEmpty, 'open');
      await client.disconnect();
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expect(client.connectionState, EchoConnectionState.disconnected);
      expect(server.connections, hasLength(1));
    });

    test('disconnect() ends although nothing of the WebSocket does', () async {
      final socket = _Unclosable(ends: false);
      final client = echo(connector: (_) => socket)..connect();
      await client.disconnect().timeout(const Duration(seconds: 2));
      expect(client.connectionState, EchoConnectionState.disconnected);
      expect(socket.closed, isTrue);
    });

    test('disconnect() ends although the upgrade is never answered, and a late '
        'answer is closed', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final asked = Completer<HttpRequest>();
      server.listen(asked.complete);
      final client = echo(
        host: 'ws://127.0.0.1:${server.port}',
        connect: const Duration(seconds: 15),
        // One of the application's: the client can only ask it to close.
        connector: WebSocketChannel.connect,
      )..connect();
      final request = await asked.future;
      await client.disconnect().timeout(const Duration(seconds: 2));
      expect(client.connectionState, EchoConnectionState.disconnected);

      final late = await WebSocketTransformer.upgrade(request);
      addTearDown(late.close);
      final received = <Object?>[];
      await late
          .listen(received.add)
          .asFuture<void>()
          .timeout(const Duration(seconds: 2));
      expect(late.closeCode, 1000);
      expect(received, isEmpty);
    });
  });

  group('a handshake that is no handshake', () {
    for (final (what, id) in <(String, Object?)>[
      ('a number', 42),
      ('none', null),
      ('empty', ''),
    ]) {
      test('a socket_id that is $what: an error, and another try; never '
          'connected without a socket id', () async {
        server.greeting = (n) => established(n == 1 ? id : '$n.1');
        final client = echo();
        final ids = <String?>[];
        final errors = <Map<String, Object?>>[];
        client.onConnectionStateChange.listen((state) {
          if (state == EchoConnectionState.connected) {
            ids.add(client.socketId);
          }
        });
        client.onError.listen(errors.add);
        client
          ..connect()
          ..channel('news');
        await until(() => client.channels['news']!.subscribed, 'subscribed');
        expect(ids, ['2.1']);
        expect(errors, [
          {'type': 'HandshakeError', 'error': 'no socket_id'},
        ]);
      });
    }

    test('again and again: the tries grow apart', () async {
      server.greeting = (_) => established(null);
      final client = echo()..connect();
      await Future<void>.delayed(const Duration(milliseconds: 900));
      // From 20 ms to 200 ms with jitter: at a steady 20 ms or less there
      // would be some forty.
      expect(server.connections.length, inInclusiveRange(4, 15));
      expect(client.connectionState, isNot(EchoConnectionState.connected));
    });
  });

  group('refused before the connection is established, as Laravel Reverb does '
      '(pusher:error, then a close without a code)', () {
    // Reverb's Server::open: error(), then terminate(), which sends no code.
    void refuse(int code) {
      server.greeting = (n) {
        scheduleMicrotask(() => server.sockets.last.close());
        return {
          'event': 'pusher:error',
          'data': '{"code":$code,"message":"No"}',
        };
      };
    }

    test('a code from 4000 to 4099 is for good', () async {
      refuse(4009);
      final client = echo();
      final errors = <Map<String, Object?>>[];
      client.onError.listen(errors.add);
      client.connect();
      await until(() => errors.isNotEmpty, 'the error');
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(client.connectionState, EchoConnectionState.disconnected);
      expect(server.connections, hasLength(1));
      expect(errors, [
        {'code': 4009, 'message': 'No'},
      ]);
      // connect() is still a new try.
      server.greeting = null;
      client.connect();
      await until(() => client.socketId != null, 'connected');
    });

    for (final (what, code, state) in [
      ('that of the close', 4009, EchoConnectionState.disconnected),
      ('none, and no close either', null, EchoConnectionState.unavailable),
    ]) {
      test('an error without a code: what counts is $what', () async {
        server.greeting = (_) {
          if (code != null) {
            Timer(
              const Duration(milliseconds: 100),
              () => server.sockets.last.close(code),
            );
          }
          return {
            'event': 'pusher:error',
            'data': {'message': 'Forbidden'},
          };
        };
        final client = echo(connect: const Duration(milliseconds: 500));
        final states = <EchoConnectionState>[];
        final errors = <Map<String, Object?>>[];
        client.onConnectionStateChange.listen(states.add);
        client.onError.listen(errors.add);
        client.connect();
        await until(() => states.length == 2, 'the end of the try');
        expect(states.last, state);
        expect(errors, [
          {'message': 'Forbidden'},
        ]);
        if (code != null) {
          await Future<void>.delayed(const Duration(milliseconds: 300));
          expect(server.connections, hasLength(1));
        }
      });
    }

    test('the ping of the connection before does not cut one that waits for '
        'the close', () async {
      final client = echo(
        connect: const Duration(seconds: 5),
        activity: const Duration(milliseconds: 100),
        pong: const Duration(milliseconds: 100),
      )..connect();
      await until(() => client.socketId != null, 'connected');
      server.greeting = (_) {
        Timer(
          const Duration(milliseconds: 500),
          () => server.sockets.last.close(4009),
        );
        return {
          'event': 'pusher:error',
          'data': {'message': 'Forbidden'},
        };
      };
      await server.drop();
      await until(
        () => client.connectionState == EchoConnectionState.disconnected,
        'refused for good',
      );
      expect(server.connections, hasLength(2));
    });

    test('another code is tried again', () async {
      refuse(4100);
      echo().connect();
      await until(() => server.connections.length > 2, 'a third try');
    });
  });

  test(
    'a pong that does not come is no loss while other messages do',
    () async {
      // The server is busy, or its rate limit counts the ping, too.
      final watch = Stopwatch();
      var pings = 0;
      server.intercept = (frame, _) {
        if (frame['event'] != 'pusher:ping') {
          return false;
        }
        pings++;
        watch.start();
        return true;
      };
      // The pong is due long before the next ping would start its wait anew.
      final client = echo(
        activity: const Duration(milliseconds: 1500),
        pong: const Duration(milliseconds: 500),
      )..connect();
      var heard = 0;
      int subscribes() =>
          server.received.where((f) => f['event'] == 'pusher:subscribe').length;
      client.channel('news').listen('.tick', (_) => heard++);
      await until(() => client.channels['news']!.subscribed, 'subscribed');
      await until(() => pings == 1, 'a ping');
      server.event('news', 'tick', {'n': 1});
      await until(() => heard == 1, 'the event');
      await until(() => watch.elapsedMilliseconds > 900, 'the pong overdue');
      expect(pings, 1);
      expect(client.connectionState, EchoConnectionState.connected);
      expect(server.connections, hasLength(1));
      // Silence is one.
      await until(() => subscribes() == 2, 'subscribed on another connection');
      await until(() => client.channels['news']!.subscribed, 'confirmed');
    },
  );

  group('cut off without a close, as by a server for a client that took '
      'nothing for too long', () {
    late ServerSocket proxy;
    late List<Socket> toClient;

    // Everything passes, until the test ends the client's side.
    setUp(() async {
      toClient = [];
      proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      proxy.listen((client) async {
        toClient.add(client);
        final upstream = await Socket.connect(
          InternetAddress.loopbackIPv4,
          server.port,
        );
        client.listen(
          upstream.add,
          onDone: upstream.destroy,
          onError: (Object _) => upstream.destroy(),
        );
        upstream.listen(
          client.add,
          onDone: client.destroy,
          onError: (Object _) => client.destroy(),
        );
        unawaited(client.done.then((_) {}, onError: (Object _) {}));
        unawaited(upstream.done.then((_) {}, onError: (Object _) {}));
      });
    });

    tearDown(() => proxy.close());

    // A text frame of 4096 bytes, of which three arrive.
    const half = [0x81, 0x7e, 0x10, 0x00, 0x7b, 0x22, 0x65];

    for (final (what, bytes) in [
      ('between two messages', const <int>[]),
      ('in the middle of a message', half),
    ]) {
      test('$what: it reconnects and subscribes again', () async {
        final client = echo(host: 'ws://127.0.0.1:${proxy.port}')..connect();
        final heard = <Map<String, Object?>>[];
        var told = 0;
        client.channel('news')
          ..subscribedTo(() => told++)
          ..listen('.tick', heard.add);
        await until(() => told == 1, 'subscribed');
        toClient.single.add(bytes);
        await toClient.single.flush();
        toClient.single.destroy();
        await until(() => told == 2, 'subscribed again');
        expect(server.connections, hasLength(2));
        server.event('news', 'tick', {'n': 1});
        await until(() => heard.isNotEmpty, 'the event');
        expect(heard, [
          {'n': 1},
        ]);
      });
    }
  });
}

/// A WebSocket that never opens, and fails when it is closed, or never
/// [ends], and the listening to it neither.
final class _Unclosable implements WebSocketChannel {
  _Unclosable({this.ends = true});

  final bool ends;

  bool get closed => _sink.closed;

  @override
  late final Stream<Object?> stream = ends
      ? Stream.fromFuture(Completer<Object?>().future)
      : StreamController<Object?>(onCancel: () => Completer<void>().future)
            .stream;

  @override
  WebSocketSink get sink => _sink;

  // ignore: close_sinks
  late final _UnclosableSink _sink = _UnclosableSink(ends: ends);

  @override
  final Future<void> ready = Completer<void>().future;

  @override
  int? get closeCode => null;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _UnclosableSink implements WebSocketSink {
  _UnclosableSink({required this.ends});

  final bool ends;
  bool closed = false;

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {
    closed = true;
    if (!ends) {
      return Completer<void>().future;
    }
    throw const SocketException('gone');
  }

  @override
  Future<void> get done => Completer<void>().future;

  @override
  void add(Object? data) {}

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<Object?> stream) async {}
}
