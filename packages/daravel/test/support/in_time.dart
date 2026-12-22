import 'dart:async';

import 'package:test/test.dart';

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
/// once on a machine that let this isolate run when it wanted to. When it
/// did not, the miss may be the machine's, and the attempt is made again,
/// five times at most: what the code causes is there every time.
Future<void> expectInTime(Future<Miss?> Function() attempt) async {
  const attempts = 5;
  for (var i = 1; ; i++) {
    final lateness = _Lateness();
    final Miss? miss;
    try {
      miss = await attempt();
    } finally {
      lateness.stop();
    }
    if (miss == null) {
      return;
    }
    final said = '${miss.what} (timers ran ${lateness.total} late in all)';
    if (i == attempts || lateness.total * 4 < miss.by) {
      fail('Attempt $i of $attempts: $said');
    }
    print('Attempt $i of $attempts, again: $said');
  }
}

/// How long the timers of this isolate had to wait for it, while it runs.
final class _Lateness {
  _Lateness() {
    _next();
  }

  static const Duration _turn = Duration(milliseconds: 10);

  Duration total = Duration.zero;
  final Stopwatch _watch = Stopwatch();
  Timer? _timer;

  void _next() {
    _watch
      ..reset()
      ..start();
    _timer = Timer(_turn, () {
      total += _watch.elapsed - _turn;
      _next();
    });
  }

  void stop() {
    _timer?.cancel();
    final waited = _watch.elapsed - _turn;
    if (waited > Duration.zero) {
      total += waited; // Held up to the end.
    }
  }
}
