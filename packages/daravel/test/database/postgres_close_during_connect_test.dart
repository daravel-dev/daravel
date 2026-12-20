// PostgresDriver.close() during connect() (#901): package:postgres cannot
// end a connect under way, so the driver lets it run and, when it arrives
// after close(), closes the pool it opened and fails that connect() with
// "Connection closed" instead of keeping the pool.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A bound only a connect left running reaches.
const Duration _bound = Duration(seconds: 5);

/// A backend message of [type] with [body].
List<int> _message(String type, List<int> body) {
  final length = ByteData(4)..setInt32(0, body.length + 4);
  return [type.codeUnitAt(0), ...length.buffer.asUint8List(), ...body];
}

List<int> _int16(int value) =>
    (ByteData(2)..setInt16(0, value)).buffer.asUint8List();

List<int> _int32(int value) =>
    (ByteData(4)..setInt32(0, value)).buffer.asUint8List();

List<int> _cString(String text) => [...utf8.encode(text), 0];

/// A RowDescription of one `int4` column in [format] (0 text, 1 binary).
List<int> _rowDescription(int format) => _message('T', [
  ..._int16(1),
  ..._cString('c'),
  ..._int32(0), // table
  ..._int16(0), // column
  ..._int32(23), // int4
  ..._int16(4),
  ..._int32(-1),
  ..._int16(format),
]);

/// A DataRow of the `int4` 1 in [format].
List<int> _dataRow(int format) => _message('D', [
  ..._int16(1),
  if (format == 1) ...[
    ..._int32(4),
    ..._int32(1),
  ] else ...[
    ..._int32(1),
    ...ascii.encode('1'),
  ],
]);

List<int> _ready() => _message('Z', ascii.encode('I'));

/// A PostgreSQL server without TLS that takes any login and answers every
/// query with one `int4` row, 1. It holds its answers from the statement
/// [_hold] matches on until [release].
final class _FakePostgres {
  _FakePostgres._(this._server, this._hold) {
    _server.listen(_accept);
  }

  static Future<_FakePostgres> start(bool Function(String sql) hold) async =>
      _FakePostgres._(
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
        hold,
      );

  final ServerSocket _server;
  final bool Function(String sql) _hold;
  final List<Socket> _sockets = [];
  final List<Future<void>> _ended = [];
  final Completer<void> _held = Completer<void>();
  final Completer<void> _released = Completer<void>();

  int get port => _server.port;

  /// Completes once a statement [_hold] matches came.
  Future<void> get holding => _held.future.timeout(_bound);

  /// Answers the statements held, and those to come.
  void release() => _released.complete();

  void _accept(Socket socket) {
    final ended = Completer<void>();
    _ended.add(ended.future);
    _sockets.add(socket);
    unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
    var buffer = <int>[];
    var started = false;
    // The result format the last Bind asked for.
    var format = 0;
    // Answers in the order of the messages.
    var answered = Future<void>.value();
    void end() {
      if (!ended.isCompleted) ended.complete();
    }

    socket.listen(
      (data) {
        buffer = [...buffer, ...data];
        while (true) {
          final header = started ? 5 : 4;
          if (buffer.length < header) break;
          final bytes = ByteData.sublistView(Uint8List.fromList(buffer));
          final length = bytes.getInt32(started ? 1 : 0);
          final total = (started ? 1 : 0) + length;
          if (buffer.length < total) break;
          final type = started ? String.fromCharCode(buffer[0]) : '';
          final body = buffer.sublist(header, total);
          buffer = buffer.sublist(total);
          if (!started) {
            started = true;
            socket.add([
              ..._message('R', _int32(0)), // AuthenticationOk
              for (final (name, value) in const [
                ('server_version', '16.0'),
                ('client_encoding', 'UTF8'),
                ('DateStyle', 'ISO, MDY'),
                ('integer_datetimes', 'on'),
                ('TimeZone', 'UTC'),
                ('standard_conforming_strings', 'on'),
              ])
                ..._message('S', [..._cString(name), ..._cString(value)]),
              ..._message('K', [..._int32(42), ..._int32(7)]),
              ..._ready(),
            ]);
            continue;
          }
          if (type == 'B') {
            format = _resultFormat(body);
          }
          final bindFormat = format;
          answered = answered.then(
            (_) => _answer(socket, type, body, bindFormat),
          );
        }
      },
      onDone: () {
        end();
        socket.destroy();
      },
      onError: (Object _) => end(),
    );
  }

  /// The result format of a Bind message's [body].
  static int _resultFormat(List<int> body) {
    final bytes = ByteData.sublistView(Uint8List.fromList(body));
    var at = body.indexOf(0) + 1; // portal
    at = body.indexOf(0, at) + 1; // statement
    final formats = bytes.getInt16(at);
    at += 2 + 2 * formats;
    final parameters = bytes.getInt16(at);
    at += 2;
    for (var i = 0; i < parameters; i++) {
      final length = bytes.getInt32(at);
      at += 4 + (length > 0 ? length : 0);
    }
    return bytes.getInt16(at) == 0 ? 0 : bytes.getInt16(at + 2);
  }

  Future<void> _answer(
    Socket socket,
    String type,
    List<int> body,
    int format,
  ) async {
    try {
      switch (type) {
        case 'P': // Parse
          final start = body.indexOf(0) + 1;
          final sql = utf8.decode(body.sublist(start, body.indexOf(0, start)));
          if (_hold(sql)) {
            if (!_held.isCompleted) _held.complete();
            await _released.future;
          }
          socket.add(_message('1', const []));
        case 'B': // Bind
          socket.add(_message('2', const []));
        case 'D': // Describe
          socket.add([
            if (body.first == 0x53) ..._message('t', _int16(0)),
            ..._rowDescription(body.first == 0x53 ? 0 : format),
          ]);
        case 'E': // Execute
          socket.add([
            ..._dataRow(format),
            ..._message('C', _cString('SELECT 1')),
          ]);
        case 'S': // Sync
          socket.add(_ready());
        case 'Q': // Query
          final sql = utf8.decode(body.sublist(0, body.indexOf(0)));
          if (_hold(sql)) {
            if (!_held.isCompleted) _held.complete();
            await _released.future;
          }
          socket.add([
            if (sql.trimLeft().toUpperCase().startsWith('SELECT')) ...[
              ..._rowDescription(0),
              ..._dataRow(0),
              ..._message('C', _cString('SELECT 1')),
            ] else
              ..._message('C', _cString('SET')),
            ..._ready(),
          ]);
        case 'C': // Close
          socket.add(_message('3', const []));
        case 'X': // Terminate
          socket.destroy();
      }
    } on Object {
      // The client closed the connection while this was held.
    }
  }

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

PostgresDriver _driver(int port) => PostgresDriver(
  host: InternetAddress.loopbackIPv4.address,
  port: port,
  database: 'app',
  username: 'app',
  password: 'secret',
  connectTimeout: const Duration(seconds: 30),
);

void main() {
  test('the fake server completes a connect without a hold', () async {
    final server = await _FakePostgres.start((_) => false);
    addTearDown(server.close);
    final driver = _driver(server.port);
    await driver.connect();
    expect(await driver.select('SELECT 1'), hasLength(1));
    await driver.close();
    await server.allClosed('close() kept the socket');
  });

  test('a connect that arrives after close() closes its pool and fails '
      'with "Connection closed"', () async {
    final server = await _FakePostgres.start((sql) => sql == 'SELECT 1');
    addTearDown(server.close);
    final driver = _driver(server.port);
    final failure = expectLater(
      driver.connect(),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('Connection closed'),
        ),
      ),
    );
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
    await server.allClosed('the pool opened after close() kept its socket');
    expect(() => driver.select('SELECT 1'), throwsStateError);
  });
}
