// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/native_core.dart';
import 'package:test/test.dart';

/// Runs [main] of a test file of [package] with the plain sockets of the
/// database drivers on the native core, or on `dart:io`'s with
/// `DARAVEL_TEST_SOCKETS=io`, which tells a failure of the socket from one
/// of the test. The process works in the directory of [package], where the
/// tests look for their fixtures. What a test starts in an isolate or a
/// process of its own has `dart:io`'s sockets.
void onNativeSockets(String package, FutureOr<void> Function() main) {
  Directory.current = Directory('../$package');
  if (Platform.environment['DARAVEL_TEST_SOCKETS'] != 'io') {
    final core = NativeCore.instance;
    if (core == null) {
      throw StateError('This build has no library of the native core.');
    }
    var opened = 0;
    ClientSockets.use((host, port, {timeout}) {
      opened++;
      return CoreSocket.connect(core, host, port, timeout: timeout);
    });
    tearDownAll(() => print('[$opened connections on the native core]'));
  }
  main();
}
