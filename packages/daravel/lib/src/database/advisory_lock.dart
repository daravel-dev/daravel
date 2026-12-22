import 'dart:async';

import 'package:meta/meta.dart';

import 'query_executor.dart';

/// A driver that holds a named lock of the database, outside its pool
/// (PostgreSQL's advisory locks, MySQL's `GET_LOCK`, a lock file beside a
/// SQLite file): what `Migrator` runs behind, so that two releases do not
/// migrate one database at once. A driver of another package may leave it
/// out; its migrations then run without a lock.
abstract interface class AdvisoryLockingDriver implements DatabaseDriver {
  /// Takes the lock [name] (lower case letters and `_`, 20 at most) of this
  /// connection's database (on PostgreSQL, of its schema there), waiting up
  /// to [wait] while another session has it; null when it still has.
  /// [onWait] is called once, when the first try found the lock taken.
  ///
  /// The lock is held on a connection of its own, so that a pool of one is
  /// left to the work it guards, and ends with that connection: a killed
  /// process leaves no lock behind.
  Future<AdvisoryLock?> advisoryLock(
    String name, {
    required Duration wait,
    void Function()? onWait,
  });
}

/// A lock taken with [AdvisoryLockingDriver.advisoryLock].
final class AdvisoryLock {
  /// A lock the driver holds: [check] asks its session whether it still
  /// does, [release] lets it go and closes the session. With [keepAlive],
  /// [check] also runs that often, so that a proxy, a firewall or the
  /// server does not close a session that is silent for a long migration.
  AdvisoryLock({
    required this._check,
    required this._release,
    Duration? keepAlive = const Duration(seconds: 30),
  }) {
    if (keepAlive != null) {
      _timer = Timer.periodic(debugKeepAlive ?? keepAlive, (_) async {
        try {
          await _check();
        } on Object {
          // [isHeld] tells whoever needs to know.
        }
      });
    }
  }

  /// Replaces the interval of the keep-alive, and [silenceLimit] with it,
  /// in tests.
  @visibleForTesting
  static Duration? debugKeepAlive;

  /// How long a server is to keep the lock of a session it hears nothing
  /// from: a driver sets it as the server's idle limit of that session. A
  /// host that vanished (power, network) closes no connection, and the
  /// server would keep its lock for hours otherwise.
  ///
  /// Ten times the default keep-alive, five minutes: a migration that keeps
  /// its isolate busy that long without awaiting anything loses the lock
  /// too, so it is not shorter.
  static Duration get silenceLimit =>
      (debugKeepAlive ?? const Duration(seconds: 30)) * 10;

  final Future<bool> Function() _check;
  final Future<void> Function() _release;
  Timer? _timer;

  /// Whether the session still holds the lock: false once its connection
  /// broke, or when it does not answer within 30 seconds.
  Future<bool> isHeld() async {
    try {
      return await _check().timeout(const Duration(seconds: 30));
    } on Object {
      return false;
    }
  }

  /// Lets the lock go. Never throws: the lock ends with its connection, and
  /// the outcome of the work it guarded is the one to report.
  Future<void> release() async {
    _timer?.cancel();
    try {
      await _release();
    } on Object {
      // The connection is gone, and the lock with it.
    }
  }

  /// Calls [attempt] until it takes the lock or [wait] has passed, every
  /// 50 ms at first and up to every 500 ms: for a driver that asks again
  /// rather than waits in the database, where a session that waits can hold
  /// up the very migration it waits for (PostgreSQL's `CREATE INDEX
  /// CONCURRENTLY` waits for every open statement).
  static Future<bool> poll(
    Future<bool> Function() attempt, {
    required Duration wait,
    void Function()? onWait,
  }) async {
    final waited = Stopwatch()..start();
    var pause = const Duration(milliseconds: 50);
    while (!await attempt()) {
      if (waited.elapsed >= wait) {
        return false;
      }
      onWait?.call();
      onWait = null;
      final left = wait - waited.elapsed;
      await Future<void>.delayed(left < pause ? left : pause);
      if (pause < const Duration(milliseconds: 500)) {
        pause *= 2;
      }
    }
    return true;
  }

  /// [name], or an [ArgumentError] when it does not fit every database.
  static String checkedName(String name) =>
      RegExp(r'^[a-z_]{1,20}$').hasMatch(name)
      ? name
      : throw ArgumentError.value(name, 'name', 'use a-z and _, at most 20');
}
