// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/native_core.dart';
import 'package:test/test.dart';

/// Runs [main] of a test file with the plain sockets of the database
/// drivers on the native core, or on `dart:io`'s with
/// `DARAVEL_TEST_SOCKETS=io`, which tells a failure of the socket from one
/// of the test. What a test starts in an isolate or a process of its own
/// has `dart:io`'s sockets.
void onNativeSockets(FutureOr<void> Function() main) {
  if (Platform.environment['DARAVEL_TEST_SOCKETS'] != 'io') {
    final core = NativeCore.instance;
    if (core == null) {
      throw StateError('This build has no library of the native core.');
    }
    var opened = 0;
    ClientSockets.use((host, port, {timeout}) {
      opened++;
      return CoreSocket.connect(core, host, port, timeout: timeout);
    }, unixSockets: CoreSocket.offersUnixSockets);
    tearDownAll(() => print('[$opened connections on the native core]'));
  }
  main();
}
