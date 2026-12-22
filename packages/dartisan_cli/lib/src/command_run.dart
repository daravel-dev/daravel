import 'dart:async';
import 'dart:io';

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

  /// Runs [body], and ends the process with its exit code when it left work
  /// behind and is what the process was started for: not inside another
  /// command, nor where an application or a test runs already.
  static Future<int> execute(Future<int> Function() body) async {
    if (Zone.current[_key] != null ||
        Container.currentOrNull != null ||
        // package:test's own mark: an exit 0 here would end the whole run of
        // the tests as if they had passed.
        Zone.current[#test.invoker] != null) {
      return body();
    }
    final run = CommandRun._();
    final code = await runZoned(body, zoneValues: {_key: run});
    if (run._leftBehind) {
      for (final out in [stdout, stderr]) {
        try {
          await out.flush();
        } on Object {
          // A closed pipe: the process ends all the same.
        }
      }
      exit(code);
    }
    return code;
  }
}
