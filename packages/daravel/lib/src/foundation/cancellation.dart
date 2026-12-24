import 'dart:async';

import 'package:meta/meta.dart';

import 'exceptions.dart';

/// Cooperative cancellation of a unit of work, such as one attempt of a
/// queued job.
///
/// Dart cannot stop a running `Future`: work that has been given up (a job
/// past its timeout) keeps running until it returns. The token marks that
/// work as given up, and code that reaches a point of no return checks it:
/// `DB.transaction` rolls back instead of committing when the
/// token of its zone is cancelled, and a query, a `Cache.lock` or a dispatch
/// to a queue does not start, so a handler that outlived its timeout cannot
/// write after the job was released or recorded as failed. What must run
/// all the same goes through [uncancellable].
///
/// [run] makes a token [current] for everything its body starts, across
/// `await`s and timers. Work that waits (a lock, a queue) can give up as
/// soon as the token is cancelled, rather than at its own timeout: through
/// [whenCancelled], or [onCancel] when the wait may end first.
final class CancellationToken {
  /// A token that is not cancelled yet.
  CancellationToken();

  static final Object _key = Object();

  /// The token of the current zone, or null outside [run].
  static CancellationToken? get current =>
      Zone.current[_key] as CancellationToken?;

  static final Object _spared = Object();

  /// Where a zone says, with true, that its work can be given up without a
  /// token: the body of a `DB.transaction` past its timeout.
  @internal
  static final Object limitKey = Object();

  /// The zone that [uncancellable] was called in, for work inside it that no
  /// [run] made cancellable again: spared as well when the work around it is
  /// given up without a token ([limitKey]).
  @internal
  static Zone? get uncancellableFrom => Zone.current[_spared] as Zone?;

  static final Stopwatch _clock = Stopwatch()..start();

  bool _cancelled = false;
  Object? _reason;

  /// When the work must have ended, in microseconds on [_clock], and what
  /// [reason] is then.
  int? _deadline;
  Object? _deadlineReason;
  void Function()? _onPassed;
  bool _expired = false;

  /// The token of the work around this one ([follow]).
  CancellationToken? _outer;
  CancellationListener? _following;

  /// Made for the first caller of [whenCancelled]: nothing for a token
  /// nobody waits on.
  Completer<void>? _whenCancelled;

  /// Made for the first listener of [onCancel], let go by [cancel].
  Set<CancellationListener>? _listeners;

  /// Whether [cancel] was called.
  bool get isCancelled => _cancelled;

  /// Why the work was cancelled.
  Object? get reason => _reason;

  /// Gives the work [after] from now: once that has passed, the next check
  /// ([throwIfCancelled]) cancels the token because of [reason], and a
  /// query is stopped at that moment ([remaining]). No timer: who made the
  /// token still cancels it. [onPassed], when given, is called in place of
  /// the cancel, and cancels the token itself.
  @internal
  void expireIn(Duration after, Object? reason, {void Function()? onPassed}) {
    _deadline = _clock.elapsedMicroseconds + after.inMicroseconds;
    _deadlineReason = reason;
    _onPassed = onPassed;
  }

  /// Takes the time limit away: the work ended within it, and what it left
  /// behind (a stream, a timer) has none.
  @internal
  void disarm() => _deadline = null;

  /// Whether the time of [expireIn] ran out, by this token's own check.
  @internal
  bool get expired => _expired;

  /// How long the work may still take, for a call that takes a time limit
  /// of its own: the time left until the timeout of the job or, with
  /// `HTTP_CANCEL_ON_TIMEOUT=enforce`, of the request. Null when nothing
  /// limits it; never below zero. In whole milliseconds, rounded up, as
  /// timers count: one for this long does not fire before the time is up.
  Duration? get remaining {
    final deadline = _deadline;
    final outer = _outer?.remaining;
    if (deadline == null) {
      return outer;
    }
    final left = deadline - _clock.elapsedMicroseconds;
    final own = left <= 0
        ? Duration.zero
        : Duration(milliseconds: (left / 1000).ceil());
    return outer != null && outer < own ? outer : own;
  }

  /// Is cancelled when [outer] is, and has no more time than it, until
  /// [unfollow].
  @internal
  void follow(CancellationToken outer) {
    _outer = outer;
    if (outer.isCancelled) {
      cancel(outer.reason); // Now, not in a microtask.
    } else {
      _following = outer.onCancel(() => cancel(outer.reason));
    }
  }

  /// Ends [follow]: this work has ended.
  @internal
  void unfollow() {
    _following?.remove();
    _following = _outer = null;
  }

  /// Marks the work as given up; later checks throw.
  void cancel([Object? reason]) {
    if (_cancelled) {
      return;
    }
    _cancelled = true;
    _reason = reason;
    _whenCancelled?.complete();
    final listeners = _listeners;
    _listeners = null;
    if (listeners != null) {
      for (final listener in listeners) {
        listener._call();
      }
    }
  }

  /// Completes once [cancel] is called, at once for a token that already
  /// is; the same future for every caller.
  ///
  /// What waits on it is held by the token until it is cancelled, or no
  /// longer used. A wait that may end first, many times over the life of a
  /// token (a loop that takes a lock), uses [onCancel] and removes its
  /// listener when it ends.
  Future<void> get whenCancelled {
    final completer = _whenCancelled ??= Completer<void>();
    if (_cancelled && !completer.isCompleted) {
      completer.complete();
    }
    return completer.future;
  }

  /// Calls [callback] once when [cancel] is called, until the listener is
  /// removed.
  ///
  /// [cancel] calls the listeners in the order they came, each in the zone
  /// it was added in: one that throws has its error go to that zone, and
  /// the others are still called. It then lets them go. On a token already
  /// cancelled, [callback] is called in a microtask, not inside [onCancel].
  CancellationListener onCancel(void Function() callback) {
    final listener = CancellationListener._(
      this,
      Zone.current.bindCallbackGuarded(callback),
    );
    if (_cancelled) {
      scheduleMicrotask(listener._call);
    } else {
      (_listeners ??= <CancellationListener>{}).add(listener);
    }
    return listener;
  }

  /// How many listeners of [onCancel] the token holds.
  @visibleForTesting
  int get listenerCount => _listeners?.length ?? 0;

  /// Throws [OperationCancelledException] once [cancel] was called, or the
  /// time the work was given has run out.
  void throwIfCancelled() {
    if (!_cancelled) {
      _checkTime();
    }
    if (_cancelled) {
      throw OperationCancelledException(_reason);
    }
  }

  void _checkTime() {
    _outer?._checkTime();
    final deadline = _deadline;
    if (deadline != null &&
        !_cancelled &&
        _clock.elapsedMicroseconds >= deadline) {
      _expired = true;
      final onPassed = _onPassed;
      onPassed == null ? cancel(_deadlineReason) : onPassed();
    }
  }

  /// Runs [body] with this token as [current].
  R run<R>(R Function() body) =>
      runZoned(body, zoneValues: <Object?, Object?>{_key: this, _spared: null});

  /// Runs [body] with no [current] token: for what cancelled work must still
  /// do, or the cancel does harm. A `DB.transaction` around it that was given
  /// up does not stop its queries on another connection either. Giving back a lock, undoing half a change,
  /// and work whose result others wait for run to their end this way.
  ///
  /// ```dart
  /// try {
  ///   await upload(file);
  /// } on Object {
  ///   await CancellationToken.uncancellable(() => row.delete());
  ///   rethrow;
  /// }
  /// ```
  ///
  /// Keep [body] short: nothing stops it. For several steps that belong
  /// together, [unbroken] first asks whether the work is still wanted.
  static R uncancellable<R>(R Function() body) {
    final values = uncancellableValues;
    return values == null ? body() : runZoned(body, zoneValues: values);
  }

  /// What the zone of [uncancellable] holds, for a zone that is made for
  /// something else too; null where nothing can be cancelled.
  @internal
  static Map<Object?, Object?>? get uncancellableValues =>
      current == null && Zone.current[limitKey] != true
      ? null
      : {_key: null, _spared: Zone.current};

  /// Runs [steps] to their end once they have begun: for steps that do harm
  /// when only the first of them happen, such as taking the old roles away
  /// and giving the new ones. Work already cancelled throws
  /// [OperationCancelledException] and does none of them; a cancel that
  /// comes later no longer stops them, as in [uncancellable].
  ///
  /// ```dart
  /// final order = await Order.query().findOrFail(id); // May be cancelled.
  /// await CancellationToken.unbroken(() async {
  ///   await gateway.capture(order.payment);
  ///   await order.update({'paid': true});
  /// });
  /// ```
  ///
  /// It is no transaction: a step that fails leaves those before it done.
  /// What can wait or read on its own stays outside. Open a transaction the
  /// steps need inside [steps]: one around this call rolls back at the
  /// cancel, and takes what the steps write to it, while they go on.
  static R unbroken<R>(R Function() steps) {
    current?.throwIfCancelled();
    return uncancellable(steps);
  }
}

/// A callback of [CancellationToken.onCancel].
final class CancellationListener {
  CancellationListener._(this._token, this._callback);

  final CancellationToken _token;
  void Function()? _callback;

  /// Stops the callback from being called, and lets the token forget it:
  /// for a wait that ended before the token was cancelled. Removing it
  /// again, or once called, does nothing.
  void remove() {
    _callback = null;
    _token._listeners?.remove(this);
  }

  void _call() {
    final callback = _callback;
    _callback = null;
    callback?.call();
  }
}

/// Thrown by [CancellationToken.throwIfCancelled]: the work was given up,
/// and what it was about to do (run a query, commit a transaction) did not
/// happen.
final class OperationCancelledException extends DaravelException {
  /// The work was cancelled because of [reason].
  OperationCancelledException(this.reason)
    : super(
        'The operation was cancelled${reason == null ? '' : ': $reason'}; '
        'its next step did not run.',
      );

  /// What [CancellationToken.cancel] was given.
  final Object? reason;
}
