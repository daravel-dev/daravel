import 'dart:io';

/// The HTTP engine the socket tests run on: `DARAVEL_ENGINE`, which a
/// `ServerEngine` started with `engine: null` follows. `package:
/// daravel_native` runs these files with `DARAVEL_ENGINE=native`
/// (#762).
final String testEngine = switch (Platform.environment['DARAVEL_ENGINE']) {
  null || '' => 'io',
  final name => name,
};

/// The reason to skip a test that checks what only `dart:io` does, on
/// another engine; `null` on `dart:io`. [why] names the difference, which
/// the deployment guide lists ("Native HTTP engine (experimental)").
///
/// The native engine on its own core (`HTTP_NATIVE_BACKEND=core`) is held to
/// what only relic_native, its other backend, does otherwise.
String? dartIoOnly(String why) =>
    testEngine == 'io' || (why.startsWith('relic_native') && onNativeCore)
    ? null
    : 'dart:io only ($testEngine engine): $why';

/// The native engine on its own core, which refuses some requests that
/// `dart:io` serves (the same list in the guide).
final bool onNativeCore =
    testEngine == 'native' &&
    Platform.environment['HTTP_NATIVE_BACKEND'] == 'core';
