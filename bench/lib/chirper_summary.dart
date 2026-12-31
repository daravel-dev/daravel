/// The metrics of Laravel's Chirper benchmark (laravel.com/blog/
/// laravel-rust-benchmark), computed from k6's JSON samples as the
/// upstream README describes them:
///
/// * the samples are bucketed by their time into non-overlapping 10-second
///   windows counted from the run's start (`start-utc.txt`); only full
///   windows (ending by `end-utc.txt`) count;
/// * request counts, durations and checks are those tagged `phase=load`;
///   `dropped_iterations` is summed over every point;
/// * an `http_req_failed` point of 0 is a successful request, 1 a failure;
/// * **ramp**: among the full windows without an HTTP failure, the one with
///   the most successful requests (the earliest on a tie): its successful
///   requests per second and the p50/p95/p99 of its `http_req_duration`;
/// * **steady**: the full window with the most successful requests (the
///   earliest on a tie), and the p50/p95/p99 of its `http_req_duration`,
///   failures included;
/// * a percentile is the sorted samples interpolated at the zero-based
///   position `(n - 1) × p / 100`;
/// * CPU and memory: the highest values of the run, between start and end;
/// * CPU in the window: what each container used on average within it, to see
///   which of them was at the end of its cores.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

/// Length of a window.
const Duration chirperWindow = Duration(seconds: 10);

/// The percentile [p] (0–100) of [sorted], interpolated at the zero-based
/// position `(n - 1) × p / 100`; `null` for no samples.
double? percentile(List<double> sorted, double p) {
  if (sorted.isEmpty) {
    return null;
  }
  final position = (sorted.length - 1) * p / 100;
  final lower = position.floor();
  final upper = position.ceil();
  if (lower == upper) {
    return sorted[lower];
  }
  final weight = position - lower;
  return sorted[lower] + (sorted[upper] - sorted[lower]) * weight;
}

/// What one 10-second window holds.
final class ChirperWindow {
  ChirperWindow(this.index);

  /// The window's number from the start: it covers
  /// `[start + index × 10 s, start + (index + 1) × 10 s)`.
  final int index;

  /// `http_req_failed` points of 0 (successful requests) and of 1.
  int ok = 0;
  int failed = 0;

  /// `http_req_duration` (ms) of every request, and of the successful ones
  /// (`expected_response=true`).
  final List<double> durations = [];
  final List<double> okDurations = [];

  /// `checks` points of 0, and `dropped_iterations` summed.
  int checksFailed = 0;
  int checksPassed = 0;
  double dropped = 0;

  /// Start of the window in seconds from the run's start.
  int get startSecond => index * chirperWindow.inSeconds;

  Map<String, Object?> toJson({bool includeFailures = true}) {
    final sorted = [...(includeFailures ? durations : okDurations)]..sort();
    double? p(double q) => percentile(sorted, q);
    return {
      'start_s': startSecond,
      'successful_rps': ok / chirperWindow.inSeconds,
      'successful': ok,
      'http_failures': failed,
      'failed_checks': checksFailed,
      'dropped_iterations': dropped,
      'latency_samples': sorted.length,
      'latency_includes_failures': includeFailures,
      'p50_ms': p(50),
      'p95_ms': p(95),
      'p99_ms': p(99),
    };
  }
}

/// The samples of one k6 run, bucketed into windows.
final class ChirperSamples {
  ChirperSamples({required this.start, required this.end});

  final DateTime start;
  final DateTime end;
  final Map<int, ChirperWindow> windows = {};

  /// Over the whole run (phase=load, except the drops).
  int ok = 0;
  int failed = 0;
  int checksFailed = 0;
  int checksPassed = 0;
  double dropped = 0;

  /// Failures by status (`0` for a request without one, as a timeout) and
  /// by k6 `error_code`.
  final Map<String, int> failuresByStatus = {};
  final Map<String, int> failuresByErrorCode = {};

  static const Set<String> _metrics = {
    'http_req_duration',
    'http_req_failed',
    'checks',
    'dropped_iterations',
  };

  /// Reads k6's `--out json` lines.
  static Future<ChirperSamples> read(
    Stream<String> lines, {
    required DateTime start,
    required DateTime end,
  }) async {
    final samples = ChirperSamples(start: start, end: end);
    await for (final line in lines) {
      samples.add(line);
    }
    return samples;
  }

  /// Reads `samples.json.gz` (or a plain `.json`) of a run directory.
  static Future<ChirperSamples> readFile(
    File file, {
    required DateTime start,
    required DateTime end,
  }) {
    Stream<List<int>> bytes = file.openRead();
    if (file.path.endsWith('.gz')) {
      bytes = bytes.transform(gzip.decoder);
    }
    return read(
      bytes.transform(utf8.decoder).transform(const LineSplitter()),
      start: start,
      end: end,
    );
  }

  /// Adds one line; lines of other metrics and types are skipped.
  void add(String line) {
    // A cheap look at the metric's name before decoding the line.
    const prefix = '{"metric":"';
    if (!line.startsWith(prefix)) {
      return;
    }
    final close = line.indexOf('"', prefix.length);
    if (close < 0 || !_metrics.contains(line.substring(prefix.length, close))) {
      return;
    }
    final point = jsonDecode(line) as Map<String, Object?>;
    if (point['type'] != 'Point') {
      return;
    }
    final metric = point['metric'] as String;
    final data = point['data'] as Map<String, Object?>;
    final tags = (data['tags'] as Map<String, Object?>?) ?? const {};
    final value = (data['value'] as num).toDouble();
    final time = DateTime.parse(data['time'] as String);
    final offset = time.difference(start).inMicroseconds;
    if (offset < 0) {
      return;
    }
    final window = windows.putIfAbsent(
      offset ~/ chirperWindow.inMicroseconds,
      () => ChirperWindow(offset ~/ chirperWindow.inMicroseconds),
    );
    if (metric == 'dropped_iterations') {
      dropped += value;
      window.dropped += value;
      return;
    }
    if (tags['phase'] != 'load') {
      return;
    }
    switch (metric) {
      case 'http_req_failed':
        if (value == 0) {
          ok++;
          window.ok++;
        } else {
          failed++;
          window.failed++;
          final status = '${tags['status'] ?? '0'}';
          failuresByStatus[status] = (failuresByStatus[status] ?? 0) + 1;
          final code = '${tags['error_code'] ?? 'none'}';
          failuresByErrorCode[code] = (failuresByErrorCode[code] ?? 0) + 1;
        }
      case 'http_req_duration':
        window.durations.add(value);
        if (tags['expected_response'] == 'true') {
          window.okDurations.add(value);
        }
      case 'checks':
        if (value == 0) {
          checksFailed++;
          window.checksFailed++;
        } else {
          checksPassed++;
          window.checksPassed++;
        }
    }
  }

  /// The windows that end by [end], in order.
  List<ChirperWindow> get fullWindows {
    final span = end.difference(start).inMicroseconds;
    final count = span ~/ chirperWindow.inMicroseconds;
    return [for (var i = 0; i < count; i++) windows[i] ?? ChirperWindow(i)];
  }

  /// Ramp: the full window without an HTTP failure that has the most
  /// successful requests, the earliest on a tie; `null` when none has one.
  ChirperWindow? bestRampWindow() {
    ChirperWindow? best;
    for (final window in fullWindows) {
      if (window.failed == 0 &&
          window.ok > 0 &&
          (best == null || window.ok > best.ok)) {
        best = window;
      }
    }
    return best;
  }

  /// Steady: the full window with the most successful requests, the
  /// earliest on a tie.
  ChirperWindow? busiestWindow() {
    ChirperWindow? best;
    for (final window in fullWindows) {
      if (window.ok > 0 && (best == null || window.ok > best.ok)) {
        best = window;
      }
    }
    return best;
  }

  Map<String, Object?> totalsJson() => {
    'successful': ok,
    'http_failures': failed,
    'failed_checks': checksFailed,
    'passed_checks': checksPassed,
    'dropped_iterations': dropped,
    'failures_by_status': failuresByStatus,
    'failures_by_error_code': failuresByErrorCode,
    'full_windows': fullWindows.length,
  };
}

/// One cgroup sample line of `stats-<name>.csv`: time (ms), CPU time (µs),
/// memory.current, anon and inactive_file (bytes).
final class ResourceSample {
  const ResourceSample(
    this.ms,
    this.usageUsec,
    this.memoryCurrent,
    this.anon,
    this.inactiveFile,
  );

  final int ms;
  final int usageUsec;
  final int memoryCurrent;
  final int anon;
  final int inactiveFile;

  /// What `docker stats` shows as memory use: memory.current less the
  /// inactive file cache.
  int get workingSet => memoryCurrent - inactiveFile;
}

/// The highest CPU (% of one core, between consecutive samples) and
/// memory of a container between [start] and [end].
final class ResourcePeaks {
  const ResourcePeaks({
    required this.samples,
    required this.maxCpuPercent,
    required this.meanCpuPercent,
    required this.maxWorkingSetBytes,
    required this.maxAnonBytes,
  });

  final int samples;
  final double? maxCpuPercent;

  /// CPU time over the time between the first and the last sample of the
  /// run, in % of one core.
  final double? meanCpuPercent;
  final int? maxWorkingSetBytes;
  final int? maxAnonBytes;

  static ResourcePeaks fromCsv(
    String csv, {
    required DateTime start,
    required DateTime end,
  }) {
    final rows = <ResourceSample>[];
    for (final line in const LineSplitter().convert(csv).skip(1)) {
      final cells = line.split(',');
      if (cells.length != 5 || cells.any((c) => int.tryParse(c) == null)) {
        continue;
      }
      final v = cells.map(int.parse).toList();
      rows.add(ResourceSample(v[0], v[1], v[2], v[3], v[4]));
    }
    final from = start.millisecondsSinceEpoch;
    final to = end.millisecondsSinceEpoch;
    double? cpu;
    int? memory;
    int? anon;
    var count = 0;
    ResourceSample? first;
    ResourceSample? last;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      if (row.ms < from || row.ms > to) {
        continue;
      }
      count++;
      first ??= row;
      last = row;
      memory = math.max(memory ?? 0, row.workingSet);
      anon = math.max(anon ?? 0, row.anon);
      if (i > 0 && rows[i - 1].ms >= from) {
        final previous = rows[i - 1];
        final elapsedUs = (row.ms - previous.ms) * 1000;
        if (elapsedUs > 0) {
          final percent =
              (row.usageUsec - previous.usageUsec) * 100 / elapsedUs;
          cpu = math.max(cpu ?? 0, percent);
        }
      }
    }
    return ResourcePeaks(
      samples: count,
      maxCpuPercent: cpu,
      meanCpuPercent: first == null || last == null || last.ms == first.ms
          ? null
          : (last.usageUsec - first.usageUsec) *
                100 /
                ((last.ms - first.ms) * 1000),
      maxWorkingSetBytes: memory,
      maxAnonBytes: anon,
    );
  }

  Map<String, Object?> toJson() => {
    'samples': samples,
    'max_cpu_percent': maxCpuPercent,
    'mean_cpu_percent': meanCpuPercent,
    'max_memory_mib': maxWorkingSetBytes == null
        ? null
        : maxWorkingSetBytes! / (1024 * 1024),
    'max_anon_mib': maxAnonBytes == null ? null : maxAnonBytes! / (1024 * 1024),
  };
}

/// The median of [values] (the mean of the middle two for an even count).
double? median(Iterable<double> values) {
  final sorted = values.toList()..sort();
  if (sorted.isEmpty) {
    return null;
  }
  final middle = sorted.length ~/ 2;
  return sorted.length.isOdd
      ? sorted[middle]
      : (sorted[middle - 1] + sorted[middle]) / 2;
}

/// The version of [package] in the text of a `pubspec.lock`.
String lockedVersion(String lock, String package) {
  final entry = RegExp(
    '^  ${RegExp.escape(package)}:\r?\n(?:    .*\n)*?    version: "([^"]+)"',
    multiLine: true,
  ).firstMatch(lock);
  if (entry == null) {
    throw StateError('no $package in the pubspec.lock');
  }
  return entry[1]!;
}

/// What the tables call the applications of `bench/chirper-run/run.sh`, with
/// the version of Daravel that `bench/chirper` was built from.
Map<String, String> chirperNames(String daravelVersion) => {
  'daravel': 'Daravel $daravelVersion',
  'daravel-native': 'Daravel $daravelVersion, native engine',
  'laravel-php': 'Laravel PHP',
  'laravel-go': 'Laravel Go',
  'laravel-rust': 'Laravel Rust',
};

/// What is wrong with the [runs] of a smoke run (their metrics, each with its
/// `app`): at 50 requests a second for a minute every one has an answer that
/// passes k6's checks, so anything else is a broken setup.
List<String> smokeProblems(List<Map<String, Object?>> runs) => [
  for (final run in runs)
    if (run['window'] == null)
      '${run['app']}: no full window with an answer'
    else if (run['totals']
        case {
          'http_failures': final int failures,
          'failed_checks': final int checks,
        }
        when failures > 0 || checks > 0)
      '${run['app']}: $failures failed requests, $checks failed checks',
];
