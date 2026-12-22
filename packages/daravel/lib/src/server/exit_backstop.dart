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

  /// Ends the process after [limit] with [code], once [report] has said
  /// why, for which it has a second. The process ends as before when nothing
  /// holds it.
  ///
  /// The time is counted in an isolate of its own: a timer here would keep
  /// this one running until [limit] at every stop. Isolates other than the
  /// main one do not keep a process alive, and the port here is told not to.
  static Future<void> arm(
    Duration limit,
    int code,
    Future<void> Function() report,
  ) async {
    if (!enabled) {
      return;
    }
    final port = RawReceivePort()..keepIsolateAlive = false;
    port.handler = (Object? _) async {
      try {
        await report().timeout(const Duration(seconds: 1));
      } finally {
        exit(code);
      }
    };
    await Isolate.spawn(_count, (
      port.sendPort,
      limit,
      code,
    ), debugName: 'daravel-exit');
  }

  static void _count((SendPort, Duration, int) from) {
    final (port, limit, code) = from;
    Timer(limit, () {
      port.send(null);
      Timer(const Duration(seconds: 2), () async {
        try {
          stderr.writeln(
            'The server has stopped, but code that does not return keeps '
            'its process running. The process ends now.',
          );
          await stderr.flush().timeout(const Duration(seconds: 1));
        } finally {
          exit(code);
        }
      });
    });
  }
}
