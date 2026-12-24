import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Lets this isolate hear of a refused connection only after [delay], until
/// the test ends.
///
/// So it is on Windows, whose system asks a closed port three times: two
/// seconds, where others say so at once.
void refuseAfter(Duration delay) {
  ClientSockets.use((host, port, {timeout}) async {
    try {
      return await RawSocket.connect(host, port, timeout: timeout);
    } on SocketException {
      await Future<void>.delayed(delay);
      rethrow;
    }
  });
  addTearDown(() => ClientSockets.use(null));
}
