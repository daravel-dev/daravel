// ignore_for_file: experimental_member_use

import 'package:daravel/daravel.dart';

import 'relic_transport.dart';

/// `withRelicEngine()` on the application builder.
extension RelicEngineApplicationBuilder on ApplicationBuilder {
  /// Registers the relic engine (experimental) under `relic`: with
  /// `DARAVEL_ENGINE=relic` the server serves through relic_native
  /// instead of `dart:io`. Where relic_native cannot run (a platform it
  /// ships no library for, musl, glibc older than 2.28, a CPU without the
  /// instructions its library is compiled for), the server logs a warning
  /// once and serves with `dart:io`.
  ///
  /// Its settings come from the application's environment:
  /// `HTTP_RELIC_CHUNKED_BODIES`, `HTTP_RELIC_INLINE_BODY` and
  /// `HTTP_RELIC_MAX_CONNECTIONS`.
  ApplicationBuilder withRelicEngine() =>
      withHttpEngine(RelicTransport.engineName, RelicTransport.fromEnv);
}
