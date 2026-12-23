/// An experimental native HTTP engine for Daravel (`DARAVEL_ENGINE=native`);
/// `dart:io` stays the default. Its library is that of Serverpod's
/// `relic_native`, or Daravel's own core (`HTTP_NATIVE_BACKEND=core`), which
/// an application's build adds with `core: true`.
library;

export 'src/setup.dart';
