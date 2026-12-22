import 'dart:async';

import 'container.dart';

/// The timers that extend a lock while what it guards runs (a computation of
/// the cache, an idempotent request), for one application: bound in its
/// container at boot, stopped when it shuts down.
///
/// What a lock guards may never end, and one timer left keeps the isolate,
/// and so the process, running after the server has stopped. A lock no
/// longer extended ends with its time to live.
final class LockExtensions {
  final Set<Timer> _running = <Timer>{};
  bool _stopped = false;

  /// Calls [tick] every [every], as [Timer.periodic], until the timer is
  /// cancelled or the application of the current zone shuts down.
  static Timer periodic(Duration every, void Function(Timer timer) tick) {
    final all = Container.currentOrNull?.tryMake<LockExtensions>();
    final timer = _Extension(all, every, tick);
    if (all != null) {
      all._stopped ? timer.cancel() : all._running.add(timer);
    }
    return timer;
  }

  /// Cancels every timer, and each one made from now on.
  void stop() {
    _stopped = true;
    for (final timer in _running.toList()) {
      timer.cancel();
    }
  }
}

final class _Extension implements Timer {
  _Extension(this._all, Duration every, void Function(Timer timer) tick) {
    _timer = Timer.periodic(every, (_) => tick(this));
  }

  final LockExtensions? _all;
  late final Timer _timer;

  @override
  bool get isActive => _timer.isActive;

  @override
  int get tick => _timer.tick;

  @override
  void cancel() {
    _timer.cancel();
    _all?._running.remove(this);
  }
}
