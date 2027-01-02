import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';

import '../logging/reader_gone_main.dart' show ChildProcess;

/// Hands on what a process of a supervisor writes while the stdout and the
/// stderr of this one are replaced; the file of the argument has what came to
/// those.
Future<void> main(List<String> arguments) async {
  final child = ChildProcess();
  final came = StringBuffer();
  // Looks at the real ones first, as the log of a server has.
  Logger(handlers: [ConsoleHandler()])
    ..info('logged')
    ..warning('logged');
  await IOOverrides.runZoned(
    () async {
      unawaited(
        ProcessSupervisor(
          executable: 'unused',
          arguments: const [],
          // Nothing listens there: the child is never ready.
          options: const ServeOptions(host: '127.0.0.1', port: 1),
          processes: 1,
          logger: Logger(handlers: const []),
          handleSignals: false,
          startProcess: (_, _, {workingDirectory, environment}) async => child,
        ).start(),
      );
      child.out.add('to stdout\n'.codeUnits);
      child.err.add('to stderr\n'.codeUnits);
      await Future<void>.delayed(const Duration(milliseconds: 200));
    },
    stdout: () => _Std(came),
    stderr: () => _Std(came),
  );
  File(arguments.single).writeAsStringSync('$came');
  exit(0);
}

final class _Std implements Stdout {
  _Std(this._came);

  final StringBuffer _came;

  @override
  void add(List<int> data) => _came.write(String.fromCharCodes(data));

  @override
  Future<void> get done => Completer<void>().future;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
