import 'dart:io';

import 'package:daravel/daravel.dart';

/// `Application.serveWith` with two processes, called as a project's
/// `bin/server.dart` calls it, for serve_processes_test.dart:
///
///     served_processes <port>
///
/// It passes the port of the command line to `serveWith`, and its children
/// run this same script with the same argument, as `dartisan serve
/// --port=N --processes=2` runs `serve --port=N` again. `GET /which`
/// answers the index of the child that serves it. Its
/// directory is the environment's `SERVED_DIRECTORY`.
///
/// With `SERVED_PORT` in the environment it takes no arguments, and refuses
/// any it is given; the arguments of its children are its own choice.
Application createApp() {
  final directory = Platform.environment['SERVED_DIRECTORY']!;
  return Application.configure(basePath: directory)
      .withEnv({
        'APP_ENV': 'local',
        'APP_DEBUG': 'false',
        'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': '$directory${Platform.pathSeparator}db.sqlite',
        'LOG_CHANNEL': 'console',
        'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
        // The supervisor kills a child that has not exited 2 s after this.
        'SHUTDOWN_TIMEOUT': '10s',
      })
      .withRouting(
        apiPrefix: '',
        api: (router) => router.get(
          '/which',
          (_) => {'index': Platform.environment['DARAVEL_PROCESS_INDEX']},
        ),
      )
      .create();
}

Future<void> main(List<String> arguments) async {
  final port = Platform.environment['SERVED_PORT'];
  exitCode = await Application.serveWith(
    createApp,
    host: '127.0.0.1',
    port: int.parse(port ?? arguments.first),
    processes: 2,
    childArguments: port == null ? arguments : const ['--child', 'of=2'],
    arguments: port == null ? const [] : arguments,
  );
}
