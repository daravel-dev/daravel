import 'dart:async';

import 'package:daravel/daravel.dart' show CancellationToken;

/// The work a console command lets finish before its application closes
/// its connections (Redis, the database, broadcasting).
///
/// `DaravelCommand.withApp` gives each run one, as `app.shutdownScope`.
/// Work registers its futures with [track], periodic tasks with
/// [periodic]. When the command returns, or a stop signal ends it
/// (`withApp(..., trapStopSignals: true)`), the scope stops and [drain]
/// waits for that work within `SHUTDOWN_TIMEOUT`; the application closes
/// after it.
final class ShutdownScope {
  /// A scope whose tracked work reports its errors to [onError] (the
  /// application's logger under `withApp`; standard error when null).
  ShutdownScope({this.onError});

  /// Told of the error of tracked work, which the scope swallows.
  final void Function(Object error, StackTrace stackTrace)? onError;

  final Completer<void> _stopped = Completer<void>();
  final Completer<bool> _abandoned = Completer<bool>();
  final Set<Future<void>> _work = {};
  final List<Timer> _timers = [];

  /// Whether the scope has stopped: a loop checks it before starting more
  /// work.
  bool get stopping => _stopped.isCompleted;

  /// Completes when the scope stops ([stop], a stop signal, the end of the
  /// command).
  Future<void> get stopped => _stopped.future;

  /// Cancelled when the work still running is abandoned: `SHUTDOWN_TIMEOUT` is
  /// over ([drain]), or a second stop signal came ([abandon]). Not by [stop],
  /// from which on the work has its time to end.
  ///
  /// Work that `cancellation.run` starts ends by itself then: its query or its
  /// wait for a connection fails, and its `DB.transaction` rolls back, before
  /// the application closes under it. Other work listens to it
  /// ([CancellationToken.onCancel]).
  final CancellationToken cancellation = CancellationToken();

  static const String _reason = 'The stop did not wait for it any longer';

  /// How much tracked work has not ended yet.
  int get pending => _work.length;

  /// Lets [work] finish before the application closes. Its error goes to
  /// [onError] and nowhere else.
  void track(Future<Object?> work) {
    late final Future<void> settled;
    settled = work
        .then<void>(
          (_) {},
          onError: (Object error, StackTrace stackTrace) {
            final report = onError;
            if (report != null) {
              try {
                report(error, stackTrace);
                return;
              } on Object catch (failure) {
                // The handler failed too: standard error, and the drain
                // goes on rather than wait for its timeout.
                Zone.root.print('onError failed: $failure');
              }
            }
            Zone.root.print('Tracked work failed: $error\n$stackTrace');
          },
        )
        .whenComplete(() => _work.remove(settled));
    _work.add(settled);
  }

  /// Runs [task] every [period] until the scope stops, one run at a time
  /// (a tick while a run is going starts none). The run going when the
  /// scope stops is tracked; one that fails goes to [onError].
  void periodic(Duration period, FutureOr<void> Function() task) {
    if (stopping) {
      return;
    }
    var running = false;
    _timers.add(
      Timer.periodic(period, (_) {
        if (running) {
          return;
        }
        running = true;
        track(Future<void>.sync(task).whenComplete(() => running = false));
      }),
    );
  }

  /// Stops the scope: [stopping] turns true, [stopped] completes and no
  /// periodic task starts again. The work tracked goes on.
  void stop() {
    if (_stopped.isCompleted) {
      return;
    }
    _stopped.complete();
    for (final timer in _timers) {
      timer.cancel();
    }
  }

  /// Ends a [drain] at once (a second stop signal): the work still running
  /// is abandoned.
  void abandon() {
    stop();
    if (!_abandoned.isCompleted) {
      _abandoned.complete(false);
    }
    cancellation.cancel(_reason);
  }

  /// Stops the scope and waits for its tracked work, the work tracked
  /// meanwhile too, at most [timeout]. True when it all ended; false when
  /// some was abandoned at the timeout or by [abandon].
  Future<bool> drain({required Duration timeout}) async {
    stop();
    final result = Completer<bool>();
    void settle(bool ended) {
      if (!result.isCompleted) {
        result.complete(ended);
      }
    }

    final timer = Timer(timeout, () {
      settle(false);
      cancellation.cancel(_reason);
    });
    unawaited(_abandoned.future.then(settle));
    unawaited(() async {
      while (_work.isNotEmpty) {
        await Future.wait([..._work]);
      }
      settle(true);
    }());
    try {
      return await result.future;
    } finally {
      timer.cancel();
    }
  }
}
