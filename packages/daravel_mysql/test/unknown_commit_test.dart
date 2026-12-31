// A connection that is lost while COMMIT is on its way: the server has
// committed, and the client cannot know. Between them stands a relay that
// hands COMMIT on and keeps the answer.
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/no_delay.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`;
/// skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;
  late _Relay relay;
  late DatabaseManager db;

  setUp(() async {
    if (skip != null) {
      return;
    }
    final uri = Uri.parse(_url!);
    final user = uri.userInfo.split(':');
    relay = await _Relay.start(uri.host, uri.port);
    db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'mysql',
        connections: {
          'mysql': ConnectionConfig(
            driver: 'mysql',
            host: '127.0.0.1',
            port: relay.port,
            database: uri.pathSegments.first,
            username: Uri.decodeComponent(user.first),
            password: Uri.decodeComponent(user.last),
            options: const {'pool': 1},
          ),
        },
      ),
      drivers: {'mysql': MySqlDriver.fromConfig},
    );
    await db.unprepared('DROP TABLE IF EXISTS lost_answers');
    await db.unprepared('CREATE TABLE lost_answers (id INT) ENGINE=InnoDB');
  });
  tearDown(() async {
    if (skip == null) {
      relay.fault = null;
      await db.unprepared('DROP TABLE IF EXISTS lost_answers');
      await db.closeAll();
      await relay.stop();
    }
  });

  for (final (fault, isOfItsClass) in [
    (_Fault.end, isA<MySQLClientException>()),
    (_Fault.reset, anyOf(isA<SocketException>(), isA<MySQLClientException>())),
    (_Fault.garbage, isA<MySQLClientException>()),
  ]) {
    test('$fault: the transaction may be committed, and is not run '
        'again', () async {
      final events = <TransactionEvent>[];
      db.listenTransactions(events.add);
      final ran = <String>[];
      relay.fault = fault;
      Object? told;
      try {
        await db.transaction(() async {
          ran.add('body');
          unawaited(db.afterCommit(() => ran.add('afterCommit')));
          db.afterRollback(() => ran.add('afterRollback'));
          await db.statement('INSERT INTO lost_answers VALUES (1)');
        }, attempts: 3);
      } catch (error) {
        told = error;
      }
      expect(told, isA<UnknownCommitException>());
      expect(told, isOfItsClass);
      expect('$told', contains('unknown'));
      expect(ran, ['body', 'afterRollback']);
      expect(
        events.last,
        isA<DbTransactionRolledBack>().having((e) => e.error, 'error', told),
      );
      expect(await db.table('lost_answers').count(), 1);
    }, skip: skip);
  }

  test('a connection that was lost before COMMIT is no such thing', () async {
    await expectLater(
      db.transaction(() async {
        await db.statement('INSERT INTO lost_answers VALUES (1)');
        await relay.lose();
      }),
      throwsA(isNot(isA<UnknownCommitException>())),
    );
    expect(await db.table('lost_answers').count(), 0);
  }, skip: skip);
}

/// What becomes of the answer to COMMIT.
enum _Fault { end, reset, garbage }

/// Hands on what the client and the server say, up to the [fault].
final class _Relay {
  _Relay._(this._listener);

  static Future<_Relay> start(String host, int port) async {
    final relay = _Relay._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    relay._listener.listen((client) => relay._serve(client, host, port));
    return relay;
  }

  final ServerSocket _listener;
  final Set<Socket> _sockets = {};

  /// The clients, each with its end.
  final Map<Socket, Completer<void>> _clients = {};
  _Fault? fault;

  int get port => _listener.port;

  /// Ends every connection, and waits until each client has heard of it: it has
  /// ended its side too. No time is long enough for that; a client that has not
  /// heard yet sends its COMMIT, and then nobody knows what became of it.
  Future<void> lose() async {
    final heard = [for (final end in _clients.values) end.future];
    for (final client in _clients.keys.toList()) {
      client.close().ignore();
    }
    await Future.wait(heard);
  }

  void drop() {
    for (final socket in _sockets.toList()) {
      socket.destroy();
    }
    _sockets.clear();
  }

  Future<void> stop() async {
    drop();
    await _listener.close();
  }

  Future<void> _serve(Socket client, String host, int port) async {
    final server = await Socket.connect(host, port);
    var isCommitted = false;
    _sockets.addAll([client, server]);
    for (final socket in [client, server]) {
      noDelay(socket);
      socket.done.ignore();
    }
    void end([Object? _]) {
      client.destroy();
      server.destroy();
    }

    final left = _clients[client] = Completer<void>();
    void leave([Object? _]) {
      _clients.remove(client);
      if (!left.isCompleted) {
        left.complete();
      }
      end();
    }

    client.listen(
      (data) {
        isCommitted =
            fault != null &&
            latin1.decode(data).toUpperCase().contains('COMMIT');
        server.add(data);
      },
      onError: leave,
      onDone: leave,
    );
    server.listen(
      (data) {
        if (!isCommitted) {
          client.add(data);
          return;
        }
        // The server has committed.
        switch (fault!) {
          case _Fault.end:
            end();
          case _Fault.reset:
            client.setRawOption(
              RawSocketOption(
                RawSocketOption.levelSocket,
                Platform.isMacOS ? 0x80 : 13,
                (ByteData(8)..setInt32(0, 1, Endian.host)).buffer.asUint8List(),
              ),
            );
            end();
          case _Fault.garbage:
            // A packet that is no answer to a statement.
            client.add([3, 0, 0, 1, 0xfb, 0xff, 0xff]);
        }
        fault = null;
      },
      onError: end,
      onDone: end,
    );
  }
}
