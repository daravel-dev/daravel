import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

/// A project's CLI with one long-running command, for
/// shutdown_scope_process_test.dart:
///
///     shutdown_scope_in work [--hang] [--ignore-stop] [--return-early]
///     shutdown_scope_in plain
///     shutdown_scope_in trap-then-wait
///
/// `work` runs a periodic task and waits for a stop signal; a request is in
/// flight when it comes. With `--hang` it also tracks work that never ends,
/// holding a timer; with `--ignore-stop` the command never returns; with
/// `--return-early` it returns at once, leaving work that ends 3 s later
/// (it prints `draining`, then `work done`).
///
/// `plain` waits 30 s in a `withApp` that does not trap the signals;
/// `trap-then-wait` runs a `withApp` that traps them and returns at once,
/// then waits 30 s outside it. Both print `ready` before they wait. The application prints `closed` when it shuts down.
/// The process ends as a project's `bin/dartisan.dart` leaves it: with
/// `exitCode` set and no call to `exit`.
Future<void> main(List<String> args) async {
  exitCode = await DartisanRunner(
    () => Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'SHUTDOWN_TIMEOUT': Platform.environment['SHUTDOWN_TIMEOUT'] ?? '10s',
        })
        .withLogLevel(LogLevel.critical)
        .withShutdown((_) async => stdout.writeln('closed'))
        .create(),
    commands: [_Work.new, _Plain.new, _TrapThenWait.new],
  ).execute(args);
}

final class _Work extends DaravelCommand {
  _Work(super.createApp) {
    argParser
      ..addFlag('hang')
      ..addFlag('ignore-stop')
      ..addFlag('return-early');
  }

  @override
  String get name => 'work';

  @override
  String get description => 'Work until stopped.';

  @override
  Future<int> run() => withApp((app) async {
    final scope = app.shutdownScope;
    if (argResults!['return-early'] as bool) {
      scope.track(
        Future<void>.delayed(
          const Duration(seconds: 3),
          () => stdout.writeln('work done'),
        ),
      );
      stdout.writeln('draining');
      return 0;
    }
    var ticks = 0;
    scope.periodic(const Duration(milliseconds: 20), () async {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (++ticks == 3) {
        stdout.writeln('ready');
      }
    });
    // A request in flight when the signal comes, ending a little later.
    scope.track(
      scope.stopped.then(
        (_) => Future<void>.delayed(
          const Duration(milliseconds: 300),
          () => stdout.writeln('request done'),
        ),
      ),
    );
    if (argResults!['hang'] as bool) {
      final hold = Timer(const Duration(hours: 1), () {});
      scope.track(Completer<void>().future.whenComplete(hold.cancel));
    }
    await scope.stopped;
    stdout.writeln('stopping');
    if (argResults!['ignore-stop'] as bool) {
      await Completer<void>().future;
    }
    return 0;
  }, trapStopSignals: true);
}

final class _Plain extends DaravelCommand {
  _Plain(super.createApp);

  @override
  String get name => 'plain';

  @override
  String get description => 'Wait without trapping the signals.';

  @override
  Future<int> run() => withApp((app) async {
    stdout.writeln('ready');
    await Future<void>.delayed(const Duration(seconds: 30));
    return 0;
  });
}

final class _TrapThenWait extends DaravelCommand {
  _TrapThenWait(super.createApp);

  @override
  String get name => 'trap-then-wait';

  @override
  String get description => 'Trap the signals in withApp, then wait.';

  @override
  Future<int> run() async {
    await withApp((app) => 0, trapStopSignals: true);
    stdout.writeln('ready');
    await Future<void>.delayed(const Duration(seconds: 30));
    return 0;
  }
}
