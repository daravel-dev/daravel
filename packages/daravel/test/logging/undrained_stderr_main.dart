import 'dart:io';

import 'package:daravel/daravel.dart';

/// Fills its stderr, a pipe that nobody drains, and then its stdout, a file
/// that takes a few kilobytes. The file of the argument says that it came to
/// its end.
Future<void> main(List<String> arguments) async {
  final log = Logger(handlers: [ConsoleHandler()]);
  final filler = 'x' * 3000;
  for (var i = 0; i < 100; i++) {
    log.warning(filler);
  }
  await Future<void>.delayed(const Duration(milliseconds: 300));
  for (var i = 0; i < 6; i++) {
    log.info(filler);
  }
  // What a sink of `dart:io` is given is written in a later turn.
  await Future<void>.delayed(const Duration(milliseconds: 50));
  File(arguments.single).writeAsStringSync('${LogLineQueue.droppedTotal}');
  exit(0);
}
