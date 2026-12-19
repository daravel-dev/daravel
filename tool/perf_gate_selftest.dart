import 'dart:io';

import 'perf_gate.dart' as gate;

/// Tests of what tool/perf_gate.dart reads and decides, run by the gate's
/// workflow (`.github/workflows/perf-gate.yml`) before it measures:
/// `dart run tool/perf_gate_selftest.dart` (a plain program, as the
/// workspace root has no `package:test`). Building and running the
/// workload under Valgrind is the gate's own run.
Future<void> main() async {
  var failures = 0;
  void check(String name, Object? actual, Object? expected) {
    if ('$actual' == '$expected') {
      stdout.writeln('ok   $name');
    } else {
      failures++;
      stderr.writeln('FAIL $name\n  expected: $expected\n  actual:   $actual');
    }
  }

  void throws<T extends Object>(String name, void Function() body) {
    try {
      body();
      failures++;
      stderr.writeln('FAIL $name: nothing was thrown');
    } on T {
      stdout.writeln('ok   $name');
    }
  }

  String dump(String trigger, int totals) =>
      '# callgrind format\nversion: 1\ncreator: callgrind-3.22.0\n'
      'cmd: perf_gate --scale=1\npart: 1\n\n'
      'desc: I1 cache: \ndesc: Timerange: Basic block 1 - 2\n'
      'desc: Trigger: $trigger\n\npositions: line\nevents: Ir\n'
      'summary: $totals\n\nob=(1) /x\nfl=(1) ???\nfn=(1) f\n0 $totals\n\n'
      'totals: $totals\n';

  // Callgrind's dumps: one per route, the end of the program ignored.
  check(
    'the route dumps are read by index',
    gate.parseCallgrindDumps([
      dump('Program termination', 7),
      dump('Client Request: route-1', 200),
      dump('Client Request: route-0', 1000),
    ]),
    {1: 200, 0: 1000},
  );
  check(
    'a dump without a route trigger counts nothing',
    gate.parseCallgrindDumps([dump('Program termination', 7)]),
    <int, int>{},
  );
  throws<gate.GateException>(
    'two dumps of one route are refused',
    () => gate.parseCallgrindDumps([
      dump('Client Request: route-0', 1),
      dump('Client Request: route-0', 2),
    ]),
  );
  throws<gate.GateException>(
    'a route dump without totals is refused',
    () => gate.parseCallgrindDumps([
      'desc: Trigger: Client Request: route-0\nevents: Ir\n',
    ]),
  );

  check('median of an odd count', gate.median([5, 1, 3]), 3.0);
  check('median of an even count', gate.median([4, 1, 3, 2]), 2.5);
  throws<ArgumentError>('median of nothing', () => gate.median([]));

  gate.RouteCounts route(String name, int requests, List<int> runs) =>
      gate.RouteCounts(name, requests, 100, runs);

  // The threshold: above it fails, at it passes; per request.
  final comparison = gate.Comparison(
    [
      route('a', 10, [1000, 1002, 1001]),
      route('b', 10, [1000]),
      route('c', 10, [1000]),
    ],
    [
      route('a', 10, [1020, 1020, 1020]), // +1.9% against the median 1001
      route('b', 10, [1021]), // +2.1%
      route('c', 10, [900]), // −10%
    ],
    0.02,
  );
  check('a route at +2.1% fails at 2%', comparison.regressions, ['b']);
  check(
    'per request, the median of the runs',
    comparison.base.first.perRequest,
    100.1,
  );
  check(
    'the spread of the runs',
    comparison.base.first.spread.toStringAsFixed(4),
    '0.0020',
  );
  final failed = comparison.markdown(
    baseLabel: 'B',
    headLabel: 'H',
    reportOnly: false,
  );
  check(
    'the report marks the route over the threshold',
    failed.contains('| b | 100 | 102 | **+2.10%** |'),
    true,
  );
  check(
    'the report names the label',
    failed.contains('**1 route(s) over the threshold:** b.') &&
        failed.contains('`perf-regression-accepted`'),
    true,
  );
  check(
    'with --report-only the report says it was accepted',
    comparison
        .markdown(baseLabel: 'B', headLabel: 'H', reportOnly: true)
        .contains('1 route(s) over the threshold, accepted'),
    true,
  );
  check(
    'a faster route is a negative change',
    comparison.change(2).toStringAsFixed(2),
    '-0.10',
  );
  final passed = gate.Comparison(
    [
      route('a', 1, [1000]),
    ],
    [
      route('a', 1, [1020]),
    ],
    0.02,
  );
  check('+2.00% exactly passes at 2%', passed.regressions, <String>[]);
  check(
    'a passing report says so',
    passed
        .markdown(baseLabel: 'B', headLabel: 'H', reportOnly: false)
        .contains('No route is over the threshold.'),
    true,
  );
  check(
    'a changed response length is shown',
    gate.Comparison(
          [
            gate.RouteCounts('a', 1, 10, [1]),
          ],
          [
            gate.RouteCounts('a', 1, 12, [1]),
          ],
          0.02,
        )
        .markdown(baseLabel: 'B', headLabel: 'H', reportOnly: false)
        .contains('| a (response 10 → 12 bytes) |'),
    true,
  );
  throws<gate.GateException>(
    'revisions with different routes are refused',
    () => gate.Comparison(
      [
        route('a', 1, [1]),
      ],
      [],
      0.02,
    ),
  );

  // Options.
  final options = gate.GateOptions.parse([
    '--base=HEAD^1',
    '--threshold=0.01',
    '--runs=3',
    '--scale=0.5',
    '--report-only',
  ]);
  check('--base', options.base, 'HEAD^1');
  check('--threshold', options.threshold, 0.01);
  check('--runs', options.runs, 3);
  check('--scale', options.scale, 0.5);
  check('--report-only', options.reportOnly, true);
  check(
    'the defaults',
    [
      gate.GateOptions.parse([]).threshold,
      gate.GateOptions.parse([]).runs,
      gate.GateOptions.parse([]).reportOnly,
    ],
    [0.02, 1, false],
  );
  for (final bad in [
    '--runs=0',
    '--threshold=-1',
    '--scale=x',
    '--nope',
    'x',
  ]) {
    throws<FormatException>(
      '$bad is refused',
      () => gate.GateOptions.parse([bad]),
    );
  }

  // What a failed step shows: the compiler's error, not its stack trace.
  const buildOutput = """Running build hooks...
Compiling perf_gate...
bin/perf_gate.dart:213:20: Error: The method 'newHelper' isn't defined for the type 'Router'.
 - 'Router' is from 'package:daravel/src/routing/router.dart'.
Try correcting the name to the name of an existing method.
            router.newHelper();
                   ^^^^^^^^^
Bad state: Generating AOT kernel dill failed!
#0      _Generator.generateKernel (package:dart2native/generate.dart:230)
<asynchronous suspension>
#1      _Progress._stop (package:dartdev/src/progress.dart:246)
<asynchronous suspension>
""";
  final relevant = gate.relevantLines(buildOutput);
  check(
    'the error line comes first',
    relevant.split('\n').first,
    "bin/perf_gate.dart:213:20: Error: The method 'newHelper' isn't "
        "defined for the type 'Router'.",
  );
  check(
    'with the lines after it, without the stack trace',
    [
      relevant.split('\n').length,
      relevant.contains('#0'),
      relevant.contains('asynchronous'),
    ],
    [5, false, false],
  );
  check(
    'without an error line, the last lines',
    gate.relevantLines(
      [for (var i = 1; i <= 30; i++) 'line $i'].join('\n'),
      limit: 3,
    ),
    'line 28\nline 29\nline 30',
  );

  // Every error ends the gate with 2 (0 with --report-only), and the
  // summary says why.
  final temp = Directory.systemTemp.createTempSync('perf-gate-selftest-');
  try {
    Future<(int, String)> guarded(
      Object error, {
      bool reportOnly = false,
    }) async {
      final summary = File('${temp.path}/summary-${error.hashCode}.md');
      final code = await gate.guardedRun(
        gate.GateOptions(summary: summary.path, reportOnly: reportOnly),
        () async => throw error,
      );
      return (code, summary.existsSync() ? summary.readAsStringSync() : '');
    }

    final (baseCode, baseSummary) = await guarded(
      gate.GateException(
        "the base does not build the head's bench/bin/perf_gate.dart",
        details: buildOutput,
        hint: gate.baseBuildHint,
        logFile: '/work/gate-error.log',
      ),
    );
    check('a base that does not build: 2', baseCode, 2);
    check(
      'its summary has the error, the next step and the log',
      [
        baseSummary.contains('**The gate could not measure**'),
        baseSummary.contains("Error: The method 'newHelper'"),
        baseSummary.contains('#0'),
        baseSummary.contains('add the label `perf-regression-accepted`'),
        baseSummary.contains("`gate-error.log` in the job's artifact"),
      ],
      [true, true, false, true, true],
    );
    for (final error in <Object>[
      const FormatException('not JSON'),
      TypeError(),
      const FileSystemException('cannot open', '/x'),
      StateError('x'),
    ]) {
      final (code, summary) = await guarded(error);
      check(
        '${error.runtimeType}: 2, and the summary says so',
        [code, summary.contains('unexpected error')],
        [2, true],
      );
    }
    final (acceptedCode, acceptedSummary) = await guarded(
      const FormatException('x'),
      reportOnly: true,
    );
    check(
      'with --report-only an error ends with 0, and says so',
      [acceptedCode, acceptedSummary.contains('passed: `perf-regression-')],
      [0, true],
    );
    check(
      'a summary that cannot be written does not change the code',
      await gate.guardedRun(
        gate.GateOptions(summary: '${temp.path}/missing/dir/summary.md'),
        () async => throw StateError('x'),
      ),
      2,
    );
    check(
      'a gate that ran returns its own code',
      await gate.guardedRun(gate.GateOptions(), () async => 1),
      1,
    );
  } finally {
    temp.deleteSync(recursive: true);
  }

  if (failures > 0) {
    stderr.writeln('$failures failure(s)');
    exitCode = 1;
  } else {
    stdout.writeln('all passed');
  }
}
