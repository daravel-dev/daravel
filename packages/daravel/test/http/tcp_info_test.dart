import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

/// What `RequestFramingSocket.reached` builds on: a system that knows less of
/// `TCP_INFO` than it is asked for leaves the rest as it was, and Dart gives
/// back all of the list. So what an older one does not tell reads as zero.
void main() {
  test(
    'a system that tells less than it is asked for leaves the rest',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final client = await Socket.connect(server.address, server.port);
      addTearDown(client.destroy);
      // Far more than any system has.
      final told = client.getRawOption(RawSocketOption(6, 11, Uint8List(4096)));
      expect(told, hasLength(4096));
      expect(told.first, 1, reason: 'established');
      expect(told.skip(2048), everyElement(0));
    },
    skip: Platform.isLinux ? null : 'only Linux tells',
  );
}
