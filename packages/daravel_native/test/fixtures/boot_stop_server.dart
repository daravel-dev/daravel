// ignore_for_file: experimental_member_use

import 'package:daravel/daravel.dart';
import 'package:daravel_native/src/native_transport.dart';
import 'package:daravel_native/src/setup.dart' show nativeTransport;

import '../../../daravel/test/server/fixtures/boot_stop_server.dart' as booting;

/// Daravel's server whose boot takes a while, with this package's engine
/// registered in each isolate. `DARAVEL_ENGINE` comes from the environment.
Application createApp() {
  ServerTransport.registerForTests(NativeTransport.engineName, nativeTransport);
  return booting.createApp();
}

Future<void> main() => booting.serveBooting(createApp);
