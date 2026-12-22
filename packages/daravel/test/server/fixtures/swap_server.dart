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
/// to it rolls back. `GET /slow` answers the version after 700 ms.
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
        // Two isolates in each process: their drains take the options too.
        'APP_ISOLATES': '2',
        'SHUTDOWN_TIMEOUT': '10s',
        // Past the proxy's checks (every 200 ms): a process that drains is
        // out of its rotation before its port closes.
        'SHUTDOWN_DRAIN_DELAY': '600ms',
      })
      // Only the release decides readiness here. A concurrent `dart run`
      // can leave the workspace's native_assets.yaml pointing at its
      // deleted SQLite library, failing the default database check on
      // every probe in both children.
      .withHealthChecks([
        CallbackHealthCheck(
          'deploy',
          () => version == 'unready'
              ? const HealthResult.failed('not ready on purpose')
              : const HealthResult.ok(),
        ),
      ], defaults: false)
      .withRouting(
        apiPrefix: '',
        api: (router) => router
          ..get('/version', (_) => {'version': version, 'pid': pid})
          // A request in flight while its process drains.
          ..get('/slow', (_) async {
            await Future<void>.delayed(const Duration(milliseconds: 700));
            return {'version': version, 'pid': pid};
          }),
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
