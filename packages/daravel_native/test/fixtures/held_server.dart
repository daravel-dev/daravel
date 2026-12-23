// ignore_for_file: experimental_member_use

import 'package:daravel/daravel.dart';
import 'package:daravel_native/src/native_transport.dart';
import 'package:daravel_native/src/setup.dart' show nativeTransport;

import '../../../daravel/test/server/fixtures/held_server.dart' as held;

void _register() => ServerTransport.registerForTests(
  NativeTransport.engineName,
  nativeTransport,
);

/// Daravel's server that something still holds when it stops, with this
/// package's engine registered in each isolate. `DARAVEL_ENGINE` comes from
/// the environment.
Future<void> main(List<String> arguments) =>
    held.serveHeld(arguments, register: _register);
