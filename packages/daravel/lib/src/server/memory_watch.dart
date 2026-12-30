import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:meta/meta.dart';

import '../foundation/processors.dart';
import '../http/server_engine.dart';
import '../logging/logger.dart';

/// What a [MemoryWatch] reads, and how often; a test puts its own in
/// [current].
@internal
class MemoryProbe {
  /// Reads this process and its cgroup.
  const MemoryProbe();

  /// The one every watch of this isolate uses.
  static MemoryProbe current = const MemoryProbe();

  /// The time between two readings.
  Duration get every => const Duration(seconds: 5);

  /// How long a process has served before it may be restarted for memory:
  /// one that needs more than its limit from the start would otherwise
  /// restart for ever, which is worse than running close to the limit.
  Duration get minUptime => const Duration(minutes: 5);

  /// The memory in use and the limit; null when there is none.
  MemoryUse? read() => readMemoryUse();

  /// The bytes process [pid] holds itself.
  int heldBy(int pid) => readHeldMemory(pid);

  /// Collects the garbage of this process.
  void collect() => collectGarbage();
}

/// Watches the memory of the server against its cgroup's limit, at which
/// the kernel kills every isolate and every request in flight
/// ([MemoryThresholds]).
///
/// It acts on what lasts: [_readings] readings in a row over a threshold.
/// Before a restart, and before readiness fails, it collects garbage and
/// reads again, since Dart lets garbage lie until its heap has grown enough
/// and knows nothing of the limit. For a warning alone it does not: a
/// collection stops the isolates.
@internal
final class MemoryWatch {
  /// Watches for [thresholds]; [restart] replaces what holds the memory.
  MemoryWatch({
    required this.thresholds,
    required this.logger,
    required this.restart,
    this.setReady,
    this.cannotRestart,
    this.collect,
    this.children = _none,
  });

  /// When it warns and when it restarts.
  final MemoryThresholds thresholds;

  /// Where it warns.
  final Logger logger;

  /// Drains and replaces the server, or one process of it. Nothing is read
  /// until it completes.
  final Future<void> Function() restart;

  /// Makes readiness fail (false) and pass again (true); null where that is
  /// not offered (the processes of `APP_PROCESSES`).
  final void Function(bool ready)? setReady;

  /// Why [restart] cannot run now, or null: the same text for the same
  /// reason, which is logged once.
  final String? Function()? cannotRestart;

  /// Makes the other processes of the server collect their garbage.
  final void Function()? collect;

  /// The other processes of the server.
  final Iterable<int> Function() children;

  static Iterable<int> _none() => const [];

  /// Readings in a row over a threshold before anything is done.
  static const int _readings = 5;

  /// The reading of those after which garbage is collected: what the last
  /// ones still see is in use.
  static const int _collectAt = 3;

  /// Readings from the first threshold on after which the restart comes when
  /// readiness fails, also below its own threshold: with no requests the
  /// memory need not grow to it, and the instance would stay out of rotation.
  static const int _failingReadings = 16;

  /// Percentage points under the first threshold at which it is over.
  static const int _slack = 5;

  final MemoryProbe _probe = MemoryProbe.current;
  final Stopwatch _uptime = Stopwatch();
  final Stopwatch _collected = Stopwatch();
  Timer? _timer;
  int _high = 0;
  int _over = 0;
  int _critical = 0;
  int _failing = 0;
  bool _ready = true;
  bool _warned = false;
  bool _restarting = false;
  bool _limited = false;
  String? _kept;

  /// Starts reading; does nothing without a threshold. The first reading
  /// comes after [MemoryProbe.every]: it takes a dozen files, and the server
  /// that calls this has not answered anybody yet. Without a limit (the
  /// machine's own memory is none: others use it too) it is the only one.
  void start() {
    if (thresholds.first == null) {
      return;
    }
    _uptime.start();
    _timer ??= Timer.periodic(_probe.every, (_) => _check());
  }

  /// Stops reading.
  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  void _check() {
    if (_restarting) {
      return;
    }
    final use = _probe.read();
    _limited = _limited || use != null;
    if (!_limited) {
      stop();
      return;
    }
    final percent = use == null ? 0 : use.used * 100 / use.limit;
    final first = thresholds.first!;
    final restartAt = thresholds.restartPercent;
    if (percent >= first) {
      _high++;
    } else if (!_warned || percent < first - _slack) {
      _high = 0;
    }
    if (use == null || _high == 0) {
      _calm();
      return;
    }
    if (_high >= _readings && !_warned) {
      _warned = true;
      if (thresholds.warnPercent != null) {
        logger.warning(
          'Memory: ${_describe(use)}. At the limit the kernel kills the '
          'server with every request in flight. Raise the limit or lower '
          'APP_ISOLATES, APP_PROCESSES or DB_POOL_SIZE'
          '${restartAt == null ? '; with SERVER_MEMORY_RESTART_PERCENT the server drains and restarts before it' : ''}.',
        );
      }
    }
    if (restartAt == null) {
      return;
    }
    // Only readings that a restart can follow count towards one, and towards
    // the collection before it.
    final kept = _whyNot(use);
    final over = percent >= restartAt;
    _over = over ? _over + 1 : 0;
    _critical = over && kept == null ? _critical + 1 : 0;
    _failing = thresholds.failReadiness && setReady != null && kept == null
        ? _failing + 1
        : 0;
    if (_critical == _collectAt || _failing == _collectAt) {
      _collect();
    }
    _setReady(_failing < _readings);
    if (kept != null && _over >= _readings && kept != _kept) {
      _kept = kept;
      logger.warning('Memory: ${_describe(use)}, but no restart: $kept.');
    }
    if (_critical < _readings && _failing < _failingReadings) {
      return;
    }
    logger.warning(
      'Memory: ${_describe(use)}; draining for a restart before the kernel '
      'kills the server.',
    );
    unawaited(_restart());
  }

  Future<void> _restart() async {
    _restarting = true;
    try {
      await restart();
    } on Object catch (error, stackTrace) {
      logger.error(
        'The restart for memory failed',
        error: error,
        stackTrace: stackTrace,
      );
    }
    _restarting = false;
    _critical = 0;
  }

  /// The memory is down again.
  void _calm() {
    _high = _over = _critical = _failing = 0;
    _kept = null;
    _setReady(true);
    if (_warned) {
      _warned = false;
      logger.info('Memory: back under ${thresholds.first! - _slack}%.');
    }
  }

  void _setReady(bool ready) {
    if (ready != _ready) {
      _ready = ready;
      setReady?.call(ready);
    }
  }

  /// Why a restart would not help, or null.
  String? _whyNot(MemoryUse use) {
    if (_uptime.elapsed < _probe.minUptime) {
      return 'the server started less than ${_probe.minUptime.inMinutes} '
          'minutes ago, so the limit looks too small for it';
    }
    // First what lasts: while a process of the server comes and goes, so does
    // what the server holds.
    final cannot = cannotRestart?.call();
    if (cannot != null) {
      return cannot;
    }
    // Another program in the container, or a file system in memory.
    return _held() * 2 < use.used
        ? 'the server itself holds less than half of it'
        : null;
  }

  int _held() => [
    pid,
    ...children(),
  ].fold(0, (sum, process) => sum + _probe.heldBy(process));

  void _collect() {
    if (_collected.isRunning &&
        _collected.elapsed < const Duration(minutes: 1)) {
      return;
    }
    _collected
      ..reset()
      ..start();
    _probe.collect();
    collect?.call();
  }

  String _describe(MemoryUse use) {
    String mib(int bytes) => '${bytes ~/ (1024 * 1024)} MiB';
    return '${use.used * 100 ~/ use.limit}% of the ${mib(use.limit)} limit in '
        'use (${mib(use.used)} without the page cache, ${mib(_held())} of it '
        "the server's)";
  }
}

/// Collects the garbage of this process, that of all its isolates, which
/// wait meanwhile: about 200 ms for a heap of 500 MiB.
///
/// Dart has no call for it, but the VM exports the one an embedder makes when
/// it expects the memory in use to shrink (`dart_api.h` of the SDK: "The VM
/// may spend O(heap-size) time performing clean up work"). Its neighbour,
/// `Dart_NotifyLowMemory`, frees almost nothing, and an object that claims a
/// large size outside the heap (`NativeFinalizer.attach`) can leave the VM
/// with a threshold so high that it stops collecting.
@internal
void collectGarbage() {
  try {
    _notifyDestroyed();
  } on ArgumentError {
    // A VM that does not export it: the watch goes by what it reads.
  }
}

/// Runs [collectGarbage] and tells whether the VM collected: an object that
/// nothing refers to is gone after it.
@internal
bool collectsGarbage() {
  final garbage = _garbage();
  collectGarbage();
  return garbage.target == null;
}

/// In a function of its own, so that no variable still refers to the object.
@pragma('vm:never-inline')
WeakReference<Object> _garbage() => WeakReference(List<int>.filled(1, 0));

final void Function() _notifyDestroyed = DynamicLibrary.process()
    .lookupFunction<Void Function(), void Function()>('Dart_NotifyDestroyed');
