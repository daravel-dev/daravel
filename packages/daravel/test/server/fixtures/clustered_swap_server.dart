import 'dart:io';

import 'package:daravel/daravel.dart';

/// `Application.serveWith` with two processes for swap_clustered_test.dart:
///
///     clustered_swap_server <port>
///
/// Its settings are the `.env` of the environment's `SERVED_DIRECTORY`,
/// which each process reads when it starts: a swap after that file changed
/// starts the configuration of another release. It binds `SERVED_HOST`, or
/// 127.0.0.1.
Application createApp() =>
    Application.configure(basePath: Platform.environment['SERVED_DIRECTORY']!)
        // Its tables are not there: only the configuration counts here.
        .withHealthChecks(const [], defaults: false)
        .withRouting(apiPrefix: '', api: (router) {})
        .create();

Future<void> main(List<String> arguments) async {
  exitCode = await Application.serveWith(
    createApp,
    host: Platform.environment['SERVED_HOST'] ?? '127.0.0.1',
    port: int.parse(arguments.first),
    processes: 2,
    childArguments: arguments,
  );
}
