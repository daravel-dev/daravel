/// An experimental native HTTP engine for Daravel (`DARAVEL_ENGINE=native`);
/// `dart:io` stays the default. Its library is Daravel's own core where the
/// build has it, which fetches it where one is released, and that of
/// Serverpod's `relic_native` elsewhere or with `HTTP_NATIVE_BACKEND=relic`.
library;

export 'src/setup.dart';
