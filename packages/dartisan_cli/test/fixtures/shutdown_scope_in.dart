import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

/// A project's CLI with one long-running command, for
/// shutdown_scope_process_test.dart:
///
///     shutdown_scope_in work [--hang] [--ignore-stop]
///
/// `work` runs a periodic task and waits for a stop signal; a request is in
/// flight when it comes. With `--hang` it also tracks work that never ends,
/// holding a timer; with `--ignore-stop` the command never returns. The application prints `closed` when it shuts down.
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
    commands: [_Work.new],
  ).execute(args);
}

final class _Work extends DaravelCommand {
  _Work(super.createApp) {
    argParser
      ..addFlag('hang')
      ..addFlag('ignore-stop');
  }

  @override
  String get name => 'work';

  @override
  String get description => 'Work until stopped.';

  @override
  Future<int> run() => withApp((app) async {
    final scope = app.shutdownScope;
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
