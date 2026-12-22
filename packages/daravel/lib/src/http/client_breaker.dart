import '../foundation/clock.dart';
import 'client.dart';

/// What `PendingRequest.breaker` was given.
typedef BreakerSettings = ({
  String? service,
  int failures,
  double share,
  Duration within,
  Duration coolDown,
  int? maxConcurrent,
});

/// Whether a service is called.
enum BreakerState {
  /// It is.
  closed('closed'),

  /// It is not, until the cool-down has passed.
  open('open'),

  /// One call finds out whether it answers again.
  halfOpen('half_open');

  const BreakerState(this.label);

  /// The metric's label value.
  final String label;
}

/// The breakers of one isolate, by service.
final class HttpBreakers {
  /// Hears each change of a service's state, with a message for the log.
  void Function(String service, BreakerState state, String message)? onChange;

  /// Hears each refused call.
  void Function(HttpBreakerException refusal)? onRefused;

  /// Services called within their window, or not closed. With the host as
  /// the service users may choose the names (webhooks), so [_sweep] drops
  /// the others.
  final Map<String, _Breaker> _all = {};
  int _sweepAt = _minSweep;
  static const int _minSweep = 1000;

  /// How many services are remembered.
  int get length => _all.length;

  /// Forgets every service.
  void clear() => _all.clear();

  /// Lets a try to [url] through, or throws [HttpBreakerException].
  BreakerTry enter(Uri url, BreakerSettings settings) {
    // Not `authority`, which holds the user and password.
    final service = settings.service ?? '${url.host}:${url.port}';
    final now = Clock.now();
    if (_all.length >= _sweepAt) {
      _sweep(now);
    }
    final breaker = _all[service] ??= _Breaker(service);
    final left = breaker.left(now);
    if (left != null) {
      _refuse(HttpBreakerException(service, left));
    }
    final max = settings.maxConcurrent;
    if (max != null && breaker.running >= max) {
      _refuse(HttpBreakerException(service, _soon, isFull: true));
    }
    if (breaker.state == BreakerState.open) {
      _change(breaker, BreakerState.halfOpen, 'one call tries it again');
    }
    breaker.running++;
    return BreakerTry._(this, breaker, settings);
  }

  /// How long a try must have run for the service to answer for it when the
  /// deadline of the request or job that made it cut it off: such a try may
  /// also have had only a moment left. Without this a service that hangs
  /// would never open the breaker while the request's timeout is no longer
  /// than the call's, as by default (30 s both).
  static const Duration answerable = Duration(seconds: 10);

  /// When to come back if that hangs on a call that is running.
  static const Duration _soon = Duration(seconds: 1);

  Never _refuse(HttpBreakerException refusal) {
    onRefused?.call(refusal);
    throw refusal;
  }

  void _change(_Breaker breaker, BreakerState state, String why) {
    breaker
      ..state = state
      ..changes += 1
      ..slots.clear()
      ..failingSince = null;
    onChange?.call(
      breaker.service,
      state,
      'HTTP service [${breaker.service}] is ${state.label}: $why',
    );
  }

  void _open(_Breaker breaker, BreakerSettings settings, String why) {
    breaker
      ..openedAt = Clock.now()
      ..coolDown = settings.coolDown;
    _change(
      breaker,
      BreakerState.open,
      '$why; not called for ${_text(settings.coolDown)}',
    );
  }

  /// Drops what nobody asks for any more: the counts out of their window,
  /// and a service that stayed failed for ten cool-downs without a call to
  /// try it (one still called is not closed without that try). Twice as
  /// many services are let in before the next sweep if most of them stay.
  void _sweep(DateTime now) {
    for (final breaker in _all.values.toList()) {
      if (breaker.state != BreakerState.closed &&
          breaker.running == 0 &&
          now.difference(breaker.openedAt) >= breaker.coolDown * 10) {
        _change(breaker, BreakerState.closed, 'not called since');
      }
      breaker.forget(now);
      _dropIdle(breaker);
    }
    _sweepAt = _all.length * 2 < _minSweep ? _minSweep : _all.length * 2;
  }

  void _dropIdle(_Breaker breaker) {
    if (breaker.running == 0 &&
        breaker.state == BreakerState.closed &&
        breaker.slots.isEmpty &&
        identical(_all[breaker.service], breaker)) {
      _all.remove(breaker.service);
    }
  }
}

final class _Breaker {
  _Breaker(this.service);

  final String service;
  BreakerState state = BreakerState.closed;

  /// Counts the changes of [state]: a try that began before the last one
  /// says nothing about the state now.
  int changes = 0;

  /// The tries running.
  int running = 0;

  /// While half open: whether the one call is running.
  bool probing = false;

  /// While closed: the tries that finished within the window, oldest slot
  /// first, however many tries there are. The window is [slotCount] slots
  /// and the current one, so never shorter than was asked for.
  final List<_Slot> slots = [];
  static const int slotCount = 10;

  /// When the first of the failures since the last success was.
  DateTime? failingSince;

  /// The length of a slot in microseconds, set by the first try counted:
  /// slots of two lengths could not be compared.
  int slotLength = 1;

  /// While open: since when, and for how long.
  DateTime openedAt = DateTime(0);
  Duration coolDown = Duration.zero;

  /// How long calls are refused, or null when one may go through.
  Duration? left(DateTime now) {
    switch (state) {
      case BreakerState.closed:
        return null;
      case BreakerState.halfOpen:
        return probing ? HttpBreakers._soon : null;
      case BreakerState.open:
        final since = now.difference(openedAt);
        // A clock set back must not keep the service away.
        return since.isNegative || since >= coolDown ? null : coolDown - since;
    }
  }

  int _slotAt(DateTime now) => now.microsecondsSinceEpoch ~/ slotLength;

  /// Forgets the slots out of the window, and those of a time to come (a
  /// clock set back).
  void forget(DateTime now) {
    final current = _slotAt(now);
    slots.removeWhere(
      (slot) => slot.number > current || slot.number < current - slotCount,
    );
  }

  /// Counts a try that finished [now].
  void count(DateTime now, BreakerSettings settings, {required bool failed}) {
    forget(now);
    if (slots.isEmpty) {
      final length = settings.within.inMicroseconds ~/ slotCount;
      slotLength = length < 1 ? 1 : length;
    }
    final number = _slotAt(now);
    if (slots.isEmpty || slots.last.number != number) {
      slots.add(_Slot(number));
    }
    final slot = slots.last..finished += 1;
    if (failed) {
      slot
        ..failed += 1
        ..failedLast += 1;
      failingSince ??= now;
    } else {
      slot.failedLast = 0;
      failingSince = null;
    }
  }

  /// The tries counted that say the service is down, or null: enough
  /// failures, and a large enough share of the tries, over the last two
  /// slots or any longer time up to the whole window; or enough failures
  /// and no success for as long as two slots.
  ///
  /// Not the whole window alone: the successes of a busy minute would keep
  /// a service that died closed for half of the next, or all of it when
  /// few calls still finish. Not one slot alone: a short burst at its start
  /// would open a busy service. The failures in a row are for one caller
  /// after another: a slot that also holds old successes hides theirs.
  ({int failed, int finished})? down(DateTime now, BreakerSettings settings) {
    final since = failingSince;
    if (since != null &&
        now.difference(since).inMicroseconds >= 2 * slotLength) {
      var row = 0;
      for (final slot in slots.reversed) {
        row += slot.failedLast;
        if (slot.failedLast < slot.finished) {
          break; // A success.
        }
      }
      if (row >= settings.failures) {
        return (failed: row, finished: row);
      }
    }
    var failed = 0, finished = 0;
    for (var i = slots.length - 1; i >= 0; i--) {
      failed += slots[i].failed;
      finished += slots[i].finished;
      final older = i == 0 ? null : slots[i - 1].number;
      if ((older == null || older < slots.last.number - 1) &&
          failed >= settings.failures &&
          failed >= settings.share * finished) {
        return (failed: failed, finished: finished);
      }
    }
    return null;
  }
}

/// The tries that finished in one part of the window.
final class _Slot {
  _Slot(this.number);

  final int number;
  int finished = 0;
  int failed = 0;

  /// The failures since the last success in it.
  int failedLast = 0;
}

/// One try that was let through.
final class BreakerTry {
  BreakerTry._(this._breakers, this._breaker, this._settings)
    : _changes = _breaker.changes {
    _breaker.probing = _breaker.state == BreakerState.halfOpen;
  }

  final HttpBreakers _breakers;
  final _Breaker _breaker;
  final BreakerSettings _settings;
  final int _changes;
  final DateTime _began = Clock.now();
  bool _left = false;
  bool _excused = false;
  bool _cutOff = false;

  /// Whether another try may follow this one.
  bool get mayFollow => _breaker.state == BreakerState.closed;

  /// The error to come is not the service's: a disk or an attachment, which
  /// may be behind a connection of its own.
  void excuse() => _excused = true;

  /// The deadline of the work that made the try cut it off: a failure of
  /// the service once it had [HttpBreakers.answerable] to answer.
  void cutOff() =>
      _cutOff = Clock.now().difference(_began) >= HttpBreakers.answerable;

  /// The try ended with [response] or [error], or with neither: something
  /// else failed, or the work it belongs to was cancelled, which tells
  /// nothing about the service unless it was [cutOff] late. Only the first
  /// call counts.
  void leave(ClientResponse? response, ConnectionException? error) {
    if (_left) {
      return;
    }
    _left = true;
    final breaker = _breaker..running -= 1;
    if (_changes == breaker.changes) {
      final failure = switch ((response, error)) {
        _ when _excused => null,
        _ when _cutOff => 'no answer before the deadline of its caller',
        (_, final error?) => error.isTimeout ? 'timeout' : 'connection error',
        (final response?, _) when response.serverError =>
          'HTTP ${response.status}',
        _ => null,
      };
      if (breaker.state == BreakerState.halfOpen) {
        breaker.probing = false;
        if (failure != null) {
          _breakers._open(breaker, _settings, 'it failed again ($failure)');
        } else if (response != null) {
          _breakers._change(breaker, BreakerState.closed, 'it answered');
        }
      } else if (failure != null || response != null) {
        final now = Clock.now();
        breaker.count(now, _settings, failed: failure != null);
        final down = failure == null ? null : breaker.down(now, _settings);
        if (down != null) {
          _breakers._open(
            breaker,
            _settings,
            '${down.failed} of the last ${down.finished} calls failed '
            '(last: $failure)',
          );
        }
      }
    }
    _breakers._dropIdle(breaker);
  }
}

String _text(Duration duration) => duration.inMilliseconds % 1000 == 0
    ? '${duration.inSeconds}s'
    : '${duration.inMilliseconds}ms';
