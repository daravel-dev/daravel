import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import 'writes_in_parts.dart';

void main() {
  test('what it has taken goes out when nobody listens to it any more, as from '
      'the socket of dart:io', () async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(listener.close);
    final accepted = listener.first;
    final socket = WritesInParts(
      await RawSocket.connect(listener.address, listener.port),
    );
    final peer = await accepted;
    addTearDown(peer.destroy);
    var taken = 0;
    final events = socket.listen((event) {
      if (event == RawSocketEvent.write) {
        taken += socket.write(Uint8List(WritesInParts.most));
        socket.writeEventsEnabled = true;
      }
    });
    // The peer does not read yet, so in the end a write stays under way.
    for (var before = -1; before < taken;) {
      before = taken;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final closed = events.cancel();
    final got = await peer.fold(0, (all, chunk) => all + chunk.length);
    expect(got, taken);
    await closed;
  });
}
