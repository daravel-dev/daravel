import 'dart:io';

import 'package:daravel/daravel.dart';

/// Runs a `ProcessSupervisor` of two processes as `serveWith` does for a
/// server started as `<link>/bin/server` in a release's directory, where the
/// program is a script that ends in `child_server.dart`. `SIGHUP` swaps.
/// Arguments: the port and the path of the launcher through the link.
Future<void> main(List<String> args) async {
  final [port, launcher] = args;
  final supervisor = ProcessSupervisor(
    executable: File(launcher).resolveSymbolicLinksSync(),
    arguments: const [],
    options: ServeOptions(
      host: '127.0.0.1',
      port: int.parse(port),
      readyTimeout: const Duration(seconds: 120),
      shutdownTimeout: const Duration(seconds: 5),
    ),
    processes: 2,
    logger: Logger(handlers: [ConsoleHandler()]),
    nextExecutable: () => launcher,
    onSwap: (outcome) => stdout.writeln('swap: $outcome'),
  );
  exitCode = await supervisor.run();
}
