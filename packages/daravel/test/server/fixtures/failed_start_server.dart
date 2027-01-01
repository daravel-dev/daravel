import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';

/// A `bin/server.dart` as `dartisan new` writes it, for
/// failed_start_test.dart: the settings come from the environment, and
/// the arguments go to `Application.serveWith`. With `ASKS_DATABASE` a
/// provider starts a timer and reads a table while the application boots.
///
/// With `THEN=serveWith` or `THEN=serve` it is a program that takes the next
/// port after a start that failed, by that call, and with `THEN=work` one that
/// has something else to do.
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
  final next = int.parse(Platform.environment['APP_PORT']!) + 1;
  switch (Platform.environment['THEN']) {
    case 'serveWith':
      exitCode = await Application.serveWith(createApp, arguments: arguments);
      exitCode = await Application.serveWith(
        createApp,
        port: next,
        arguments: arguments,
      );
    case 'serve':
      exitCode = await Application.serveWith(createApp, arguments: arguments);
      await createApp().serve(
        options: ServeOptions(host: '127.0.0.1', port: next),
      );
    case 'work':
      final code = await Application.serveWith(createApp, arguments: arguments);
      await Future<void>.delayed(const Duration(seconds: 4));
      stdout.writeln('went on after $code');
    default:
      exitCode = await Application.serveWith(createApp, arguments: arguments);
  }
}
