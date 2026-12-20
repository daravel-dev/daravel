// A TLS handshake the MySQL server never answers (#884): the greeting
// offers CLIENT_SSL, the client sends its SSLRequest and then its
// ClientHello, which is never answered. The connect timeout, closing the
// connection, the pool or the driver end the handshake and close the TCP
// connection.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_mysql/src/wire/mysql_dart.dart';
import 'package:test/test.dart';

/// A bound only a handshake left running reaches.
const Duration _bound = Duration(seconds: 5);

/// The initial handshake, offering CLIENT_SSL and mysql_native_password.
List<int> _greeting() {
  final payload = <int>[
    10,
    ...ascii.encode('8.0.0'),
    0,
    1, 0, 0, 0, // connection id
    ...ascii.encode('12345678'),
    0,
    0x00, 0x8a, // CLIENT_SSL, CLIENT_PROTOCOL_41, secure connection
    45, // utf8mb4
    2, 0, // server status
    0x08, 0x00, // CLIENT_PLUGIN_AUTH
    21, // auth plugin data length
    ...List<int>.filled(10, 0),
    ...ascii.encode('abcdefghijkl'),
    0,
    ...ascii.encode('mysql_native_password'),
    0,
  ];
  return <int>[
    payload.length & 0xff,
    (payload.length >> 8) & 0xff,
    (payload.length >> 16) & 0xff,
    0,
    ...payload,
  ];
}

/// A server that sends the greeting, reads the SSLRequest (36 bytes) and
/// the ClientHello after it, and never answers.
final class _StalledMySql {
  _StalledMySql._(this._server) {
    _server.listen((socket) {
      final ended = Completer<void>();
      _ended.add(ended.future);
      _sockets.add(socket);
      // A client that closes before reading the greeting resets the
      // connection, which fails the write.
      unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
      socket.add(_greeting());
      var read = 0;
      socket.listen(
        (data) {
          read += data.length;
          // The SSLRequest packet is 4 + 32 bytes; what follows is TLS.
          if (read > 36 && !_hello.isCompleted) {
            _hello.complete();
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

  static Future<_StalledMySql> start() async =>
      _StalledMySql._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final ServerSocket _server;
  final List<Socket> _sockets = [];
  final List<Future<void>> _ended = [];
  final Completer<void> _hello = Completer<void>();

  int get port => _server.port;

  /// How many connections were accepted.
  int get accepted => _sockets.length;

  /// Completes once the client's ClientHello came (its handshake response
  /// without TLS).
  Future<void> get handshaking => _hello.future.timeout(_bound);

  /// Completes once the client closed every connection it opened.
  Future<void> allClosed(String reason) =>
      Future.wait(_ended).timeout(_bound, onTimeout: () => fail(reason));

  Future<void> close() async {
    for (final socket in _sockets) {
      socket.destroy();
    }
    await _server.close();
  }
}

Future<MySQLConnection> _connection(int port, {bool secure = true}) =>
    MySQLConnection.createConnection(
      host: InternetAddress.loopbackIPv4.address,
      port: port,
      userName: 'app',
      password: 'secret',
      databaseName: 'app',
      secure: secure,
      verifyServerCertificate: false,
    );

MySQLConnectionPool _pool(int port) => MySQLConnectionPool(
  host: InternetAddress.loopbackIPv4.address,
  port: port,
  userName: 'app',
  password: 'secret',
  maxConnections: 1,
  databaseName: 'app',
  secure: true,
  verifyServerCertificate: false,
  timeoutMs: 30000,
);

Matcher _closed = isA<MySQLClientException>().having(
  (error) => error.message,
  'message',
  'Connection closed',
);

MySqlDriver _driver(int port, Duration connectTimeout) => MySqlDriver(
  host: InternetAddress.loopbackIPv4.address,
  port: port,
  database: 'app',
  username: 'app',
  password: 'secret',
  secure: true,
  verifyServerCertificate: false,
  connectTimeout: connectTimeout,
);

void main() {
  group('a TLS handshake the server never answers', () {
    test('is ended by the connect timeout', () async {
      final server = await _StalledMySql.start();
      addTearDown(server.close);
      final driver = _driver(server.port, const Duration(milliseconds: 500));
      addTearDown(driver.close);
      await expectLater(
        driver.connect(),
        throwsA(anything),
      ).timeout(_bound, onTimeout: () => fail('connect() still waits'));
      await server.allClosed('the timed-out handshake kept its socket');
    });

    test('is ended by closing the driver', () async {
      final server = await _StalledMySql.start();
      addTearDown(server.close);
      final driver = _driver(server.port, const Duration(seconds: 30));
      final connecting = driver.connect().then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      await server.handshaking;
      await driver.close();
      expect(
        await connecting.timeout(
          _bound,
          onTimeout: () => fail('connect() still waits after close()'),
        ),
        isNotNull,
      );
      await server.allClosed('the handshake kept its socket after close()');
    });

    test("is ended by the connection's close(), which connect() fails "
        'with', () async {
      final server = await _StalledMySql.start();
      addTearDown(server.close);
      final connection = await _connection(server.port);
      final connecting = connection.connect(timeoutMs: 30000);
      final failure = expectLater(connecting, throwsA(_closed));
      await server.handshaking;
      await connection.close().timeout(
        _bound,
        onTimeout: () => fail('close() still waits'),
      );
      await failure.timeout(
        _bound,
        onTimeout: () => fail('connect() still waits after close()'),
      );
      expect(connection.connected, isFalse);
      await server.allClosed('the handshake kept its socket after close()');
    });

    test("close() while the login waits for the server's answer ends "
        'connect()', () async {
      final server = await _StalledMySql.start();
      addTearDown(server.close);
      final connection = await _connection(server.port, secure: false);
      final failure = expectLater(
        connection.connect(timeoutMs: 30000),
        throwsA(_closed),
      );
      await server.handshaking;
      await connection.close().timeout(
        _bound,
        onTimeout: () => fail('close() still waits'),
      );
      await failure.timeout(
        _bound,
        onTimeout: () => fail('connect() still waits after close()'),
      );
      await server.allClosed('the login kept its socket after close()');
    });

    test('close() before connect() closes the socket', () async {
      final server = await _StalledMySql.start();
      addTearDown(server.close);
      final connection = await _connection(server.port);
      await connection.close().timeout(
        _bound,
        onTimeout: () => fail('close() still waits'),
      );
      await expectLater(
        connection.connect(),
        throwsA(isA<MySQLClientException>()),
      );
      await server.allClosed('close() kept the socket');
    });

    test("is ended by the pool's close(), which the statement waiting "
        'for it fails with', () async {
      final server = await _StalledMySql.start();
      addTearDown(server.close);
      final pool = _pool(server.port);
      final executing = expectLater(pool.execute('SELECT 1'), throwsA(_closed));
      await server.handshaking;
      await pool.close().timeout(
        _bound,
        onTimeout: () => fail('close() still waits'),
      );
      await executing.timeout(
        _bound,
        onTimeout: () => fail('execute() still waits after close()'),
      );
      await server.allClosed('the handshake kept its socket after close()');
    });

    test("the pool's close() during the TCP connect ends the connection "
        'it opens', () async {
      final server = await _StalledMySql.start();
      addTearDown(server.close);
      final pool = _pool(server.port);
      final executing = expectLater(pool.execute('SELECT 1'), throwsA(_closed));
      // The TCP connect cannot have finished yet.
      final closing = pool.close();
      await closing.timeout(
        _bound,
        onTimeout: () => fail('close() still waits'),
      );
      await executing.timeout(
        _bound,
        onTimeout: () => fail('execute() still waits after close()'),
      );
      await server.allClosed('the connection kept its socket after close()');
      expect(server.accepted, 1);
    });

    test('a pool closed before can open connections again', () async {
      final server = await _StalledMySql.start();
      addTearDown(server.close);
      final pool = _pool(server.port);
      await pool.close();
      final executing = expectLater(pool.execute('SELECT 1'), throwsA(_closed));
      await server.handshaking;
      await pool.close();
      await executing.timeout(
        _bound,
        onTimeout: () => fail('execute() still waits after close()'),
      );
    });
  });
}
