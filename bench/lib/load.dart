import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel_bench/load_connection.dart';

/// One benchmark request shape.
final class LoadSpec {
  const LoadSpec(
    this.method,
    this.path, {
    this.json,
    this.body,
    this.contentType,
    this.headers = const {},
  });

  /// A `multipart/form-data` request with one file field [field] holding
  /// [size] bytes named [fileName].
  factory LoadSpec.upload(
    String path, {
    String field = 'file',
    String fileName = 'bench.bin',
    int size = 64 * 1024,
  }) {
    const boundary = 'daravel-bench-boundary';
    final body = <int>[
      ...utf8.encode(
        '--$boundary\r\n'
        'Content-Disposition: form-data; name="$field"; '
        'filename="$fileName"\r\n'
        'Content-Type: application/octet-stream\r\n\r\n',
      ),
      ...List<int>.generate(size, (i) => i % 251),
      ...utf8.encode('\r\n--$boundary--\r\n'),
    ];
    return LoadSpec(
      'POST',
      path,
      body: body,
      contentType: 'multipart/form-data; boundary=$boundary',
    );
  }

  final String method;
  final String path;
  final Object? Function(int sequence)? json;

  /// A body sent as it is with [contentType], instead of [json].
  final List<int>? body;
  final String? contentType;

  /// Request headers (an `Authorization` token, say).
  final Map<String, String> headers;
}

/// Result of a load run: throughput and latency percentiles of the
/// successful requests; [shed] counts the `503`s a server refused with
/// load shedding (`HTTP_MAX_IN_FLIGHT`), apart from other errors.
final class LoadResult {
  LoadResult(
    this.requests,
    this.errors,
    this.elapsed,
    List<int> latencies, {
    this.shed = 0,
    this.serverCpuUs,
    this.clientCpuUs,
    this.clientLimit,
  }) : _sorted = (List<int>.of(latencies)..sort());

  final int requests;
  final int errors;
  final int shed;
  final Duration elapsed;
  final List<int> _sorted;

  /// CPU time the server used while the load ran, in microseconds, when
  /// the caller could read it (`serverCpu` of [runLoad]).
  final int? serverCpuUs;

  /// CPU time this process, the load generator, used in the same time.
  final int? clientCpuUs;

  /// The most cores the load generator can keep busy: its isolates, or the
  /// CPUs it may run on when those are fewer.
  final int? clientLimit;

  /// Cores the server kept busy on average: its CPU time over the time
  /// the load ran. More than its worker count when work runs on threads
  /// outside its workers.
  double? get serverCores =>
      serverCpuUs == null ? null : serverCpuUs! / elapsed.inMicroseconds;

  /// Cores the load generator kept busy: when these come near [clientLimit]
  /// and [serverCores] is less than the server has, the number is the
  /// generator's, and the server can do more.
  double? get clientCores =>
      clientCpuUs == null ? null : clientCpuUs! / elapsed.inMicroseconds;

  double get rps => requests / (elapsed.inMicroseconds / 1e6);

  /// Share of attempts the server refused with `503`.
  double get shedShare => requests + shed == 0 ? 0 : shed / (requests + shed);

  /// Latency percentile in microseconds.
  int percentile(double p) => _sorted.isEmpty
      ? 0
      : _sorted[min(_sorted.length - 1, (p / 100 * _sorted.length).floor())];

  Map<String, Object?> toJson() => {
    'requests': requests,
    'errors': errors,
    'rps': rps.round(),
    'p50_us': percentile(50),
    'p95_us': percentile(95),
    'p99_us': percentile(99),
    if (shed > 0) 'shed': shed,
    if (serverCores case final cores?)
      'server_cores': double.parse(cores.toStringAsFixed(2)),
    if (clientCores case final cores?) ...{
      'client_cores': double.parse(cores.toStringAsFixed(2)),
      'client_limit': ?clientLimit,
    },
  };
}

/// Drives [spec] against `http://127.0.0.1:[port]` with [connections]
/// keep-alive connections spread over [clientIsolates] isolates, so the
/// client is not the bottleneck.
///
/// [serverCpu] returns the CPU time the server has used so far, in
/// microseconds, or null where it cannot be read. It is read when the
/// warm-up ends and when the load ends, for [LoadResult.serverCores].
/// [clientCpu] gives the same for this process, for [LoadResult.clientCores];
/// [clientLimit] is what that can be at most.
///
/// An answer that is not whole [patience] after the load has ended counts as
/// an error: a server that hangs does not hold the run.
Future<LoadResult> runLoad(
  int port,
  LoadSpec spec, {
  int connections = 64,
  int clientIsolates = 4,
  Duration duration = const Duration(seconds: 10),
  Duration warmup = const Duration(seconds: 2),
  int ports = 1,
  int? Function()? serverCpu,
  int? Function()? clientCpu,
  int? clientLimit,
  Duration patience = const Duration(seconds: 10),
}) async {
  final shares = _shares(connections, clientIsolates);
  // With [ports] > 1 (servers on consecutive ports, `APP_PROCESSES`), client
  // isolate i loads port + i % ports, as a proxy would spread connections.
  Future<_WorkerResult> spawn(int i, Duration d) => Isolate.run(
    () => _worker(port + i % ports, spec, shares[i], d, patience),
  );
  await Future.wait([
    for (var i = 0; i < clientIsolates; i++) spawn(i, warmup),
  ]);
  final cpuBefore = serverCpu?.call();
  final clientBefore = clientCpu?.call();
  final watch = Stopwatch()..start();
  final parts = await Future.wait([
    for (var i = 0; i < clientIsolates; i++) spawn(i, duration),
  ]);
  final elapsed = watch.elapsed;
  final cpuAfter = serverCpu?.call();
  final clientAfter = clientCpu?.call();
  return LoadResult(
    parts.fold(0, (sum, p) => sum + p.ok),
    parts.fold(0, (sum, p) => sum + p.errors),
    elapsed,
    [for (final p in parts) ...p.latencies],
    shed: parts.fold(0, (sum, p) => sum + p.shed),
    serverCpuUs: cpuBefore == null || cpuAfter == null
        ? null
        : cpuAfter - cpuBefore,
    clientCpuUs: clientBefore == null || clientAfter == null
        ? null
        : clientAfter - clientBefore,
    clientLimit: clientLimit,
  );
}

typedef _WorkerResult = ({int ok, int errors, int shed, List<int> latencies});

/// How many of [connections] each of [isolates] opens: one at least.
List<int> _shares(int connections, int isolates) => [
  for (var i = 0; i < isolates; i++)
    max(1, connections ~/ isolates + (i < connections % isolates ? 1 : 0)),
];

/// The requests of [spec] as bytes. They ask for no compressed answer, so
/// that no server is measured at compressing.
final class _Requests {
  _Requests(this.spec, int port, this._sequence)
    : _head = StringBuffer(
        '${spec.method} ${spec.path} HTTP/1.1\r\n'
        'Host: 127.0.0.1:$port\r\nUser-Agent: daravel-bench\r\n',
      ) {
    spec.headers.forEach((name, value) => _head.write('$name: $value\r\n'));
    if (spec.json == null) {
      final body = spec.body ?? const [];
      if (body.isNotEmpty || spec.method != 'GET') {
        _head.write('Content-Length: ${body.length}\r\n');
      }
      if (spec.contentType case final type?) {
        _head.write('Content-Type: $type\r\n');
      }
      _always = Uint8List.fromList([...utf8.encode('$_head\r\n'), ...body]);
    } else {
      _head.write(
        'Content-Type: application/json; charset=utf-8\r\nContent-Length: ',
      );
    }
  }

  final LoadSpec spec;
  final StringBuffer _head;
  int _sequence;

  /// The request, when each is the same.
  Uint8List? _always;

  Uint8List next() {
    if (_always case final request?) {
      return request;
    }
    final body = utf8.encode(jsonEncode(spec.json!(_sequence++)));
    final head = ascii.encode('$_head${body.length}\r\n\r\n');
    return Uint8List(head.length + body.length)
      ..setAll(0, head)
      ..setAll(head.length, body);
  }
}

Future<_WorkerResult> _worker(
  int port,
  LoadSpec spec,
  int connections,
  Duration duration,
  Duration patience,
) async {
  final requests = _Requests(spec, port, Isolate.current.hashCode);
  // Not the wall clock, which a virtual machine may set while it runs.
  final clock = Stopwatch()..start();
  final end = duration.inMicroseconds;
  final latencies = <int>[];
  var ok = 0;
  var errors = 0;
  var shed = 0;
  final all = [for (var c = 0; c < connections; c++) LoadConnection(port)];
  final late = Timer(duration + patience, () {
    for (final connection in all) {
      connection.giveUp();
    }
  });
  await Future.wait([
    for (final connection in all)
      () async {
        while (true) {
          final sent = clock.elapsedMicroseconds;
          if (sent >= end) {
            break;
          }
          try {
            final status = await connection.send(requests.next());
            if (status < 400) {
              ok++;
              latencies.add(clock.elapsedMicroseconds - sent);
            } else if (status == HttpStatus.serviceUnavailable) {
              // A refusal may end the connection; the next attempt opens one
              // again, at once: the harness is a client that ignores
              // `Retry-After`, which is the worst case for the server.
              shed++;
            } else {
              errors++;
            }
          } on Object {
            errors++;
          }
        }
        connection.close();
      }(),
  ]);
  late.cancel();
  return (ok: ok, errors: errors, shed: shed, latencies: latencies);
}

/// Open loop: [rate] requests per second arrive whatever the server does,
/// as from many independent users, spread over [clientIsolates] isolates
/// with up to [connections] keep-alive connections in all. A refused
/// request is not retried, unlike [runLoad], whose clients send the next
/// request as soon as one is answered, so the number waiting never falls.
///
/// Latency runs from when a request was *due*, not from when it was sent:
/// time spent waiting for a free connection or behind a slow server counts
/// (no coordinated omission). The connections open during [warmup], a few
/// at a time, so none is refused for arriving in a burst. After [duration]
/// the requests still outstanding get
/// [grace] to finish; the rest count as errors. Throughput is completions
/// of the requests due within [duration], per second of it (goodput).
Future<LoadResult> runOpenLoop(
  int port,
  LoadSpec spec, {
  required double rate,
  int connections = 512,
  int clientIsolates = 4,
  Duration duration = const Duration(seconds: 10),
  Duration warmup = const Duration(seconds: 2),
  Duration grace = const Duration(seconds: 2),
}) async {
  final shares = _shares(connections, clientIsolates);
  final perRate = rate / clientIsolates;
  final parts = await Future.wait([
    for (var i = 0; i < clientIsolates; i++)
      Isolate.run(
        () => _openWorker(
          port,
          spec,
          shares[i],
          perRate,
          warmup,
          duration,
          grace,
        ),
      ),
  ]);
  return LoadResult(
    parts.fold(0, (sum, p) => sum + p.ok),
    parts.fold(0, (sum, p) => sum + p.errors),
    duration,
    [for (final p in parts) ...p.latencies],
    shed: parts.fold(0, (sum, p) => sum + p.shed),
  );
}

Future<_WorkerResult> _openWorker(
  int port,
  LoadSpec spec,
  int connections,
  double rate,
  Duration warmup,
  Duration duration,
  Duration grace,
) async {
  final requests = _Requests(spec, port, Isolate.current.hashCode);
  final all = <LoadConnection>[];
  final idle = <LoadConnection>[];

  /// When the requests that wait for a connection were due, oldest first.
  final waiting = Queue<int>();
  final latencies = <int>[];
  var ok = 0;
  var errors = 0;
  var shed = 0;
  var outstanding = 0;
  var closed = false;
  final clock = Stopwatch()..start();

  /// The status of one answer, or null without one.
  Future<int?> ask(LoadConnection connection) async {
    try {
      return await connection.send(requests.next());
    } on Object {
      return null;
    }
  }

  /// Sends the request due at [first] on [connection], then those that
  /// waited for one, until none does.
  Future<void> serve(LoadConnection connection, int first) async {
    var due = first;
    while (true) {
      final status = await ask(connection);
      if (closed) {
        return;
      }
      outstanding--;
      if (status == null || (status >= 400 && status != 503)) {
        errors++;
      } else if (status == HttpStatus.serviceUnavailable) {
        shed++;
      } else {
        ok++;
        latencies.add(clock.elapsedMicroseconds - due);
      }
      if (waiting.isEmpty) {
        idle.add(connection);
        return;
      }
      due = waiting.removeFirst();
    }
  }

  // Warm-up: open the connections a few at a time over its first half (a
  // burst of new connections overflows the kernel's SYN backlog, and the
  // refused ones would count against the server), each kept busy until the
  // warm-up ends, so the measured window starts with a full pool.
  final step = warmup.inMicroseconds ~/ (2 * connections);
  Future<void> warm(int number) async {
    await Future<void>.delayed(Duration(microseconds: number * step));
    final connection = LoadConnection(port);
    all.add(connection);
    do {
      await ask(connection);
    } while (clock.elapsedMicroseconds < warmup.inMicroseconds);
    if (waiting.isEmpty) {
      idle.add(connection);
    } else {
      // The load began without this one.
      await serve(connection, waiting.removeFirst());
    }
  }

  // A server that leaves connections without an answer has these missing in
  // the load, as its users would.
  await Future.wait([for (var c = 0; c < connections; c++) warm(c)])
      .timeout(warmup + grace, onTimeout: () => const []);

  // The load, each request at its due time, without waiting for answers.
  final start = clock.elapsedMicroseconds;
  final end = start + (duration + grace).inMicroseconds;
  final interval = 1e6 / rate;
  final total = (duration.inMicroseconds / interval).floor();
  var sent = 0;
  for (; sent < total; sent++) {
    final due = start + (sent * interval).round();
    var wait = due - clock.elapsedMicroseconds;
    if (wait <= 0 && sent % 64 == 0) {
      // Behind schedule: still let answers in now and then.
      await Future<void>.delayed(Duration.zero);
      if (clock.elapsedMicroseconds >= end) {
        break;
      }
    }
    // A timer knows whole milliseconds only and comes up to one too early.
    while (wait > 0) {
      await Future<void>.delayed(Duration(microseconds: wait));
      wait = due - clock.elapsedMicroseconds;
    }
    outstanding++;
    if (idle.isEmpty) {
      waiting.add(due);
    } else {
      unawaited(serve(idle.removeLast(), due));
    }
  }
  while (outstanding > 0 && clock.elapsedMicroseconds < end) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  closed = true;
  errors += outstanding + total - sent;
  for (final connection in all) {
    connection.close();
  }
  return (ok: ok, errors: errors, shed: shed, latencies: latencies);
}
