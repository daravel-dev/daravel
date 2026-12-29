// The port of a server that lost its core and cannot have it back at once.
// In a file of its own: a core that fails 4 times in a minute ends the process.
// ignore_for_file: experimental_member_use
@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/native_core.dart';
import 'package:test/test.dart';

import '../support/backend.dart';

void main() {
  final core = testCore();
  if (core == null) {
    test('a port that is taken', () {}, skip: 'No library of the core here.');
    return;
  }

  late List<String> logged;
  setUp(() => logged = []);

  Future<ServerTransportListener> serve() => CoreTransport().bind(
    const ServeOptions(host: '127.0.0.1', port: 0),
    (exchange) => unawaited(
      exchange.respond(
        ServerTransportResponse(
          status: 200,
          headers: Headers(),
          bytes: utf8.encode('hello'),
        ),
      ),
    ),
  );

  Future<String> get(int port) async {
    final socket = await Socket.connect('127.0.0.1', port);
    socket.write('GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n');
    try {
      return await utf8.decodeStream(socket);
    } finally {
      socket.destroy();
    }
  }

  /// Another core, which listens on [port] as soon as this one has lost it.
  /// With [throws], the log takes the first message only.
  NativeCore takeWhenLost(int port, {bool throws = false}) {
    final other = NativeCore.forServer()!;
    core.log = (message) {
      logged.add(message);
      if (logged.length > 1) return throws ? throw StateError('no log') : null;
      other.listen(
        InternetAddress.loopbackIPv4,
        port,
        shared: false,
        headBytes: 1 << 16,
        headFields: 100,
        inlineBody: 0,
        maxConnections: 10,
        idle: const Duration(minutes: 1),
        head: const Duration(minutes: 1),
        body: const Duration(minutes: 1),
        stall: const Duration(minutes: 1),
      );
    };
    return other;
  }

  for (final throws in [false, true]) {
    test('a server that cannot listen again says so, and tries on'
        '${throws ? ', also when its log throws' : ''}', () async {
      final server = await serve();
      final port = server.port;
      final other = takeWhenLost(port, throws: throws);
      core.fail();
      while (logged.length < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(logged.last, contains('cannot listen on port $port again'));
      // The core has its turns all the same.
      final echo = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final client = await CoreSocket.connect(core, '127.0.0.1', echo.port);
      await client.close();
      await echo.close();

      other
        ..end()
        ..close();
      final clock = Stopwatch()..start();
      for (;;) {
        try {
          expect(await get(port), endsWith('\r\n\r\nhello'));
          break;
        } on SocketException {
          if (clock.elapsed > const Duration(seconds: 10)) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
      await server.close();
      await server.forceClose();
    });
  }

  test('a server that stops tries no more to listen', () async {
    final server = await serve();
    final port = server.port;
    final other = takeWhenLost(port);
    core.fail();
    while (logged.length < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await server.close();
    other
      ..end()
      ..close();
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    await expectLater(
      Socket.connect('127.0.0.1', port),
      throwsA(isA<SocketException>()),
    );
    expect(logged, hasLength(2));
  });
}
