// ClientSockets, as the native engine, is experimental (#762).
// ignore_for_file: experimental_member_use
import 'dart:io';

import 'package:daravel/daravel.dart' show ClientSockets;
import 'package:test/test.dart';

void main() {
  tearDown(() => ClientSockets.use(null));

  final unix = InternetAddress('/tmp/s', type: InternetAddressType.unix);
  Future<RawSocket> opener(Object host, int port, {Duration? timeout}) =>
      throw UnimplementedError();

  test('an opener gets Unix sockets when it takes them, and TLS never', () {
    final logged = <String>[];
    ClientSockets.use(opener, unixSockets: true, log: logged.add);
    expect(ClientSockets.openerFor(unix, client: 'MySQL'), same(opener));
    expect(logged, isEmpty);
    expect(
      ClientSockets.openerFor(unix, client: 'MySQL', secure: true),
      isNull,
    );
    expect(logged.single, contains('MySQL connects with TLS'));
  });

  test('without them they stay with dart:io, said once for each client', () {
    final logged = <String>[];
    ClientSockets.use(opener, log: logged.add);
    for (final client in ['PostgreSQL', 'PostgreSQL', 'MySQL']) {
      expect(ClientSockets.openerFor(unix, client: client), isNull);
      expect(
        ClientSockets.openerFor('127.0.0.1', client: client),
        same(opener),
      );
    }
    expect(logged, hasLength(2));
    expect(
      logged.first,
      'PostgreSQL connects over a Unix socket, which the native engine does '
      'not offer here: dart:io serves its connections.',
    );
  });
}
