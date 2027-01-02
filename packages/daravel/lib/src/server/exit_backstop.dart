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

  /// The ports of the ends that are counted down to, and what counts.
  static final Map<RawReceivePort, Isolate?> _counting = {};

  /// How often [disarm] was called.
  static int _disarmed = 0;

  /// Ends the process after [limit] with [code], once [report] has said
  /// why, for which it has a second. The process ends as before when nothing
  /// holds it, and goes on after a [disarm].
  ///
  /// With [ifFailed] it goes on too when its `exitCode` is 0 by then: the
  /// program has not taken what it was told for its end.
  ///
  /// The time is counted in an isolate of its own: a timer here would keep
  /// this one running until [limit] at every stop. Isolates other than the
  /// main one do not keep a process alive, and the port here is told not to.
  static Future<void> arm(
    Duration limit,
    int code,
    Future<void> Function() report, {
    bool ifFailed = false,
  }) async {
    if (!enabled) {
      return;
    }
    final before = _disarmed;
    final port = RawReceivePort()..keepIsolateAlive = false;
    _counting[port] = null;
    port.handler = (Object? ends) async {
      if (ends == false) {
        _counting.remove(port);
        return port.close();
      }
      try {
        await report().timeout(const Duration(seconds: 1));
      } on Object {
        // It ends without its report.
      }
      // The program may have begun to serve again meanwhile.
      if (before == _disarmed) {
        exit(code);
      }
    };
    final counting = await Isolate.spawn(_count, (
      port.sendPort,
      limit,
      code,
      ifFailed,
    ), debugName: 'daravel-exit');
    if (_counting.containsKey(port)) {
      _counting[port] = counting;
    } else {
      counting.kill(priority: Isolate.immediate);
    }
  }

  /// The program begins to serve (again), so it is not to end.
  static void disarm() {
    _disarmed++;
    for (final MapEntry(key: port, value: counting) in _counting.entries) {
      port.close();
      counting?.kill(priority: Isolate.immediate);
    }
    _counting.clear();
  }

  static void _count((SendPort, Duration, int, bool) from) {
    final (port, limit, code, ifFailed) = from;
    Timer(limit, () {
      // The process has one for all its isolates.
      if (ifFailed && exitCode == 0) {
        return port.send(false);
      }
      port.send(true);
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
