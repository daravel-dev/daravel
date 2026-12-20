import 'dart:io';

import 'package:daravel/daravel.dart';

/// `Application.serveWith` with two processes for serve_swap_test.dart:
///
///     swap_server <port>
///
/// Each process reads the version it serves from the `version` file of
/// the environment's `SERVED_DIRECTORY` when it starts, so a swap starts
/// "new code": `GET /version` answers it. The version `unready` never
/// answers `/up/ready` with 200 (a readiness check that fails), so a swap
/// to it rolls back.
Application createApp() {
  final directory = Platform.environment['SERVED_DIRECTORY']!;
  final version = File('$directory${Platform.pathSeparator}version')
      .readAsStringSync()
      .trim();
  return Application.configure(basePath: directory)
      .withEnv({
        'APP_ENV': 'local',
        'APP_DEBUG': 'false',
        'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': '$directory${Platform.pathSeparator}db.sqlite',
        'LOG_CHANNEL': 'console',
        'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
        'SHUTDOWN_TIMEOUT': '10s',
      })
      .withHealthChecks([
        if (version == 'unready')
          CallbackHealthCheck(
            'deploy',
            () async => const HealthResult.failed('not ready on purpose'),
          ),
      ])
      .withRouting(
        apiPrefix: '',
        api: (router) =>
            router.get('/version', (_) => {'version': version, 'pid': pid}),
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
