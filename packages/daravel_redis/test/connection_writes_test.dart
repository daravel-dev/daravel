// ClientSockets, as the native engine, is experimental (#762).
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart' show ClientSockets;
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/writes_in_parts.dart';

/// A connection whose socket takes 64 KiB in a write, as on Windows.
void main() {
  test('commands larger than a socket takes in one write arrive whole, and in '
      'their order', () async {
    String command(List<String> args) => [
      '*${args.length}\r\n',
      for (final arg in args) '\$${arg.length}\r\n$arg\r\n',
    ].join();
    final commands = [
      for (final c in ['a', 'b', 'c', 'd']) ...[
        ['SET', c, c * 300000],
        ['GET', c],
      ],
    ];
    final all = commands.map(command).join();

    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final heard = StringBuffer();
    var isAnswered = false;
    server.listen((peer) {
      peer.done.ignore();
      peer.listen((data) {
        final text = latin1.decode(data);
        if (text.contains('PING')) {
          peer.write('+PONG\r\n');
          return;
        }
        heard.write(text);
        if (heard.length >= all.length && !isAnswered) {
          isAnswered = true;
          peer.write('+ok\r\n' * commands.length);
        }
      }, onError: (Object _) {});
    });
    late WritesInParts socket;
    ClientSockets.use((host, port, {timeout}) async {
      final raw = await RawSocket.connect(host, port, timeout: timeout);
      return socket = WritesInParts(raw);
    });
    addTearDown(() => ClientSockets.use(null));
    final client = RedisClient(RedisConnectionConfig(port: server.port));
    addTearDown(client.close);
    final answers = await Future.wait([
      for (final args in commands) client.command(args),
    ]).timeout(const Duration(seconds: 10));
    expect(answers, List.filled(commands.length, 'ok'));
    expect('$heard' == all, isTrue);
    expect(socket.cut, greaterThan(15));
  });
}
