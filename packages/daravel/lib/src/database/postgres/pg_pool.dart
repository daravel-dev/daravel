import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';

import 'package:postgres/postgres.dart' as pg;

import '../../foundation/cancellation.dart';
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
  /// Opens connections as [_settings] says, each when it is needed. Tells
  /// [_onFull] when the server has none left to give and the pool goes on with
  /// those it has.
  PgWirePool(this._settings, [this._onFull]);

  final PgSettings _settings;
  final void Function(int connections, Object refusal)? _onFull;
  final PgStatements _statements = PgStatements();

  /// Every connection, those still opening too.
  final Set<PgWireConnection> _all = <PgWireConnection>{};

  /// The free ones; the one used last is used next.
  final List<PgWireConnection> _free = <PgWireConnection>[];

  /// The connections that are open, opening, or promised to a waiter.
  int _taken = 0;

  /// How many there may be: what the settings say, or as many as there are
  /// while the server has no more to give, until [_growsAt].
  late int _room = _settings.maxConnections;
  int _growsAt = 0;

  /// How long the pool stays as it is after the server refused it another
  /// connection: it asks again once in that time, and not for each query.
  static const int _pause = 1000000;

  /// The ones of [_all] that are still opening.
  final Set<PgWireConnection> _opening = <PgWireConnection>{};

  /// Why the last attempt to open one failed, and when; null once one has
  /// opened since.
  Object? _refusal;
  int _refusedAt = 0;

  /// Those that wait for a connection of their own, and the reads that would
  /// share one.
  final ListQueue<_Waiter> _waiters = ListQueue<_Waiter>();
  final ListQueue<_Waiter> _readers = ListQueue<_Waiter>();

  /// The connections that reads share now.
  final List<PgLine> _lines = <PgLine>[];

  /// How many connections reads share now, or have shared and are still to
  /// be answered on.
  int get lines => _lines.length + _ending;
  int _ending = 0;
  late final PgAlarm _alarm = PgAlarm(_waitedTooLong);

  /// Rings when the pause after a refusal is over.
  late final PgAlarm _recovery = PgAlarm(_askAgain);
  bool _isClosing = false;

  static const int _maxAge = 12 * 3600 * 1000000;
  static const int _maxUse = 4 * 3600 * 1000000;
  static const int _maxQueries = 100000;

  @override
  Future<T> withConnection<T>(
    Future<T> Function(PgConnection connection) body,
  ) async {
    final connection = takeReady(pgNow()) ?? await acquire();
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
  /// it back with [giveBack]. It is [now] ([pgNow]).
  PgWireConnection? takeReady(int now) {
    if (_isClosing || _free.isEmpty) {
      return null;
    }
    final connection = _free.last;
    if (connection.isDirty || !_isUsable(connection, now)) {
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
    final now = pgNow();
    connection.used += now - since;
    final isBroken = failure != null && endsConnection(failure);
    if (_mayStay(connection) && !isBroken) {
      _release(connection, now);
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
          _release(connection, pgNow());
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

  void _release(PgWireConnection connection, int now) {
    if (_waiters.isEmpty && _readers.isEmpty) {
      _promised = 0;
      _free.add(connection);
    } else {
      _passedOn = now;
      _nextWaiter()!.turn.complete(connection);
    }
  }

  /// When a connection last went from one user to the next: whoever waited for
  /// it goes on in the same turn of the event loop.
  int _passedOn = 0;

  /// How many connections that become free are for [_waiters], because reads
  /// were kept away from them for that: for whoever is first among these by
  /// then, not for the one that waited when it was promised.
  int _promised = 0;

  /// Takes out the one whose turn it is: the one that has waited longest,
  /// unless the place is [_promised].
  _Waiter? _nextWaiter() {
    if (_waiters.isEmpty) {
      _promised = 0;
      return _readers.isEmpty ? null : _readers.removeFirst();
    }
    if (_promised > 0) {
      _promised--;
    } else if (_readers.isNotEmpty &&
        _readers.first.deadline < _waiters.first.deadline) {
      return _readers.removeFirst();
    }
    final waiter = _waiters.removeFirst();
    _reserve();
    return waiter;
  }

  /// A connection less: a waiter may open another.
  void _giveUpPlace() {
    if (_nextWaiter() case final waiter?) {
      waiter.turn.complete(null);
    } else {
      _taken--;
    }
  }

  /// Whether the pool is smaller than it may be, and has waited long enough.
  bool get _mayGrow => _room < _settings.maxConnections && pgNow() >= _growsAt;

  /// The server may have connections again: the places are for those that
  /// wait, first.
  void _grow() {
    _room = _settings.maxConnections;
    while (_taken < _room) {
      final waiter = _nextWaiter();
      if (waiter == null) {
        return;
      }
      _taken++;
      waiter.turn.complete(null);
    }
  }

  /// Those that wait ask the server again, though nobody else comes.
  int _askAgain(int now) {
    if (!_mayGrow) {
      // Refused again meanwhile, or as large as it may be.
      return _room < _settings.maxConnections ? _growsAt : never;
    }
    _grow();
    return never;
  }

  /// A connection that the pool has, after the server refused another: one that
  /// became free meanwhile, else the next, for whoever stands where this one
  /// would had it waited from the start.
  Future<PgWireConnection> _haveInstead(int deadline, _Asker? asker) async {
    asker?.ensureWaits(); // Its place is given up already.
    PgWireConnection? connection;
    if (_free.isNotEmpty) {
      connection = _free.removeLast();
    } else {
      final waiter = _Waiter(deadline);
      asker?.waiter = waiter;
      final later = <_Waiter>[];
      while (_waiters.isNotEmpty && _waiters.last.deadline > deadline) {
        later.add(_waiters.removeLast());
      }
      _waiters
        ..add(waiter)
        ..addAll(later.reversed);
      _alarm.by(deadline);
      _reserve();
      connection = await waiter.turn.future;
      if (_isClosing) {
        await _turnedAway(connection);
      }
      _passOnIfLeft(asker, connection);
    }
    return connection != null &&
            !connection.isDirty &&
            _isUsable(connection, pgNow())
        ? connection
        : _madeReady(connection, deadline, asker);
  }

  /// A connection, once there is one, within the connect timeout. Work whose
  /// [CancellationToken] is cancelled meanwhile waits no longer.
  Future<PgWireConnection> acquire() => switch (CancellationToken.current) {
    null => _acquire(null),
    final token => _whileWanted(
      token,
      _acquire,
      (late) => giveBack(late, pgNow(), null)?.ignore(),
    ),
  };

  /// What [ask] gives, or an [OperationCancelledException] as soon as [token]
  /// is cancelled. The asker has left the queue then: what was on its way to
  /// it, a connection that opens for one, goes to [giveBack] when it comes,
  /// and so to the next that waits.
  Future<T> _whileWanted<T>(
    CancellationToken token,
    Future<T> Function(_Asker asker) ask,
    void Function(T late) giveBack,
  ) {
    try {
      token.throwIfCancelled();
    } catch (error, stack) {
      return Future<T>.error(error, stack);
    }
    final asker = _Asker();
    // Nothing comes between the last look at the token and the caller.
    final given = Completer<T>.sync();
    final listener = token.onCancel(() {
      asker.hasLeft = true;
      asker.timer?.cancel();
      if (asker.waiter case final waiter?) {
        _leaveQueue(waiter);
      }
      // Not while the token calls its listeners.
      scheduleMicrotask(
        () => given.completeError(
          OperationCancelledException(token.reason),
          StackTrace.empty,
        ),
      );
    });
    ask(asker).then<void>(
      (got) {
        if (asker.hasLeft) {
          giveBack(got);
          return;
        }
        listener.remove();
        given.complete(got);
      },
      onError: (Object error, StackTrace stack) {
        if (!asker.hasLeft) {
          listener.remove();
          given.completeError(error, stack);
        }
      },
    );
    return given.future;
  }

  void _leaveQueue(_Waiter waiter) {
    if (_waiters.remove(waiter) || _readers.remove(waiter)) {
      _someLeft();
    }
  }

  /// Some that waited do not any more, and have no connection either.
  void _someLeft() {
    // Whoever a place was promised to may have been one of them.
    _promised = min(_promised, _waiters.length);
    _reserve();
  }

  /// Has the next one take [connection], or the place to open one, when
  /// [asker] has left in the turn in which it was given that.
  void _passOnIfLeft(_Asker? asker, PgWireConnection? connection) {
    if (asker == null || !asker.hasLeft) {
      return;
    }
    if (connection != null) {
      giveBack(connection, pgNow(), null)?.ignore();
    } else {
      _giveUpPlace();
    }
    asker.ensureWaits();
  }

  Future<PgWireConnection> _acquire(_Asker? asker) async {
    _checkOpen();
    if (_mayGrow) {
      _grow();
    }
    var now = pgNow();
    final deadline = now + _settings.connectTimeout.inMicroseconds;
    PgWireConnection? connection;
    if (_free.isNotEmpty) {
      connection = _free.removeLast();
    } else if (_taken < _room) {
      _taken++;
      return _connect(deadline, asker);
    } else {
      final waiter = _Waiter(deadline);
      asker?.waiter = waiter;
      _waiters.add(waiter);
      _alarm.by(deadline);
      _reserve();
      connection = await waiter.turn.future;
      if (_isClosing) {
        await _turnedAway(connection);
      }
      _passOnIfLeft(asker, connection);
      now = _passedOn;
    }
    // No future more than needed: under load every query comes this way.
    return connection != null &&
            !connection.isDirty &&
            _isUsable(connection, now)
        ? connection
        : _madeReady(connection, deadline, asker);
  }

  /// The pool has closed before [connection], or a place, could be used.
  Future<void> _turnedAway(PgWireConnection? connection) async {
    if (connection == null) {
      _giveUpPlace();
    } else {
      await _drop(connection);
    }
    _checkOpen();
  }

  /// [connection], or a new one in its place when there is none or it is not
  /// good any more.
  Future<PgWireConnection> _madeReady(
    PgWireConnection? connection,
    int deadline,
    _Asker? asker,
  ) async {
    if (connection != null) {
      if (_isUsable(connection, pgNow())) {
        if (!connection.isDirty) {
          return connection;
        }
        try {
          await connection.reset().timeout(_leftTo(deadline));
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
    return _inTime(_connect(deadline, asker), deadline, asker);
  }

  /// Not less than is left: a timer counts whole milliseconds.
  static Duration _leftTo(int deadline) =>
      Duration(microseconds: deadline - pgNow() + 999);

  /// What [opening] gives, for one that has waited already: until [deadline].
  /// A connection that comes later is for the next that waits.
  Future<PgWireConnection> _inTime(
    Future<PgWireConnection> opening,
    int deadline,
    _Asker? asker,
  ) {
    final given = Completer<PgWireConnection>.sync();
    final timer = Timer(_leftTo(deadline), () {
      given.completeError(_whyNone, StackTrace.empty);
    });
    asker?.timer = timer;
    opening.then<void>(
      (connection) {
        timer.cancel();
        given.isCompleted
            ? giveBack(connection, pgNow(), null)?.ignore()
            : given.complete(connection);
      },
      onError: (Object error, StackTrace stack) {
        timer.cancel();
        if (!given.isCompleted) {
          given.completeError(error, stack);
        }
      },
    );
    return given.future;
  }

  /// Opens a connection in a place that is counted already. One whose first
  /// statements left a cancel on its way is no good to anybody: then another,
  /// until [deadline].
  Future<PgWireConnection> _connect(int deadline, _Asker? asker) async {
    for (var isFirst = true; ; isFirst = false) {
      final connection = PgWireConnection(_settings, _statements);
      _all.add(connection);
      try {
        _checkOpen();
        _opening.add(connection);
        // The first has the whole time, however long its place was waited for.
        await connection.connect(deadline: isFirst ? null : deadline);
        _refusal = null;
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
      } catch (error) {
        if (_isOfServer(error)) {
          _refusal = error;
          _refusedAt = pgNow();
        }
        if (hasNoConnectionLeft(error) &&
            _all.length > 1 &&
            !_isClosing &&
            pgNow() < deadline) {
          // Another is open or opening. Its place is not for the next that
          // waits: the server would refuse that one too.
          _all.remove(connection);
          unawaited(connection.close(force: true));
          _taken--;
          _room = _taken;
          _growsAt = pgNow() + _pause;
          _recovery.by(_growsAt);
          _onFull?.call(_taken, error);
          return _haveInstead(deadline, asker);
        }
        // That cancel may have hit one of them.
        if (!connection.isSpent || _isClosing || pgNow() >= deadline) {
          await _drop(connection);
          rethrow;
        }
      } finally {
        _opening.remove(connection);
      }
      _all.remove(connection);
      unawaited(connection.close(force: true));
    }
  }

  /// Whether [error] of a connection that was opened would meet everybody, and
  /// is not about the work that needed one: its time limit, say.
  static bool _isOfServer(Object error) => error is TimeoutException
      ? error.message == pgConnectTimeout
      : error is IOException || error is pg.PgException;

  /// What those are told that have waited too long: that no connection became
  /// free, or why there is none at all. An older refusal is not why when an
  /// attempt since then has been without an answer for nearly the whole
  /// connect timeout: whoever waits began a moment before it, and gives up
  /// before it does.
  Object get _whyNone {
    if (_all.any((one) => one.isOpen && !_opening.contains(one))) {
      return TimeoutException(pgPoolTimeout, _settings.connectTimeout);
    }
    final late = pgNow() - _settings.connectTimeout.inMicroseconds * 9 ~/ 10;
    final refusal = _refusal;
    if (_opening.any(
      (one) =>
          one.openedAt <= late &&
          (refusal == null || one.openedAt >= _refusedAt),
    )) {
      return TimeoutException(pgConnectTimeout, _settings.connectTimeout);
    }
    return refusal ?? TimeoutException(pgPoolTimeout, _settings.connectTimeout);
  }

  bool _isUsable(PgWireConnection connection, int now) =>
      connection.isOpen &&
      connection.queries < _maxQueries &&
      now - connection.openedAt < _maxAge &&
      connection.used < _maxUse;

  void _checkOpen() {
    if (_isClosing) {
      throw _closing();
    }
  }

  static pg.PgException _closing() =>
      pg.PgException('The pool is closing, cannot open a connection.');

  int _waitedTooLong(int now) {
    var next = never;
    final reason = _whyNone;
    for (final waiting in [_waiters, _readers]) {
      while (waiting.isNotEmpty && waiting.first.deadline <= now) {
        waiting.removeFirst().turn.completeError(reason, StackTrace.empty);
      }
      // All wait equally long, so the first is due first.
      if (waiting.isNotEmpty) {
        next = min(next, waiting.first.deadline);
      }
    }
    _someLeft();
    return next;
  }

  // --- Reads that share a connection --------------------------------------

  /// Whether the statement [sql] may share a connection with others: a plain
  /// read that was short the last time.
  bool mayShare(String sql) {
    final statement = _statements.of(sql);
    return statement.isRead && statement.history.isShort;
  }

  /// A connection for a read that shares it: a free one first, else the one
  /// with the fewest reads. Null when [waitForLine] has to wait for one. Who
  /// takes it gives it back with [leave]. It is [now] ([pgNow]).
  PgLine? takeLine(int now) {
    final ready = takeReady(now);
    if (ready != null) {
      return _begin(ready, now);
    }
    if (_isClosing ||
        _free.isNotEmpty ||
        _taken < _room ||
        _mayGrow ||
        _readers.isNotEmpty) {
      return null;
    }
    return _join(now);
  }

  /// [takeLine], once there is one, within the connect timeout. Work that is
  /// cancelled meanwhile waits no longer, as in [acquire].
  Future<PgLine> waitForLine() => switch (CancellationToken.current) {
    null => _waitForLine(null),
    final token => _whileWanted(token, _waitForLine, leave),
  };

  Future<PgLine> _waitForLine(_Asker? asker) async {
    _checkOpen();
    if (_free.isNotEmpty || _taken < _room || _mayGrow) {
      return _begin(await _acquire(asker), pgNow());
    }
    final deadline = pgDeadline(_settings.connectTimeout);
    final waiter = _Waiter(deadline);
    asker?.waiter = waiter;
    _readers.add(waiter);
    _alarm.by(deadline);
    final connection = await waiter.turn.future;
    if (waiter.line case final line?) {
      return line;
    }
    if (_isClosing) {
      await _turnedAway(connection);
    }
    _passOnIfLeft(asker, connection);
    return _begin(await _madeReady(connection, deadline, asker), pgNow());
  }

  /// One read less in [line].
  void leave(PgLine line) {
    if (--line._users > 0) {
      if (_waiters.isNotEmpty) {
        // Perhaps this line, now that another does not move.
        _reserve();
      }
      _fill();
      return;
    }
    _lines.remove(line);
    if (line.connection.isBusy) {
      // Answers that nobody waits for any more are still to come.
      _ending++;
      unawaited(
        line.connection.quiet.then((_) {
          _ending--;
          _end(line);
        }),
      );
    } else {
      _end(line);
    }
  }

  void _end(PgLine line) {
    // Whoever it was kept free for may have gone, or have another by now.
    if (line._isReserved && _promised < _waiters.length) {
      _promised++;
    }
    line.connection.endSharing();
    giveBack(line.connection, line._since, null)?.ignore();
  }

  PgLine _begin(PgWireConnection connection, int now) {
    final line = PgLine._(
      connection..beginSharing(
        hasRoom: (now) => _hasRoom(connection, now),
        endSooner: (time, now) => _endSooner(connection, time, now),
      ),
      now,
    );
    _lines.add(line);
    // Those first that have waited longer than who needs one alone.
    if (_waiters.firstOrNull case final waiter?) {
      _fill(before: waiter.deadline);
      _reserve();
    }
    _fill();
    return line;
  }

  /// Whether another connection than [stuck] gets on at [now] and has ended its
  /// last statement in less than [time]. That one has begun, or that a
  /// connection went to its next user, says nothing: so it does on a server
  /// that is slow for all. No longer once the pool closes: those that were not
  /// sent would find no other.
  bool _endSooner(PgWireConnection stuck, int time, int now) =>
      !_isClosing &&
      _all.any(
        (other) =>
            !identical(other, stuck) &&
            other.endsWithin(time, now) &&
            other.moves(now),
      );

  /// Whether a read would get on at [now] on another connection than [stuck].
  bool _hasRoom(PgWireConnection stuck, int now) =>
      !_isClosing &&
      (_free.isNotEmpty ||
          _taken < _room ||
          _lines.any(
            (line) =>
                !identical(line.connection, stuck) &&
                line.connection.takesReads &&
                line.connection.moves(now),
          ));

  /// The place of one more read, where the fewest are.
  PgLine? _join(int now) {
    PgLine? best;
    for (final line in _lines) {
      if (!line._isReserved &&
          line._users < (best?._users ?? _settings.sharedReads) &&
          line.connection.takesReads &&
          _isUsable(line.connection, now)) {
        best = line;
      }
    }
    best?._users++;
    return best;
  }

  /// Lets reads that wait join, where there is room; only those that came
  /// [before] somebody else, by the deadline of both.
  void _fill({int before = never}) {
    while (_readers.isNotEmpty && _readers.first.deadline < before) {
      final line = _join(pgNow());
      if (line == null) {
        return;
      }
      (_readers.removeFirst()..line = line).turn.complete(null);
    }
  }

  /// Keeps one line free of new reads for each that waits for a connection of
  /// its own: the one with the fewest. So nobody waits longer than the reads
  /// that were there before.
  ///
  /// A line that does not move, because a read on it waits for a lock for one,
  /// does not count: it stays reserved, and another is as well.
  void _reserve() {
    if (_lines.isEmpty) {
      return;
    }
    if (_waiters.isEmpty) {
      for (final line in _lines) {
        line._isReserved = false;
      }
      _fill();
      return;
    }
    final now = pgNow();
    var reserved = 0;
    var moving = 0;
    for (final line in _lines) {
      if (line._isReserved) {
        reserved++;
        if (line.connection.moves(now)) {
          moving++;
        }
      }
    }
    while (moving < _waiters.length) {
      if (_fewest(now) case final line?) {
        line._isReserved = true;
        reserved++;
        moving++;
      } else if (reserved < _waiters.length) {
        // None that moves: then any, for whenever it does.
        final line = _fewest(null);
        if (line == null) {
          return;
        }
        line._isReserved = true;
        reserved++;
      } else {
        return;
      }
    }
    if (moving > _waiters.length) {
      for (final line in _lines) {
        if (line._isReserved &&
            moving > _waiters.length &&
            line.connection.moves(now)) {
          line._isReserved = false;
          moving--;
        }
      }
      _fill();
    }
  }

  /// The line with the fewest reads that is not reserved yet, of those that
  /// move at [now], or of all.
  PgLine? _fewest(int? now) {
    PgLine? best;
    for (final line in _lines) {
      if (!line._isReserved &&
          line._users < (best?._users ?? _many) &&
          (now == null || line.connection.moves(now))) {
        best = line;
      }
    }
    return best;
  }

  static const int _many = 1 << 30;

  @override
  Future<void> close({bool force = false}) async {
    _isClosing = true;
    _alarm.stop();
    for (final waiting in [_waiters, _readers]) {
      while (waiting.isNotEmpty) {
        waiting.removeFirst().turn.completeError(_closing(), StackTrace.empty);
      }
    }
    _recovery.stop();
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

/// A connection that several reads use at once, as one user of the pool.
final class PgLine {
  PgLine._(this.connection, this._since);

  /// The connection.
  final PgWireConnection connection;
  final int _since;
  int _users = 1;

  /// Whether it takes no more: somebody waits for a connection.
  bool _isReserved = false;
}

/// Work that asks for a connection and may be cancelled before it has one.
final class _Asker {
  /// Rings when its time is up while a connection opens for it.
  Timer? timer;

  /// Where it waits, or did.
  _Waiter? waiter;

  /// Whether it was cancelled, and has been told.
  bool hasLeft = false;

  /// Ends what is still done for it once it [hasLeft]. Nobody hears of that.
  void ensureWaits() {
    if (hasLeft) {
      throw OperationCancelledException(null);
    }
  }
}

/// One that waits for a connection, or for the place to open one (null).
final class _Waiter {
  _Waiter(this.deadline) {
    turn.future.ignore();
  }

  final int deadline;

  /// The line it has joined, if that is what it waited for.
  PgLine? line;
  final Completer<PgWireConnection?> turn = Completer<PgWireConnection?>();
}
