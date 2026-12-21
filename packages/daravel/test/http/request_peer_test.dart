import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/graceful_server_socket.dart';
import 'package:daravel/src/http/request_framing.dart';
import 'package:test/test.dart';

/// `dart:io` builds a new [HttpConnectionInfo] on every read of
/// `HttpRequest.connectionInfo`, asking the socket for its peer twice
/// (`getpeername` for the address, again for the port). A request reads it
/// when its address is first used, not when it is made (#750).
final class PeerHeaders implements HttpHeaders {
  PeerHeaders(this.values);

  final Map<String, List<String>> values;

  @override
  List<String>? operator [](String name) => values[name.toLowerCase()];

  @override
  void forEach(void Function(String, List<String>) action) =>
      values.forEach(action);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class PeerInfo implements HttpConnectionInfo {
  PeerInfo(String address) : remoteAddress = InternetAddress(address);

  @override
  final InternetAddress remoteAddress;

  @override
  int get remotePort => 50123;

  @override
  int get localPort => 8080;
}

/// Counts the reads of [connectionInfo].
final class CountingRequest extends Stream<Uint8List> implements HttpRequest {
  CountingRequest({this.peer, Map<String, List<String>> headers = const {}})
    : headers = PeerHeaders({
        'host': ['localhost'],
        ...headers,
      });

  final HttpConnectionInfo? peer;
  var connectionInfoReads = 0;

  @override
  final PeerHeaders headers;

  @override
  HttpConnectionInfo? get connectionInfo {
    connectionInfoReads++;
    return peer;
  }

  @override
  String get method => 'GET';

  @override
  String get protocolVersion => '1.1';

  @override
  Uri get uri => Uri(path: '/peer');

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => const Stream<Uint8List>.empty().listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('Request reads its peer address when it is first used', () {
    test('a request that never reads it never reads connectionInfo', () {
      final incoming = CountingRequest(peer: PeerInfo('10.0.0.7'));
      final request = Request.fromHttpRequest(incoming, id: 'r1');
      expect(request.method, 'GET');
      expect(request.uri.path, '/peer');
      expect(request.headers.first('host'), 'localhost');
      expect(request.id, 'r1');
      expect(incoming.connectionInfoReads, 0);
    });

    test('remoteAddress, ip and ips read connectionInfo once', () {
      final incoming = CountingRequest(peer: PeerInfo('10.0.0.7'));
      final request = Request.fromHttpRequest(incoming, id: 'r2');
      expect(request.ip, '10.0.0.7');
      expect(request.remoteAddress, '10.0.0.7');
      expect(request.ips, ['10.0.0.7']);
      expect(request.ip, '10.0.0.7');
      expect(incoming.connectionInfoReads, 1);
    });

    test('no connection info is an empty address, read once', () {
      final incoming = CountingRequest();
      final request = Request.fromHttpRequest(incoming, id: 'r3');
      expect(request.remoteAddress, '');
      expect(request.ip, '');
      expect(incoming.connectionInfoReads, 1);
    });

    test('a trusted proxy reads it once and forwards the client', () async {
      final incoming = CountingRequest(
        peer: PeerInfo('10.0.0.7'),
        headers: {
          'x-forwarded-for': ['203.0.113.9'],
        },
      );
      final request = Request.fromHttpRequest(incoming, id: 'r4');
      expect(incoming.connectionInfoReads, 0);
      await TrustProxiesMiddleware(proxies: ['10.0.0.0/8'])
          .handle(request, (r) async => Response.noContent());
      expect(request.ip, '203.0.113.9');
      expect(request.remoteAddress, '10.0.0.7');
      expect(request.isFromTrustedProxy, isTrue);
      expect(incoming.connectionInfoReads, 1);
    });

    test('a fake request has the address it was given', () {
      expect(Request.fake(ip: '192.0.2.1').ip, '192.0.2.1');
      expect(Request.fake().remoteAddress, Request.fake().ip);
    });
  });

  group('a served connection keeps the peer it was accepted from', () {
    test('after its socket is gone', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final accepted = server.first;
      final client = await Socket.connect(
        InternetAddress.loopbackIPv4,
        server.port,
      );
      addTearDown(client.destroy);
      // ignore: close_sinks (destroyed below through its wrapper)
      final socket = await accepted;
      final connection = RequestFramingSocket(socket);
      connection.destroy();
      // dart:io has let go of the socket: it tells nothing any more.
      expect(() => socket.port, throwsA(isA<SocketException>()));
      expect(connection.remoteAddress.address, '127.0.0.1');
      expect(connection.remotePort, client.port);
      expect(connection.port, server.port);
    });

    test('one closed before it was accepted asks its socket', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final accepted = server.first;
      final client = await Socket.connect(
        InternetAddress.loopbackIPv4,
        server.port,
      );
      addTearDown(client.destroy);
      final socket = await accepted;
      socket.destroy();
      // ignore: close_sinks (its socket is destroyed above)
      final connection = RequestFramingSocket(socket);
      expect(() => connection.remoteAddress, throwsA(isA<SocketException>()));
      expect(() => connection.remotePort, throwsA(isA<SocketException>()));
    });

    test('ip read after dart:io has let go of a reset connection', () async {
      final inner = <Socket>[];
      final listener = await GracefulServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        wrap: (connection) {
          inner.add(connection);
          return RequestFramingSocket(connection);
        },
      );
      final server = HttpServer.listenOn(listener);
      addTearDown(() => server.close(force: true));
      final clientGone = Completer<void>();
      final seen = Completer<String>();
      server.listen((httpRequest) async {
        final request = Request.fromHttpRequest(httpRequest, id: 'gone');
        await clientGone.future;
        // The write fails on the reset connection, and dart:io drops the
        // socket: from then on it can tell nothing.
        try {
          httpRequest.response.write('x' * 65536);
          await httpRequest.response.close();
        } on Object {
          // Expected: the client is gone.
        }
        final dropped = Stopwatch()..start();
        while (!_isDropped(inner.single)) {
          if (dropped.elapsed > const Duration(seconds: 5)) {
            seen.completeError(StateError('the socket was never dropped'));
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        seen.complete(request.ip);
      });
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        listener.port,
      );
      socket.add(
        latin1.encode('GET /gone HTTP/1.1\r\nHost: localhost\r\n\r\n'),
      );
      await socket.flush();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      _reset(socket);
      clientGone.complete();
      expect(
        await seen.future.timeout(const Duration(seconds: 10)),
        '127.0.0.1',
      );
    }, skip: _linger);

    // Before its response is written, dart:io still holds the reset
    // socket, which can no longer tell its peer (the system closes it).
    test('a handler that reads ip once its client has gone', () async {
      final clientGone = Completer<void>();
      final seen = Completer<String>();
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withRouting(
            api: (r) {
              r.get('/late', (Request request) async {
                await clientGone.future;
                // Long enough for dart:io to see the closed connection.
                await Future<void>.delayed(const Duration(milliseconds: 300));
                seen.complete(request.ip);
                return {'ok': true};
              });
            },
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      final engine = ServerEngine(
        app,
        // The reset connection holds its slot until the drain ends.
        const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          shutdownTimeout: Duration(seconds: 1),
        ),
        kernel: app.kernel,
        logger: Logger(minimumLevel: LogLevel.critical),
      );
      await engine.start();
      addTearDown(engine.stop);
      final socket = await Socket.connect('127.0.0.1', engine.port!);
      socket.add(
        latin1.encode('GET /api/late HTTP/1.1\r\nHost: localhost\r\n\r\n'),
      );
      await socket.flush();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      _reset(socket);
      clientGone.complete();
      expect(
        await seen.future.timeout(const Duration(seconds: 10)),
        '127.0.0.1',
      );
    }, skip: _linger);
  });
}

/// The tests that reset a connection set SO_LINGER with Linux's numbers.
final Object _linger = Platform.isLinux
    ? false
    : 'resets a connection with the SO_LINGER option numbers of Linux';

/// Closes [socket] with a reset, not a FIN (a half-closed connection still
/// tells its peer): SO_LINGER (SOL_SOCKET 1, option 13 on Linux, a
/// `struct linger` of two ints) on, for 0 seconds.
void _reset(Socket socket) {
  socket.setRawOption(
    RawSocketOption(1, 13, Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0])),
  );
  socket.destroy();
}

/// Whether dart:io has let go of [socket]: it can then tell nothing, not
/// even its own port.
bool _isDropped(Socket socket) {
  try {
    socket.port;
    return false;
  } on SocketException {
    return true;
  }
}
