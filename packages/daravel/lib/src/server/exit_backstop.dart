import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:meta/meta.dart';

/// Ends the process of a server that was told to end and has stopped, when
/// something still keeps it running: a timer the application left, a
/// shutdown hook that never returns. Nothing listens any more, and a server
/// that restarts itself for its memory has no process manager counting down
/// to a kill.
@internal
abstract final class ExitBackstop {
  /// False in a test that serves in its own process, which goes on after
  /// the server has stopped.
  @visibleForTesting
  static bool enabled = true;

  /// Ends the process after [limit] with the code [held] returns, which has
  /// a second to log why. The process ends as before when nothing holds it.
  ///
  /// The time is counted in an isolate of its own: a timer here would keep
  /// this one running until [limit] at every stop. Isolates other than the
  /// main one do not keep a process alive, and the port here is told not to.
  static Future<void> arm(Duration limit, Future<int> Function() held) async {
    if (!enabled) {
      return;
    }
    final port = RawReceivePort()..keepIsolateAlive = false;
    port.handler = (Object? _) async {
      var code = exitCode;
      try {
        code = await held().timeout(const Duration(seconds: 1));
      } finally {
        exit(code);
      }
    };
    await Isolate.spawn(_count, (
      port.sendPort,
      limit,
    ), debugName: 'daravel-exit');
  }

  static void _count((SendPort, Duration) from) {
    final (port, limit) = from;
    Timer(limit, () {
      port.send(null);
      // The main isolate is stuck in code that does not return.
      Timer(const Duration(seconds: 2), () => exit(exitCode));
    });
  }
}
