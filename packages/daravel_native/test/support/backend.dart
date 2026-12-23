// ignore_for_file: experimental_member_use

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/native_core.dart';
import 'package:daravel_native/src/native_transport.dart';
import 'package:daravel_native/src/preflight.dart';

/// The backend these tests run on: `HTTP_NATIVE_BACKEND`, `relic` without
/// it. CI runs them on both.
final bool onCore = Platform.environment['HTTP_NATIVE_BACKEND'] == 'core';

/// Why the backend cannot run here, or `null`.
String? backendUnavailable() => onCore
    ? (NativeCore.instance == null ? 'no library of the core' : null)
    : nativeUnavailableReason();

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
