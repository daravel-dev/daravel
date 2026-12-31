import 'dart:io';
import 'dart:math' as math;

import 'package:meta/meta.dart';

/// The files this process may still open: each connection is one. Only Linux
/// tells.
@internal
final class OpenFiles {
  /// Asks the system, unless a test says what is there.
  OpenFiles({int? Function() limit = _softLimit, this._open = _countOpen})
    : _limitOf = limit;

  final int? Function() _limitOf;
  final int Function() _open;

  int? _limit;
  int _reserve = 0;

  /// How many more connections may be taken in, all workers together: a
  /// quarter of the limit stays free for what the application opens
  /// (connections to its database, files), or half of what was free at the
  /// first look where that is less. `null` where the system does not say.
  int? room() {
    try {
      if (_limit case final limit?) {
        return math.max(0, limit - _open() - _reserve);
      }
      final limit = _limit = _limitOf();
      if (limit == null) {
        return null;
      }
      final free = math.max(0, limit - _open());
      _reserve = math.min(limit ~/ 4, free ~/ 2);
      return free - _reserve;
    } on FileSystemException catch (error) {
      // To look takes a file itself.
      if (_limit != null || error.osError?.errorCode == _tooManyOpen) {
        return 0;
      }
      return null; // No Linux, or no /proc.
    }
  }

  /// `EMFILE` on Linux.
  static const int _tooManyOpen = 24;

  /// The soft limit; `null` when there is none.
  static int? _softLimit() {
    for (final line in File('/proc/self/limits').readAsLinesSync()) {
      if (line.startsWith('Max open files')) {
        return int.tryParse(line.substring(14).trim().split(' ').first);
      }
    }
    return null;
  }

  static int _countOpen() {
    // Linux says how many since 6.2, and 0 before.
    final size = FileStat.statSync('/proc/self/fd').size;
    return size > 0 ? size : listed();
  }

  /// How many there are, counted by their names alone. To go behind each link
  /// as well fails when another isolate closes one meanwhile, which [room]
  /// would take for no file left.
  @visibleForTesting
  static int listed() =>
      Directory('/proc/self/fd').listSync(followLinks: false).length;
}
