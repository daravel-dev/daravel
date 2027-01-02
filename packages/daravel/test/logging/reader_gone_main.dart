import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;

/// Writes to stdout and stderr, as a server does, long after who read them
/// has gone; for `reader_gone_test.dart`. The file of the first argument says
/// that it came to its end.
Future<void> main(List<String> arguments) async {
  final [end, writer] = arguments;
  final child = ChildProcess();
  final Logger logger;
  if (writer == 'supervisor') {
    // It hands on what its processes write, and logs nothing of its own.
    logger = Logger(handlers: const []);
    final supervisor = ProcessSupervisor(
      executable: 'unused',
      arguments: const [],
      // Nothing listens there: the child is never ready.
      options: const ServeOptions(host: '127.0.0.1', port: 1),
      processes: 1,
      logger: logger,
      handleSignals: false,
      startProcess: (_, _, {workingDirectory, environment}) async => child,
    );
    unawaited(supervisor.start());
  } else {
    logger = Logger(
      handlers: [
        switch (writer) {
          'json' => JsonHandler(),
          'console' => ConsoleHandler(),
          // Its folder is this file: it says on stderr that it cannot write.
          _ => DailyFileHandler(p.absolute('pubspec.yaml', 'logs')),
        },
      ],
    );
  }
  void write(String line) {
    logger
      ..info(line)
      ..warning(line);
    child.out.add('$line\n'.codeUnits);
    child.err.add('$line\n'.codeUnits);
  }

  if (writer == 'file') {
    print('ready');
  } else {
    write('ready');
  }
  await stdin.drain<void>();
  for (var i = 0; i < 200; i++) {
    write('line $i');
    await Future<void>.delayed(Duration(milliseconds: i.isEven ? 0 : 2));
  }
  await logger.close();
  File(end).writeAsStringSync('served on');
  exit(0);
}

/// A process of a supervisor that writes what a test says.
final class ChildProcess implements Process {
  // ignore: close_sinks (the process ends with them open)
  final StreamController<List<int>> out = StreamController();
  // ignore: close_sinks (the same)
  final StreamController<List<int>> err = StreamController();

  @override
  final int pid = 1;

  @override
  Future<int> get exitCode => Completer<int>().future;

  @override
  Stream<List<int>> get stdout => out.stream;

  @override
  Stream<List<int>> get stderr => err.stream;

  @override
  IOSink get stdin => throw UnsupportedError('no stdin in a fake child');

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;
}
