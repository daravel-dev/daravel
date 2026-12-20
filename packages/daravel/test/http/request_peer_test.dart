import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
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
      final connection = RequestFramingSocket(await accepted);
      connection.destroy();
      expect(connection.remoteAddress.address, '127.0.0.1');
      expect(connection.remotePort, client.port);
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
      // A reset, not a FIN: a half-closed connection still tells its peer.
      // SO_LINGER (SOL_SOCKET 1, option 13 on Linux) on, for 0 seconds.
      socket.setRawOption(
        RawSocketOption(1, 13, Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0])),
      );
      socket.destroy();
      clientGone.complete();
      expect(
        await seen.future.timeout(const Duration(seconds: 10)),
        '127.0.0.1',
      );
    });
  });
}
