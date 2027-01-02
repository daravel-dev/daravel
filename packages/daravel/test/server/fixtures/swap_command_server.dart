import 'dart:io';

import 'package:daravel/daravel.dart';

/// A `bin/server.dart` as `dartisan new` writes it, for
/// serve_swap_command_test.dart: the settings come from the environment, and
/// the arguments go to `Application.serveWith`.
///
/// Each process reads the version it serves from the `version` file of
/// `SERVED_DIRECTORY` when it starts. The version `unready` never gets ready.
/// `GET /version` answers it, and `GET /slow` does too, which writes the file
/// `asked` and waits for the file `answer`.
/// `SERVED_PROCESSES` is the number that the code itself passes, as
/// `reverb:start` does. With `SERVER_EMBED_SCHEDULER=true` it adds its version
/// and the second to the `ticks` file every second.
/// `SERVED_WITHOUT_ARGUMENTS` leaves `arguments` out, as a `bin/server.dart`
/// from before 1.35 does.
/// A process of the server does not listen while there is a `held` file.
Application createApp() {
  final directory = Platform.environment['SERVED_DIRECTORY']!;
  final version = File('$directory${Platform.pathSeparator}version')
      .readAsStringSync()
      .trim();
  return Application.configure(basePath: directory)
      .withEnv({
        'APP_ENV': 'local',
        'APP_DEBUG': 'false',
        'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': '$directory${Platform.pathSeparator}db.sqlite',
        'LOG_CHANNEL': 'console',
        'SERVER_READY_TIMEOUT': '15s',
        'SHUTDOWN_TIMEOUT': '60s',
      })
      .withHealthChecks([
        CallbackHealthCheck(
          'deploy',
          () => version == 'unready'
              ? const HealthResult.failed('not ready on purpose')
              : const HealthResult.ok(),
        ),
      ], defaults: false)
      .withSchedule(
        (schedule) => schedule
            .call(
              () =>
                  File('$directory${Platform.pathSeparator}ticks')
                      .writeAsStringSync(
                        '$version '
                        '${DateTime.now().millisecondsSinceEpoch ~/ 1000}\n',
                        mode: FileMode.append,
                      ),
            )
            .everySecond()
            .named('tick'),
      )
      .withRouting(
        apiPrefix: '',
        api: (router) => router
          ..get('/version', (_) => {'version': version, 'pid': pid})
          ..get('/slow', (_) async {
            File('$directory${Platform.pathSeparator}asked').createSync();
            final answer = File('$directory${Platform.pathSeparator}answer');
            while (!answer.existsSync()) {
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
            return {'version': version};
          }),
      )
      .create();
}

Future<void> main(List<String> arguments) async {
  if (Platform.environment.containsKey('DARAVEL_PROCESS_INDEX')) {
    final held = File(
      '${Platform.environment['SERVED_DIRECTORY']}${Platform.pathSeparator}held',
    );
    while (held.existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }
  exitCode = await Application.serveWith(
    createApp,
    processes: int.tryParse(Platform.environment['SERVED_PROCESSES'] ?? ''),
    arguments: Platform.environment.containsKey('SERVED_WITHOUT_ARGUMENTS')
        ? const []
        : arguments,
  );
}
