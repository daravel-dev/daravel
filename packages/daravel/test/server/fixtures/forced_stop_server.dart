import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';

/// A `bin/server.dart` for forced_stop_test.dart: its settings come from the
/// environment, `SHUTDOWN_TIMEOUT` is one second. `GET /never` never answers,
/// `GET /stop` stops the server as `reverb:restart` does. The embedded worker
/// `busy` does not end when it is asked to, and the scheduled task never ends.
Application createApp() =>
    Application.configure(basePath: Platform.environment['SERVED_DIRECTORY']!)
        .withEnv({
          'APP_ENV': 'local',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': 'forced.sqlite',
          'LOG_CHANNEL': 'console',
          'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
          'SHUTDOWN_TIMEOUT': '1s',
          // Its timer keeps the process of a restart, which has no limit.
          'HTTP_REQUEST_TIMEOUT': '5s',
        })
        .withHealthChecks(const [], defaults: false)
        .withEmbeddedWorker('busy', (app, control) async {
          stdout.writeln('busy started');
          await Completer<void>().future;
          return 0;
        })
        .withSchedule(
          (schedule) => schedule.call(() {
            stdout.writeln('task started');
            return Completer<void>().future;
          }).everyMinute(),
        )
        .withRouting(
          apiPrefix: '',
          api: (router) => router
            ..get('/never', (_) {
              stdout.writeln('request started');
              return Completer<String>().future;
            })
            ..get('/timer', (_) {
              Timer.periodic(const Duration(hours: 1), (_) {});
              return 'a timer is left';
            })
            ..get('/slow', (_) async {
              stdout.writeln('request started');
              await Future<void>.delayed(const Duration(milliseconds: 600));
              return 'whole';
            })
            ..get('/stop', (_) {
              unawaited(App.make<Application>().restart());
              return 'stopping';
            }),
        )
        .create();

Future<void> main(List<String> arguments) async {
  exitCode = await Application.serveWith(createApp, arguments: arguments);
}
