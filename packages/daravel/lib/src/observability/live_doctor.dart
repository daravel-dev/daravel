import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import '../auth/hashing.dart' show constantTimeEquals;
import '../foundation/config.dart';
import '../foundation/env.dart';
import '../foundation/exceptions.dart';
import '../foundation/url_redaction.dart';
import '../http/request.dart';
import '../logging/logger.dart';
import '../server/coordinator.dart';
import '../server/worker_reports.dart';

/// `DOCTOR_LIVE_*`: the endpoint `dartisan doctor --live` asks a running
/// server to diagnose itself on (#448). Off unless `DOCTOR_LIVE_TOKEN` is
/// set.
///
/// The endpoint answers only a request that comes straight from this
/// machine and carries the token: from a loopback address, with a loopback
/// `Host`, through no proxy (no `Forwarded`, `X-Forwarded-*`, `X-Real-IP`
/// or similar header) and with `Authorization: Bearer <token>`. Anything
/// else, with any method, goes on as a request for a path nothing serves
/// (it is not a route: no `405` or `Allow` tells it is there), except a
/// direct request from this machine with a wrong or missing token, which
/// gets a 401. A proxy on the same machine connects from a loopback address, so
/// the token is what keeps a request it forwards out; the other checks
/// keep the token from being enough on its own.
final class LiveDoctorConfig implements ConfigSection {
  /// The endpoint, on when [token] is set.
  const LiveDoctorConfig({this.token});

  /// The settings in `DOCTOR_LIVE_*`. A token shorter than [minTokenLength]
  /// stops the boot: a short one could be guessed by whoever can reach the
  /// port.
  factory LiveDoctorConfig.fromEnv(Env env) {
    final token = env.maybeString('DOCTOR_LIVE_TOKEN');
    if (token != null && token.trim().length < minTokenLength) {
      throw const ConfigException(
        'DOCTOR_LIVE_TOKEN must be at least $minTokenLength characters '
        '(for example `openssl rand -hex 32`), or unset to turn '
        'the live doctor endpoint off.',
      );
    }
    return LiveDoctorConfig(token: token?.trim());
  }

  /// The shortest token accepted.
  static const int minTokenLength = 32;

  /// Where the endpoint is served.
  static const String path = '/_daravel/doctor';

  /// The bearer token the endpoint requires; null turns it off.
  final String? token;

  /// Whether the endpoint is served.
  bool get enabled => token != null;

  @override
  String get key => 'doctor_live';

  @override
  Map<String, Object?> toMap() => <String, Object?>{
    'enabled': enabled,
    'path': path,
  };
}

/// What the live doctor endpoint answers a request with.
enum LiveDoctorAccess {
  /// Straight from this machine with the token: answered.
  granted,

  /// Straight from this machine without the right token: 401.
  unauthenticated,

  /// From elsewhere or through a proxy: 404, as if nothing were there.
  hidden,
}

/// Headers a proxy adds; a request that has one went through one.
const Set<String> _proxyHeaders = <String>{
  'forwarded',
  'x-real-ip',
  'x-client-ip',
  'true-client-ip',
  'cf-connecting-ip',
  'fastly-client-ip',
  'x-cluster-client-ip',
  'x-original-forwarded-for',
};

/// Whether [request] may read the live diagnosis with [token]
/// ([LiveDoctorConfig]): the socket's own address is checked, never the
/// client address a trusted proxy reports.
LiveDoctorAccess liveDoctorAccess(Request request, String token) {
  if (!_isLoopback(request.remoteAddress) || !_loopbackHost(request)) {
    return LiveDoctorAccess.hidden;
  }
  for (final name in request.headers.names) {
    final lower = name.toLowerCase();
    if (_proxyHeaders.contains(lower) || lower.startsWith('x-forwarded-')) {
      return LiveDoctorAccess.hidden;
    }
  }
  final header = request.headers['authorization'] ?? '';
  return constantTimeEquals(header, 'Bearer $token')
      ? LiveDoctorAccess.granted
      : LiveDoctorAccess.unauthenticated;
}

bool _isLoopback(String address) {
  var text = address;
  if (text.toLowerCase().startsWith('::ffff:')) {
    text = text.substring(7); // an IPv4 address on an IPv6 socket
  }
  return InternetAddress.tryParse(text)?.isLoopback ?? false;
}

bool _loopbackHost(Request request) {
  final host = request.headers['host'];
  if (host == null || host.isEmpty) {
    return true; // HTTP/1.0 without a Host: only the socket tells
  }
  final name = Uri.tryParse('http://$host')?.host.toLowerCase();
  if (name == null) {
    return false;
  }
  return name == 'localhost' ||
      _isLoopback(
        name.startsWith('[') ? name.substring(1, name.length - 1) : name,
      );
}

/// The last error records of this isolate's default log channel, newest
/// last, for the live diagnosis: time, level, message and the error's type
/// and first line (an address or a DSN in them redacted), never a context
/// or a stack trace.
final class RecentErrors implements LogHandler {
  /// Keeps the last [capacity] records at [LogLevel.error] or above.
  RecentErrors({this.capacity = 20});

  /// How many records are kept.
  final int capacity;

  final List<Map<String, Object?>> _records = <Map<String, Object?>>[];
  int _total = 0;

  /// The kept records, oldest first.
  List<Map<String, Object?>> get records =>
      List<Map<String, Object?>>.unmodifiable(_records);

  /// Records seen since this isolate started, kept or not.
  int get total => _total;

  @override
  void handle(LogRecord record) {
    if (record.level.index < LogLevel.error.index) {
      return;
    }
    _total++;
    final error = record.error;
    String? firstLine(Object? value) {
      if (value == null) {
        return null;
      }
      String text;
      try {
        text = '$value';
      } on Object {
        text = '[unprintable ${value.runtimeType}]';
      }
      final line = text.split('\n').first;
      return redactUrlInText(
        line.length > 300 ? '${line.substring(0, 300)}…' : line,
      );
    }

    _records.add(<String, Object?>{
      'time': record.time.toUtc().toIso8601String(),
      'level': record.level.name,
      'message': firstLine(record.message),
      if (error != null) 'error': error.runtimeType.toString(),
      if (error != null) 'detail': firstLine(error),
    });
    if (_records.length > capacity) {
      _records.removeAt(0);
    }
  }

  @override
  Future<void> close() async {}
}

/// Measures how late this isolate's event loop runs a timer: a handler
/// that computes for 300 ms holds every other request of its isolate as
/// long, and this is where it shows.
final class EventLoopLag {
  /// Samples every [tick].
  EventLoopLag({this.tick = const Duration(milliseconds: 250)});

  /// How often a sample is taken.
  final Duration tick;

  /// The worst lag of the current and the previous minute.
  static const int _windows = 2;

  Timer? _timer;
  final Stopwatch _clock = Stopwatch();
  int _expectedUs = 0;
  final List<int> _peakUs = List<int>.filled(_windows, 0);
  int _window = 0;
  int _windowStartUs = 0;
  int _lastUs = 0;

  /// Whether samples are being taken.
  bool get running => _timer != null;

  /// Starts sampling; does nothing when already started.
  void start() {
    if (_timer != null) {
      return;
    }
    _clock.start();
    _expectedUs = _clock.elapsedMicroseconds + tick.inMicroseconds;
    _timer = Timer.periodic(tick, (_) => _sample());
  }

  /// Stops sampling.
  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  void _sample() {
    final now = _clock.elapsedMicroseconds;
    final late = now - _expectedUs;
    _lastUs = late < 0 ? 0 : late;
    _expectedUs = now + tick.inMicroseconds;
    if (now - _windowStartUs >= 60 * Duration.microsecondsPerSecond) {
      _window = (_window + 1) % _windows;
      _peakUs[_window] = 0;
      _windowStartUs = now;
    }
    if (_lastUs > _peakUs[_window]) {
      _peakUs[_window] = _lastUs;
    }
  }

  /// The lag of the last sample.
  Duration get last => Duration(microseconds: _lastUs);

  /// The worst lag over the last one to two minutes.
  Duration get peak =>
      Duration(microseconds: _peakUs.reduce((a, b) => a > b ? a : b));
}

/// This isolate's part of the live diagnosis: its event loop lag and its
/// recent errors, published to the coordinator every [every] while the
/// server runs (`WorkerReports`, topic [topic]) so the worker that answers
/// `dartisan doctor --live` reports every isolate of the process.
final class LiveDoctor {
  /// The diagnosis of this isolate, published through [channel].
  LiveDoctor({
    required this.channel,
    RecentErrors? errors,
    EventLoopLag? lag,
    this.every = const Duration(seconds: 5),
    String? name,
  }) : errors = errors ?? RecentErrors(),
       lag = lag ?? EventLoopLag(),
       name = name ?? isolateName;

  /// The `WorkerReports` topic.
  static const String topic = 'doctor';

  /// The coordinator, or null (no server).
  final CoordinatorChannel? channel;

  /// The recent errors, added to the application's logger.
  final RecentErrors errors;

  /// The event loop lag, measured while the server runs.
  final EventLoopLag lag;

  /// How often the report is published.
  final Duration every;

  final Stopwatch _uptime = Stopwatch();
  Timer? _publishing;

  /// The name this isolate's report goes under, [isolateName] by default.
  final String name;

  /// This isolate's name: `daravel-worker-N` under a supervisor.
  static String get isolateName =>
      Isolate.current.debugName ?? 'isolate-${Isolate.current.hashCode}';

  /// Starts measuring, and publishing when there is a coordinator in
  /// another isolate; called when the server starts listening.
  void start() {
    _uptime.start();
    lag.start();
    final remote = channel;
    if (_publishing == null && remote != null && remote.isRemote) {
      final reports = WorkerReports(remote, worker: name);
      // The next report supersedes a lost one.
      void publish() =>
          unawaited(reports.publish(topic, report()).catchError((Object _) {}));
      publish();
      _publishing = Timer.periodic(every, (_) => publish());
    }
  }

  /// Stops measuring and publishing.
  void stop() {
    _publishing?.cancel();
    _publishing = null;
    lag.stop();
  }

  /// This isolate's report.
  Map<String, Object?> report() => <String, Object?>{
    'lag_ms': lag.last.inMicroseconds / 1000,
    'lag_peak_ms': lag.peak.inMicroseconds / 1000,
    'measuring': lag.running,
    'uptime_s': _uptime.elapsed.inSeconds,
    'errors_total': errors.total,
    'errors': errors.records,
    'reported_at': DateTime.now().toUtc().toIso8601String(),
  };

  /// Every isolate's report, by name: the others' last published ones
  /// and this one's now.
  Future<Map<String, Object?>> reports() async {
    final remote = channel;
    final all = <String, Object?>{};
    if (remote != null && remote.isRemote) {
      try {
        all.addAll(await WorkerReports(remote).collect(topic));
      } on Object {
        // The coordinator did not answer: this isolate's own report only.
      }
    }
    all[name] = report();
    return all;
  }
}
