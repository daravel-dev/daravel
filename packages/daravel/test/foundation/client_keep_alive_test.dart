// ClientSockets, as the native engine, is experimental (#762).
// ignore_for_file: experimental_member_use
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart' show ClientSockets;
import 'package:daravel/src/database/postgres/pg_transport.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import '../support/options_refused.dart';

/// A host that vanishes ends no connection: nothing arrives that could. The
/// operating system asks for a sign of life, if it is told to, and soon.
void main() {
  tearDown(() => ClientSockets.use(null));

  late ServerSocket server;
  setUp(() async {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((client) => client.listen(null, onError: (_) {}));
    addTearDown(server.close);
  });

  /// What the system says of [option] of [socket].
  int asked(RawSocket socket, int level, int option) => ByteData.sublistView(
    socket.getRawOption(RawSocketOption(level, option, Uint8List(4))),
  ).getUint32(0, Endian.host);

  /// On after half a minute without a word, three questions ten seconds
  /// apart, and what was sent is given up after a minute without an answer.
  void expectWatched(RawSocket socket) {
    const tcp = 6;
    final (
      on,
      idle,
      between,
      times,
      unanswered,
    ) = switch (Platform.operatingSystem) {
      'linux' => (9, 4, 5, 6, (18, 60000)),
      'macos' => (8, 0x10, 0x101, 0x102, (0x80, 60)),
      'windows' => (8, 3, 17, 16, null),
      final other => throw UnsupportedError(other),
    };
    expect(asked(socket, RawSocketOption.levelSocket, on), isNonZero);
    expect(asked(socket, tcp, idle), 30);
    expect(asked(socket, tcp, between), 10);
    expect(asked(socket, tcp, times), 3);
    if (unanswered case (final option, final value)) {
      expect(asked(socket, tcp, option), value);
    }
  }

  test('the system watches a connection for its client', () async {
    final socket = await ClientSockets.connect(
      '127.0.0.1',
      server.port,
      client: 'a test',
    );
    addTearDown(socket.close);
    expectWatched(socket);
  });

  test('and one that TLS will be put on', () async {
    final socket = await ClientSockets.connect(
      '127.0.0.1',
      server.port,
      client: 'a test',
      secure: true,
    );
    addTearDown(socket.close);
    expectWatched(socket);
  });

  test('a socket that takes no options is given as it is', () async {
    late RawSocket own;
    ClientSockets.use(
      (host, port, {timeout}) async => own = OptionsRefused(
        await RawSocket.connect(host, port, timeout: timeout),
      ),
    );
    final socket = await ClientSockets.connect(
      '127.0.0.1',
      server.port,
      client: 'a test',
    );
    addTearDown(socket.close);
    expect(socket, same(own));
  });

  test('a Unix socket needs none', () async {
    final folder = await Directory.systemTemp.createTemp('keep_alive');
    addTearDown(() => folder.delete(recursive: true));
    final address = InternetAddress(
      '${folder.path}/s',
      type: InternetAddressType.unix,
    );
    final local = await ServerSocket.bind(address, 0);
    addTearDown(local.close);
    final socket = await ClientSockets.connect(address, 0, client: 'a test');
    addTearDown(socket.close);
    expect(socket.write([1]), 1);
  }, testOn: '!windows');

  test('that of PostgreSQL is one of them', () async {
    final socket = await openPgSocket(
      pg.Endpoint(host: '127.0.0.1', port: server.port, database: 'd'),
      sslMode: pg.SslMode.disable,
      securityContext: null,
      timeout: const Duration(seconds: 5),
      opened: (_) {},
    );
    addTearDown(() => closePgSocket(socket));
    expectWatched(socket);
  });
}
