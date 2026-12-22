// ignore_for_file: experimental_member_use

import 'package:daravel/daravel.dart';

import 'native_transport.dart';

/// `withNativeEngine()` on the application builder.
extension NativeEngineApplicationBuilder on ApplicationBuilder {
  /// Registers the native engine (experimental) under `native`: with
  /// `DARAVEL_ENGINE=native` the server serves through a native library
  /// instead of `dart:io`. Where that cannot run (a platform it has no
  /// library for, musl, glibc older than 2.28, a CPU without the
  /// instructions its library is compiled for), the server logs a warning
  /// once and serves with `dart:io`.
  ///
  /// Its settings come from the application's environment:
  /// `HTTP_NATIVE_CHUNKED_BODIES`, `HTTP_NATIVE_INLINE_BODY` and
  /// `HTTP_NATIVE_MAX_CONNECTIONS`.
  ApplicationBuilder withNativeEngine() =>
      withHttpEngine(NativeTransport.engineName, NativeTransport.fromEnv);
}
