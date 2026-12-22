import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';

/// The command a process was started for (`DartisanRunner.execute` in
/// `bin/dartisan.dart`), with every command that one runs inside it.
///
/// Work nobody waits for any more, such as the handler of a job given up
/// past its timeout, cannot be stopped in Dart: a timer it holds, or a
/// connection it opens after the application has closed its own, keeps the
/// process alive. A command that leaves some says so ([leaveBehind]), and
/// the process ends with the command it was started for, not before.
final class CommandRun {
  CommandRun._();

  static final Object _key = Object();

  bool _leftBehind = false;

  /// Whether the command running in this zone left work behind; nothing
  /// where no process's command runs (a command run by a test or by a
  /// server's own code).
  static void leaveBehind() =>
      (Zone.current[_key] as CommandRun?)?._leftBehind = true;

  static final Object _scheduledKey = Object();

  /// Runs [body], a command of [scheduler] under `schedule:work` or
  /// `schedule:run`.
  static Future<int> scheduled(
    Scheduler scheduler,
    Future<int> Function() body,
  ) => runZoned(body, zoneValues: {_scheduledKey: scheduler});

  static Future<void>? _ending;

  /// Ends the process of the scheduler that runs this command with 1, once
  /// the overlap locks of its tasks are released, for which it has
  /// [Scheduler.releaseTimeout].
  static Future<Never> endScheduler() async {
    final scheduler = Zone.current[_scheduledKey] as Scheduler;
    scheduler.stop(drain: Duration.zero);
    await (_ending ??= scheduler.finish().then((_) {}, onError: (Object _) {}));
    return end(1);
  }

  /// Never completes while [endScheduler] ends the process: the scheduler's
  /// command must not close the application under it, nor end first with a
  /// code of its own.
  static Future<void> unlessEnding() async {
    if (_ending != null) {
      await Completer<void>().future;
    }
  }

  /// Whether [endScheduler] may end this process for a worker its scheduler
  /// runs: the process was started for that scheduler.
  static bool get isScheduler =>
      Zone.current[_key] != null && Zone.current[_scheduledKey] != null;

  /// Whether this command runs in a process that was started for a command,
  /// which ends with it: not in an isolate a program started, such as the
  /// embedded scheduler, nor beside an application or a test.
  static bool get endsProcess => Zone.current[_key] != null;

  /// Writes the output out and ends the process.
  static Future<Never> end(int code) async {
    for (final out in [stdout, stderr]) {
      try {
        await out.flush();
      } on Object {
        // A closed pipe: the process ends all the same.
      }
    }
    exit(code);
  }

  /// The name the VM gives the isolate that runs a program's `main`, compiled
  /// or not; one of `Isolate.run` or `Isolate.spawn` has its function's name.
  /// It does not tell a program started by `Isolate.spawnUri`, nor an isolate
  /// a program named `main` itself.
  static bool get _isMain => Isolate.current.debugName == 'main';

  /// [exit], but nothing in an isolate a program started: the command
  /// returns [code] to it.
  static void endProcess(int code) {
    if (_isMain) {
      exit(code);
    }
  }

  /// Runs [body], and ends the process with its exit code when it left work
  /// behind and is what the process was started for: not inside another
  /// command, nor where an application or a test runs already, nor in an
  /// isolate a program started, which exit would end.
  static Future<int> execute(Future<int> Function() body) async {
    if (Zone.current[_key] != null ||
        !_isMain ||
        Container.currentOrNull != null ||
        // package:test's own mark: an exit 0 here would end the whole run of
        // the tests as if they had passed.
        Zone.current[#test.invoker] != null) {
      return body();
    }
    final run = CommandRun._();
    final code = await runZoned(body, zoneValues: {_key: run});
    if (run._leftBehind) {
      await end(code);
    }
    return code;
  }
}
