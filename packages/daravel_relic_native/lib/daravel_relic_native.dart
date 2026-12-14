/// An experimental native HTTP engine for Daravel (`DARAVEL_ENGINE=relic`)
/// on Serverpod's `relic_native`; `dart:io` stays the default.
library;

export 'src/relic_transport.dart' show RelicTransport;
export 'src/preflight.dart' show relicUnavailableReason;
export 'src/setup.dart';
