import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';

/// `Application.serveWith` whose boot takes a while, for
/// serve_boot_stop_test.dart:
///
///     boot_stop_server
///
/// Its first provider prints `up` and the isolate's name when it boots and
/// `down` when it is shut down; the second one prints `booting` and takes
/// `BOOT_TAKES` milliseconds (never ends with `forever`), in the isolates
/// that `BOOT_SLOW` names (`main`, or `worker`
/// for the HTTP isolates and the processes of `APP_PROCESSES`). The process
/// prints `served` once serveWith returned, or `Application.serve` with
/// `BOOT_SERVE=alone`. With `BOOT_LEAVES_TIMER` the first provider leaves a
/// timer running. The environment gives
/// `APP_ISOLATES`, `APP_PROCESSES`, `APP_PORT` and `SHUTDOWN_TIMEOUT`.
Application createApp() {
  final environment = Platform.environment;
  return Application.configure(basePath: environment['SERVED_DIRECTORY']!)
      .withEnv({
        'APP_ENV': 'local',
        'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
        'LOG_CHANNEL': 'console',
        'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
      })
      .withProviders([_Traced(), _Slow()])
      .create();
}

String get _name {
  final index = Platform.environment['DARAVEL_PROCESS_INDEX'];
  return index == null ? '${Isolate.current.debugName}' : 'process-$index';
}

final class _Traced extends ServiceProvider {
  @override
  void boot(Container container) {
    if (Platform.environment.containsKey('BOOT_LEAVES_TIMER')) {
      Timer.periodic(const Duration(seconds: 1), (_) {});
    }
    stdout.writeln('up $_name');
  }

  @override
  Future<void> shutdown(Container container) async {
    // The work a stop must not lose takes a moment.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    stdout.writeln('down $_name');
  }
}

final class _Slow extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    final slow = Platform.environment['BOOT_SLOW'] ?? 'main';
    if ((_name == 'main') != (slow == 'main')) {
      return;
    }
    stdout.writeln('booting $_name');
    final takes = Platform.environment['BOOT_TAKES']!;
    if (takes == 'forever') {
      // A port, as a connection that never answers: the isolate lives on.
      await ReceivePort().first;
    }
    await Future<void>.delayed(Duration(milliseconds: int.parse(takes)));
  }
}

Future<void> main() => serveBooting(createApp);

/// Serves what [factory] creates: [createApp], or that of
/// `package:daravel_native`, which registers its engine first (#762).
Future<void> serveBooting(Application Function() factory) async {
  if (Platform.environment['BOOT_SERVE'] == 'alone') {
    await factory().serve();
  } else {
    exitCode = await Application.serveWith(factory);
  }
  stdout.writeln('served');
}
