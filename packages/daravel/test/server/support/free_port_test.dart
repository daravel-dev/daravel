import 'package:test/test.dart';

import 'free_port.dart';

void main() {
  test('nobody gets a port that somebody else got before and does not listen '
      'on yet', () async {
    final given = <int>{};
    for (var i = 0; i < 20; i++) {
      final first = await freePort(4, (from: 19000, to: 19200));
      for (var port = first; port < first + 4; port++) {
        expect(given.add(port), isTrue, reason: 'port $port, a second time');
      }
    }
  });

  test('where none is free that is an error, and not a search without '
      'end', () async {
    final port = await freePort();
    await expectLater(
      freePort(1, (from: port, to: port + 1)),
      throwsA(
        isA<StateError>()
            .having((e) => e.message, 'message', contains('from $port to'))
            .having((e) => e.message, 'message', contains('SocketException')),
      ),
    );
  });
}
