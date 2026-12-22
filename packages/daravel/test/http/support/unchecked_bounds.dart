import 'dart:io';

import 'package:daravel/daravel.dart';

/// Run without assertions, as a compiled server: what takes a
/// [HandlerConcurrency] whose bounds cannot hold has to refuse it itself.
/// Prints one line for every one that does, and fails for one that does
/// not.
Future<void> main() async {
  Application app() =>
      Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withLogLevel(LogLevel.critical)
          .create();
  final min = int.parse('1');
  assert(() {
    stderr.writeln('run this without assertions');
    exit(3);
  }());
  final served = app();
  await served.boot();
  for (final bad in [
    HandlerConcurrency.auto(min: min - 1, max: -1),
    HandlerConcurrency.auto(min: min - 1, max: 5),
    HandlerConcurrency.auto(min: min + 7, max: 4),
    HandlerConcurrency.fixed(min - 1),
    HandlerConcurrency.fixed(min - 4),
  ]) {
    final takers = <String, Future<void> Function()>{
      'fromEnv': () async =>
          ServeOptions.fromEnv(Env.fromMap(const {}), concurrency: bad),
      'serveWith': () => Application.serveWith(
        () => throw StateError('built'),
        concurrency: bad,
      ),
      'engine': () async => ServerEngine(
        served,
        ServeOptions(concurrency: bad),
        kernel: served.kernel,
        logger: Logger(),
      ),
    };
    for (final MapEntry(key: name, value: take) in takers.entries) {
      try {
        await take();
        stderr.writeln('$name took $bad');
        exit(2);
      } on ArgumentError catch (error) {
        print('$name refused ${error.invalidValue}');
      }
    }
  }
  await served.shutdown();
  exit(0);
}
