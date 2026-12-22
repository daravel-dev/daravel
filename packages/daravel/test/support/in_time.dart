import 'dart:async';

import 'package:test/test.dart';

import 'own_time.dart';

/// By how much something was too late (or too soon), and what it was.
typedef Miss = ({Duration by, String what});

/// The [Miss] of [elapsed] against [bound]; null when it is under it.
Miss? late(Duration elapsed, Duration bound, String what) => elapsed < bound
    ? null
    : (by: elapsed - bound, what: '$what: $elapsed, not under $bound');

/// Runs [attempt] and fails when it misses its time on the clock, the one
/// it returns; other expectations fail in it as anywhere.
///
/// For work that waits: for a socket, a timer, a database. A miss counts at
/// once unless the machine kept this isolate from running for at least half
/// as long as the miss ([_Held]): then the attempt is made again, five times
/// at most. Half, because the threads that wait for the sockets were held up
/// too, and that is not seen here; on an idle machine it is next to nothing.
/// Time in which this process itself was at work never excuses a miss. Where
/// that is not known (on Windows), every miss counts at once.
///
/// What it cannot tell: a call that blocks the isolate without computing
/// (`sleep`, `Process.runSync`, an FFI call that waits) reads as a hold of
/// the machine, so one that blocks in some attempts only is excused; do not
/// use it for work that may. And the hold is read too low for work that
/// computes in this isolate, or beside a suite that does: such a miss mostly
/// counts at once.
Future<void> expectInTime(Future<Miss?> Function() attempt) async {
  const attempts = 5;
  for (var i = 1; ; i++) {
    final held = _Held();
    final Miss? miss;
    try {
      miss = await attempt();
    } finally {
      held.stop();
    }
    if (miss == null) {
      return;
    }
    final said = '${miss.what} (the machine held it up for ${held.total})';
    if (i == attempts || held.total * 2 < miss.by) {
      fail('Attempt $i of $attempts: $said');
    }
    print('Attempt $i of $attempts, again: $said');
  }
}

/// How long the machine kept this isolate waiting for a processor, while it
/// runs: by how much a timer that is always set was late, without the
/// processor time the process used meanwhile. That is this isolate's own
/// work and, to be sure not to call work a wait, all other work of the
/// process.
final class _Held {
  _Held() {
    _next();
  }

  static const Duration _turn = Duration(milliseconds: 10);

  /// What a timer is late on an idle machine: it is set to the millisecond
  /// after its time.
  static const Duration _usual = Duration(milliseconds: 2);

  Duration total = Duration.zero;
  final Stopwatch _watch = Stopwatch();
  int? _used;
  Timer? _timer;

  void _next() {
    _used = OwnTime.processMicroseconds();
    _watch
      ..reset()
      ..start();
    _timer = Timer(_turn, () {
      _count();
      _next();
    });
  }

  void _count() {
    final before = _used;
    final now = OwnTime.processMicroseconds();
    if (before == null || now == null) {
      return;
    }
    final waited =
        _watch.elapsed - _turn - _usual - Duration(microseconds: now - before);
    if (waited > Duration.zero) {
      total += waited;
    }
  }

  void stop() {
    _timer?.cancel();
    _count();
  }
}
