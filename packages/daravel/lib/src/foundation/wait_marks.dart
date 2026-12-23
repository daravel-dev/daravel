import 'container.dart';

/// What a request waits on, as `http_request_timeouts_total{waiting_on}`
/// names it. In the order it is reported when several are open at once: a
/// sync job, an after-commit callback and a lock run queries of their own,
/// and a transaction is open around the queries of its body, so the kind
/// that says most comes first.
enum WaitKind {
  /// A job the `sync` queue runs inside the request.
  syncJob('sync_job'),

  /// The callbacks of a transaction that has committed.
  afterCommit('after_commit'),

  /// `Lock.block`, until it has the lock.
  lock('lock'),

  /// A query, with its wait for a connection of the pool.
  query('query'),

  /// An outgoing request of the HTTP client, with its retries.
  http('http'),

  /// `DB.transaction`: its body between two queries, or its BEGIN, COMMIT
  /// or ROLLBACK.
  transaction('transaction');

  const WaitKind(this.label);

  /// The metric's label value.
  final String label;
}

/// One open wait of a request, kept on its [Scope] so that a request past
/// its timeout can be reported with what it waits on.
///
/// Every query of a request opens and ends one, so both are a few field
/// writes: a linked list, no map and no timer. On the scope, whose zone the
/// request runs in anyway: a zone of its own for the marks was 3% of the
/// CPU of a plain route.
final class WaitMark {
  WaitMark._(this._scope, this.kind, this.name, this._since, this._previous);

  static final Stopwatch _clock = Stopwatch()..start();

  /// Opens a wait on [name] (a connection, a host, a lock: never SQL or a
  /// URL, since it is logged) in the scope of the current zone; null, and
  /// nothing to end, outside one.
  static WaitMark? enter(WaitKind kind, String name) {
    final scope = Scope.current;
    if (scope == null) {
      return null;
    }
    final last = scope.lastWait;
    final mark = WaitMark._(
      scope,
      kind,
      name,
      _clock.elapsedMicroseconds,
      last,
    );
    last?._next = mark;
    return scope.lastWait = mark;
  }

  /// The open wait of [scope] that says most about where its work is: the
  /// first kind of [WaitKind] that is open, and the oldest of that kind.
  /// Null when none is: the work computes, or waits on something else.
  static WaitMark? telling(Scope? scope) {
    WaitMark? found;
    for (var mark = scope?.lastWait; mark != null; mark = mark._previous) {
      // `<=`: the list runs from the newest to the oldest.
      if (found == null || mark.kind.index <= found.kind.index) {
        found = mark;
      }
    }
    return found;
  }

  final Scope _scope;

  /// What is waited on.
  final WaitKind kind;

  /// Which one: the connection, host, lock or job.
  final String name;

  /// Microseconds on [_clock].
  final int _since;
  WaitMark? _previous;
  WaitMark? _next;

  /// How long the wait has been open.
  Duration get waited =>
      Duration(microseconds: _clock.elapsedMicroseconds - _since);

  /// Ends the wait; called once.
  void leave() {
    final previous = _previous;
    final next = _next;
    previous?._next = next;
    if (next == null) {
      _scope.lastWait = previous;
    } else {
      next._previous = previous;
    }
  }
}
