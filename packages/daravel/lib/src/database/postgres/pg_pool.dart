import 'dart:async';
import 'dart:collection';

import 'package:postgres/postgres.dart' as pg;

import 'pg_alarm.dart';
import 'pg_client.dart';
import 'pg_connection.dart';
import 'pg_errors.dart';
import 'pg_statement.dart';

/// A pool of [PgWireConnection]s with the rules of the pool of
/// `package:postgres`: a session that a statement may have changed is reset
/// (`DISCARD ALL`) before somebody else gets it, one that is closed or left
/// inside a transaction is dropped, and each is replaced after half a day.
final class PgWirePool implements PgPool {
  /// Opens connections as [_settings] says, each when it is needed.
  PgWirePool(this._settings);

  final PgSettings _settings;
  final PgStatements _statements = PgStatements();

  /// Every connection, those still opening too.
  final Set<PgWireConnection> _all = <PgWireConnection>{};

  /// The free ones; the one used last is used next.
  final List<PgWireConnection> _free = <PgWireConnection>[];

  /// The connections that are open, opening, or promised to a waiter.
  int _taken = 0;

  final ListQueue<_Waiter> _waiters = ListQueue<_Waiter>();
  late final PgAlarm _alarm = PgAlarm(_waitedTooLong);
  bool _isClosing = false;

  static const int _maxAge = 12 * 3600 * 1000000;
  static const int _maxUse = 4 * 3600 * 1000000;
  static const int _maxQueries = 100000;

  @override
  Future<T> withConnection<T>(
    Future<T> Function(PgConnection connection) body,
  ) async {
    final connection = takeReady() ?? await acquire();
    final since = pgNow();
    Object? failure;
    try {
      return await body(connection);
    } catch (error) {
      failure = error;
      rethrow;
    } finally {
      final retiring = giveBack(connection, since, failure);
      if (retiring != null) {
        await retiring;
      }
    }
  }

  /// A free connection that can be used as it is; null when one has to be
  /// waited for, reset or opened, and then [acquire] does. Who takes it gives
  /// it back with [giveBack].
  PgWireConnection? takeReady() {
    if (_isClosing || _free.isEmpty) {
      return null;
    }
    final connection = _free.last;
    if (connection.isDirty || !_isUsable(connection)) {
      return null;
    }
    return _free.removeLast();
  }

  /// Takes back [connection], in use since [since] ([pgNow]) by work that
  /// failed with [failure], if it did. What it gives, when that is not null,
  /// ends once the connection is good again or closed.
  Future<void>? giveBack(
    PgWireConnection connection,
    int since,
    Object? failure,
  ) {
    connection.used += pgNow() - since;
    final isBroken = failure != null && endsConnection(failure);
    if (_mayStay(connection) && !isBroken) {
      _release(connection);
      return null;
    }
    return _retire(connection, isBroken: isBroken);
  }

  /// Whether [connection] can go to the next one as it is.
  bool _mayStay(PgWireConnection connection) =>
      !_isClosing &&
      connection.isOpen &&
      connection.isIdle &&
      !connection.isBusy &&
      !connection.isSpent &&
      !connection.mayHoldLocks;

  /// Closes a connection that was in use, unless a reset makes it good again.
  Future<void> _retire(
    PgWireConnection connection, {
    required bool isBroken,
  }) async {
    final isWhole =
        connection.isOpen && connection.isIdle && !connection.isBusy;
    var isStuck = !isWhole;
    if (isWhole && !isBroken && !_isClosing && !connection.isSpent) {
      // An advisory lock of the session must not stay while nobody uses it.
      try {
        await connection.reset().timeout(_settings.connectTimeout);
        if (_mayStay(connection)) {
          _release(connection);
          return;
        }
      } catch (_) {
        // Its statement may still be running: nobody waits for that.
        isStuck = true;
      }
    }
    await _drop(connection, force: isStuck);
  }

  Future<void> _drop(PgWireConnection connection, {bool force = true}) async {
    try {
      await connection.close(force: force);
    } finally {
      _all.remove(connection);
      _giveUpPlace();
    }
  }

  void _release(PgWireConnection connection) {
    if (_waiters.isEmpty) {
      _free.add(connection);
    } else {
      _waiters.removeFirst().turn.complete(connection);
    }
  }

  /// A connection less: a waiter may open another.
  void _giveUpPlace() {
    if (_waiters.isEmpty) {
      _taken--;
    } else {
      _waiters.removeFirst().turn.complete(null);
    }
  }

  /// A connection, once there is one, within the connect timeout.
  Future<PgWireConnection> acquire() async {
    _checkOpen();
    final deadline = pgDeadline(_settings.connectTimeout);
    PgWireConnection? connection;
    if (_free.isNotEmpty) {
      connection = _free.removeLast();
    } else if (_taken < _settings.maxConnections) {
      _taken++;
    } else {
      final waiter = _Waiter(deadline);
      _waiters.add(waiter);
      _alarm.by(deadline);
      connection = await waiter.turn.future;
      if (_isClosing) {
        if (connection == null) {
          _giveUpPlace();
        } else {
          await _drop(connection);
        }
        _checkOpen();
      }
    }
    if (connection != null) {
      if (_isUsable(connection)) {
        if (!connection.isDirty) {
          return connection;
        }
        // Not less than is left: a timer counts whole milliseconds.
        final left = Duration(microseconds: deadline - pgNow() + 999);
        try {
          await connection.reset().timeout(left);
          if (connection.isOpen && !connection.isSpent && !_isClosing) {
            return connection;
          }
        } catch (_) {
          // Not good any more: a new one takes its place.
        }
      }
      _all.remove(connection);
      // Its place is kept for the new one.
      unawaited(connection.close(force: true));
      if (pgNow() >= deadline && !_isClosing) {
        _giveUpPlace();
        throw TimeoutException(pgPoolTimeout, _settings.connectTimeout);
      }
    }
    return _connect(deadline);
  }

  /// Opens a connection in a place that is counted already. One whose first
  /// statements left a cancel on its way is no good to anybody: then another,
  /// until [deadline].
  Future<PgWireConnection> _connect(int deadline) async {
    for (var isFirst = true; ; isFirst = false) {
      final connection = PgWireConnection(_settings, _statements);
      _all.add(connection);
      try {
        _checkOpen();
        // The first has the whole time, however long its place was waited for.
        await connection.connect(deadline: isFirst ? null : deadline);
        _checkOpen();
        if (!connection.isSpent) {
          return connection;
        }
        if (pgNow() >= deadline) {
          throw TimeoutException(
            'The first statements of a new connection ran out of time.',
            _settings.connectTimeout,
          );
        }
      } catch (_) {
        // That cancel may have hit one of them.
        if (!connection.isSpent || _isClosing || pgNow() >= deadline) {
          await _drop(connection);
          rethrow;
        }
      }
      _all.remove(connection);
      unawaited(connection.close(force: true));
    }
  }

  bool _isUsable(PgWireConnection connection) =>
      connection.isOpen &&
      connection.queries < _maxQueries &&
      pgNow() - connection.openedAt < _maxAge &&
      connection.used < _maxUse;

  void _checkOpen() {
    if (_isClosing) {
      throw _closing();
    }
  }

  static pg.PgException _closing() =>
      pg.PgException('The pool is closing, cannot open a connection.');

  int _waitedTooLong(int now) {
    while (_waiters.isNotEmpty && _waiters.first.deadline <= now) {
      _waiters.removeFirst().turn.completeError(
        TimeoutException(pgPoolTimeout, _settings.connectTimeout),
        StackTrace.empty,
      );
    }
    // All wait equally long, so the first is due first.
    return _waiters.isEmpty ? never : _waiters.first.deadline;
  }

  @override
  Future<void> close({bool force = false}) async {
    _isClosing = true;
    _alarm.stop();
    while (_waiters.isNotEmpty) {
      _waiters.removeFirst().turn.completeError(_closing(), StackTrace.empty);
    }
    final free = _free.toList();
    _free.clear();
    final ending = [
      for (final connection in free) _drop(connection, force: force),
      if (force)
        for (final connection in _all.difference(free.toSet()))
          connection.close(force: true),
    ];
    await Future.wait(ending);
    // Those in use go when they are given back.
    await Future.wait([for (final connection in _all) connection.closed]);
  }
}

/// One that waits for a connection, or for the place to open one (null).
final class _Waiter {
  _Waiter(this.deadline) {
    turn.future.ignore();
  }

  final int deadline;
  final Completer<PgWireConnection?> turn = Completer<PgWireConnection?>();
}
