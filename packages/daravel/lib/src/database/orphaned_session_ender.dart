import 'dart:async';

import 'package:meta/meta.dart';

import 'database_manager.dart';

/// Ends the database sessions of the worker isolates a supervisor kills
/// (#207), from a [DatabaseManager] of its own, opened when first needed:
/// `serveWith`'s `Supervisor.terminateSession`.
///
/// Once [close] is called, nothing more is ended: an ending still opening
/// its connection or waiting for one of its pool asks before it ends a
/// session ([DatabaseManager.terminateSession]'s `proceed`), so a kill
/// never runs after the close. [close] waits for the endings under way
/// (each bounded by the connection's connect and statement timeouts) up to
/// [wait], then closes the manager; one still running then closes it once
/// more when it ends, so a connection it opened late is not left open.
@internal
final class OrphanedSessionEnder {
  /// Opens its manager with [open] when it first ends a session.
  OrphanedSessionEnder(this._open, {this.wait = const Duration(seconds: 10)});

  final DatabaseManager Function() _open;

  /// How long [close] waits for the endings under way.
  final Duration wait;

  DatabaseManager? _manager;
  bool _closed = false;
  final Set<Future<void>> _running = <Future<void>>{};

  /// Ends the session [id] of the connection named [connection]
  /// ([DatabaseManager.terminateSession]); false once [close] was called.
  /// The driver asks [proceed] too, right before it ends the session: the
  /// supervisor's, false once it stopped.
  Future<bool> terminate(
    String connection,
    String id, [
    bool Function()? proceed,
  ]) {
    if (_closed) {
      return Future.value(false);
    }
    final manager = _manager ??= _open();
    final ending = manager
        .terminateSession(
          connection,
          id,
          proceed: () => !_closed && (proceed?.call() ?? true),
        )
        // The close came while its connection opened: it ended nothing.
        .onError<StateError>((_, _) => false, test: (_) => _closed);
    final tracked = ending.then<void>((_) {}, onError: (Object _) {});
    _running.add(tracked);
    unawaited(tracked.whenComplete(() => _running.remove(tracked)));
    return ending;
  }

  /// Ends nothing more, waits for the endings under way (up to [wait]) and
  /// closes the manager.
  Future<void> close() async {
    _closed = true;
    final manager = _manager;
    if (manager == null) {
      return;
    }
    try {
      await Future.wait(List.of(_running)).timeout(wait);
    } on TimeoutException {
      // Closed below; they end nothing now, and close it again when done.
    }
    final late = List.of(_running);
    try {
      await manager.closeAll();
    } finally {
      if (late.isNotEmpty) {
        // The tracked endings never fail; a failed close is the last word.
        unawaited(
          Future.wait(late)
              .then((_) => manager.closeAll())
              .then<void>((_) {}, onError: (Object _) {}),
        );
      }
    }
  }
}
