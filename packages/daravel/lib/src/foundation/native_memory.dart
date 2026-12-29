import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'processors.dart';

typedef _MalloptNative = Int Function(Int, Int);

/// The memory outside the Dart heap: what is read from and written to
/// sockets and files, and what the native libraries take.
///
/// glibc keeps what is freed there. After the first buffer of some megabytes
/// it takes the next ones up to that size from its heaps, of which it has
/// eight for each processor, and what lies between two pieces still in use
/// stays there. A server that takes uploads so grows to several times what it
/// holds, and never gets smaller again.
@internal
abstract final class NativeMemory {
  /// `mallopt` of glibc: sets an option, and gives 0 when it could not. Null
  /// where the C library has none (musl, macOS, Windows). A test puts its own
  /// here.
  static int Function(int option, int value)? mallopt = _find();

  static const int _trimThreshold = -1;
  static const int _mmapThreshold = -3;
  static const int _arenaMax = -8;

  /// Has glibc take what is large (128 KB and more) from the system each time
  /// and give it back at once, keep little at the end of a heap, and have
  /// one heap for each processor (4 at least), not eight.
  ///
  /// The two sizes are those glibc starts with, held where they are. A
  /// smaller one costs: with 64 KB each block of a file or a socket is taken
  /// from the system anew, for a quarter more of its time.
  ///
  /// What the environment of the process says of one of these itself
  /// (`MALLOC_ARENA_MAX`, `MALLOC_MMAP_THRESHOLD_`, `MALLOC_TRIM_THRESHOLD_`,
  /// `GLIBC_TUNABLES`) stays as it is there.
  static void giveBack({Map<String, String>? environment, int? processors}) {
    final set = mallopt;
    if (set == null) {
      return;
    }
    final given = environment ?? Platform.environment;
    final tunables = given['GLIBC_TUNABLES'] ?? '';
    for (final (option, variable, tunable, value) in [
      (
        _arenaMax,
        'MALLOC_ARENA_MAX',
        'arena_max',
        math.max(4, processors ?? usableProcessors),
      ),
      (_mmapThreshold, 'MALLOC_MMAP_THRESHOLD_', 'mmap_threshold', 128 << 10),
      (_trimThreshold, 'MALLOC_TRIM_THRESHOLD_', 'trim_threshold', 128 << 10),
    ]) {
      if (!given.containsKey(variable) &&
          !tunables.contains('glibc.malloc.$tunable=')) {
        set(option, value);
      }
    }
  }

  static int Function(int, int)? _find() {
    if (!Platform.isLinux) {
      return null;
    }
    try {
      return DynamicLibrary.process()
          .lookupFunction<_MalloptNative, int Function(int, int)>('mallopt');
    } on ArgumentError {
      return null;
    }
  }
}
