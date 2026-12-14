import 'dart:convert';
import 'dart:io';

import 'package:daravel_bench/chirper_summary.dart';
import 'package:test/test.dart';

final DateTime start = DateTime.utc(2026, 12, 14, 10);

/// One k6 `--out json` point, [seconds] after [start].
String point(
  String metric,
  num seconds,
  num value, {
  String phase = 'load',
  bool ok = true,
}) => jsonEncode({
  'metric': metric,
  'type': 'Point',
  'data': {
    'time': start
        .add(Duration(microseconds: (seconds * 1e6).round()))
        .toIso8601String(),
    'value': value,
    'tags': {
      'phase': phase,
      'status': ok ? '200' : '0',
      'expected_response': '$ok',
      if (!ok) 'error_code': '1050',
    },
  },
});

/// A request: its failure point and its duration.
List<String> request(num seconds, num ms, {bool ok = true}) => [
  point('http_req_failed', seconds, ok ? 0 : 1, ok: ok),
  point('http_req_duration', seconds, ms, ok: ok),
];

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('chirper_summary'));
  tearDown(() => dir.deleteSync(recursive: true));

  Future<ChirperSamples> samples(List<String> lines, {double endS = 35}) {
    final file = File('${dir.path}/samples.json.gz')
      ..writeAsBytesSync(gzip.encode(utf8.encode('${lines.join('\n')}\n')));
    return ChirperSamples.readFile(
      file,
      start: start,
      end: start.add(Duration(milliseconds: (endS * 1000).round())),
    );
  }

  // Window 0 [0, 10): 2 successes. Window 1 [10, 20): 4 successes and a
  // timeout. Window 2 [20, 30): 3 successes. [30, 35) is not a full window.
  final lines = [
    '{"type":"Metric","data":{"name":"http_req_duration"},"metric":"http_req_duration"}',
    point('http_req_duration', 0.5, 9999, phase: 'setup'),
    point('http_req_failed', 0.5, 1, phase: 'setup', ok: false),
    ...request(1, 5),
    ...request(9.999, 7),
    for (var i = 0; i < 4; i++) ...request(10 + i, 100.0 + i),
    ...request(15, 5000, ok: false),
    point('checks', 15, 0),
    point('dropped_iterations', 16, 3, phase: 'none'),
    ...request(20, 30),
    ...request(21, 10),
    ...request(29.5, 20),
    for (var i = 0; i < 10; i++) ...request(31, 1),
    point('http_reqs', 31, 1),
  ];

  test('percentiles interpolate at (n - 1) × p / 100', () {
    expect(percentile([10, 20, 30], 50), 20);
    expect(percentile([10, 20, 30], 95), closeTo(29, 1e-9));
    expect(percentile([10, 20, 30], 99), closeTo(29.8, 1e-9));
    expect(percentile([1, 2, 3, 4], 50), 2.5);
    expect(percentile([42], 99), 42);
    expect(percentile([], 50), isNull);
  });

  test('only full windows count, from the start time', () async {
    final read = await samples(lines);
    expect(read.fullWindows.map((w) => w.index), [0, 1, 2]);
    expect(read.fullWindows.map((w) => w.ok), [2, 4, 3]);
    // The setup request is not a load request.
    expect(read.ok, 19);
    expect(read.failed, 1);
    expect(read.failuresByErrorCode, {'1050': 1});
    expect(read.dropped, 3);
    expect(read.checksFailed, 1);
  });

  test('ramp: the busiest window without an HTTP failure', () async {
    final best = (await samples(lines)).bestRampWindow()!;
    expect(best.index, 2);
    final json = best.toJson(includeFailures: false);
    expect(json['successful_rps'], 0.3);
    expect(json['p50_ms'], 20);
    expect(json['p95_ms'], closeTo(29, 1e-9));
    expect(json['p99_ms'], closeTo(29.8, 1e-9));
  });

  test('steady: the busiest window, failures in its latency', () async {
    final busiest = (await samples(lines)).busiestWindow()!;
    expect(busiest.index, 1);
    final json = busiest.toJson();
    expect(json['successful'], 4);
    expect(json['http_failures'], 1);
    expect(json['dropped_iterations'], 3);
    expect(json['failed_checks'], 1);
    // 100, 101, 102, 103 and the 5 000 ms timeout.
    expect(json['p50_ms'], 102);
    expect(json['p99_ms'], closeTo(103 + (5000 - 103) * 0.96, 1e-9));
    expect(
      busiest.toJson(includeFailures: false)['p99_ms'],
      closeTo(102.97, 1e-9),
    );
  });

  test('a tie goes to the earliest window', () async {
    final tied = await samples([
      ...request(1, 1),
      ...request(11, 2),
      ...request(21, 3),
    ]);
    expect(tied.bestRampWindow()!.index, 0);
    expect(tied.busiestWindow()!.index, 0);
  });

  test('no window without failures: no ramp result', () async {
    final failing = await samples([
      ...request(1, 1),
      ...request(2, 5000, ok: false),
    ], endS: 10);
    expect(failing.bestRampWindow(), isNull);
    expect(failing.busiestWindow()!.index, 0);
  });

  test('CPU and memory peaks between start and end', () {
    final ms = start.millisecondsSinceEpoch;
    const mib = 1024 * 1024;
    final csv = [
      'ms,usage_usec,memory_current,anon,inactive_file',
      '${ms - 1000},0,${900 * mib},${800 * mib},0', // before the run
      '$ms,1000000,${100 * mib},${80 * mib},${10 * mib}',
      '${ms + 1000},1500000,${120 * mib},${90 * mib},${10 * mib}', // 50 %
      '${ms + 2000},1600000,${110 * mib},${95 * mib},${30 * mib}', // 10 %
      '${ms + 99000},9000000,${999 * mib},${999 * mib},0', // after the run
    ].join('\n');
    final peaks = ResourcePeaks.fromCsv(
      csv,
      start: start,
      end: start.add(const Duration(seconds: 10)),
    );
    expect(peaks.samples, 3);
    expect(peaks.maxCpuPercent, 50);
    // 600 000 µs over 2 s.
    expect(peaks.meanCpuPercent, 30);
    expect(peaks.toJson()['max_memory_mib'], 110);
    expect(peaks.toJson()['max_anon_mib'], 95);
  });

  test('median', () {
    expect(median([3, 1, 2]), 2);
    expect(median([4, 1, 2, 3]), 2.5);
    expect(median([]), isNull);
  });
}
