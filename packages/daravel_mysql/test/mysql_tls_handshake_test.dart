// A TLS handshake the MySQL server never answers (#884): the greeting
// offers CLIENT_SSL, the client sends its SSLRequest and then its
// ClientHello, which is never answered. The connect timeout, closing the
// connection, the pool or the driver end the handshake and close the TCP
// connection. So does closing them while a login that finished waits for
// the server's answer to a statement of the connect (the charset, a pool's
// onConnectionOpen, the driver's probe).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_mysql/src/wire/mysql_dart.dart';
import 'package:test/test.dart';

/// A bound only a handshake left running reaches.
const Duration _bound = Duration(seconds: 5);

/// [payload] as a packet of sequence number [sequence].
List<int> _packet(int sequence, List<int> payload) => <int>[
  payload.length & 0xff,
  (payload.length >> 8) & 0xff,
  (payload.length >> 16) & 0xff,
  sequence,
  ...payload,
];

/// The initial handshake with mysql_native_password, offering CLIENT_SSL
/// when [ssl].
List<int> _greeting({bool ssl = true}) => _packet(0, <int>[
  10,
  ...ascii.encode('8.0.0'),
  0,
  1, 0, 0, 0, // connection id
  ...ascii.encode('12345678'),
  0,
  // CLIENT_PROTOCOL_41, secure connection, and CLIENT_SSL when [ssl].
  0x00, ssl ? 0x8a : 0x82,
  45, // utf8mb4
  2, 0, // server status
  0x08, 0x00, // CLIENT_PLUGIN_AUTH
  21, // auth plugin data length
  ...List<int>.filled(10, 0),
  ...ascii.encode('abcdefghijkl'),
  0,
  ...ascii.encode('mysql_native_password'),
  0,
]);

/// An OK packet's payload.
const List<int> _ok = [0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00];

/// An EOF packet's payload.
const List<int> _eof = [0xfe, 0x00, 0x00, 0x02, 0x00];

/// [text] as a length-encoded string (shorter than 251 bytes).
List<int> _lengthEncoded(String text) {
  final bytes = utf8.encode(text);
  return [bytes.length, ...bytes];
}

/// A column definition of a column named [name] of [type].
List<int> _column(String name, int type) => [
  ..._lengthEncoded('def'),
  0, 0, 0, // schema, table, original table
  ..._lengthEncoded(name),
  0, // original name
  0x0c,
  45, 0, // utf8mb4
  0xff, 0, 0, 0, // length
  type,
  0, 0, // flags
  0, // decimals
  0, 0,
];

/// The bookkeeping of a fake server: its connections, and when the client
/// closed them.
abstract base class _FakeServer {
  _FakeServer(this._server) {
    _server.listen((socket) {
      final ended = Completer<void>();
      _ended.add(ended.future);
      _sockets.add(socket);
      // A client that closes before reading what was sent resets the
      // connection, which fails the write.
      unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
      void end() {
        if (!ended.isCompleted) ended.complete();
      }

      accept(socket, end);
    });
  }

  final ServerSocket _server;
  final List<Socket> _sockets = [];
  final List<Future<void>> _ended = [];

  /// Starts serving [socket]; [ended] is called once the client closed it.
  void accept(Socket socket, void Function() ended);

  int get port => _server.port;

  /// How many connections were accepted.
  int get accepted => _sockets.length;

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

/// A server that sends the greeting, reads the SSLRequest (36 bytes) and
/// the ClientHello after it, and never answers.
final class _StalledMySql extends _FakeServer {
  _StalledMySql._(super.server);

  static Future<_StalledMySql> start() async =>
      _StalledMySql._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final Completer<void> _hello = Completer<void>();

  @override
  void accept(Socket socket, void Function() ended) {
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
        ended();
        socket.destroy();
      },
      onError: (Object _) => ended(),
    );
  }

  /// Completes once the client's ClientHello came (its handshake response
  /// without TLS).
  Future<void> get handshaking => _hello.future.timeout(_bound);
}

/// A server without TLS that takes any login, answers OK to a statement
/// and one row to a SELECT, and holds its answer to the statements [hold]
/// matches until [release].
final class _LoginMySql extends _FakeServer {
  _LoginMySql._(super.server, this._hold);

  static Future<_LoginMySql> start(bool Function(String sql) hold) async =>
      _LoginMySql._(
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
        hold,
      );

  final bool Function(String sql) _hold;
  final Completer<void> _held = Completer<void>();
  final Completer<void> _released = Completer<void>();
  var _statements = 0;

  /// How many COM_QUIT came: a graceful close() sends one.
  int quits = 0;

  /// Completes once a statement [_hold] matches came.
  Future<void> get holding => _held.future.timeout(_bound);

  /// Answers the statements held, and those to come.
  void release() => _released.complete();

  @override
  void accept(Socket socket, void Function() ended) {
    socket.add(_greeting(ssl: false));
    var buffer = <int>[];
    var loggedIn = false;
    // Answers in the order of the commands.
    var answered = Future<void>.value();
    socket.listen(
      (data) {
        buffer = [...buffer, ...data];
        while (buffer.length >= 4) {
          final length = buffer[0] | buffer[1] << 8 | buffer[2] << 16;
          if (buffer.length < 4 + length) break;
          final payload = buffer.sublist(4, 4 + length);
          buffer = buffer.sublist(4 + length);
          if (!loggedIn) {
            loggedIn = true;
            socket.add(_packet(2, _ok));
            continue;
          }
          answered = answered.then((_) => _answer(socket, payload));
        }
      },
      onDone: () {
        ended();
        socket.destroy();
      },
      onError: (Object _) => ended(),
    );
  }

  Future<void> _answer(Socket socket, List<int> payload) async {
    final sql = utf8.decode(payload.sublist(1), allowMalformed: true);
    try {
      switch (payload[0]) {
        case 0x01: // COM_QUIT
          quits++;
          socket.destroy();
        case 0x03: // COM_QUERY
          if (_hold(sql)) {
            if (!_held.isCompleted) _held.complete();
            await _released.future;
          }
          if (!sql.trimLeft().toUpperCase().startsWith('SELECT')) {
            socket.add(_packet(1, _ok));
            return;
          }
          final name = RegExp(r'AS (\w+)').firstMatch(sql)?.group(1) ?? '1';
          socket
            ..add(_packet(1, [1]))
            ..add(_packet(2, _column(name, 0xfd)))
            ..add(_packet(3, _eof))
            ..add(_packet(4, _lengthEncoded('1')))
            ..add(_packet(5, _eof));
        case 0x16: // COM_STMT_PREPARE, of a statement without rows
          final parameters = '?'.allMatches(sql).length;
          var sequence = 1;
          socket.add(
            _packet(sequence++, [
              0x00,
              ++_statements, 0, 0, 0, // statement id
              0, 0, // columns
              parameters, 0,
              0x00,
              0, 0, // warnings
            ]),
          );
          if (parameters > 0) {
            for (var i = 0; i < parameters; i++) {
              socket.add(_packet(sequence++, _column('?', 0xfd)));
            }
            socket.add(_packet(sequence, _eof));
          }
        case 0x17: // COM_STMT_EXECUTE
          socket.add(_packet(1, _ok));
      }
    } on Object {
      // The client closed the connection while this was held.
    }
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

MySqlDriver _plainDriver(int port) => MySqlDriver(
  host: InternetAddress.loopbackIPv4.address,
  port: port,
  database: 'app',
  username: 'app',
  password: 'secret',
  timeZone: '+00:00',
  queryTimeout: null,
  connectTimeout: const Duration(seconds: 30),
  // The server answers OK to everything, which the check for sharing refuses.
  sharedReads: 0,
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

  group('a connect waiting for the answer to a statement after the login', () {
    test('the fake server completes a connect without a hold', () async {
      final server = await _LoginMySql.start((_) => false);
      addTearDown(server.close);
      final connection = await _connection(server.port, secure: false);
      await connection.connect(timeoutMs: 5000);
      expect((await connection.execute('SELECT 1')).rows, hasLength(1));
      await connection.close();
      await server.allClosed('close() kept the socket');
      expect(server.quits, 1, reason: 'a connection opened closes gracefully');

      final driver = _plainDriver(server.port);
      await driver.connect();
      await driver.close();
      await server.allClosed('the driver kept a socket', connections: 2);
    });

    test("is ended by the connection's close() during the charset "
        'statement', () async {
      final server = await _LoginMySql.start(
        (sql) => sql.contains('@@collation_connection'),
      );
      addTearDown(server.close);
      final connection = await _connection(server.port, secure: false);
      final failure = expectLater(
        connection.connect(timeoutMs: 30000),
        throwsA(_closed),
      );
      await server.holding;
      await connection.close().timeout(
        _bound,
        onTimeout: () => fail('close() still waits'),
      );
      await failure.timeout(
        _bound,
        onTimeout: () => fail('connect() still waits after close()'),
      );
      await server.allClosed('the connect kept its socket after close()');
    });

    test("is ended by the pool's close() during onConnectionOpen", () async {
      final server = await _LoginMySql.start((sql) => sql.contains('@open'));
      addTearDown(server.close);
      final pool = MySQLConnectionPool(
        host: InternetAddress.loopbackIPv4.address,
        port: server.port,
        userName: 'app',
        password: 'secret',
        maxConnections: 1,
        databaseName: 'app',
        secure: false,
        timeoutMs: 30000,
        onConnectionOpen: (connection) => connection.execute('SET @open = 1'),
      );
      final executing = expectLater(pool.execute('SELECT 1'), throwsA(_closed));
      await server.holding;
      await pool.close().timeout(
        _bound,
        onTimeout: () => fail('close() still waits'),
      );
      await executing.timeout(
        _bound,
        onTimeout: () => fail('execute() still waits after close()'),
      );
      await server.allClosed('the connection kept its socket after close()');
    });

    test("a probe answered after the driver's close() fails connect() and "
        'leaves no pool', () async {
      final server = await _LoginMySql.start((sql) => sql.trim() == 'SELECT 1');
      addTearDown(server.close);
      final driver = _plainDriver(server.port);
      final failure = expectLater(driver.connect(), throwsA(_closed));
      await server.holding;
      await driver.close().timeout(
        _bound,
        onTimeout: () => fail('close() still waits'),
      );
      server.release();
      await failure.timeout(
        _bound,
        onTimeout: () => fail('connect() still waits after close()'),
      );
      await server.allClosed('the probe kept its socket after close()');
      await expectLater(driver.select('SELECT 1'), throwsA(isA<StateError>()));
    });
  });
}
