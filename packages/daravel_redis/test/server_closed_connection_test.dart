import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// A server that answers every `PING` with `PONG`, and whose end of each
/// connection says when the client has closed its own (#622).
final class _PingServer {
  _PingServer._(this._server) {
    _server.listen((socket) {
      final ended = Completer<void>();
      sockets.add((socket, ended.future));
      socket.listen(
        (data) {
          final pings = 'PING'.allMatches(latin1.decode(data)).length;
          for (var i = 0; i < pings; i++) {
            socket.add(latin1.encode('+PONG\r\n'));
          }
          if (pings == 0) {
            onOther?.call(socket);
          }
        },
        onDone: () {
          if (!ended.isCompleted) {
            ended.complete();
          }
          socket.destroy();
        },
        onError: (Object _) {
          if (!ended.isCompleted) {
            ended.complete();
          }
        },
      );
    });
  }

  static Future<_PingServer> start() async =>
      _PingServer._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final ServerSocket _server;

  /// Told of data with no `PING` in it, which goes unanswered.
  void Function(Socket socket)? onOther;

  /// Each connection accepted, with when the client closed it.
  final List<(Socket, Future<void>)> sockets = [];

  int get port => _server.port;

  Future<void> close() async {
    for (final (socket, _) in sockets) {
      socket.destroy();
    }
    await _server.close();
  }
}

/// Makes [socket]'s close reset the connection (`SO_LINGER` on, for 0
/// seconds), as a server that crashes or a proxy that drops it does.
void _resetOnClose(Socket socket) {
  // `struct linger` is two ints, and two unsigned shorts on Windows, where
  // `SO_LINGER` is 0x80 as on macOS; it is 13 on Linux.
  final linger = Platform.isWindows
      ? (ByteData(4)
          ..setUint16(0, 1, Endian.host)
          ..setUint16(2, 0, Endian.host))
      : (ByteData(8)
          ..setInt32(0, 1, Endian.host)
          ..setInt32(4, 0, Endian.host));
  socket.setRawOption(
    RawSocketOption(
      RawSocketOption.levelSocket,
      Platform.isLinux ? 13 : 0x80,
      linger.buffer.asUint8List(),
    ),
  );
}

void main() {
  for (final whenRead in [false, true]) {
    test(
      'a connection the server resets '
      '${whenRead ? 'once it read the command' : 'before the command is written'} '
      'fails the command waiting on it, and no error escapes (#893)',
      () async {
        final server = await _PingServer.start();
        addTearDown(server.close);
        // Opened directly: a client runs its connections detached, where an
        // escaped error is logged rather than failing this test.
        final connection = await RedisConnection.open(
          RedisConnectionConfig(port: server.port),
        );
        addTearDown(connection.close);

        // The connection has written, so its socket's sink is under way when
        // the reset comes.
        expect(await connection.send(['PING']), 'PONG');
        final (socket, _) = server.sockets.single;
        void reset(Socket socket) {
          _resetOnClose(socket);
          socket.destroy();
        }

        if (whenRead) {
          server.onOther = reset;
        }
        // Unanswered: it waits on the connection the server resets.
        final failed = expectLater(
          connection.send(['GET', 'key']),
          throwsA(isA<RedisConnectionException>()),
        );
        if (!whenRead) {
          reset(socket);
        }
        await failed;
        await connection.done;
        expect(connection.isClosed, isTrue);
        // An error the socket reports a second time, past the stream's own
        // error handler, would reach this test's zone meanwhile.
        await Future<void>.delayed(const Duration(milliseconds: 100));
      },
    );
  }

  test('a connection the server closed is closed on this side too, before and '
      'after the client reconnects', () async {
    final server = await _PingServer.start();
    addTearDown(server.close);
    final client = RedisClient(RedisConnectionConfig(port: server.port));
    addTearDown(client.close);

    expect(await client.command(['PING']), 'PONG');
    expect(server.sockets, hasLength(1));
    final (first, firstEnded) = server.sockets.single;

    // The server ends the connection (a restart, an idle timeout): the
    // client must close its side, or the socket keeps the process alive.
    await first.close();
    await firstEnded.timeout(
      const Duration(seconds: 2),
      onTimeout: () => fail('the client kept its side of the connection'),
    );

    expect(await client.command(['PING']), 'PONG');
    expect(server.sockets, hasLength(2), reason: 'a new connection');

    await client.close();
    await server.sockets.last.$2.timeout(
      const Duration(seconds: 2),
      onTimeout: () => fail('close() left the new connection open'),
    );
  });
}
