import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../bench/perf_gate/recorded_server.dart';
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
    '--parts=sqlite,oracle',
    '--measure=',
    '--plant=map,listener',
    '--held-limit=0',
    '--jobs=0',
  ]) {
    throws<FormatException>(
      '$bad is refused',
      () => gate.GateOptions.parse([bad]),
    );
  }

  check(
    'the parts keep their order',
    gate.GateOptions.parse(['--parts=native,sqlite']).parts,
    ['sqlite', 'native'],
  );
  check(
    'each part has a label of its own',
    {for (final part in gate.allParts) gate.partLabel(part)}.length,
    gate.allParts.length,
  );
  check(
    'a part behind the native engine answers from the recording of its database',
    [
      for (final part in ['pgsql', 'mysql', 'native-pgsql', 'native-mysql'])
        gate.recordingOf('r', part).split('/').last,
    ],
    ['pgsql.json', 'mysql.json', 'pgsql.json', 'mysql.json'],
  );
  final memoryOnly = gate.GateOptions.parse([
    '--measure=memory',
    '--memory-report-only',
    '--memory-threshold=0.05',
    '--held-limit=16',
    '--jobs=2',
    '--plant=map',
  ]);
  check(
    'the options of memory',
    [
      memoryOnly.measures,
      memoryOnly.memoryThreshold,
      memoryOnly.heldLimit,
      memoryOnly.jobs,
      memoryOnly.plant,
      memoryOnly.acceptsAll,
    ],
    [
      {'memory'},
      0.05,
      16.0,
      2,
      'map',
      true,
    ],
  );
  check(
    'each label accepts its own measure',
    [
      for (final (cpu, memory, args) in [
        (['a'], <String>[], <String>[]),
        (['a'], <String>[], ['--memory-report-only']),
        (['a'], <String>[], ['--report-only']),
        (<String>[], ['a'], ['--report-only']),
        (<String>[], ['a'], ['--memory-report-only']),
        (<String>[], <String>[], <String>[]),
      ])
        gate.gateCode(
          cpu: cpu,
          memory: memory,
          options: gate.GateOptions.parse(args),
        ),
    ],
    [1, 1, 0, 1, 0, 0],
  );

  // Memory: what a request allocates, and what stays of it.
  gate.RouteMemory memory(
    String name,
    int allocated, [
    int held = 0,
    int native = 0,
  ]) => gate.RouteMemory(name, 1000, [allocated], [held], [native]);
  final memories = gate.MemoryComparison(
    [for (final name in 'abcdef'.split('')) memory(name, 100000, 500)],
    [
      memory('a', 102000, 1500), // +2% and 1 byte: both at the limit
      memory('b', 105000), // +5%
      memory('c', 100000, 1600), // 1.1 bytes more
      memory('d', 90000, -9000),
      memory('e', 100000, 500, 8001), // in malloc
      memory('f', 100000, 500, 8000),
    ],
  );
  check('the routes over a limit of memory', memories.regressions, [
    'b',
    'c',
    'e',
  ]);
  final memoryReport = memories.markdown(
    reportOnly: false,
    classes: {
      'c': ['`Leak (x.dart)`: 1.1 bytes'],
    },
  );
  check(
    'the memory report marks what is over, and names label and classes',
    [
      memoryReport.contains('| b | 100 | 105 | **+5.00%** |'),
      memoryReport.contains('| 0.5 / **1.6** |'),
      memoryReport.contains('`memory-regression-accepted`'),
      memoryReport.contains('- `Leak (x.dart)`: 1.1 bytes'),
      memories
          .markdown(reportOnly: true)
          .contains('3 route(s) over a limit, accepted'),
    ],
    [true, true, true, true, true],
  );
  Map<String, Object?> classes(Map<String, (int, int)> held) => {
    'requests': 1000,
    'classes': [
      for (final MapEntry(:key, value: (instances, bytes)) in held.entries)
        {'class': key, 'instances': instances, 'bytes': bytes},
    ],
  };
  check(
    'the classes the head holds more of, the most bytes first',
    gate.classesHeld(
      classes({'_List': (10, 5000)}),
      classes({
        '_List': (10, 5100),
        'Entry': (1000, 32000),
        'Request': (1000, 480000),
      }),
    ),
    [
      '`Request`: 480.0 bytes, 1.00 objects',
      '`Entry`: 32.0 bytes, 1.00 objects',
    ],
  );

  // Runs side by side.
  var running = 0;
  var most = 0;
  Future<int> task(int value) async {
    running++;
    most = running > most ? running : most;
    await Future<void>.delayed(Duration(milliseconds: 5 - value));
    running--;
    return value;
  }

  check(
    'the cores a process may use',
    [
      for (final list in ['12-15,20,26-27', '3', '0-1'])
        gate.allowedCores('Name:\tdart\nCpus_allowed_list:\t$list\nMems:\t0\n'),
      gate.allowedCores('Name:\tdart\n'),
    ],
    [
      [12, 13, 14, 15, 20, 26, 27],
      [3],
      [0, 1],
      <int>[],
    ],
  );
  check(
    'the results keep the order of the tasks',
    await gate.sideBySide([for (var i = 0; i < 5; i++) () => task(i)], 2),
    [0, 1, 2, 3, 4],
  );
  check('no more than so many at once', most, 2);
  var began = 0;
  final failure = await gate
      .sideBySide([
        for (var i = 0; i < 5; i++)
          () async => ++began == 2 ? throw StateError('second') : began,
      ], 1)
      .then<Object?>((_) => null, onError: (Object error) => error);
  check(
    'after a failure none is started',
    [failure, began],
    ['Bad state: second', 2],
  );

  await _recordedServers(check);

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
      bool memoryReportOnly = false,
    }) async {
      final summary = File('${temp.path}/summary-${error.hashCode}.md');
      final code = await gate.guardedRun(
        gate.GateOptions(
          summary: summary.path,
          reportOnly: reportOnly,
          memoryReportOnly: memoryReportOnly,
        ),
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
        baseSummary.contains('add the labels `perf-regression-accepted` and '),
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
      memoryReportOnly: true,
    );
    check(
      'with both labels an error ends with 0, and says so',
      [acceptedCode, acceptedSummary.contains('passed: accepted by label')],
      [0, true],
    );
    check(
      'with one label of two an error ends with 2',
      (await guarded(const FormatException('y'), reportOnly: true)).$1,
      2,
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

/// The servers of the gate, and what records them: a client that writes bytes,
/// the recorder and a recorded server in a row have to give back the recording.
Future<void> _recordedServers(
  void Function(String name, Object? actual, Object? expected) check,
) async {
  Uint8List pg(String type, List<int> body) => Uint8List.fromList([
    ...type.codeUnits,
    ...(ByteData(4)..setInt32(0, body.length + 4)).buffer.asUint8List(),
    ...body,
  ]);
  Uint8List my(int sequence, List<int> body) =>
      Uint8List.fromList([body.length, 0, 0, sequence, ...body]);
  final row = pg('D', [0, 1, 0, 0, 0, 1, 0x37]);
  final columns = pg('T', [0, 0]);
  final done = pg('C', [...'SELECT 1'.codeUnits, 0]);
  final eof = [0xfe, 0, 0, 2, 0];
  final result = [
    ...my(1, [1]),
    ...my(2, [3, ...'def'.codeUnits]),
    ...my(3, eof),
    // It begins with the byte of an OK.
    ...my(4, [0, 0, 7]),
    ...my(5, eof),
  ];

  Future<void> play(
    String protocol,
    Map<String, List<int>> answers,
    List<List<int>> writes, {
    required List<int> unknown,
  }) async {
    final recording = Recording('9.9', {
      for (final MapEntry(:key, :value) in answers.entries)
        key: Uint8List.fromList(value),
    });
    final server = await RecordedServer.start(protocol, recording);
    final recorder = await Recorder.start(
      protocol,
      InternetAddress.loopbackIPv4.address,
      server.port,
    );
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      recorder.port,
    );
    final received = StreamIterator(socket);
    if (protocol == 'mysql') {
      await received.moveNext(); // The greeting.
    }
    for (final bytes in writes) {
      socket.add(bytes);
      await received.moveNext();
    }
    socket.destroy();
    final made = await recorder.stop();
    final file = File(
      '${Directory.systemTemp.createTempSync('perf-gate-').path}/made.json',
    );
    made.write(file);
    final read = Recording.read(file);
    file.parent.deleteSync(recursive: true);
    check(
      '$protocol: what is recorded from a recorded server is its recording',
      [
        read.server,
        for (final MapEntry(:key, :value) in read.answers.entries)
          // The number of a prepared statement is the server's.
          (key, key.startsWith('prepare') ? value.length : value.join(' ')),
      ].join('\n'),
      [
        '9.9',
        for (final key in answers.keys.toList()..sort())
          (
            key,
            key.startsWith('prepare')
                ? answers[key]!.length
                : answers[key]!.join(' '),
          ),
      ].join('\n'),
    );

    final direct = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server.port,
    );
    final answered = StreamIterator(direct);
    if (protocol == 'mysql') {
      await answered.moveNext();
    }
    direct.add(writes.first);
    await answered.moveNext();
    direct.add(unknown);
    await answered.moveNext();
    check(
      '$protocol: a statement that is not in it is an error that names it',
      latin1
          .decode(answered.current)
          .contains('not in the recording of the performance gate: '),
      true,
    );
    direct.destroy();
    await server.stop();
  }

  List<int> text(String value) => [...utf8.encode(value), 0];

  // A server that counts: the row a route finds is another after each update.
  var asked = 0;
  final counting = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  counting.listen((socket) {
    var isStarted = false;
    socket.listen((_) {
      socket.add([
        ...isStarted
            ? pg('C', text('UPDATE ${++asked}'))
            : [
                ...pg('R', [0, 0, 0, 0]),
                ...pg('S', [...text('server_version'), ...text('9.9')]),
              ],
        ...pg('Z', [0x49]),
      ]);
      isStarted = true;
    }, onDone: socket.destroy);
  });
  final first = await Recorder.start(
    'pgsql',
    InternetAddress.loopbackIPv4.address,
    counting.port,
  );
  final client = await Socket.connect(InternetAddress.loopbackIPv4, first.port);
  final replies = StreamIterator(client);
  for (final bytes in [
    [0, 0, 0, 8, 0, 3, 0, 0],
    pg('Q', text('UPDATE a')),
    pg('Q', text('UPDATE a')),
  ]) {
    client.add(bytes);
    await replies.moveNext();
  }
  client.destroy();
  final kept = (await first.stop()).answers['query UPDATE a'];
  await counting.close();
  check(
    'the first answer to a statement is the one that is recorded',
    [asked, latin1.decode(kept ?? const []).contains('UPDATE 1')],
    [2, true],
  );

  await play(
    'pgsql',
    {
      'describe SELECT \$1': [
        ...pg('t', [0, 1, 0, 0, 0, 23]),
        ...columns,
      ],
      'execute 1 SELECT \$1': [...row, ...done],
      'query SET a': pg('C', text('SET')),
    },
    [
      [0, 0, 0, 8, 0, 3, 0, 0],
      [
        ...pg('P', [...text('s1'), ...text('SELECT \$1'), 0, 0]),
        ...pg('D', [0x53, ...text('s1')]),
        ...pg('B', [
          ...[...text(''), ...text('s1')],
          // One parameter of one byte, and the result in the binary format.
          ...[0, 1, 0, 1, 0, 1, 0, 0, 0, 1, 7, 0, 1, 0, 1],
        ]),
        ...pg('E', [...text(''), 0, 0, 0, 0]),
        ...pg('S', []),
      ],
      pg('Q', text('SET a')),
    ],
    unknown: pg('Q', text('SELECT 2')),
  );
  await play(
    'mysql',
    {
      'execute SELECT ?': result,
      'prepare SELECT ?': [
        ...my(1, [0, 9, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0]),
        ...my(2, [3]),
        ...my(3, eof),
        ...my(4, [3]),
        ...my(5, eof),
      ],
      'query SET a': my(1, [0, 0, 0, 2, 0, 0, 0]),
    },
    [
      my(1, [1, 2, 3]),
      my(0, [0x16, ...'SELECT ?'.codeUnits]),
      // The first statement that is prepared has the number 1.
      my(0, [0x17, 1, 0, 0, 0, 0, 1, 0, 0, 0]),
      my(0, [3, ...'SET a'.codeUnits]),
    ],
    unknown: my(0, [3, ...'SELECT 2'.codeUnits]),
  );
}
