// The server drops the connection with a reset (SO_LINGER, 0 s) as soon as it
// has the command. On Linux the client's read then fails with the system's
// error instead of ending; other systems may report the end of the stream.
// protocol_faults_test.dart meets a reset only by chance.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel_mysql/src/wire/exception.dart';
import 'package:daravel_mysql/src/wire/mysql_dart.dart';
import 'package:test/test.dart';

void main() {
  test('a connection reset under a running command fails the command, and '
      'the connection is closed', () async {
    final exchanges = _exchanges();
    // The greeting, then the answers to the client's packets: the handshake
    // response and the collation statement of connect(). The packet after
    // those is the command.
    final turns = [
      for (final packet in exchanges[0]) [packet],
      exchanges[1],
    ];
    final clients = <Socket>[];
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      for (final client in clients) {
        client.destroy();
      }
      await server.close();
    });
    var resets = 0;
    server.listen((client) {
      clients.add(client);
      client.done.ignore();
      turns.first.forEach(client.add);
      var answered = 1;
      var pending = Uint8List(0);
      client.listen((data) {
        pending = Uint8List.fromList([...pending, ...data]);
        while (pending.length >= 4) {
          final end = 4 + (pending[0] | pending[1] << 8 | pending[2] << 16);
          if (pending.length < end) {
            return;
          }
          pending = Uint8List.sublistView(pending, end);
          if (answered < turns.length) {
            turns[answered++].forEach(client.add);
          } else {
            resets++;
            _reset(client);
            return;
          }
        }
      }, onError: (_) {});
    });

    final connection = await MySQLConnection.createConnection(
      host: '127.0.0.1',
      port: server.port,
      userName: 'dart',
      password: 'dart',
      databaseName: 'banco_teste',
      secure: false,
    );
    await connection.connect(timeoutMs: 5000);
    expect(connection.connected, isTrue);
    expect(resets, 0);

    // ECONNRESET on macOS and Linux, WSAECONNRESET, WSAECONNABORTED.
    final reset = isA<SocketException>().having(
      (e) => e.osError?.errorCode,
      'the code of the system',
      isIn([54, 104, 10054, 10053]),
    );
    await expectLater(
      connection.execute('SELECT 1').timeout(const Duration(seconds: 10)),
      throwsA(
        Platform.isLinux
            ? reset
            : anyOf(
                reset,
                isA<MySQLClientException>().having(
                  (e) => e.message,
                  'message',
                  'Connection closed',
                ),
              ),
      ),
    );
    expect(resets, 1);
    expect(connection.connected, isFalse);
    // The next command is refused; it does not wait for an answer that
    // cannot come.
    await expectLater(
      Future.sync(() => connection.execute('SELECT 1'))
          .timeout(const Duration(seconds: 10)),
      throwsA(isA<MySQLClientException>()),
    );
  });
}

/// Closes [socket] with a TCP reset (SO_LINGER on, 0 s).
void _reset(Socket socket) {
  final linger = Platform.isWindows
      ? (Uint8List(4)..[0] = 1) // struct linger of two u_short
      : (Uint8List(8)..[0] = 1); // struct linger of two int
  socket
    ..setRawOption(
      RawSocketOption(
        RawSocketOption.levelSocket,
        Platform.isLinux ? 13 : 0x80,
        linger,
      ),
    )
    ..destroy();
}

/// The server's packets of each exchange captured from MySQL 5.7.
List<List<Uint8List>> _exchanges() {
  final fixture = jsonDecode(
    File('test/wire/fixtures/server_packets_mysql57.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  return [
    for (final exchange
        in (fixture['exchanges'] as List).cast<Map<String, dynamic>>())
      [
        for (final hex in (exchange['packets'] as List).cast<String>())
          Uint8List.fromList([
            for (var i = 0; i < hex.length; i += 2)
              int.parse(hex.substring(i, i + 2), radix: 16),
          ]),
      ],
  ];
}
