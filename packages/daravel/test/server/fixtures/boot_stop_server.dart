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
/// timer running. `BOOT_LOG` adds a log handler that keeps its lines and
/// prints them, with the name of the application, when it closes; its value
/// says what else it does then ([_KeptLog]). The environment gives
/// `APP_ISOLATES`, `APP_PROCESSES`, `APP_PORT` and `SHUTDOWN_TIMEOUT`.
Application createApp() {
  final environment = Platform.environment;
  return Application.configure(basePath: environment['SERVED_DIRECTORY']!)
      .withEnv({
        'APP_ENV': 'local',
        'APP_NAME': 'Boot stop',
        'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
        'LOG_CHANNEL': 'console',
        'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
      })
      .withProviders([_Logs(), _Traced(), _Slow()])
      .create();
}

String get _name {
  final index = Platform.environment['DARAVEL_PROCESS_INDEX'];
  return index == null ? '${Isolate.current.debugName}' : 'process-$index';
}

final class _Logs extends ServiceProvider {
  @override
  void boot(Container container) {
    if (Platform.environment['BOOT_LOG'] case final then?) {
      container.make<Logger>().addHandler(_KeptLog(then));
    }
  }
}

/// Made in the zone of the boot, which guards the server against errors
/// that nothing caught.
final class _KeptLog implements LogHandler {
  _KeptLog(this.then);

  /// What `close()` does: `fails`, `hangs`, `strays` (an error that nothing
  /// waits for), `strays and hangs`, `fails elsewhere` (it waits for work
  /// that fails in the zone of the boot), `works late` and `fails late`
  /// (half a second after the time to stop is over), or nothing more.
  final String then;

  final List<String> _lines = [];
  final Completer<void> _work = Completer<void>();

  /// Since the stop was asked for, as `SHUTDOWN_TIMEOUT` counts.
  final Stopwatch _stopping = Stopwatch();

  @override
  void handle(LogRecord record) {
    // As one that writes each line at once.
    Config.get<String>('app.name');
    _lines.add(record.message);
    if (record.message.contains('while starting')) {
      _stopping.start();
    }
  }

  Future<void> _late() {
    final timeout = Platform.environment['SHUTDOWN_TIMEOUT']!;
    final seconds = int.parse(timeout.substring(0, timeout.length - 1));
    return Future<void>.delayed(
      Duration(seconds: seconds, milliseconds: 500) - _stopping.elapsed,
    );
  }

  @override
  Future<void> close() async {
    // A facade, as a handler that writes to the database uses.
    final name = Config.get<String>('app.name');
    stdout.writeln('kept for $name: ${_lines.join(' | ')}');
    switch (then) {
      case 'fails':
        throw StateError('the log handler failed');
      case 'hangs':
        await Completer<void>().future;
      case 'strays':
        unawaited(Future<void>.error(StateError('nothing waits for this')));
      case 'works late':
        await _late();
        stdout.writeln('written late');
      case 'fails late':
        await _late();
        throw StateError('the log handler failed late');
      case 'strays and hangs':
        unawaited(Future<void>.error(StateError('nothing waits for this')));
        await Completer<void>().future;
      case 'fails elsewhere':
        _work.completeError(StateError('the work of the handler failed'));
        await _work.future;
    }
  }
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
