import 'dart:async';

import 'application.dart';
import 'shared_result.dart';

/// The error zone an application that serves is built and booted in, so
/// that what its providers start at boot (a periodic timer, a stream
/// subscription) runs in it: a callback runs in the zone it was registered
/// in, and the server engine's own zone exists only once the socket is
/// being bound. Not exported.
///
/// An uncaught error once the application has booted is reported as the
/// engine reports one of its own (logged, counted in
/// `http_server_uncaught_errors_total`), and the isolate goes on serving.
/// Before boot has completed it is handed on to the zone around this one,
/// as before, so a start still fails; so is an [OutOfMemoryError] or a
/// [StackOverflowError] at any time, which is not a state to go on in.
final class ServeGuard {
  /// The application guarded, set by [create] or by the caller.
  Application? app;

  /// The zone; made on first use, in the zone that uses it.
  late final Zone zone = runZonedGuarded<Zone>(() => Zone.current, _report)!;

  /// Builds the application with [factory] in [zone].
  Application create(Application Function() factory) =>
      app = zone.run<Application>(factory);

  /// Runs [body] in [zone]. The future is the caller's: a future hands
  /// its error to listeners of its own error zone only, so the result is
  /// carried across by a [SharedResult].
  Future<T> run<T>(Future<T> Function() body) =>
      zone.run(() => SharedResult<T>(body)).value;

  void _report(Object error, StackTrace stackTrace) {
    final app = this.app;
    if (app == null ||
        !app.booted ||
        error is OutOfMemoryError ||
        error is StackOverflowError) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    final engine = app.engine;
    if (engine != null) {
      engine.reportUncaught(error, stackTrace);
      return;
    }
    // No server running (a supervisor's probe, or one that has stopped):
    // logged. A log handler that fails is not reported in turn.
    runZonedGuarded(() {
      app.logger.error(
        'Uncaught error in the application',
        error: error,
        stackTrace: stackTrace,
      );
    }, (Object _, StackTrace _) {});
  }
}
