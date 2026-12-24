import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/processors.dart';
import 'package:daravel/src/server/memory_watch.dart';

/// `Application.serveWith` for stop_held_test.dart:
///
///     held_server <port> [memory|hook|stuck|supervised|processes|log]...
///
/// `GET /flexible` keeps a value that is stale after 50 ms; its second
/// computation never ends. `GET /remember` and `POST /idempotent` never end.
/// `GET /timer` leaves a periodic timer running. With `hook`, a
/// `withShutdown` hook never ends, with `stuck` one never even returns; with
/// `supervised`, two isolates serve and a hook of the supervisor leaves a
/// timer in the main one; with `memory`, the server is over its memory limit
/// once `GET /timer` was called; with `processes`, two processes serve and a
/// provider leaves a timer in the one that started them; with `log`, a log
/// handler keeps its lines and prints them when it closes ([_KeptLog]).
var _left = false;

final class _High extends MemoryProbe {
  const _High();

  @override
  Duration get every => const Duration(milliseconds: 50);

  @override
  Duration get minUptime => Duration.zero;

  @override
  MemoryUse? read() => (used: _left ? 95 << 20 : 1 << 20, limit: 100 << 20);

  // Not the process's real size, which only Linux tells.
  @override
  int heldBy(int pid) => 90 << 20;
}

final class _LeavesTimer extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    if (!Platform.environment.containsKey('DARAVEL_PROCESS_INDEX')) {
      Timer.periodic(const Duration(seconds: 1), (_) {});
    }
  }
}

/// Prints what it kept when it closes, with a name that a facade gives, as a
/// handler that writes to the database uses.
final class _KeptLog implements LogHandler {
  final List<String> _lines = [];

  @override
  void handle(LogRecord record) {
    // As one that writes each line at once.
    Config.get<String>('app.name');
    _lines.add(record.message);
  }

  @override
  Future<void> close() async {
    final name = Config.get<String>('app.name');
    stdout.writeln('kept for $name: ${_lines.join(' | ')}');
    _lines.clear();
  }
}

final class _Logs extends ServiceProvider {
  @override
  void boot(Container container) =>
      container.make<Logger>().addHandler(_KeptLog());
}

Future<void> main(List<String> arguments) => serveHeld(arguments);

/// [main], after [register] in each isolate: what `package:daravel_native`
/// registers its engine with (#762).
Future<void> serveHeld(
  List<String> arguments, {
  void Function()? register,
}) async {
  final supervised = arguments.contains('supervised');
  final hook = arguments.contains('hook');
  if (arguments.contains('memory')) {
    MemoryProbe.current = const _High();
  }
  Application createApp() {
    register?.call();
    var runs = 0;
    var app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'local',
          'APP_NAME': 'Held',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'CACHE_STORE': 'process',
          'QUEUE_CONNECTION': 'sync',
          'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
          'SERVER_EMBED_QUEUE': 'false',
          'LOG_CHANNEL': 'console',
          'SHUTDOWN_TIMEOUT': '1s',
          'HTTP_REQUEST_TIMEOUT': '1s',
          'SERVER_MEMORY_RESTART_PERCENT': '90',
        })
        .withHealthChecks(const [], defaults: false)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router
                .post('/idempotent', (_) => Completer<Response>().future)
                .idempotent();
            router
              ..get('/flexible', (_) async {
                final value = await Cache.flexible(
                  'held',
                  (50.milliseconds, 1.hours),
                  () async {
                    if (runs++ > 0) {
                      await Completer<void>().future;
                    }
                    return runs;
                  },
                );
                return {'value': value};
              })
              ..get(
                '/remember',
                (_) => Cache.remember(
                  'held-for-ever',
                  1.hours,
                  () => Completer<String>().future,
                ),
              )
              ..get('/timer', (_) {
                Timer.periodic(const Duration(seconds: 1), (_) {});
                _left = true;
                return {'timer': true};
              });
          },
        );
    if (hook) {
      app = app.withShutdown(
        (_) => Stream<void>.periodic(const Duration(seconds: 1)).drain<void>(),
      );
    }
    if (arguments.contains('stuck')) {
      app = app.withShutdown((_) {
        while (true) {}
      });
    }
    if (supervised) {
      app = app.withSupervisorHook((_, _) {
        Timer.periodic(const Duration(seconds: 1), (_) {});
        print('timer left in the main isolate');
        return null;
      });
    }
    if (arguments.contains('processes')) {
      app = app.withProviders([_LeavesTimer()]);
    }
    if (arguments.contains('log')) {
      app = app.withProviders([_Logs()]);
    }
    return app.create();
  }

  exitCode = await Application.serveWith(
    createApp,
    host: '127.0.0.1',
    port: int.parse(arguments.first),
    isolates: supervised ? 2 : 1,
    processes: arguments.contains('processes') ? 2 : 1,
    childArguments: arguments,
  );
  stdout.writeln('served');
}
