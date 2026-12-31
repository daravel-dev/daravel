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
}
