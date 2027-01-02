import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:ffi/ffi.dart';

import 'reader_gone_main.dart' show ChildProcess;

/// Writes to the files of stdout and stderr, which take a few kilobytes each:
/// until they are full, then there is room again, and it writes once more. The
/// `logger` writes, or the `supervisor` what one of its processes did.
Future<void> main(List<String> arguments) async {
  final writer = arguments.first;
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
  _makeRoom();
  await write('after, $dropped dropped');
  await log.close();
  // Past the logger: what the application prints itself.
  print('printed');
  exit(0);
}

/// Lifts the limit on the size of a file that the shell has set. Emptying the
/// files is not enough on macOS, which looks at the place of the last write.
void _makeRoom() {
  const fileSize = 1; // RLIMIT_FSIZE, on Linux and macOS.
  final limit = malloc<Uint64>(2); // The one that counts, and the highest.
  int call(String name) =>
      DynamicLibrary.process().lookupFunction<
        Int Function(Int, Pointer<Uint64>),
        int Function(int, Pointer<Uint64>)
      >(name)(fileSize, limit);
  if (call('getrlimit') != 0) throw StateError('getrlimit');
  limit[0] = limit[1];
  if (call('setrlimit') != 0) throw StateError('setrlimit');
  malloc.free(limit);
}
