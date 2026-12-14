// ignore_for_file: experimental_member_use

import 'package:daravel/daravel.dart';

import 'relic_transport.dart';

/// `withRelicEngine()` on the application builder.
extension RelicEngineApplicationBuilder on ApplicationBuilder {
  /// Makes the relic engine selectable (experimental): with
  /// `DARAVEL_ENGINE=relic` the server serves through relic_native
  /// instead of `dart:io`. Without it, or where relic_native cannot run
  /// (another platform, musl, a CPU without AES instructions, a build by
  /// `dart compile exe`), the server logs a warning once and serves with
  /// `dart:io`.
  ///
  /// Every isolate that builds the application registers it, the worker
  /// isolates of `APP_ISOLATES` among them.
  ApplicationBuilder withRelicEngine() =>
      withBindings((_) => registerRelicEngine());
}

/// Registers [RelicTransport] in this isolate, for a server not built
/// with [RelicEngineApplicationBuilder.withRelicEngine] (a test that
/// starts a `ServerEngine` itself).
void registerRelicEngine() => ServerTransport.register(RelicTransport());
