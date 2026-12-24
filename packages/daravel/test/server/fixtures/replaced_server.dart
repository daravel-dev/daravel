import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/processors.dart';
import 'package:daravel/src/server/memory_watch.dart';

/// `Application.serveWith` with three processes, for
/// serve_replacement_test.dart:
///
///     replaced_server <port>
///
/// The files of `SERVED_DIRECTORY` steer it: `percent` holds the memory in
/// use, `heavy` the pid of the process that holds the most of it, and while
/// `hang` exists a process that boots never gets further. With `wait` in it
/// a provider waits for what never comes, with `spin` it also keeps the
/// isolate busy, so that no signal is heard. Each process prints `boot`,
/// its index and its pid; `GET /which` answers the pid.
final String _directory = Platform.environment['SERVED_DIRECTORY']!;

String? _read(String name) {
  final file = File('$_directory/$name');
  return file.existsSync() ? file.readAsStringSync().trim() : null;
}

final class _Steered extends MemoryProbe {
  const _Steered();

  @override
  Duration get every => const Duration(milliseconds: 50);

  @override
  Duration get minUptime => Duration.zero;

  @override
  MemoryUse? read() =>
      (used: int.tryParse(_read('percent') ?? '') ?? 10, limit: 100);

  @override
  int heldBy(int process) => '$process' == _read('heavy') ? 90 : 5;

  @override
  void collect() {}
}

final class _Hanging extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    final index = Platform.environment['DARAVEL_PROCESS_INDEX'];
    if (index == null) {
      return;
    }
    stdout.writeln('boot $index $pid');
    await stdout.flush();
    switch (_read('hang')) {
      case 'wait':
        await ReceivePort().first;
      case 'spin':
        // Not for ever: nothing but a kill ends it, should the test be gone.
        final watch = Stopwatch()..start();
        while (watch.elapsed < const Duration(minutes: 2)) {}
        exit(1);
    }
  }

  @override
  void shutdown(Container container) => stdout.writeln('down $pid');
}

Application createApp() => Application.configure(basePath: _directory)
    .withEnv({
      'APP_ENV': 'local',
      'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
      'DB_CONNECTION': 'sqlite',
      'DB_DATABASE': '$_directory/db.sqlite',
      'LOG_CHANNEL': 'console',
      'HTTP_ACCESS_LOG': 'false',
      'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
      'SERVER_MEMORY_RESTART_PERCENT': '90',
    })
    // SQLite is not there in a program compiled to a kernel file.
    .withHealthChecks(const [], defaults: false)
    .withProviders([_Hanging()])
    .withRouting(
      apiPrefix: '',
      api: (router) => router.get('/which', (_) => {'pid': pid}),
    )
    .create();

Future<void> main(List<String> arguments) async {
  MemoryProbe.current = const _Steered();
  exitCode = await Application.serveWith(
    createApp,
    host: '127.0.0.1',
    port: int.parse(arguments.first),
    processes: 3,
    childArguments: [
      // Compiled for the test, which `childArguments` alone would not run.
      if (Platform.script.path.endsWith('.dill')) Platform.script.toFilePath(),
      ...arguments,
    ],
  );
}
