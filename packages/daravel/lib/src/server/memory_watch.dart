import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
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

  /// Asks for a garbage collection of this process.
  void collect() => unawaited(collectGarbage());
}

/// Watches the memory of the server against its cgroup's limit, at which
/// the kernel kills every isolate and every request in flight
/// ([MemoryThresholds]).
///
/// It acts on what lasts: [_readings] readings in a row over a threshold,
/// with a garbage collection asked for on the way, since Dart lets garbage
/// lie until its heap has grown enough and knows nothing of the limit.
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

  /// Asks the other processes of the server for a garbage collection.
  final void Function()? collect;

  /// The other processes of the server.
  final Iterable<int> Function() children;

  static Iterable<int> _none() => const [];

  /// Readings in a row over a threshold before anything is done.
  static const int _readings = 5;

  /// The reading of those after which garbage is collected: what the last
  /// ones still see is in use.
  static const int _collectAt = 3;

  /// Readings with readiness failing before the restart comes, also below
  /// its threshold: with no requests the memory need not grow to it, and
  /// the instance would stay out of rotation.
  static const int _unreadyReadings = 12;

  /// Percentage points under the first threshold at which it is over.
  static const int _slack = 5;

  final MemoryProbe _probe = MemoryProbe.current;
  final Stopwatch _uptime = Stopwatch();
  final Stopwatch _collected = Stopwatch();
  Timer? _timer;
  int _high = 0;
  int _critical = 0;
  int _unready = 0;
  bool _warned = false;
  bool _restarting = false;
  String? _kept;

  /// Starts reading; does nothing without a threshold, or without a limit
  /// (the machine's own memory is none: others use it too).
  void start() {
    if (thresholds.first == null || _probe.read() == null) {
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
    final percent = use == null ? 0 : use.used * 100 / use.limit;
    final first = thresholds.first!;
    final restartAt = thresholds.restartPercent;
    _critical = restartAt != null && percent >= restartAt ? _critical + 1 : 0;
    if (percent >= first) {
      _high++;
    } else if (!_warned || percent < first - _slack) {
      _high = 0;
    }
    if (use == null || _high == 0) {
      _calm();
      return;
    }
    if (_high == _collectAt || _critical == _collectAt) {
      _collect();
    }
    if (_high < _readings) {
      return;
    }
    if (!_warned) {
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
    final kept = _whyNot(use);
    _setUnready(thresholds.failReadiness && kept == null);
    if (_critical < _readings && _unready < _unreadyReadings) {
      return;
    }
    if (kept != null) {
      if (kept != _kept) {
        _kept = kept;
        logger.warning('Memory: ${_describe(use)}, but no restart: $kept.');
      }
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
    _high = 0;
    _kept = null;
    _setUnready(false);
    if (_warned) {
      _warned = false;
      logger.info('Memory: back under ${thresholds.first! - _slack}%.');
    }
  }

  void _setUnready(bool unready) {
    final setReady = this.setReady;
    if (setReady == null) {
      return;
    }
    if (unready != _unready > 0) {
      setReady(!unready);
    }
    _unready = unready ? _unready + 1 : 0;
  }

  /// Why a restart would not help, or null.
  String? _whyNot(MemoryUse use) {
    if (_uptime.elapsed < _probe.minUptime) {
      return 'the server started less than ${_probe.minUptime.inMinutes} '
          'minutes ago, so the limit looks too small for it';
    }
    // Another program in the container, or a file system in memory.
    if (_held() * 2 < use.used) {
      return 'the server itself holds less than half of it';
    }
    return cannotRestart?.call();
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

final class _Ballast implements Finalizable {}

final NativeFinalizer _ballasts = NativeFinalizer(malloc.nativeFree);

/// Asks the VM to collect the garbage of this process, all its isolates
/// included, and waits until it had the time to.
///
/// Dart has no call for it. An object that claims a large size outside the
/// heap makes the VM start the collection it would start under memory
/// pressure: marking runs beside the application, which pauses for some
/// milliseconds. Nothing is allocated, and the object lets go at once. The
/// second and third claim are for garbage of a collection already under way,
/// and of new space, which the first only moves.
@internal
Future<void> collectGarbage() async {
  try {
    for (var i = 0; i < 3; i++) {
      final ballast = _Ballast();
      _ballasts
        ..attach(ballast, nullptr, detach: ballast, externalSize: 1 << 40)
        ..detach(ballast);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  } on Object {
    // Only a hint: without it the watch goes by what it reads.
  }
}
