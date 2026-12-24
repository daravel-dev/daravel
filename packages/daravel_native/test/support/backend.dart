// ignore_for_file: experimental_member_use

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/native_core.dart';
import 'package:daravel_native/src/native_transport.dart';
import 'package:daravel_native/src/preflight.dart';

/// The backend these tests run on: `HTTP_NATIVE_BACKEND`, `relic` without
/// it, whatever the build would choose ([testBackend] names it to the
/// application). Without the library of the core its tests skip, which hides a build
/// that lost it: where there must be one, `DARAVEL_TEST_NATIVE_CORE=required`
/// makes them fail.
final bool onCore = Platform.environment['HTTP_NATIVE_BACKEND'] == 'core';

/// `HTTP_NATIVE_BACKEND` for the applications of these tests.
final String testBackend = onCore ? 'core' : 'relic';

/// The transport of [env] on the backend.
ServerTransport testTransport(Env env) =>
    onCore ? CoreTransport.fromEnv(env) : NativeTransport.fromEnv(env);

/// Why the backend cannot run here, or `null`.
String? backendUnavailable() => onCore
    ? (testCore() == null ? 'no library of the core' : null)
    : nativeUnavailableReason();

/// The core of this isolate, or `null` where its tests skip.
NativeCore? testCore() {
  final core = NativeCore.instance;
  if (core == null &&
      Platform.environment['DARAVEL_TEST_NATIVE_CORE'] == 'required') {
    throw StateError('No library of the native core in this build');
  }
  return core;
}

/// The reason to skip a test of what only relic_native does.
String? relicOnly(String why) => onCore ? 'relic only: $why' : null;

/// The transport of [env] on the backend, with chunked request bodies let
/// through, which relic refuses by default.
ServerTransport chunkedTransport(Env env) => onCore
    ? CoreTransport.fromEnv(env)
    : NativeTransport(
        chunkedBodies: true,
        inlineBody: env.integer(
          'HTTP_NATIVE_INLINE_BODY',
          NativeTransport.defaultInlineBody,
        ),
      );
