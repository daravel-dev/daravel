import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import '../server/process_supervisor.dart' show watchSupervisorParent;
import 'processors.dart';

/// Hears a stop asked for while a server starts, before what serves (the
/// engine, a supervisor) has signal handlers of its own: `SIGINT`,
/// `SIGTERM`, `SIGHUP` ([hangupStops]), and for a child of `APP_PROCESSES` the end of its parent.
/// Without it a signal during the boot ends the process at once, and what
/// had booted is never released. Not exported.
final class StartStop {
  /// [stop] is called once, when a stop is asked for, with why;
  /// [onOverdue] when the start has not ended [within] that moment, right
  /// before the process exits.
  StartStop({
    required this.stop,
    required this.within,
    required this.onOverdue,
  });

  /// Begins to stop what has started.
  final void Function(String why) stop;

  /// How long the stop may take, read when it is asked for: the
  /// environment that says so is loaded by the boot.
  final Duration Function() within;

  /// Tells that the stop took longer than [within]. The process waits for
  /// it, so it has to end; it exits also when this fails.
  final Future<void> Function(Duration within) onOverdue;

  final List<StreamSubscription<ProcessSignal>> _signals = [];
  Future<void> Function()? _stopWatchingParent;
  Timer? _deadline;

  /// Whether a stop was asked for: the start goes no further.
  bool get asked => _asked;
  bool _asked = false;

  /// What is left of [within] since the stop was asked for.
  Duration get left {
    final rest = within() - _sinceAsked.elapsed;
    return rest.isNegative ? Duration.zero : rest;
  }

  final Stopwatch _sinceAsked = Stopwatch();

  /// Completes once a child that a swap started serves in place of the one
  /// before. Null in any other process, whose server is the only one.
  Future<void>? get takenOver => _takenOver?.future;
  Completer<void>? _takenOver;

  /// Whether the parent of this process is gone.
  bool _parentGone = false;

  /// What to do when the parent goes away once the server runs, in place of
  /// [stop]. The process waits for it, so it has to end, and exits then,
  /// also when it fails.
  Future<void> Function()? onParentGone;

  /// Hears the signals until [handOver].
  void watchSignals() {
    void on(ProcessSignal signal, String name) => _signals.add(
      signal.watch().listen((_) => _ask('Received $name while starting')),
    );
    on(ProcessSignal.sigint, 'SIGINT');
    if (!Platform.isWindows) {
      on(ProcessSignal.sigterm, 'SIGTERM');
    }
    if (hangupStops()) {
      on(ProcessSignal.sighup, 'SIGHUP');
    }
  }

  /// Hears the end of the parent until [close], in a child of
  /// `APP_PROCESSES`.
  void watchParent(Map<String, String> environment) {
    if (environment['DARAVEL_PROCESS_WATCH_PARENT'] == 'stdin' &&
        !Platform.isWindows) {
      _outliveTerminate().ignore();
    }
    if (environment['DARAVEL_PROCESS_TAKES_OVER'] == 'stdin') {
      _takenOver = Completer<void>();
    }
    _stopWatchingParent = watchSupervisorParent(
      environment,
      () async {
        if (_parentGone) {
          return;
        }
        _parentGone = true;
        if (onParentGone case final gone?) {
          _asked = true;
          // Nobody else ends an orphan, which would keep its port.
          await _exitAfter(gone);
        } else {
          _ask('Parent process is gone');
        }
      },
      onTakenOver: () {
        if (_takenOver case final taken? when !taken.isCompleted) {
          taken.complete();
        }
      },
    );
  }

  /// Hears `SIGTERM` until the process ends, and does nothing: what drains
  /// hears the first only, and the next would end the process with its
  /// requests in flight. A child of a launcher gets two at a stop, when the
  /// process manager signals every process (`KillMode=control-group`, the
  /// default of systemd) and the launcher its children. The launcher kills
  /// one that takes too long. A second Ctrl-C still ends it at once.
  ///
  /// In an isolate of its own: no isolate but the main one keeps a process
  /// running.
  static Future<void> _outliveTerminate() =>
      Isolate.spawn(_hearTerminate, null, debugName: 'daravel-signals');

  static void _hearTerminate(Object? _) =>
      ProcessSignal.sigterm.watch().listen((_) {});

  void _ask(String why) {
    if (_asked) {
      return;
    }
    _asked = true;
    _sinceAsked.start();
    // As the engine and the supervisors do: a second signal ends the
    // process at once.
    handOver();
    final limit = within();
    _deadline = Timer(
      limit,
      () => unawaited(_exitAfter(() => onOverdue(limit))),
    );
    stop(why);
  }

  /// Ends the process with 0 after [last], as a stop that was asked for
  /// does, whatever that meets: a process manager takes another code for a
  /// crash.
  Future<void> _exitAfter(Future<void> Function() last) async {
    void report(Object? error) =>
        stderr.writeln('While the process exits: $error');
    try {
      // An error that nothing catches ends the process with 255 before the
      // exit below. It may come from any zone: what guards a server hands on
      // the errors of an application that has not booted.
      final reported = Completer<void>();
      final uncaught = RawReceivePort((Object? message) {
        if (message case [final Object? error, ...]) {
          report(error);
        } else {
          reported.complete();
        }
      });
      Isolate.current
        ..addErrorListener(uncaught.sendPort)
        ..setErrorsFatal(false);
      try {
        await last();
      } on Object catch (error) {
        report(error);
      }
      // The errors come as messages, each in a later turn: this one comes
      // after those of all that has run by now.
      await Future<void>.delayed(Duration.zero);
      uncaught.sendPort.send(null);
      await reported.future;
      await stderr.flush().timeout(const Duration(seconds: 1));
    } finally {
      exit(0);
    }
  }

  /// Leaves the signals to what serves, which watches them by now.
  void handOver() {
    for (final subscription in _signals) {
      unawaited(subscription.cancel());
    }
    _signals.clear();
  }

  /// Hears nothing more, and lets the process go on: a watched stdin would
  /// keep it running.
  Future<void> close() async {
    handOver();
    _deadline?.cancel();
    final stopWatchingParent = _stopWatchingParent;
    _stopWatchingParent = null;
    await stopWatchingParent?.call();
  }
}
