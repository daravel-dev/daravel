import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';

/// A `bin/server.dart` as `dartisan new` writes it, for
/// failed_start_test.dart: the settings come from the environment, and
/// the arguments go to `Application.serveWith`. With `ASKS_DATABASE` a
/// provider starts a timer and reads a table while the application boots.
final class _AsksDatabase extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    if (Platform.environment.containsKey('ASKS_DATABASE')) {
      // It alone would keep the process running.
      Timer.periodic(const Duration(seconds: 1), (_) {});
      await DB.table('settings').get();
    }
  }
}

Application createApp() =>
    Application.configure(basePath: Platform.environment['SERVED_DIRECTORY'])
        .withEnv({
          'APP_ENV': 'local',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_CONNECTION': 'pgsql',
          'DB_HOST': '127.0.0.1',
          'DB_PORT': '1',
          'DB_DATABASE': 'nowhere',
          'LOG_CHANNEL': 'console',
        })
        .withProviders([_AsksDatabase()])
        // Ready without the database.
        .withHealthChecks(const [], defaults: false)
        .withRouting(api: (router) => router.get('/', (_) => 'served'))
        .create();

Future<void> main(List<String> arguments) async {
  exitCode = await Application.serveWith(createApp, arguments: arguments);
}
