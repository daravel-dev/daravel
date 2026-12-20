// A TLS handshake the PostgreSQL server never answers (#884): the server
// answers `S` to the SSLRequest, then never answers the ClientHello. The
// connect timeout ends the handshake and closes the TCP connection, which
// package:postgres does from 3.7.1.
import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A bound only a handshake left running reaches.
const Duration _bound = Duration(seconds: 5);

/// A server that accepts, answers `S` to the 8-byte SSLRequest and then
/// reads the client's ClientHello without ever answering it.
final class _StalledPostgres {
  _StalledPostgres._(this._server) {
    _server.listen((socket) {
      final ended = Completer<void>();
      _ended.add(ended.future);
      _sockets.add(socket);
      var read = 0;
      socket.listen(
        (data) {
          final before = read;
          read += data.length;
          if (before < 8 && read >= 8) {
            socket.add([0x53]); // 'S': SSL is supported, go ahead.
          }
        },
        onDone: () {
          if (!ended.isCompleted) ended.complete();
          socket.destroy();
        },
        onError: (Object _) {
          if (!ended.isCompleted) ended.complete();
        },
      );
    });
  }

  static Future<_StalledPostgres> start() async => _StalledPostgres._(
    await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
  );

  final ServerSocket _server;
  final List<Socket> _sockets = [];
  final List<Future<void>> _ended = [];

  int get port => _server.port;

  /// Completes once [connections] connections were accepted and the
  /// client closed every connection it opened.
  Future<void> allClosed(String reason, {int connections = 1}) async {
    final deadline = DateTime.now().add(_bound);
    while (_sockets.length < connections) {
      if (DateTime.now().isAfter(deadline)) {
        fail('$reason: ${_sockets.length} of $connections accepted');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await Future.wait(_ended).timeout(_bound, onTimeout: () => fail(reason));
  }

  Future<void> close() async {
    for (final socket in _sockets) {
      socket.destroy();
    }
    await _server.close();
  }
}

PostgresDriver _driver(int port, Duration connectTimeout) => PostgresDriver(
  host: InternetAddress.loopbackIPv4.address,
  port: port,
  database: 'app',
  username: 'app',
  password: 'secret',
  sslMode: PostgresSslMode.require,
  connectTimeout: connectTimeout,
);

void main() {
  group('a TLS handshake the server never answers', () {
    test('is ended by the connect timeout', () async {
      final server = await _StalledPostgres.start();
      addTearDown(server.close);
      final driver = _driver(server.port, const Duration(milliseconds: 500));
      addTearDown(driver.close);
      await expectLater(
        driver.connect(),
        throwsA(isA<TimeoutException>()),
      ).timeout(_bound, onTimeout: () => fail('connect() still waits'));
      await server.allClosed('the timed-out handshake kept its socket');
    });
  });
}
