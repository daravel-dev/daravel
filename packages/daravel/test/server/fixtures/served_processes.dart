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
Application createApp() {
  final directory = Platform.environment['SERVED_DIRECTORY']!;
  return Application.configure(basePath: directory)
      .withEnv({
        'APP_ENV': 'local',
        'APP_DEBUG': 'false',
        'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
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
  exitCode = await Application.serveWith(
    createApp,
    host: '127.0.0.1',
    port: int.parse(arguments.first),
    processes: 2,
    childArguments: arguments,
  );
}
