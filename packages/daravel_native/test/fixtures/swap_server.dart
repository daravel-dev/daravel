// ignore_for_file: experimental_member_use

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/src/native_transport.dart';
import 'package:daravel_native/src/setup.dart' show nativeTransport;

import '../../../daravel/test/server/fixtures/swap_server.dart' as swap;

/// Daravel's swap server with this package's engine registered, in each
/// worker isolate too. `DARAVEL_ENGINE` comes from the environment, which
/// the supervisor hands on to its processes.
Application createApp() {
  ServerTransport.registerForTests(NativeTransport.engineName, nativeTransport);
  return swap.createApp();
}

Future<void> main(List<String> arguments) async {
  exitCode = await Application.serveWith(
    createApp,
    host: '127.0.0.1',
    port: int.parse(arguments.first),
    processes: 2,
    childArguments: arguments,
  );
}
