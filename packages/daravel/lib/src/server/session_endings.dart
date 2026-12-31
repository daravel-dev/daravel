import 'dart:async';

import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import '../database/database_manager.dart';
import '../database/query_executor.dart' show SessionReassignedException;
import '../foundation/container.dart';
import '../logging/logger.dart';

/// Ends the database sessions of worker isolates that were killed or died: a
/// dead isolate's sockets stay open, and its sessions keep their transactions
/// and locks, for as long as the process lives (#207). One for all the
/// isolates of a `Supervisor`, or of an `EmbeddedWorkers`.
@internal
final class SessionEndings {
  /// Ends them with [terminateSession] (`Supervisor.terminateSession`), or
  /// names them in a warning without it.
  ///
  /// With those of another group of isolates [beside] it, on the same
  /// databases, a connection has one queue, and what one learns of it (a
  /// pooler in between, no answer) holds for both.
  SessionEndings(this.logger, this.terminateSession, {SessionEndings? beside})
    : _reassigned = beside?._reassigned ?? <String>{},
      _endings = beside?._endings ?? <String, Future<void>>{};

  /// Says what was ended, and what was not.
  final Logger logger;

  /// Ends one session of a connection name.
  final Future<bool> Function(
    String connection,
    String id,
    bool Function() proceed,
  )?
  terminateSession;

  /// How long ending one session may take.
  static const Duration _terminateTimeout = Duration(seconds: 5);

  /// How long more an ending that did not answer in [_terminateTimeout]
  /// holds the endings queued on its connection name: past it, nothing more
  /// is ended on that name ([_reassigned]), since what the ending will do is
  /// not known.
  static const Duration _settleCap = Duration(seconds: 10);

  /// The endings still running ([endLater]).
  final Set<Future<void>> _cleanups = <Future<void>>{};

  /// The [terminateSession] calls under way, also those not waited for any
  /// more.
  final Set<Future<void>> _terminations = <Future<void>>{};

  /// Set by [finish]: a [terminateSession] still under way ends nothing from
  /// then on (its `proceed` answers false).
  bool _stopped = false;

  /// Ends [sessions], by connection name, of the isolate [who] (`worker 0`),
  /// which is dead or killed ([why]); [finish] waits for it.
  void endLater(
    String who,
    String why, {
    required Map<String, List<String>> sessions,
    List<String> sqliteFiles = const [],
  }) {
    final ending = _end(who, why, sessions, sqliteFiles).catchError(
      (Object error, StackTrace stackTrace) => logger.error(
        'Ending the sessions of $who failed',
        error: error,
        stackTrace: stackTrace,
      ),
    );
    _cleanups.add(ending);
    unawaited(ending.whenComplete(() => _cleanups.remove(ending)));
  }

  Future<void> _end(
    String who,
    String why,
    Map<String, List<String>> sessions,
    List<String> sqliteFiles,
  ) async {
    final subject = '${who[0].toUpperCase()}${who.substring(1)}';
    if (sqliteFiles.isNotEmpty) {
      logger.warning(
        '$subject $why with the SQLite file of connection '
        '${sqliteFiles.join(', ')} open: its lock is released only by a '
        'restart of the process.',
      );
    }
    if (sessions.isEmpty) {
      return;
    }
    final terminate = terminateSession;
    final count = sessions.values.fold<int>(0, (n, ids) => n + ids.length);
    if (terminate == null) {
      logger.warning(
        '$subject $why with $count database session(s) open; '
        'nothing ends them (no terminateSession; serveWith gives none with '
        'DB_TERMINATE_ORPHANED_SESSIONS=false), so their transactions and '
        'locks stay until the process exits.',
      );
      return;
    }
    // One session at a time per connection name, across workers (two
    // killed at once queue on the name), so that ending them takes one
    // connection of each database, and the databases at once. A session
    // that is not ended in time leaves the others of its connection: the
    // server does not answer.
    var requested = 0;
    var skipped = 0;
    await Future.wait<void>([
      for (final MapEntry(key: connection, value: ids) in sessions.entries)
        _onConnection(connection, () async {
          for (final (i, id) in ids.indexed) {
            // The whole id also names the database user or the application.
            final number = id.split(':').first;
            if (_reassigned.contains(connection)) {
              // A pooler is in between: nothing more is ended on it.
              skipped += ids.length - i;
              return;
            }
            // Settled whenever the ending answers, late or not: a
            // reassignment told after the wait below is recorded too.
            late final Future<void> settled;
            try {
              // Asked by the driver right before it ends the session: an
              // ending that outlives the wait below ends nothing once the
              // stop is over ([finish]) or its connection name was given up
              // ([_markReassigned]). A terminator that throws before it
              // returns its future fails that future, so every failure takes
              // the path below.
              final ending = Future<bool>.sync(
                () => terminate(
                  connection,
                  id,
                  () => !_stopped && !_reassigned.contains(connection),
                ),
              );
              settled = ending.then<void>(
                (_) {},
                onError: (Object error) {
                  if (error is SessionReassignedException) {
                    _markReassigned(
                      connection,
                      '$subject: session $number of connection '
                      '$connection now serves another client '
                      '(${error.message}): a pooler such as PgBouncer in '
                      'transaction mode seems to be in between, so no '
                      'session of connection $connection is ended from now '
                      'on. Set DB_TERMINATE_ORPHANED_SESSIONS=false behind '
                      'such a pooler.',
                    );
                  }
                },
              );
              _terminations.add(settled);
              unawaited(
                settled.whenComplete(() => _terminations.remove(settled)),
              );
              if (await ending.timeout(_terminateTimeout)) {
                requested++;
              }
            } on SessionReassignedException {
              skipped += ids.length - i;
              return;
            } on TimeoutException {
              final left = ids.length - i - 1;
              logger.error(
                'Could not end session $number ($connection) of '
                '$who: no answer within '
                '${_terminateTimeout.inSeconds}s.',
              );
              if (left > 0) {
                logger.warning(
                  '$subject: connection $connection did not '
                  'answer in time; its other $left session(s) are left.',
                );
              }
              // The next ending of this name waits until this one is
              // settled: two at once on one database, or one after a
              // reassignment not yet told, is what the queue prevents.
              try {
                await settled.timeout(_settleCap);
              } on TimeoutException {
                _markReassigned(
                  connection,
                  '$subject: session $number of connection '
                  '$connection still had no answer '
                  '${(_terminateTimeout + _settleCap).inSeconds}s after it '
                  'was asked to end; what it does is not known, so no '
                  'session of connection $connection is ended from now on.',
                );
              }
              return;
            } on Object catch (error) {
              logger.error(
                'Could not end session $number ($connection) of '
                '$who: $error',
              );
            }
          }
        }),
    ]);
    logger.info(
      '$subject $why: termination requested for $requested of '
      'its $count database session(s)'
      '${skipped == 0 ? '' : ' ($skipped left behind a pooler)'}.',
    );
  }

  /// The connection names on which a session changed hands
  /// ([SessionReassignedException]): a pooler is in between, and no
  /// session of theirs is ended from then on. So is a name whose ending never
  /// answered ([_settleCap]).
  final Set<String> _reassigned;

  /// Ends nothing more on [connection], with one warning, [message],
  /// whenever that is learned (also after the wait for the ending that
  /// tells it).
  void _markReassigned(String connection, String message) {
    if (_reassigned.add(connection)) {
      logger.warning(message);
    }
  }

  /// The last session ending queued on each connection name ([_onConnection]).
  final Map<String, Future<void>> _endings;

  /// Runs [body] after the endings already queued on [connection], from
  /// any worker: one session of a database is ended at a time.
  Future<void> _onConnection(String connection, Future<void> Function() body) {
    final previous = _endings[connection] ?? Future<void>.value();
    final next = previous.then((_) => body());
    // The queue goes on after a failure; the failure is the caller's.
    final queued = next.then<void>((_) {}, onError: (Object _) {});
    _endings[connection] = queued;
    unawaited(
      queued.whenComplete(() {
        if (identical(_endings[connection], queued)) {
          _endings.remove(connection);
        }
      }),
    );
    return next;
  }

  /// Completes once no ending runs; one that outlived its wait is told to end
  /// nothing ([_stopped]) and waited for as long again, so none ends a session
  /// after this.
  Future<void> finish() async {
    while (_cleanups.isNotEmpty) {
      await Future.wait(List.of(_cleanups));
    }
    _stopped = true;
    if (_terminations.isNotEmpty) {
      try {
        await Future.wait(List.of(_terminations)).timeout(_terminateTimeout);
      } on TimeoutException {
        logger.warning(
          '${_terminations.length} database session ending(s) still had no '
          'answer when the supervisor stopped; they were told to end '
          'nothing.',
        );
      }
    }
  }
}

/// The reports of a worker isolate about its database sessions: when they
/// change, and once more when it stops reporting, so whoever would have to end
/// them ([SessionEndings]) knows what was still open at its end (a connection
/// closed since the last tick is not ended, nor a SQLite file closed since
/// named). The database manager is read once made, never made for this.
@internal
final class SessionReporter {
  /// Reports the sessions of the database manager in [_container] to [_send].
  SessionReporter(this._container, this._send);

  /// How often it looks for a change.
  static const Duration interval = Duration(seconds: 1);

  final Container _container;
  final void Function(
    Map<String, List<String>> sessions,
    List<String> sqliteFiles,
  )
  _send;
  Timer? _timer;
  Map<String, List<String>> _lastSessions = const {};
  List<String> _lastFiles = const [];

  /// Reports from now on.
  void start() {
    _timer = Timer.periodic(interval, (_) => report());
  }

  /// Sends what is open now, when it changed since the last report.
  void report() {
    final Map<String, List<String>> sessions;
    final List<String> sqliteFiles;
    try {
      final db = _container.resolved<DatabaseManager>();
      sessions = db?.openSessions() ?? const {};
      sqliteFiles = db?.openSqliteFiles() ?? const [];
    } on Object {
      return;
    }
    const equality = DeepCollectionEquality();
    if (equality.equals(sessions, _lastSessions) &&
        equality.equals(sqliteFiles, _lastFiles)) {
      return;
    }
    _lastSessions = sessions;
    _lastFiles = sqliteFiles;
    _send(sessions, sqliteFiles);
  }

  /// Reports a last time, and stops.
  void cancel() {
    if (_timer case final timer?) {
      timer.cancel();
      _timer = null;
      report();
    }
  }
}
