import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'load_connection.dart';
import 'raw_clock.dart';

typedef _Part = ({
  int ok,
  int shed,
  int timeouts,
  int errors,
  int most,
  List<int> times,
  List<int> refusals,
  List<int> perSecond,
});

/// clients.dart <port> <us of work> <rate> <seconds>: requests come at
/// [rate], whatever the server does, each on an idle connection or a new
/// one, as from as many users. Who has no answer after 5 seconds gives up.
Future<void> main(List<String> args) async {
  final [port, us, rate, seconds] = [for (final arg in args) int.parse(arg)];
  const isolates = 3;
  final (parts, probes) = await (
    Future.wait([
      for (var i = 0; i < isolates; i++)
        Isolate.run(() => _worker(port, us, rate / isolates, seconds)),
    ]),
    Isolate.run(() => _probe(port, seconds)),
  ).wait;
  probes.sort();
  int at(List<int> sorted, double p) => sorted.isEmpty
      ? 0
      : (sorted[min(sorted.length - 1, (p / 100 * sorted.length).floor())] /
                1000)
            .round();
  final times = [for (final p in parts) ...p.times]..sort();
  final refusals = [for (final p in parts) ...p.refusals]..sort();
  int sum(int Function(_Part) of) => parts.fold(0, (s, p) => s + of(p));
  final offered = rate * seconds;
  stdout.writeln(
    jsonEncode({
      'us': us,
      'rate': rate,
      'ok_rps': (sum((p) => p.ok) / seconds).round(),
      'busy': double.parse(
        (sum((p) => p.ok) * us / 1e6 / seconds).toStringAsFixed(2),
      ),
      'answered': double.parse(
        ((sum((p) => p.ok) + sum((p) => p.shed)) / offered).toStringAsFixed(3),
      ),
      'shed': sum((p) => p.shed),
      'timeouts': sum((p) => p.timeouts),
      'errors': sum((p) => p.errors),
      'p50': at(times, 50),
      'p95': at(times, 95),
      'p99': at(times, 99),
      'max': at(times, 100),
      'refused_p50': at(refusals, 50),
      'refused_p99': at(refusals, 99),
      'refused_max': at(refusals, 100),
      'probe_p50': at(probes, 50),
      'probe_max': at(probes, 100),
      'connections': sum((p) => p.most),
      'ok_per_second': [
        for (var s = 0; s < seconds; s++) sum((p) => p.perSecond[s]),
      ],
    }),
  );
}

/// How long a health check takes, asked for every 100 ms on a connection of
/// its own; 5 seconds for none.
Future<List<int>> _probe(int port, int seconds) async {
  final request = utf8.encode('GET /up HTTP/1.1\r\nHost: localhost\r\n\r\n');
  final clock = RawClock();
  final idle = <LoadConnection>[];
  Future<int> ask() async {
    final since = clock.elapsedMicroseconds;
    final connection = idle.isEmpty ? LoadConnection(port) : idle.removeLast();
    try {
      await connection.send(request).timeout(const Duration(seconds: 5));
      idle.add(connection);
      return clock.elapsedMicroseconds - since;
    } on Object {
      connection.close();
      return 5000000;
    }
  }

  final asked = <Future<int>>[];
  for (var n = 0; n < seconds * 10; n++) {
    asked.add(ask());
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  final times = await Future.wait(asked);
  for (final connection in idle) {
    connection.close();
  }
  return times;
}

Future<_Part> _worker(int port, int us, double rate, int seconds) async {
  final request = utf8.encode(
    'GET /work?us=$us HTTP/1.1\r\nHost: localhost\r\n\r\n',
  );
  final idle = <LoadConnection>[];
  final times = <int>[];
  final refusals = <int>[];
  final perSecond = List.filled(seconds, 0);
  var ok = 0, shed = 0, timeouts = 0, errors = 0, open = 0, most = 0;
  var outstanding = 0;
  final clock = RawClock();

  Future<void> ask(int due) async {
    outstanding++;
    final LoadConnection connection;
    if (idle.isEmpty) {
      connection = LoadConnection(port);
      open++;
      most = max(most, open);
    } else {
      connection = idle.removeLast();
    }
    try {
      final status = await connection
          .send(request)
          .timeout(const Duration(seconds: 5));
      final now = clock.elapsedMicroseconds;
      if (status == 200) {
        ok++;
        times.add(now - due);
        final second = now ~/ 1000000;
        if (second < seconds) {
          perSecond[second]++;
        }
      } else if (status == 503) {
        shed++;
        refusals.add(now - due);
      } else {
        errors++;
      }
      idle.add(connection);
    } on TimeoutException {
      timeouts++;
      open--;
      connection.close();
    } on Object {
      errors++;
      open--;
      connection.close();
    }
    outstanding--;
  }

  final interval = 1e6 / rate;
  final total = (seconds * 1e6 / interval).floor();
  for (var sent = 0; sent < total; sent++) {
    final due = (sent * interval).round();
    var wait = due - clock.elapsedMicroseconds;
    if (wait <= 0 && sent % 32 == 0) {
      await Future<void>.delayed(Duration.zero);
    }
    while (wait > 0) {
      await Future<void>.delayed(Duration(microseconds: wait));
      wait = due - clock.elapsedMicroseconds;
    }
    unawaited(ask(due));
  }
  while (outstanding > 0) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  for (final connection in idle) {
    connection.close();
  }
  return (
    ok: ok,
    shed: shed,
    timeouts: timeouts,
    errors: errors,
    most: most,
    times: times,
    refusals: refusals,
    perSecond: perSecond,
  );
}
