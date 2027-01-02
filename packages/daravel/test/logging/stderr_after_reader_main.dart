import 'dart:io';

import 'package:daravel/daravel.dart';

/// Logs to a stderr whose reader dies, then opens a file, the first argument,
/// and writes to stderr. The file of the second says that it came to its end.
Future<void> main(List<String> arguments) async {
  final [opened, end] = arguments;
  final log = Logger(handlers: [ConsoleHandler()]);
  final waited = Stopwatch()..start();
  while (LogLineQueue.droppedTotal == 0) {
    if (waited.elapsed > const Duration(seconds: 20)) {
      exit(1);
    }
    log.warning('read by somebody, or by nobody');
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  final file = File(opened).openSync(mode: FileMode.write);
  stderr.done.ignore();
  for (var i = 0; i < 5; i++) {
    stderr.writeln('for stderr');
    log.warning('for stderr');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  file
    ..writeStringSync('its own')
    ..closeSync();
  File(end).writeAsStringSync('end');
  exit(0);
}
