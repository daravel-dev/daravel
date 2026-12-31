import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'support/redis_relay.dart';

/// TCP gives bytes, not commands and answers: the relay must not take a part
/// of one for the whole.
void main() {
  late ServerSocket server;
  late RedisRelay relay;
  late Socket client;
  final accepted = Completer<Socket>();
  final got = StringBuffer();

  Future<void> inParts(Socket socket, List<String> parts) async {
    socket.setOption(SocketOption.tcpNoDelay, true);
    for (final part in parts) {
      socket.add(latin1.encode(part));
      await socket.flush();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  Future<void> until(bool Function() done) async {
    final watch = Stopwatch()..start();
    while (!done() && watch.elapsed < const Duration(seconds: 10)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  test('a script and its answers in parts', () async {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((socket) {
      accepted.complete(socket);
      socket.drain<void>().ignore();
    });
    relay = await RedisRelay.to(Uri.parse('redis://127.0.0.1:${server.port}'));
    addTearDown(relay.close);
    client = await Socket.connect('127.0.0.1', relay.url.port);
    addTearDown(client.destroy);
    client.listen((data) => got.write(latin1.decode(data)));
    final behind = await accepted.future;
    addTearDown(behind.destroy);
    String? before;
    relay.afterScript = () async => before = '$got';

    await inParts(client, [
      '*3\r\n\$7\r\nEVALSHA\r\n\$3\r\nab',
      'c\r\n\$1\r\n0\r\n',
    ]);
    await inParts(behind, ['-NOSCR', 'IPT No matching script.\r\n']);
    await until(() => '$got'.endsWith('\n'));
    expect('$got', '-NOSCRIPT No matching script.\r\n');
    expect(before, isNull, reason: 'the script has not run');

    await inParts(client, [
      '*3\r\n\$4\r\nEV',
      'AL\r\n\$1\r\nx\r\n\$1\r\n0\r\n',
    ]);
    await inParts(behind, ['*2\r\n:1\r\n', ':0\r\n']);
    await until(() => '$got'.endsWith(':0\r\n'));
    expect(before, '-NOSCRIPT No matching script.\r\n', reason: 'held');
    expect('$got', endsWith('*2\r\n:1\r\n:0\r\n'));
    expect(relay.longest, 31);
  });
}
