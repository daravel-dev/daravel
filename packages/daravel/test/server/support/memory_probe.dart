import 'dart:io';

import 'package:daravel/src/foundation/processors.dart';
import 'package:daravel/src/server/memory_watch.dart';

/// Readings the test sets, in percent of a limit of 100 MiB, in place of
/// the machine's.
final class FakeMemory extends MemoryProbe {
  FakeMemory({
    this.percent = 10,
    this.every = const Duration(milliseconds: 10),
    this.minUptime = Duration.zero,
  });

  /// Makes this the probe of every watch started from here on.
  void install() => MemoryProbe.current = this;

  static const int mib = 1024 * 1024;

  /// The memory in use; null is no limit.
  int? percent;

  /// What each process holds: by default this one holds all of it.
  Map<int, int>? held;

  int reads = 0;
  int collections = 0;

  /// Called at each collection: garbage goes away, for a test.
  void Function()? onCollect;

  @override
  final Duration every;

  @override
  final Duration minUptime;

  @override
  MemoryUse? read() {
    reads++;
    final percent = this.percent;
    return percent == null ? null : (used: percent * mib, limit: 100 * mib);
  }

  @override
  int heldBy(int process) =>
      (held?[process] ?? (held == null && process == pid ? percent ?? 0 : 0)) *
      mib;

  @override
  void collect() {
    collections++;
    onCollect?.call();
  }
}
