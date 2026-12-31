import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'load_connection.dart';
import 'raw_clock.dart';

/// Of one kind of client: how many were served and refused in the seconds
/// that count, how long each waited, and who got nothing.
typedef _Seen = ({List<int> served, List<int> refused, int lost});

/// `mixed.dart port us-of-work rate clients think-ms seconds`:
/// requests that come at [rate], each from another user, and [clients] that ask
/// again [think] ms after they were answered, whatever the answer was. The
/// first two seconds do not count. Who has no answer after 5 seconds gives up.
Future<void> main(List<String> args) async {
  final [port, us, rate, clients, think, seconds] = [
    for (final arg in args) int.parse(arg),
  ];
  const isolates = 3;
  final (open, again, probes) = await (
    Future.wait([
      if (rate > 0)
        for (var i = 0; i < isolates; i++)
          Isolate.run(() => _come(port, us, rate / isolates, seconds)),
    ]),
    Future.wait([
      if (clients > 0)
        for (var i = 0; i < isolates; i++)
          Isolate.run(
            () => _again(port, us, clients ~/ isolates, think, seconds),
          ),
    ]),
    Isolate.run(() => _probe(port, seconds)),
  ).wait;
  final counted = seconds - 2;
  Map<String, Object> of(List<_Seen> parts) {
    final served = [for (final p in parts) ...p.served]..sort();
    final refused = [for (final p in parts) ...p.refused]..sort();
    return {
      'ok': (served.length / counted).round(),
      'shed': (refused.length / counted).round(),
      'lost': parts.fold<int>(0, (sum, p) => sum + p.lost),
      'p50': _at(served, 50),
      'p99': _at(served, 99),
      'no50': _at(refused, 50),
      'no99': _at(refused, 99),
      'nomax': _at(refused, 100),
    };
  }

  probes.sort();
  final all = of([...open, ...again]);
  stdout.writeln(
    jsonEncode({
      'all': all,
      if (rate > 0 && clients > 0) ...{'open': of(open), 'again': of(again)},
      'busy': double.parse(((all['ok']! as int) * us / 1e6).toStringAsFixed(2)),
      'up50': _at(probes, 50),
      'upmax': _at(probes, 100),
    }),
  );
}

int _at(List<int> sorted, double p) => sorted.isEmpty
    ? 0
    : (sorted[min(sorted.length - 1, (p / 100 * sorted.length).floor())] / 1000)
          .round();

Uint8List _request(String target) =>
    utf8.encode('GET $target HTTP/1.1\r\nHost: localhost\r\n\r\n');

const int _from = 2000000;

/// Whether who comes once comes on a new connection each time.
final bool _isFresh = Platform.environment['ZZ_FRESH'] == '1';

/// How long a health check takes, asked for every 100 ms on a connection of
/// its own; 5 seconds for none.
Future<List<int>> _probe(int port, int seconds) async {
  final request = _request('/up');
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

Future<_Seen> _again(
  int port,
  int us,
  int clients,
  int think,
  int seconds,
) async {
  final request = _request('/work?us=$us');
  final served = <int>[];
  final refused = <int>[];
  var lost = 0;
  final clock = RawClock();
  Future<void> client(int n) async {
    // They begin within a tenth of a second.
    await Future<void>.delayed(Duration(microseconds: 100000 * n ~/ clients));
    LoadConnection? connection;
    while (clock.elapsedMicroseconds < seconds * 1000000) {
      final since = clock.elapsedMicroseconds;
      try {
        final status = await (connection ??= LoadConnection(
          port,
        )).send(request).timeout(const Duration(seconds: 5));
        final now = clock.elapsedMicroseconds;
        if (now >= _from && now < seconds * 1000000) {
          switch (status) {
            case 200:
              served.add(now - since);
            case 503:
              refused.add(now - since);
            default:
              lost++;
          }
        }
      } on Object {
        lost++;
        connection?.close();
        connection = null;
      }
      if (think > 0) {
        await Future<void>.delayed(Duration(milliseconds: think));
      }
    }
    connection?.close();
  }

  await Future.wait([for (var n = 0; n < clients; n++) client(n)]);
  return (served: served, refused: refused, lost: lost);
}

Future<_Seen> _come(int port, int us, double rate, int seconds) async {
  final request = _request('/work?us=$us');
  final idle = <LoadConnection>[];
  final served = <int>[];
  final refused = <int>[];
  var lost = 0;
  var outstanding = 0;
  final clock = RawClock();
  Future<void> ask(int due) async {
    outstanding++;
    final connection = idle.isEmpty ? LoadConnection(port) : idle.removeLast();
    try {
      final status = await connection
          .send(request)
          .timeout(const Duration(seconds: 5));
      final now = clock.elapsedMicroseconds;
      if (now >= _from && now < seconds * 1000000) {
        switch (status) {
          case 200:
            served.add(now - due);
          case 503:
            refused.add(now - due);
          default:
            lost++;
        }
      }
      if (_isFresh) {
        connection.close();
      } else {
        idle.add(connection);
      }
    } on Object {
      lost++;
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
  return (served: served, refused: refused, lost: lost);
}
