import 'dart:io';

/// The HTTP engine the socket tests run on: `DARAVEL_ENGINE`, which a
/// `ServerEngine` started with `engine: null` follows. `package:
/// daravel_relic_native` runs these files with `DARAVEL_ENGINE=relic`
/// (#762).
final String testEngine = switch (Platform.environment['DARAVEL_ENGINE']) {
  null || '' => 'io',
  final name => name,
};

/// The reason to skip a test that checks what only `dart:io` does, on
/// another engine; `null` on `dart:io`. [why] names the difference, which
/// the deployment guide lists ("Relic HTTP engine (experimental)").
String? dartIoOnly(String why) =>
    testEngine == 'io' ? null : 'dart:io only ($testEngine engine): $why';
