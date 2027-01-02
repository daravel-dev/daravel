import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';

import 'reader_gone_main.dart' show ChildProcess;

/// Writes to the files of stdout and stderr (the arguments behind the first),
/// which take a few kilobytes each: until they are full, then empties them, as
/// who makes room on a disk, and writes again. The `logger` writes, or the
/// `supervisor` what one of its processes did.
Future<void> main(List<String> arguments) async {
  final [writer, ...files] = arguments;
  final log = Logger(handlers: [if (writer == 'logger') ConsoleHandler()]);
  final child = ChildProcess();
  if (writer == 'supervisor') {
    unawaited(
      ProcessSupervisor(
        executable: 'unused',
        arguments: const [],
        // Nothing listens there: the child is never ready.
        options: const ServeOptions(host: '127.0.0.1', port: 1),
        processes: 1,
        logger: log,
        handleSignals: false,
        startProcess: (_, _, {workingDirectory, environment}) async => child,
      ).start(),
    );
  }
  Future<void> write(String line) async {
    log
      ..info(line)
      ..warning(line);
    // As a pipe may hand it over: in two parts.
    for (final part in ['[OUT] ', '$line\n']) {
      child.out.add(part.codeUnits);
      child.err.add(part.codeUnits);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  for (var i = 0; i < 6; i++) {
    await write('before $i ${'x' * 3000}');
  }
  final dropped = LogLineQueue.droppedTotal;
  for (final path in files) {
    File(path).openSync(mode: FileMode.append)
      ..truncateSync(0)
      ..closeSync();
  }
  await write('after, $dropped dropped');
  await log.close();
  // Past the logger: what the application prints itself.
  print('printed');
  exit(0);
}
