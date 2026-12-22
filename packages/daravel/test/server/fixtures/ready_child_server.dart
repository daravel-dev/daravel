import 'dart:io';

import 'package:daravel/daravel.dart';

/// One child of `APP_PROCESSES` for ready_token_test.dart, which starts it
/// with the environment a supervisor gives it. `GET /failing` makes its
/// readiness check fail, `GET /memory` marks its memory as high.
Application createApp() {
  var failing = false;
  late final Application app;
  return app =
      Application.configure(basePath: Platform.environment['SERVED_DIRECTORY']!)
          .withEnv(const {
            'APP_ENV': 'local',
            'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
            'APP_ISOLATES': '1',
            'DB_CONNECTION': 'sqlite',
            'DB_DATABASE': ':memory:',
            'LOG_CHANNEL': 'null',
            'SHUTDOWN_TIMEOUT': '20s',
            // Long enough to ask it while it drains.
            'SHUTDOWN_DRAIN_DELAY': '5s',
          })
          .withHealthChecks([
            CallbackHealthCheck(
              'store',
              () => failing
                  ? const HealthResult.failed('down on purpose')
                  : const HealthResult.ok(),
            ),
          ], defaults: false)
          .withRouting(
            apiPrefix: '',
            api: (router) => router
              ..get('/failing', (_) {
                failing = true;
                return {'failing': true};
              })
              ..get('/memory', (_) {
                app.markMemoryHigh(true);
                return {'memory': true};
              }),
          )
          .create();
}

Future<void> main() async {
  exitCode = await Application.serveWith(createApp);
}
