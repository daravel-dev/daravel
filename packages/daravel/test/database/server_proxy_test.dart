import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';

import 'support/store_server.dart';

/// The proxy that the tests of an outage cut.
void main() {
  test('a cut is heard when the client has ended its side, and not when the '
      'server has', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen(
      (socket) => socket.listen(socket.add, onDone: socket.destroy),
    );
    final proxy = await ServerProxy.start('127.0.0.1', server.port);
    // Several, since a proxy that ends both sides does it now and then only.
    for (var round = 0; round < 20; round++) {
      proxy.back();
      final client = await Socket.connect('127.0.0.1', proxy.port);
      addTearDown(client.destroy);
      final answers = StreamIterator(client);
      client.add([1]);
      expect(await answers.moveNext(), isTrue);

      var isHeard = false;
      final heard = proxy.untilHeard(proxy.away).then((_) => isHeard = true);
      expect(await answers.moveNext(), isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(isHeard, isFalse, reason: 'round $round');

      client.destroy();
      await heard;
    }
  });
}
