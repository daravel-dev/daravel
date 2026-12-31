import 'dart:async';
import 'dart:io';

/// The times from `Process.start` of [executable] to its first 200 of `/up`,
/// of [starts] starts one after another. A single one says little: a
/// processor that has slept needs several times as long for it. Those of
/// [warmUp] before them are not counted.
Future<List<Duration>> measureStarts(
  String executable,
  Map<String, String> environment,
  int port, {
  String? cpus,
  int starts = 31,
  int warmUp = 5,
  Duration patience = const Duration(seconds: 30),
}) async {
  // Another server there would answer for each of them.
  if (await _isUp(port, const Duration(seconds: 1))) {
    throw StateError('Something answers on port $port already.');
  }
  final times = <Duration>[];
  for (var i = 0; i < warmUp + starts; i++) {
    final watch = Stopwatch()..start();
    final process = await Process.start(cpus == null ? executable : 'taskset', [
      if (cpus != null) ...['-c', cpus, executable],
    ], environment: environment);
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    try {
      while (!await _isUp(port, patience - watch.elapsed)) {
        if (watch.elapsed > patience) {
          throw StateError('$executable did not become ready on port $port.');
        }
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      if (i >= warmUp) {
        times.add(watch.elapsed);
      }
    } finally {
      process.kill();
      await process.exitCode.timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          process.kill(ProcessSignal.sigkill);
          return process.exitCode;
        },
      );
    }
  }
  return times;
}

/// Whether the server on [port] answers `/up` with a 200 within [patience].
Future<bool> _isUp(int port, Duration patience) async {
  final Socket socket;
  try {
    socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      port,
      timeout: patience > Duration.zero ? patience : Duration.zero,
    );
  } on SocketException {
    return false;
  }
  try {
    socket.write(
      'GET /up HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n',
    );
    const ok = 'HTTP/1.1 200';
    final head = <int>[];
    await socket
        .takeWhile((part) {
          head.addAll(part);
          return head.length < ok.length;
        })
        .drain<void>()
        .timeout(patience);
    return String.fromCharCodes(head.take(ok.length)) == ok;
  } on Object {
    // Closed without an answer: not up yet.
    return false;
  } finally {
    socket.destroy();
  }
}

/// [times] as the results keep them: the median, the quartiles and how many
/// there are.
Map<String, Object?> startTimesJson(List<Duration> times) {
  final sorted = [for (final time in times) time.inMicroseconds / 1000]..sort();
  double at(double part) => sorted[((sorted.length - 1) * part).round()];
  return {
    'startup_ms': at(0.5),
    'startup_quartiles_ms': [at(0.25), at(0.75)],
    'starts': sorted.length,
  };
}
