/// What `pg_pool.dart` needs of a connection and of the time, simulated: each
/// thing that takes time ends when the model says so. See README.md.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:math';

/// One world for each order of events that is tried.
World world = World();

final class World {
  int now = 0;
  int connections = 0;
  final List<PgWireConnection> all = <PgWireConnection>[];
  final List<SimTimer> timers = <SimTimer>[];
  final ListQueue<void Function()> _soon = ListQueue<void Function()>();

  /// The deadlines that count without a timer.
  Iterable<int> Function() deadlines = () => const <int>[];

  /// Whether the server refused a connection a moment ago. That this is over
  /// is an event, not a time.
  bool isPaused = false;

  /// Whether the pool has yet to ask again after that, an event as well.
  bool asksAgain = false;

  /// How often it has: a few times, not for ever before one deadline.
  int asked = 0;

  /// What nobody caught.
  final List<Object> uncaught = <Object>[];

  late final Zone zone = Zone.root.fork(
    specification: ZoneSpecification(
      scheduleMicrotask: (_, _, zone, run) =>
          _soon.add(() => zone.runGuarded(run)),
      createTimer: (_, _, zone, wait, run) {
        final timer = zone.run(
          () => SimTimer(now + wait.inMicroseconds, () => zone.runGuarded(run)),
        );
        timers.add(timer);
        return timer;
      },
      handleUncaughtError: (_, _, _, error, stack) =>
          uncaught.add('$error\n$stack'),
    ),
  );

  /// A little later, but before the next deadline: only [ring] reaches one. So
  /// the order of the times is all that counts, and not how far apart they are.
  void _goOn() {
    var step = 1 << 25;
    for (final due in timers.map((one) => one.due).followedBy(deadlines())) {
      if (due > now) {
        step = min(step, (due - now) ~/ 2);
      }
    }
    if (step == 0) {
      throw StateError('Too many events before one deadline.');
    }
    now += step;
  }

  /// Runs [what], and then all that follows without waiting for anything. The
  /// code of an application may call the pool in the middle of that: [then],
  /// once [after] microtasks have run. False when there were not so many.
  bool run(void Function() what, {int? after, void Function()? then}) {
    _goOn();
    return _follow(what, after: after, then: then);
  }

  bool _follow(void Function() what, {int? after, void Function()? then}) {
    zone.runGuarded(what);
    for (var i = 0; _soon.isNotEmpty; i++) {
      if (i == after) {
        zone.runGuarded(then!);
        after = null;
      }
      _soon.removeFirst()();
      if (i > 10000) {
        // It would go round for ever, and no timer would ever ring.
        uncaught.add('one turn never ends');
        _soon.clear();
      }
    }
    return after == null;
  }

  /// Goes to the time of the next timer and rings it.
  void ring() {
    var next = timers.first;
    for (final timer in timers) {
      if (timer.due < next.due) {
        next = timer;
      }
    }
    timers.remove(next);
    if (next.due > now) {
      now = next.due;
    } else {
      // It is late: some other thing came first.
      _goOn();
    }
    _follow(next.ring);
  }
}

final class SimTimer implements Timer {
  SimTimer(this.due, this.ring);

  final int due;
  final void Function() ring;

  /// For whom it is.
  final int by = callerNow;

  @override
  bool get isActive => world.timers.contains(this);
  @override
  int get tick => 0;
  @override
  void cancel() => world.timers.remove(this);
}

/// The caller in whose name something runs.
int get callerNow => (Zone.current[#caller] as int?) ?? -1;

// --- The names pg_pool.dart takes from elsewhere ----------------------------

enum Severity { error, fatal }

final class PgException implements Exception {
  PgException(this.message, {this.severity = Severity.error});

  final String message;
  final Severity severity;

  @override
  String toString() => message;
}

/// What a server without a connection left says.
const String noneLeft = 'No connection left.';

bool hasNoConnectionLeft(Object error) =>
    error is PgException && error.message == noneLeft;

bool endsConnection(Object error) =>
    error is PgException && error.severity == Severity.fatal;

/// How long anybody waits: much longer than all events take together, and much
/// shorter than a connection may live.
const int limit = 1 << 32;

/// The token of the work of a caller, as `foundation/cancellation.dart` has it.
final class CancellationToken {
  static CancellationToken? get current =>
      Zone.current[#token] as CancellationToken?;

  final List<CancellationListener> _listeners = <CancellationListener>[];
  bool isCancelled = false;
  Object? get reason => null;

  CancellationListener onCancel(void Function() callback) {
    final listener = CancellationListener._(
      this,
      Zone.current.bindCallbackGuarded(callback),
    );
    _listeners.add(listener);
    return listener;
  }

  void cancel() {
    isCancelled = true;
    for (final listener in _listeners.toList()) {
      listener._callback();
    }
    _listeners.clear();
  }

  void throwIfCancelled() {
    if (isCancelled) {
      throw OperationCancelledException(null);
    }
  }
}

final class CancellationListener {
  CancellationListener._(this._token, this._callback);

  final CancellationToken _token;
  final void Function() _callback;

  void remove() => _token._listeners.remove(this);
}

final class OperationCancelledException implements Exception {
  OperationCancelledException(this.reason);

  final Object? reason;
}

const String pgPoolTimeout = 'Failed to acquire pool lock.';
const String pgConnectTimeout = 'Failed to acquire connection.';

/// Of `dart:io`; no connection of the model fails with one.
abstract interface class IOException implements Exception {}

abstract interface class PgConnection {}

abstract interface class PgPool {
  Future<T> withConnection<T>(Future<T> Function(PgConnection connection) body);
  Future<void> close({bool force = false});
}

final class PgSettings {
  const PgSettings({required this.maxConnections, required this.sharedReads});

  final int maxConnections;
  final int sharedReads;
  Duration get connectTimeout => const Duration(microseconds: limit);
}

final class PgStatements {
  PgStatement of(String sql) => const PgStatement();
}

final class PgStatement {
  const PgStatement();

  bool get isRead => true;
  PgReadHistory get history => const PgReadHistory();
}

final class PgReadHistory {
  const PgReadHistory();

  static const int longPatience = 50 * 1000;
  bool get isShort => true;
}

// --- The connection ---------------------------------------------------------

/// A read whose connection could not run it any more; it may go elsewhere.
final class NotRun implements Exception {}

final class SimRead {
  final Completer<void> answer = Completer<void>();

  /// Whether its caller has stopped waiting.
  bool isDropped = false;
}

final class PgWireConnection implements PgConnection {
  PgWireConnection(PgSettings settings, PgStatements _)
    : _connectTimeout = settings.connectTimeout {
    world.all.add(this);
  }

  final Duration _connectTimeout;
  final int id = world.connections++;

  int used = 0;
  int queries = 0;
  int openedAt = 0;
  bool isDirty = false;
  bool isSpent = false;
  bool mayHoldLocks = false;
  bool isIdle = true;

  /// Who works on it alone, in the model's own books.
  int? owner;
  bool isRunning = false;
  bool isShut = false;

  Completer<void>? opening;
  Completer<void>? resetting;

  /// For whom [opening] or [resetting] is.
  int by = -1;

  /// Who waits until it is closed.
  final Set<int> closing = <int>{};

  /// Whether it has had a socket.
  bool hasDialled = false;

  bool isSharing = false;
  bool takesNoMore = false;

  /// Whether the read whose turn it is takes long.
  bool isSlow = false;

  /// Whether a cancel for the only read is on its way.
  bool isCancelling = false;

  /// Unanswered, in order.
  List<SimRead> reads = <SimRead>[];
  Completer<void>? _quiet;
  final Completer<void> _closed = Completer<void>();

  bool get isOpen => !isShut;
  bool get isBusy => isRunning || resetting != null || reads.isNotEmpty;
  Future<void> get closed {
    closing.add(callerNow);
    return _closed.future;
  }

  bool get hasClosed => _closed.isCompleted;

  Future<void> connect({int? deadline}) async {
    openedAt = world.now;
    hasDialled = true;
    final waiting = opening = Completer<void>();
    by = callerNow;
    final timer = Zone.current.createTimer(
      deadline == null
          ? _connectTimeout
          : Duration(microseconds: deadline - openedAt),
      () => shut(TimeoutException(pgConnectTimeout)),
    );
    try {
      await waiting.future;
    } catch (error) {
      shut(error);
      rethrow;
    } finally {
      opening = null;
      timer.cancel();
    }
  }

  Future<void> reset() async {
    if (isShut) {
      throw PgException('Connection closed.');
    }
    by = callerNow;
    final waiting = resetting = Completer<void>();
    await waiting.future;
    isDirty = false;
    mayHoldLocks = false;
  }

  Future<void> close({bool force = false}) async {
    closing.add(callerNow);
    if (!force) {
      while (!isShut && isBusy) {
        await quiet;
      }
    }
    shut(PgException('Connection closed.'));
    await closed;
  }

  void shut(Object cause) {
    if (isShut) {
      return;
    }
    isShut = true;
    isRunning = false;
    if (!hasDialled) {
      gone();
    }
    if (opening case final waiting? when !waiting.isCompleted) {
      waiting.completeError(cause);
    }
    if (resetting case final waiting?) {
      resetting = null;
      waiting.completeError(cause);
    }
    takesNoMore = true;
    isCancelling = false;
    final lost = reads;
    reads = <SimRead>[];
    for (final read in lost) {
      if (!read.isDropped) {
        read.answer.completeError(
          identical(read, lost.first) ? cause : NotRun(),
        );
      }
    }
    _tellQuiet();
  }

  /// The socket is gone as well.
  void gone() => _closed.complete();

  // Reads that share it.

  /// The model has no slow read stopped for others, so nobody asks these.
  void beginSharing({
    required bool Function(int now) hasRoom,
    required bool Function(int time, int now) endSooner,
  }) {
    if (isBusy || isDirty) {
      throw StateError('Shared while it has a user.');
    }
    isSharing = true;
    takesNoMore = false;
  }

  void endSharing() {
    if (isBusy) {
      throw StateError('Reads are on their way.');
    }
    isSharing = false;
  }

  bool get takesReads =>
      isOpen && !isSpent && !isDirty && isSharing && !takesNoMore;

  bool moves(int now) => reads.isEmpty || !isSlow;
  bool endsWithin(int time, int now) => false;

  Future<void> get quiet =>
      isBusy ? (_quiet ??= Completer<void>()).future : Future<void>.value();

  void _tellQuiet() {
    if (!isBusy) {
      _quiet?.complete();
      _quiet = null;
    }
  }

  SimRead read() {
    final read = SimRead();
    if (isShut || takesNoMore) {
      read.answer.completeError(NotRun());
    } else {
      reads.add(read);
    }
    return read;
  }

  /// The first is answered.
  void answer() {
    final read = reads.removeAt(0);
    isSlow = false;
    if (!read.isDropped) {
      read.answer.complete();
    }
    if (reads.isEmpty) {
      takesNoMore = false;
    }
    _tellQuiet();
  }

  /// The time of [read] is over, and it was sent together with others: its
  /// answer still comes. Those behind it go elsewhere, unless they [wereSent].
  void late(SimRead read, {required bool wereSent}) {
    if (wereSent || identical(read, reads.first)) {
      read.isDropped = true;
      takesNoMore = true;
      if (!wereSent) {
        _sendAway();
      }
    } else {
      reads.remove(read);
    }
    read.answer.completeError(TimeoutException('The read ran out of time.'));
    _tellQuiet();
  }

  /// The time of the first read is over, and it alone was sent: the server is
  /// asked to cancel it, and its caller waits for what comes of that.
  void cancel() {
    isCancelling = true;
    takesNoMore = true;
    _sendAway();
  }

  void _sendAway() {
    final waiting = reads.sublist(1);
    reads = [reads.first];
    for (final other in waiting) {
      if (!other.isDropped) {
        other.answer.completeError(NotRun());
      }
    }
  }

  /// The cancel has stopped the read, or came [tooLate]: then it may still hit
  /// what is sent next.
  void cancelled({required bool tooLate}) {
    isCancelling = false;
    if (tooLate) {
      isSpent = true;
    } else {
      final read = reads.single..isDropped = true;
      read.answer.completeError(TimeoutException('The read ran out of time.'));
    }
    answer();
  }

  /// A statement that ran alone is over.
  void ended() {
    isRunning = false;
    _tellQuiet();
  }
}
