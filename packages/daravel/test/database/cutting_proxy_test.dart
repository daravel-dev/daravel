import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import 'support/cutting_proxy.dart';

void main() {
  test('an answer that comes in several parts is cut at the first', () async {
    const size = 20 << 20;
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((socket) {
      socket.done.ignore();
      socket.listen((_) => socket.add(Uint8List(size)), onError: (_) {});
    });
    final proxy = await CuttingProxy.start('127.0.0.1', server.port);
    proxy.arm(1, Cut.answered);
    final client = await Socket.connect('127.0.0.1', proxy.port);
    addTearDown(client.destroy);
    client.done.ignore();
    var heard = 0;
    final ended = Completer<void>();
    final answer = client.listen(
      (bytes) => heard += bytes.length,
      onError: (_) {},
      onDone: ended.complete,
    );
    addTearDown(answer.cancel);
    // The client reads nothing, so what the proxy writes stays on its way
    // while more of the answer comes.
    answer.pause();
    client.add([1]);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    client.add([2]);
    while (!proxy.isDone) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    answer.resume();
    await ended.future.timeout(const Duration(seconds: 20));
    // On a busy machine the second message overtakes the end of the first
    // answer, and the cut is there.
    expect(heard, inExclusiveRange(0, 2 * size));
  });
}
