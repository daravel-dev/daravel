import 'dart:io';
import 'dart:math' as math;

import 'package:meta/meta.dart';

/// The files this process may still open: each connection is one. Only Linux
/// tells.
@internal
abstract final class OpenFiles {
  /// How many more connections may be taken in at once, all workers together:
  /// a quarter of the limit stays free for what the application opens
  /// (connections to its database, files), and half of what is left where
  /// that is less. `null` where the system does not say.
  static int? room() {
    try {
      final limit = _limit();
      if (limit == null) {
        return null;
      }
      final free = math.max(0, limit - _open());
      return free - math.min(limit ~/ 4, free ~/ 2);
    } on FileSystemException {
      return null; // No Linux, or no /proc.
    }
  }

  /// The soft limit; `null` when there is none.
  static int? _limit() {
    for (final line in File('/proc/self/limits').readAsLinesSync()) {
      if (line.startsWith('Max open files')) {
        return int.tryParse(line.substring(14).trim().split(' ').first);
      }
    }
    return null;
  }

  static int _open() {
    // Linux says how many since 6.2, and 0 before.
    final size = FileStat.statSync('/proc/self/fd').size;
    return size > 0 ? size : Directory('/proc/self/fd').listSync().length;
  }
}
