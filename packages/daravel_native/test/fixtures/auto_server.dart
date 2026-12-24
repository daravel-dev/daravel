import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/daravel_native.dart';

import '../support/backend.dart';

/// `Application.serveWith` on the native engine with `APP_ISOLATES`,
/// `CACHE_STORE` and `HTTP_NATIVE_BACKEND` from the environment, for native_workers_test.dart:
///
///     auto_server <port>
///
/// `GET /worker` answers the isolate, the engine and the number of isolates
/// that `APP_ISOLATES` came to.
Application createApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withNativeEngine()
        .withEnv({
          'HTTP_NATIVE_BACKEND':
              Platform.environment['HTTP_NATIVE_BACKEND'] ?? testBackend,
          'APP_ENV': 'local',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          // Never opened; SQLite, the default, would hold it to one.
          'DB_CONNECTION': 'pgsql',
          'QUEUE_CONNECTION': 'sync',
          'PENNANT_STORE': 'database',
          'SERVER_EMBED_QUEUE': 'false',
          'LOG_CHANNEL': 'console',
          'SHUTDOWN_TIMEOUT': '5s',
        })
        .withHealthChecks(const [], defaults: false)
        .withRouting(
          apiPrefix: '',
          api: (router) => router.get('/worker', (_) {
            final app = App.make<Application>();
            return '${Isolate.current.debugName} ${app.engine?.engineName} '
                '${app.env.integer('APP_ISOLATES')}';
          }),
        )
        .create();

Future<void> main(List<String> arguments) async {
  exitCode = await Application.serveWith(
    createApp,
    host: '127.0.0.1',
    port: int.parse(arguments.single),
    childArguments: arguments,
  );
}
