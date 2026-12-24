// Daravel's own (not part of mysql_dart); see
// packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

// A statement passes its time limit, and the server answers it with the error
// that ends the transaction while the client is busy with its KILL QUERY. The
// caller gets the timeout, but the transaction is gone all the same: the
// session is in autocommit, and what is sent after it would stay.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/database_driver.dart' show SavepointExecutor;
import 'package:daravel_mysql/daravel_mysql.dart' show MySqlDriver;
import 'package:daravel_mysql/src/wire/exception.dart';
import 'package:daravel_mysql/src/wire/mysql_dart.dart';
import 'package:test/test.dart';

const _limit = Duration(milliseconds: 50);

void main() {
  late _Server server;
  late MySQLConnection connection;

  setUp(() async {
    server = await _Server.start();
    connection = await MySQLConnection.createConnection(
      host: '127.0.0.1',
      port: server.port,
      userName: 'dart',
      password: 'dart',
      secure: false,
    );
    await connection.connect();
    server.commands.clear();
  });
  tearDown(() async {
    await connection.close();
    await server.close();
  });

  Future<Object?> within(MySQLConnection c, [Object? params]) =>
      c.executeWithin(
          'SLOW', params, () => _limit, (killer, threadId) async => true);

  final asks = <String, (int, Future<Object?> Function(MySQLConnection))>{
    'a query': (0x03, (c) => c.execute('SLOW', null, false, _limit)),
    'a query of executeWithin': (0x03, within),
    'a prepared statement': (
      0x17,
      (c) => c.execute('SLOW', [1], false, _limit)
    ),
    'a prepared statement of executeWithin': (0x17, (c) => within(c, [1])),
    'the prepare of executeWithin': (0x16, (c) => within(c, [1])),
  };

  final timedOut = throwsA(isA<MySQLClientException>()
      .having((error) => error.message, 'message', contains('timed out')));
  Matcher fails(int code) => throwsA(isA<MySQLServerException>()
      .having((error) => error.errorCode, 'errorCode', code));

  for (final MapEntry(key: name, value: (command, ask)) in asks.entries) {
    for (final when in _Answer.values) {
      for (final code in [1213, 1020, 1206]) {
        test('$name answered with $code ${when.text}: nothing after it is sent',
            () async {
          server
            ..slow = command
            ..answer = when
            ..error = code;
          late Future<void> behind;
          await expectLater(connection.transactional((c) async {
            final slow = ask(c);
            behind = expectLater(c.execute('BEHIND'), fails(code));
            await expectLater(slow, timedOut);
            await expectLater(c.execute('LATER'), fails(code));
          }), fails(code));
          await behind;
          expect(server.commands, ['START TRANSACTION', 'ROLLBACK']);
          await connection.execute('NEXT');
          await connection.transactional((c) => c.execute('AGAIN'));
          expect(server.commands.skip(2),
              ['NEXT', 'START TRANSACTION', 'AGAIN', 'COMMIT']);
        });
      }
    }

    test('$name that the KILL stops leaves the transaction open', () async {
      server
        ..slow = command
        ..answer = _Answer.afterKill
        ..error = 1317;
      await connection.transactional((c) async {
        await expectLater(ask(c), timedOut);
        await c.execute('LATER');
      });
      expect(server.commands, ['START TRANSACTION', 'LATER', 'COMMIT']);
    });
  }

  // This server never says that a transaction is open, as a proxy might not:
  // START TRANSACTION before the savepoint would commit what came before.
  test('a transaction the server does not tell of is not opened again',
      () async {
    final driver = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'app',
      username: 'dart',
      password: 'dart',
      secure: false,
      // Asks for no version, which this server does not tell.
      strict: false,
      queryTimeout: null,
      // It answers OK to everything, which the check for sharing refuses.
      sharedReads: 0,
    );
    addTearDown(driver.close);
    await connection.close();
    server.countAll();
    await driver.connect();
    server.commands.clear();
    await driver.transaction((tx) async {
      await SavepointExecutor.set(tx, 'daravel_sp_2');
      await SavepointExecutor.release(tx, 'daravel_sp_2');
    });
    expect(server.commands, [
      'START TRANSACTION',
      'SAVEPOINT daravel_sp_2',
      'RELEASE SAVEPOINT daravel_sp_2',
      'COMMIT',
    ]);
  });

  // The connection is free for a moment between the two prepares.
  test(
      'a prepare refused after the KILL and tried again: the answer to the '
      'second one counts', () async {
    await connection.execute('KEPT ?', [1]);
    server
      ..slow = 0x16
      ..answer = _Answer.afterKill
      ..error = 1461
      ..errorOfNext = 1213;
    await expectLater(connection.transactional((c) async {
      await expectLater(within(c, [1]), timedOut);
      await expectLater(c.execute('LATER'), fails(1213));
    }), fails(1213));
    expect(server.commands, ['START TRANSACTION', 'ROLLBACK']);
  });
}

/// When the statement is answered.
enum _Answer {
  connecting("while the KILL's connection opens"),
  beforeKill('before the KILL is'),
  afterKill('after the KILL is');

  const _Answer(this.text);
  final String text;
}

/// Answers every statement with OK, but for the one held back: that one gets
/// [error] at the time [answer] says.
class _Server {
  _Server._(this._socket) {
    _socket.listen(_serve);
  }

  static Future<_Server> start() async =>
      _Server._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final ServerSocket _socket;
  final _clients = <Socket>[];
  int get port => _socket.port;

  /// The first command of this kind on the first connection is held back.
  int? slow;
  _Answer answer = _Answer.connecting;
  int error = 0;

  /// What the same command gets when it comes again, a little later.
  int? errorOfNext;
  Socket? _held;

  /// The queries of the first connection that were answered; of every one
  /// after [countAll].
  final commands = <String>[];
  bool _all = false;
  void countAll() => _all = true;

  Future<void> close() async {
    for (final client in _clients) {
      client.destroy();
    }
    await _socket.close();
  }

  Future<void> _answerHeld() async {
    final held = _held;
    _held = null;
    held?.add(_error(error));
    // Read by the client before what the KILL's connection gets next.
    await held?.flush();
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  Future<void> _serve(Socket client) async {
    _clients.add(client);
    final first = _clients.length == 1;
    client.done.ignore();
    if (!first && answer == _Answer.connecting) {
      await _answerHeld();
    }
    client.add(_packet(0, [
      10,
      ...ascii.encode('8.4.0-fake'),
      0,
      ...[1, 0, 0, 0],
      ...List.filled(8, 0x41),
      0,
      // Protocol 4.1, plugin authentication.
      ...[0x0f, 0x82, 45, 2, 0, 0x0f, 0],
      21,
      ...List.filled(10, 0),
      ...List.filled(12, 0x42),
      0,
      ...ascii.encode('mysql_native_password'),
      0,
    ]));
    var loggedIn = false;
    var pending = <int>[];
    try {
      await for (final data in client) {
        pending = [...pending, ...data];
        while (pending.length >= 4) {
          final end = 4 + (pending[0] | pending[1] << 8 | pending[2] << 16);
          if (pending.length < end) break;
          final command = pending[4];
          final text =
              utf8.decode(pending.sublist(5, end), allowMalformed: true);
          pending = pending.sublist(end);
          if (!loggedIn) {
            loggedIn = true;
            client.add(_packet(2, _ok));
          } else if (first &&
              command == slow &&
              (command != 0x03 || text == 'SLOW')) {
            slow = null;
            _held = client;
          } else if (errorOfNext case final next? when command == 0x16) {
            errorOfNext = null;
            await Future<void>.delayed(const Duration(milliseconds: 50));
            client.add(_error(next));
          } else if (command == 0x16) {
            client.add([
              ..._packet(1, [0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0]),
              ..._packet(2, _parameter),
              ..._packet(3, [0xfe, 0, 0, 2, 0]),
            ]);
          } else if (command == 0x03) {
            if (first || _all) {
              _query(client, text);
              continue;
            }
            final kill = text.startsWith('KILL');
            if (kill && answer == _Answer.beforeKill) {
              await _answerHeld();
            }
            client.add(_packet(1, _ok));
            if (kill && answer == _Answer.afterKill) {
              await client.flush();
              await Future<void>.delayed(const Duration(milliseconds: 20));
              await _answerHeld();
            }
          } else if (command == 0x17) {
            client.add(_packet(1, _ok));
          }
        }
      }
    } on SocketException {
      // The client closed the connection.
    }
  }

  void _query(Socket client, String text) {
    commands.add(text);
    client.add(_packet(1, _ok));
  }

  static List<int> _error(int code) =>
      _packet(1, [0xff, code & 255, code >> 8, ...ascii.encode('#40001ended')]);

  static const _ok = [0, 0, 0, 2, 0, 0, 0];

  static final _parameter = [
    ...[3, ...ascii.encode('def'), 0, 0, 0, 1, 0x3f, 0],
    ...[0x0c, 0x3f, 0, 0, 0, 0, 0, 0xfd, 0, 0, 0, 0, 0],
  ];

  static List<int> _packet(int sequence, List<int> payload) =>
      [payload.length & 255, payload.length >> 8, 0, sequence, ...payload];
}
