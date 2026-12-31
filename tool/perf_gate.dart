import 'dart:convert';
import 'dart:io';

/// The performance gate: counts what a set of HTTP + ORM + JSON requests
/// costs on two revisions, in instructions and in memory, and fails when one
/// route costs more on the head than on the base.
///
/// ```bash
/// dart run tool/perf_gate.dart                  # the working tree against
///                                               # its merge-base with origin/main
/// dart run tool/perf_gate.dart --base=HEAD^1    # CI: the merge commit against main
/// ```
///
/// The workload is `bench/bin/perf_gate.dart`: a Chirper-like application
/// with four routes and, through a database client, two that write (a row
/// created, a row updated by its key); two more, a rate limited route and one
/// with a token, a rate limit and a cached value, run on SQLite in process and
/// on the native engine only. Its parts: on SQLite in process,
/// through the clients of PostgreSQL and MySQL against a server that answers
/// from a recording, served by `dart:io` and by the native engine on a socket
/// (one route with a new connection for each request as well), and the routes
/// that write through both, engine and client. The head's copy of it is built
/// on both revisions (a git worktree of the base, in the work directory), AOT.
/// No stored baseline, and the speed of the runner does not matter.
///
/// **CPU**: each build runs under Valgrind's Callgrind, which counts the
/// instructions executed, on whatever machine. Only the measured requests
/// are counted, not the boot or the warm-up
/// (`bench/perf_gate/client_requests.c`). The Dart VM runs with
/// `--deterministic` (no concurrent marking or
/// sweeping, no parallel scavenging, a fixed random seed, a heap growth
/// policy that does not read the clock), marking and compaction on the
/// mutator thread, and thread pool workers that stay. A count then
/// repeats from run to run to within 0.3% on Linux x64, and to within 0.6%
/// with a new connection for each request; what is left is
/// work the framework does once a second of wall time (the
/// maintenance-mode check), which each route's run is long enough to
/// dilute. Between revisions, a change of what is allocated can move
/// garbage collection from one route to another, by up to about 0.3%: a
/// result near the threshold can flip.
///
/// **Memory**: each build runs natively and reads the counters of its heap:
/// the bytes a request allocates, and the bytes that are still held after
/// 10,000 more of them and full collections. Both repeat to within 0.01%.
/// What malloc has given out is looked at as well, for the native engine
/// holds its memory there; that repeats to within 3 bytes for a request.
/// When more is held, the classes of the objects are named, from the VM
/// service.
///
/// Options: `--base=<rev>`, `--measure=cpu,memory`,
/// `--parts=sqlite,pgsql,mysql,io,native,native-pgsql,native-mysql`,
/// `--threshold=0.02` (of the
/// instructions), `--memory-threshold=0.02` (of the bytes allocated),
/// `--held-limit=1` (bytes for each request), `--runs=1` (runs of each
/// revision; their median is compared), `--scale=1` (requests per route),
/// `--jobs=<n>` (runs side by side; the processors, 4 at most),
/// `--valgrind=valgrind`, `--work=<dir>` (the builds and Callgrind's
/// dumps stay there; by default a temporary directory, removed),
/// `--summary=<file>` (the Markdown report is appended, e.g.
/// `$GITHUB_STEP_SUMMARY`), `--json=<file>`,
/// `--report-only` (report a CPU regression but end with 0; the
/// `perf-regression-accepted` label of a pull request),
/// `--memory-report-only` (the same for memory;
/// `memory-regression-accepted`), `--plant=map|listener|allocation` (a fault
/// planted in the head's runs, to see the gate find it).
///
/// CPU needs `taskset` (util-linux), `valgrind` (its headers too, `valgrind/callgrind.h`, which
/// Ubuntu's package has) and a C compiler (`cc`, or `CC`). Linux only.
///
/// It ends with 0 when no route is over a limit, 1 when one is, 2
/// when it could not measure (a build failed, valgrind is missing, or any
/// other error; the summary then says why), and 64 on an
/// unknown option. With `--report-only` and `--memory-report-only`, 0
/// instead of 2 as well (one of them is enough when only that is measured).
/// The base's worktree and a temporary work directory are removed also on an
/// error and on Ctrl-C or a SIGINT or SIGTERM sent to the gate alone.
Future<void> main(List<String> args) async {
  final GateOptions options;
  try {
    options = GateOptions.parse(args);
  } on FormatException catch (error) {
    stderr
      ..writeln(error.message)
      ..writeln(
        'Usage: dart run tool/perf_gate.dart [--base=<rev>] '
        '[--measure=cpu,memory] [--parts=${allParts.join(',')}] '
        '[--threshold=0.02] [--memory-threshold=0.02] [--held-limit=1] '
        '[--runs=1] [--scale=1] [--jobs=<n>] [--valgrind=valgrind] '
        '[--work=<dir>] [--summary=<file>] [--json=<file>] [--report-only] '
        '[--memory-report-only] [--plant=map|listener|allocation]',
      );
    exitCode = 64;
    return;
  }
  // Ctrl-C (or SIGINT or SIGTERM sent to this process alone): the step
  // that runs is stopped and waited for, then the base's worktree and the
  // temporary directory are removed before the process ends.
  final signals = [
    for (final (signal, code) in [
      (ProcessSignal.sigint, 130),
      (ProcessSignal.sigterm, 143),
    ])
      signal.watch().listen((_) => _interrupted(code)),
  ];
  try {
    exitCode = await guardedRun(options, () => _run(options));
  } finally {
    for (final subscription in signals) {
      await subscription.cancel();
    }
  }
}

/// The steps running now (git, a build, the runs), for [_interrupted].
final Set<Process> _children = {};

var _interrupting = false;

/// Stops the [_children] and waits for them (a `git worktree add` still writes into
/// the directory that is about to be removed, and a child started with
/// `Process.start` does not get a signal sent to this process alone),
/// then removes what the gate made and exits with [code].
Future<void> _interrupted(int code) async {
  if (_interrupting) {
    return;
  }
  _interrupting = true;
  final children = [..._children];
  for (final child in children) {
    child.kill(ProcessSignal.sigint);
  }
  for (final child in children) {
    var ended = await child.exitCode
        .then((_) => true)
        .timeout(const Duration(seconds: 10), onTimeout: () => false);
    if (!ended) {
      child.kill(ProcessSignal.sigkill);
      ended = await child.exitCode
          .then((_) => true)
          .timeout(const Duration(seconds: 5), onTimeout: () => false);
    }
    if (!ended) {
      _log('pid ${child.pid} did not end; removing the work all the same');
    }
  }
  _cleanUp?.call();
  exit(code);
}

/// Runs [body] and returns its exit code, or, when it throws, reports why
/// the gate could not measure (on stderr, and in `--summary`) and returns
/// 2, or 0 with `--report-only`. Any error counts, not only a
/// [GateException]: the job's result is always 0, 1 or 2.
Future<int> guardedRun(GateOptions options, Future<int> Function() body) async {
  try {
    return await body();
  } on Object catch (error, stackTrace) {
    if (_interrupting) {
      // A step stopped by Ctrl-C: _interrupted reports and exits.
      return 130;
    }
    final failure = error is GateException
        ? error
        : GateException(
            'unexpected error: $error',
            details: '$error\n$stackTrace',
          );
    stderr.writeln('perf gate: ${failure.message}');
    if (failure.details case final details?) {
      stderr.writeln(details);
    }
    if (failure.hint case final hint?) {
      stderr.writeln('perf gate: $hint');
    }
    if (options.summary case final summary?) {
      try {
        File(summary).writeAsStringSync(
          failure.markdown(reportOnly: options.acceptsAll),
          mode: FileMode.append,
        );
      } on Object catch (summaryError) {
        stderr.writeln('perf gate: cannot write $summary: $summaryError');
      }
    }
    return options.acceptsAll ? 0 : 2;
  }
}

/// Removes what the running gate made (see [_run]); `null` when there is
/// nothing to remove.
void Function()? _cleanUp;

/// The relative increase of instructions per request above which a route
/// fails the gate: +2%.
const double defaultThreshold = 0.02;

/// The same of the bytes allocated for a request: +2%, some hundred times
/// what they differ by from run to run.
const double defaultMemoryThreshold = 0.02;

/// The bytes for each request that the head may hold more than the base
/// after all of them. The smallest object is 16 bytes, so one that stays
/// after every tenth request is over it.
const double defaultHeldLimit = 1;

/// The same of what malloc has given out. The library of the VM uses it too,
/// and that differs by up to 3 bytes from run to run.
const double nativeHeldLimit = 8;

/// The parts of the workload, in the order of the report.
const List<String> allParts = [
  'sqlite',
  'pgsql',
  'mysql',
  'io',
  'native',
  'native-pgsql',
  'native-mysql',
];

/// What a part is called in the report. That of SQLite has no name: its
/// routes are called as they were when they were the only ones.
String partLabel(String part) => switch (part) {
  'sqlite' => '',
  'pgsql' => 'PostgreSQL client: ',
  'mysql' => 'MySQL client: ',
  'io' => 'dart:io: ',
  'native-pgsql' => 'native engine, PostgreSQL client: ',
  'native-mysql' => 'native engine, MySQL client: ',
  _ => 'native engine: ',
};

/// The recording under [root] that the database server of [part] answers
/// from; a part on SQLite has none and does not look for it.
String recordingOf(String root, String part) =>
    '$root/bench/perf_gate/recordings/${part.split('-').last}.json';

/// The label of a pull request that accepts more CPU, and more memory.
const String cpuLabel = 'perf-regression-accepted';
const String memoryLabel = 'memory-regression-accepted';

/// The VM flags of the runs that measure CPU (see the library comment).
const String vmOptions =
    '--deterministic,--marker_tasks=0,--compactor_tasks=0,'
    '--worker_timeout_millis=3600000';

/// Those of the runs that measure memory: a young generation of 64 MB, of
/// which `_Heap.portion` in the workload is half, that is never smaller.
const String memoryVmOptions =
    '$vmOptions,--new_gen_semi_max_size=64,--new_gen_semi_initial_size=64';

/// How long the server and the client beside the workload wait under
/// Callgrind (`PERF_GATE_PAUSE_US`), in microseconds.
const String pause = '1000';

/// What the gate was asked to do.
final class GateOptions {
  GateOptions({
    this.base,
    this.measures = const {'cpu', 'memory'},
    this.parts = allParts,
    this.threshold = defaultThreshold,
    this.memoryThreshold = defaultMemoryThreshold,
    this.heldLimit = defaultHeldLimit,
    this.runs = 1,
    this.scale = 1,
    this.valgrind = 'valgrind',
    this.work,
    this.summary,
    this.json,
    this.reportOnly = false,
    this.memoryReportOnly = false,
    this.plant,
    int? jobs,
  }) : jobs = jobs ?? Platform.numberOfProcessors.clamp(1, 4);

  /// Reads `--name=value` options; a [FormatException] for anything else.
  factory GateOptions.parse(List<String> args) {
    String? base;
    var measures = const {'cpu', 'memory'};
    var parts = allParts;
    var threshold = defaultThreshold;
    var memoryThreshold = defaultMemoryThreshold;
    var heldLimit = defaultHeldLimit;
    int? jobs;
    String? plant;
    var memoryReportOnly = false;
    var runs = 1;
    num scale = 1;
    var valgrind = 'valgrind';
    String? work;
    String? summary;
    String? json;
    var reportOnly = false;
    for (final arg in args) {
      if (arg == '--report-only') {
        reportOnly = true;
        continue;
      }
      if (arg == '--memory-report-only') {
        memoryReportOnly = true;
        continue;
      }
      final match = RegExp(r'^--([a-z-]+)=(.+)$').firstMatch(arg);
      if (match == null) {
        throw FormatException('Unknown option: $arg');
      }
      final value = match[2]!;
      switch (match[1]) {
        case 'base':
          base = value;
        case 'measure':
          measures = _some(arg, value, const ['cpu', 'memory']).toSet();
        case 'parts':
          parts = _some(arg, value, allParts);
        case 'plant':
          plant = const {'map', 'listener', 'allocation'}.contains(value)
              ? value
              : throw FormatException('Unknown fault: $arg');
        case 'jobs':
          jobs = _positive(arg, int.tryParse(value));
        case 'threshold':
          threshold = _positive(arg, double.tryParse(value));
        case 'memory-threshold':
          memoryThreshold = _positive(arg, double.tryParse(value));
        case 'held-limit':
          heldLimit = _positive(arg, double.tryParse(value));
        case 'runs':
          runs = _positive(arg, int.tryParse(value)).toInt();
        case 'scale':
          scale = _positive(arg, num.tryParse(value));
        case 'valgrind':
          valgrind = value;
        case 'work':
          work = value;
        case 'summary':
          summary = value;
        case 'json':
          json = value;
        default:
          throw FormatException('Unknown option: $arg');
      }
    }
    return GateOptions(
      base: base,
      measures: measures,
      parts: parts,
      threshold: threshold,
      memoryThreshold: memoryThreshold,
      heldLimit: heldLimit,
      jobs: jobs,
      plant: plant,
      memoryReportOnly: memoryReportOnly,
      runs: runs,
      scale: scale,
      valgrind: valgrind,
      work: work,
      summary: summary,
      json: json,
      reportOnly: reportOnly,
    );
  }

  /// The names of [value] that are among [known], in the order of those.
  static List<String> _some(String arg, String value, List<String> known) {
    final named = value.split(',').toSet();
    return named.difference(known.toSet()).isEmpty
        ? [
            for (final one in known)
              if (named.contains(one)) one,
          ]
        : throw FormatException('Not of ${known.join(', ')}: $arg');
  }

  static T _positive<T extends num>(String arg, T? value) =>
      value != null && value > 0
      ? value
      : throw FormatException('Not a positive number: $arg');

  final String? base;

  /// `cpu`, `memory`.
  final Set<String> measures;
  final List<String> parts;
  final double threshold;
  final double memoryThreshold;
  final double heldLimit;

  /// How many runs go on at the same time: none of what is counted depends on
  /// how fast a run is.
  final int jobs;

  /// The fault in the head's runs.
  final String? plant;
  final int runs;
  final num scale;
  final String valgrind;
  final String? work;
  final String? summary;
  final String? json;
  final bool reportOnly;
  final bool memoryReportOnly;

  /// Whether everything that is measured is accepted whatever it costs.
  bool get acceptsAll =>
      (reportOnly || !measures.contains('cpu')) &&
      (memoryReportOnly || !measures.contains('memory'));
}

/// The gate could not measure: the message says why.
final class GateException implements Exception {
  GateException(this.message, {this.details, this.hint, this.logFile});

  /// What failed, in one line.
  final String message;

  /// The whole output of the step that failed (a compiler's, say).
  final String? details;

  /// What to do about it.
  final String? hint;

  /// Where [details] were kept, when the work directory is kept.
  final String? logFile;

  GateException withLog(String path) =>
      GateException(message, details: details, hint: hint, logFile: path);

  /// The job summary's section for a gate that could not measure: the
  /// message, the relevant lines of [details], [hint].
  String markdown({required bool reportOnly}) {
    final out = StringBuffer()
      ..writeln('### Performance gate')
      ..writeln()
      ..writeln(
        '**The gate could not measure**'
        '${reportOnly ? ' (passed: accepted by label)' : ''}: '
        '$message',
      );
    if (details case final details?) {
      out
        ..writeln()
        ..writeln('```')
        ..writeln(relevantLines(details))
        ..writeln('```');
    }
    if (hint case final hint?) {
      out
        ..writeln()
        ..writeln(hint);
    }
    if (details != null) {
      out
        ..writeln()
        ..writeln(
          logFile == null
              ? 'The whole output is in the log of this step.'
              : 'The whole output is `${logFile!.split('/').last}` in the '
                    "job's artifact, and in the log of this step.",
        );
    }
    return out.toString();
  }

  @override
  String toString() => message;
}

/// The lines of a failed step's [output] worth reading first: each error
/// line (`file:line:col: Error: ...`, `error:`) with the few lines after
/// it, without stack frames, at most [limit] lines; the last [limit]
/// lines when no line is an error.
String relevantLines(String output, {int limit = 20}) {
  final lines = [
    for (final line in output.split('\n'))
      if (!RegExp(r'^#\d+\s').hasMatch(line) &&
          line.trim() != '<asynchronous suspension>')
        line.trimRight(),
  ];
  final error = RegExp(r'\bError:|\berror:|\berror -', caseSensitive: true);
  final picked = <String>[];
  for (var i = 0; i < lines.length && picked.length < limit; i++) {
    if (!error.hasMatch(lines[i])) {
      continue;
    }
    picked.add(lines[i]);
    final start = i;
    while (i + 1 < lines.length &&
        i + 1 <= start + 4 &&
        lines[i + 1].isNotEmpty &&
        !error.hasMatch(lines[i + 1]) &&
        picked.length < limit) {
      i++;
      picked.add(lines[i]);
    }
  }
  if (picked.isEmpty) {
    final rest = lines.where((line) => line.isNotEmpty).toList();
    picked.addAll(rest.skip(rest.length > limit ? rest.length - limit : 0));
  }
  return picked.join('\n');
}

/// What to do when the base does not build the head's workload.
const String baseBuildHint =
    'The workload is built from the pull request on both revisions, so it '
    'can only use what the base has. Either make `bench/bin/perf_gate.dart` '
    'build on the base too (use a new API in it in a later pull request), '
    'or add the labels `$cpuLabel` and `$memoryLabel` to pass the gate for '
    'this pull request.';

/// What to do when a statement is not in the recording of a database.
const String recordingHint =
    'The server of this part answers from `bench/perf_gate/recordings/`, by '
    'the text of the statement. Record the new ones from a real server '
    '(`bench/README.md`, "The recorded servers"); the old ones stay, so the '
    'base finds its own.';

/// One route of the workload as one revision ran it.
final class RouteCounts {
  RouteCounts(this.name, this.requests, this.responseBytes, this.runs);

  final String name;

  /// Measured requests per run.
  final int requests;

  /// The length of the route's response body.
  final int responseBytes;

  /// The instructions of the measured requests, one entry per run.
  final List<int> runs;

  /// The median of [runs], per request.
  double get perRequest => median(runs) / requests;

  /// (max - min) / min of [runs]: how far the runs of this revision were
  /// apart.
  double get spread {
    final sorted = [...runs]..sort();
    return sorted.last / sorted.first - 1;
  }
}

/// The median of [values] (the mean of the two middle ones for an even
/// count).
double median(List<int> values) {
  if (values.isEmpty) {
    throw ArgumentError.value(values, 'values', 'is empty');
  }
  final sorted = [...values]..sort();
  final middle = sorted.length ~/ 2;
  return sorted.length.isOdd
      ? sorted[middle].toDouble()
      : (sorted[middle - 1] + sorted[middle]) / 2;
}

/// The instructions of each `route-<index>` dump of Callgrind, by index:
/// [dumps] are the texts of the files `--callgrind-out-file` and the
/// client request `CALLGRIND_DUMP_STATS_AT` wrote. A dump of another
/// trigger (the end of the program) is ignored.
Map<int, int> parseCallgrindDumps(Iterable<String> dumps) {
  final counts = <int, int>{};
  for (final text in dumps) {
    final trigger = RegExp(
      r'^desc: Trigger: Client Request: route-(\d+)\s*$',
      multiLine: true,
    ).firstMatch(text);
    if (trigger == null) {
      continue;
    }
    final totals = RegExp(
      r'^(?:totals|summary): (\d+)',
      multiLine: true,
    ).firstMatch(text);
    if (totals == null) {
      throw GateException('a Callgrind dump without totals: ${trigger[0]}');
    }
    final index = int.parse(trigger[1]!);
    if (counts.containsKey(index)) {
      throw GateException('two Callgrind dumps of route-$index');
    }
    counts[index] = int.parse(totals[1]!);
  }
  return counts;
}

/// The head's routes against the base's, in the workload's order.
final class Comparison {
  Comparison(this.base, this.head, this.threshold) {
    if (base.length != head.length) {
      throw GateException(
        'the base measured ${base.length} routes and the head ${head.length}',
      );
    }
  }

  final List<RouteCounts> base;
  final List<RouteCounts> head;
  final double threshold;

  /// head / base - 1 of the instructions per request of route [index].
  double change(int index) =>
      head[index].perRequest / base[index].perRequest - 1;

  /// Whether route [index] is over [threshold] (by more than a rounding
  /// error: +2.00% passes a threshold of 2%).
  bool over(int index) => change(index) > threshold + 1e-9;

  /// The names of the routes over [threshold].
  List<String> get regressions => [
    for (var i = 0; i < base.length; i++)
      if (over(i)) head[i].name,
  ];

  /// The report: a table of the routes, and the verdict.
  String markdown({
    required String baseLabel,
    required String headLabel,
    required bool reportOnly,
    String? details,
  }) {
    final out = StringBuffer()
      ..writeln('### CPU per request (instructions, Callgrind)')
      ..writeln()
      ..writeln(
        'Base $baseLabel against head $headLabel, '
        '${base.first.runs.length} run(s) each (median). A route fails '
        'above ${percent(threshold)}.',
      )
      ..writeln()
      ..writeln('| Route | Base | Head | Change | Spread (base / head) |')
      ..writeln('| :-- | --: | --: | --: | --: |');
    for (var i = 0; i < base.length; i++) {
      final bytes = base[i].responseBytes == head[i].responseBytes
          ? ''
          : ' (response ${base[i].responseBytes} → '
                '${head[i].responseBytes} bytes)';
      out.writeln(
        '| ${head[i].name}$bytes '
        '| ${count(base[i].perRequest)} '
        '| ${count(head[i].perRequest)} '
        '| ${over(i) ? '**${percent(change(i))}**' : percent(change(i))} '
        '| ${_spread(base[i])} / ${_spread(head[i])} |',
      );
    }
    out.writeln();
    final failed = regressions;
    if (failed.isEmpty) {
      out.writeln('No route is over the threshold.');
    } else if (reportOnly) {
      out.writeln(
        '${failed.length} route(s) over the threshold, accepted '
        '(`$cpuLabel`): ${failed.join('; ')}.',
      );
    } else {
      out.writeln(
        '**${failed.length} route(s) over the threshold:** '
        '${failed.join('; ')}. If the cost is intended, say why in the pull '
        'request and add the label `$cpuLabel`.',
      );
    }
    if (details != null) {
      out
        ..writeln()
        ..writeln(details);
    }
    return out.toString();
  }

  Map<String, Object?> toJson() => {
    'threshold': threshold,
    'routes': [
      for (var i = 0; i < base.length; i++)
        {
          'route': head[i].name,
          'requests': head[i].requests,
          'base_instructions': base[i].runs,
          'head_instructions': head[i].runs,
          'base_per_request': base[i].perRequest,
          'head_per_request': head[i].perRequest,
          'base_response_bytes': base[i].responseBytes,
          'head_response_bytes': head[i].responseBytes,
          'change': change(i),
        },
    ],
    'regressions': regressions,
  };

  static String count(double value) {
    final digits = value.round().toString();
    final out = StringBuffer();
    for (var i = 0; i < digits.length; i++) {
      if (i > 0 && (digits.length - i) % 3 == 0) {
        out.write(',');
      }
      out.write(digits[i]);
    }
    return out.toString();
  }

  static String percent(double value) =>
      '${value >= 0 ? '+' : '−'}${(value.abs() * 100).toStringAsFixed(2)}%';

  static String _spread(RouteCounts counts) => counts.runs.length < 2
      ? '–'
      : '${(counts.spread * 100).toStringAsFixed(3)}%';
}

/// The memory of one route as one revision ran it.
final class RouteMemory {
  RouteMemory(
    this.name,
    this.requests,
    this.allocated,
    this.held,
    this.heldNative, {
    this.part = 'sqlite',
    this.index = 0,
  });

  final String name;

  /// Its part of the workload, and its number there.
  final String part;
  final int index;

  /// Measured requests per run.
  final int requests;

  /// One entry per run: the bytes all requests allocated; those of the heap
  /// that are held after them and were not before; the same of malloc.
  final List<int> allocated;
  final List<int> held;
  final List<int> heldNative;

  double get allocatedPerRequest => median(allocated) / requests;
  double get heldPerRequest => median(held) / requests;
  double get heldNativePerRequest => median(heldNative) / requests;
}

/// The memory of the head's routes against the base's.
final class MemoryComparison {
  MemoryComparison(
    this.base,
    this.head, {
    this.threshold = defaultMemoryThreshold,
    this.heldLimit = defaultHeldLimit,
  }) {
    if (base.length != head.length) {
      throw GateException(
        'the base measured ${base.length} routes and the head ${head.length}',
      );
    }
  }

  final List<RouteMemory> base;
  final List<RouteMemory> head;
  final double threshold;
  final double heldLimit;

  /// head / base - 1 of the bytes a request of route [index] allocates.
  double change(int index) =>
      head[index].allocatedPerRequest / base[index].allocatedPerRequest - 1;

  /// The bytes the head holds more for each request, in the heap or malloc.
  double heldMore(int index) =>
      head[index].heldPerRequest - base[index].heldPerRequest;
  double heldNativeMore(int index) =>
      head[index].heldNativePerRequest - base[index].heldNativePerRequest;

  bool allocatesMore(int index) => change(index) > threshold + 1e-9;

  /// Whether route [index] holds more than the limits let it. Of malloc only
  /// what is over [nativeHeldLimit].
  bool holdsMore(int index) =>
      heldMore(index) > heldLimit || heldNativeMore(index) > nativeHeldLimit;

  /// The names of the routes over a limit.
  List<String> get regressions => [
    for (var i = 0; i < base.length; i++)
      if (allocatesMore(i) || holdsMore(i)) head[i].name,
  ];

  /// The report. [classes] names what is held, by the name of the route.
  String markdown({
    required bool reportOnly,
    Map<String, List<String>> classes = const {},
  }) {
    String mark(bool over, String text) => over ? '**$text**' : text;
    String bytes(double value) => value.abs() < 0.05
        ? '0'
        : '${value < 0 ? '−' : ''}${value.abs().toStringAsFixed(1)}';
    final out = StringBuffer()
      ..writeln('### Memory per request (bytes)')
      ..writeln()
      ..writeln(
        'Allocated for a request, and still held for each of '
        '${head.first.requests} requests after full collections. A route '
        'fails above ${Comparison.percent(threshold)} allocated, '
        '${bytes(heldLimit)} more held in the heap or '
        '${bytes(nativeHeldLimit)} more in malloc.',
      )
      ..writeln()
      ..writeln(
        '| Route | Base | Head | Change | Held (base / head) '
        '| Held in malloc (base / head) |',
      )
      ..writeln('| :-- | --: | --: | --: | --: | --: |');
    for (var i = 0; i < base.length; i++) {
      out.writeln(
        '| ${head[i].name} '
        '| ${Comparison.count(base[i].allocatedPerRequest)} '
        '| ${Comparison.count(head[i].allocatedPerRequest)} '
        '| ${mark(allocatesMore(i), Comparison.percent(change(i)))} '
        '| ${bytes(base[i].heldPerRequest)} / '
        '${mark(heldMore(i) > heldLimit, bytes(head[i].heldPerRequest))} '
        '| ${bytes(base[i].heldNativePerRequest)} / '
        '${mark(heldNativeMore(i) > nativeHeldLimit, bytes(head[i].heldNativePerRequest))} |',
      );
    }
    out.writeln();
    final failed = regressions;
    if (failed.isEmpty) {
      out.writeln('No route is over a limit.');
    } else if (reportOnly) {
      out.writeln(
        '${failed.length} route(s) over a limit, accepted '
        '(`$memoryLabel`): ${failed.join('; ')}.',
      );
    } else {
      out.writeln(
        '**${failed.length} route(s) over a limit:** ${failed.join('; ')}. '
        'If that is intended, say why in the pull request and add the label '
        '`$memoryLabel`. What is held for each request is a leak unless it '
        'ends somewhere.',
      );
    }
    for (final MapEntry(key: route, value: names) in classes.entries) {
      out
        ..writeln()
        ..writeln(
          'What the head holds more than the base, $route, by class (as the '
          'JIT compiles it, for each request):',
        )
        ..writeln();
      for (final name in names) {
        out.writeln('- $name');
      }
    }
    return out.toString();
  }

  Map<String, Object?> toJson() => {
    'threshold': threshold,
    'held_limit': heldLimit,
    'native_held_limit': nativeHeldLimit,
    'routes': [
      for (var i = 0; i < base.length; i++)
        {
          'route': head[i].name,
          'requests': head[i].requests,
          'base_allocated': base[i].allocated,
          'head_allocated': head[i].allocated,
          'base_held': base[i].held,
          'head_held': head[i].held,
          'base_held_native': base[i].heldNative,
          'head_held_native': head[i].heldNative,
          'change': change(i),
          'held_more': heldMore(i),
          'held_native_more': heldNativeMore(i),
        },
    ],
    'regressions': regressions,
  };
}

/// What the head holds more than the base of each class, for each request:
/// [base] and [head] are what `--classes` of the workload said of one route.
List<String> classesHeld(
  Map<String, Object?> base,
  Map<String, Object?> head, {
  double limit = defaultHeldLimit,
}) {
  final requests = head['requests']! as int;
  Map<String, (int, int)> read(Map<String, Object?> route) => {
    for (final entry in route['classes']! as List<Object?>)
      if (entry case {
        'class': final String name,
        'instances': final int instances,
        'bytes': final int bytes,
      })
        name: (instances, bytes),
  };
  final before = read(base);
  final more = [
    for (final MapEntry(key: name, value: (instances, bytes)) in read(
      head,
    ).entries)
      (
        name: name,
        instances: (instances - (before[name]?.$1 ?? 0)) / requests,
        bytes: (bytes - (before[name]?.$2 ?? 0)) / requests,
      ),
  ]..sort((a, b) => b.bytes.compareTo(a.bytes));
  return [
    for (final one in more)
      if (one.bytes > limit)
        '`${one.name}`: ${one.bytes.toStringAsFixed(1)} bytes, '
            '${one.instances.toStringAsFixed(2)} objects',
  ];
}

/// The cores this process may use, from the text of `/proc/self/status`.
List<int> allowedCores(String status) {
  final list = RegExp(
    r'^Cpus_allowed_list:\s*([\d,-]+)$',
    multiLine: true,
  ).firstMatch(status)?[1];
  return [
    for (final range in list?.split(',') ?? const <String>[])
      if (range.split('-').map(int.parse).toList() case [
        final first,
        ...final rest,
      ])
        for (var core = first; core <= (rest.firstOrNull ?? first); core++)
          core,
  ];
}

/// Runs [tasks], [jobs] at a time, and gives what they gave in their order.
/// After a failure none is started any more, and it is thrown when those that
/// were running have ended.
Future<List<T>> sideBySide<T>(
  List<Future<T> Function()> tasks,
  int jobs,
) async {
  final results = List<T?>.filled(tasks.length, null);
  var next = 0;
  (Object, StackTrace)? failure;
  Future<void> work() async {
    while (next < tasks.length && failure == null) {
      final index = next++;
      try {
        results[index] = await tasks[index]();
      } on Object catch (error, stackTrace) {
        failure ??= (error, stackTrace);
      }
    }
  }

  await Future.wait([for (var i = 0; i < jobs; i++) work()]);
  if (failure case (final error, final stackTrace)?) {
    Error.throwWithStackTrace(error, stackTrace);
  }
  return results.cast<T>();
}

Future<int> _run(GateOptions options) async {
  final started = DateTime.now();
  if (!Platform.isLinux) {
    throw GateException('Callgrind runs on Linux only.');
  }
  final root = (await _git(['rev-parse', '--show-toplevel'], '.')).trim();
  final baseRev =
      options.base ??
      (await _git(['merge-base', 'HEAD', 'origin/main'], root)).trim();
  final baseSha = (await _git([
    'rev-parse',
    '--verify',
    '$baseRev^{commit}',
  ], root)).trim();
  final headSha = (await _git(['rev-parse', 'HEAD'], root)).trim();
  final dirty = (await _git(['status', '--porcelain'], root)).trim().isNotEmpty;
  final measuresCpu = options.measures.contains('cpu');
  final valgrindVersion = measuresCpu
      ? (await _exec(options.valgrind, ['--version'], root)).trim()
      : null;

  final temporary = options.work == null;
  final work = temporary
      ? Directory.systemTemp.createTempSync('daravel-perf-gate-')
      : (Directory(options.work!)..createSync(recursive: true));
  final baseTree = Directory('${work.path}/base');
  if (baseTree.existsSync()) {
    throw GateException('${baseTree.path} exists: remove it, or use --work');
  }
  void cleanUp() => _removeWork(root, baseTree, temporary ? work : null);
  _cleanUp = cleanUp;
  try {
    final library = measuresCpu
        ? await _clientRequests(root, work.path, options.valgrind)
        : null;
    _log('base ${_short(baseSha)}: a worktree in ${baseTree.path}');
    await _git(['worktree', 'add', '--detach', baseTree.path, baseSha], root);
    // The head's workload on both revisions: the same requests are counted.
    copyWorkload(root, baseTree.path);
    _copySqliteDownloads(root, baseTree.path);
    await _exec(Platform.resolvedExecutable, ['pub', 'get'], baseTree.path);

    final trees = {'base': baseTree.path, 'head': root};
    final builds = Map.fromIterables(
      trees.keys,
      await sideBySide([
        for (final MapEntry(key: name, value: tree) in trees.entries)
          () => _build(name, tree, '${work.path}/build-$name'),
      ], options.jobs),
    );

    // Every run is a process of its own and counts the same whatever runs
    // beside it.
    final tasks = [
      for (final measure in options.measures)
        for (final part in options.parts)
          for (var run = 1; run <= options.runs; run++)
            for (final name in trees.keys)
              (measure: measure, part: part, run: run, name: name),
    ];
    _log(
      '${tasks.length} runs of ${options.parts.join(', ')}, '
      '${options.jobs} at a time',
    );
    final cores = allowedCores(File('/proc/self/status').readAsStringSync());
    final runs = await sideBySide([
      for (final (:measure, :part, :run, :name) in tasks)
        () async {
          // With more jobs than cores some have none of their own.
          final core = measure == 'cpu' && part == 'io' && cores.isNotEmpty
              ? cores.removeAt(0)
              : null;
          try {
            return await _measure(
              builds[name]!,
              measure == 'cpu' ? library : null,
              '${work.path}/${measure == 'cpu' ? 'callgrind' : measure}'
              '-$name-$part-$run',
              recordingOf(root, part),
              part,
              options,
              isHead: name == 'head',
              core: core,
            );
          } on GateException catch (error) {
            throw GateException(
              'the $name could not run the part $part ($measure): '
              '${error.message}',
              details: error.details,
              hint: error.details?.contains('not in the recording') ?? false
                  ? recordingHint
                  : null,
            );
          } finally {
            if (core != null) {
              cores.add(core);
            }
          }
        },
    ], options.jobs);
    List<_Run> of(String measure, String part, String name) => [
      for (final (i, task) in tasks.indexed)
        if (task.measure == measure && task.part == part && task.name == name)
          runs[i],
    ];

    final cpu = measuresCpu
        ? Comparison(
            [
              for (final part in options.parts)
                ..._routes(of('cpu', part, 'base'), part),
            ],
            [
              for (final part in options.parts)
                ..._routes(of('cpu', part, 'head'), part),
            ],
            options.threshold,
          )
        : null;
    final memory = options.measures.contains('memory')
        ? MemoryComparison(
            [
              for (final part in options.parts)
                ..._memoryRoutes(of('memory', part, 'base'), part),
            ],
            [
              for (final part in options.parts)
                ..._memoryRoutes(of('memory', part, 'head'), part),
            ],
            threshold: options.memoryThreshold,
            heldLimit: options.heldLimit,
          )
        : null;
    final classes = memory == null
        ? const <String, List<String>>{}
        : await _nameHeld(memory, trees, options);
    final elapsed = DateTime.now().difference(started);
    final report = [
      ?cpu?.markdown(
        baseLabel: '`${_short(baseSha)}`',
        headLabel:
            '`${_short(headSha)}`${dirty ? ' with uncommitted changes' : ''}'
            '${options.plant == null ? '' : ' and a planted fault '
                      '(${options.plant})'}',
        reportOnly: options.reportOnly,
      ),
      ?memory?.markdown(reportOnly: options.memoryReportOnly, classes: classes),
      '<sub>${valgrindVersion == null ? '' : '$valgrindVersion, '}'
          'Dart ${Platform.version.split(' ').first}, '
          'VM flags `$vmOptions`, scale ${options.scale}; '
          '${elapsed.inSeconds} s in all. Locally: '
          '`dart run tool/perf_gate.dart` (CONTRIBUTING.md).</sub>\n',
    ].join('\n');
    stdout.write(report);
    if (options.summary case final summary?) {
      File(summary).writeAsStringSync(report, mode: FileMode.append);
    }
    if (options.json case final json?) {
      File(json).writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert({
          'base': baseSha,
          'head': headSha,
          'head_dirty': dirty,
          ...?cpu?.toJson(),
          'memory': ?memory?.toJson(),
        }),
      );
    }
    return gateCode(
      cpu: cpu?.regressions ?? const [],
      memory: memory?.regressions ?? const [],
      options: options,
    );
  } on GateException catch (error) {
    // The whole output, for the job's artifact (--work is kept).
    if (!temporary && error.details != null) {
      final log = File('${work.path}/gate-error.log');
      var written = false;
      try {
        log.writeAsStringSync(error.details!);
        written = true;
      } on Object catch (logError) {
        _log('cannot write ${log.path}: $logError');
      }
      if (written) {
        throw error.withLog(log.path);
      }
    }
    rethrow;
  } finally {
    _cleanUp = null;
    cleanUp();
  }
}

/// 1 when a route is over a limit and no label accepts that, else 0.
int gateCode({
  required List<String> cpu,
  required List<String> memory,
  required GateOptions options,
}) =>
    (cpu.isEmpty || options.reportOnly) &&
        (memory.isEmpty || options.memoryReportOnly)
    ? 0
    : 1;

/// Puts the head's workload in the place of the base's, so that the same
/// requests are counted on both: the program, what it is made of, and the
/// packages it asks for.
void copyWorkload(String root, String baseTree) {
  for (final file in [
    'bench/pubspec.yaml',
    'bench/bin/perf_gate.dart',
    for (final entry in Directory('$root/bench/perf_gate').listSync())
      if (entry is File && entry.path.endsWith('.dart'))
        'bench/perf_gate/${entry.uri.pathSegments.last}',
  ]) {
    final target = File('$baseTree/$file');
    target.parent.createSync(recursive: true);
    File('$root/$file').copySync(target.path);
  }
}

/// Builds the workload in [tree], and gives the executable.
Future<String> _build(String name, String tree, String out) async {
  _log('$name: dart build cli');
  try {
    await _exec(Platform.resolvedExecutable, [
      'build',
      'cli',
      '-t',
      'bin/perf_gate.dart',
      '-o',
      out,
    ], '$tree/bench');
  } on GateException catch (error) {
    throw GateException(
      name == 'base'
          ? "the base does not build the head's bench/bin/perf_gate.dart"
          : 'the head does not build bench/bin/perf_gate.dart',
      details: error.details,
      hint: name == 'base' ? baseBuildHint : null,
    );
  }
  return '$out/bundle/bin/perf_gate';
}

/// For the routes that hold more: which classes, by the name of the route. Only
/// for the first part that has such routes: what leaks in one mostly leaks in
/// those after it. It never fails the gate, which has its verdict by then.
Future<Map<String, List<String>>> _nameHeld(
  MemoryComparison memory,
  Map<String, String> trees,
  GateOptions options,
) async {
  final over = [
    for (var i = 0; i < memory.head.length; i++)
      if (memory.heldMore(i) > memory.heldLimit) memory.head[i],
  ];
  final classes = <String, List<String>>{};
  if (over.firstOrNull?.part case final part?) {
    _log('$part holds more: asking the VM service for the classes');
    try {
      final [base, head] = await sideBySide([
        for (final MapEntry(key: name, value: tree) in trees.entries)
          () async => _report(
            await _exec(Platform.resolvedExecutable, [
              'run',
              '--enable-vm-service=0',
              'bin/perf_gate.dart',
              '--classes',
              '--scale=0.2',
              '--part=$part',
              '--recording=${recordingOf(trees['head']!, part)}',
              ..._plant(options, isHead: name == 'head'),
            ], '$tree/bench'),
          ),
      ], options.jobs);
      for (final route in over.where((route) => route.part == part)) {
        classes[route.name] = classesHeld(base[route.index], head[route.index]);
      }
    } on GateException catch (error) {
      _log('no classes of $part: ${error.message}');
    }
  }
  return classes;
}

/// The option that plants the fault in the head. The base gets the same
/// middleware without one, so that they differ by the fault alone.
List<String> _plant(GateOptions options, {required bool isHead}) => [
  if (options.plant case final plant?) '--plant=${isHead ? plant : 'none'}',
];

/// Removes the base's worktree, and [work] when it is given. It never
/// throws, so that it cannot hide the error the gate ended with: what it
/// cannot remove is reported. When `git worktree remove` fails (a
/// worktree still being made when Ctrl-C came is locked), the directory
/// is deleted and `git worktree prune` forgets it.
void _removeWork(String root, Directory baseTree, Directory? work) {
  var prune = false;
  if (baseTree.existsSync()) {
    final removed = Process.runSync('git', [
      'worktree',
      'remove',
      '--force',
      '--force',
      baseTree.path,
    ], workingDirectory: root);
    if (removed.exitCode != 0) {
      // An interrupted `git worktree add` may have dropped the worktree
      // and left the directory: it is deleted here, and the worktree
      // pruned below.
      prune = true;
      _delete(baseTree);
    }
  }
  if (work != null) {
    _delete(work);
  }
  if (prune) {
    final pruned = Process.runSync('git', [
      'worktree',
      'prune',
    ], workingDirectory: root);
    if (pruned.exitCode != 0) {
      _log('git worktree prune failed: ${pruned.stderr}'.trim());
    }
  }
}

/// Deletes [directory], trying again for two seconds while it fails (a
/// process that was writing in it may just be ending); reports what it
/// cannot delete.
void _delete(Directory directory) {
  for (var attempt = 1; directory.existsSync(); attempt++) {
    try {
      directory.deleteSync(recursive: true);
    } on Object catch (error) {
      if (attempt == 20) {
        _log('cannot remove ${directory.path}: $error');
        return;
      }
      // "Directory not empty": something still writes in it.
      sleep(const Duration(milliseconds: 100));
    }
  }
}

/// One run of one build: the workload's own report and the counts.
final class _Run {
  _Run(this.report, this.counts);

  final List<Map<String, Object?>> report;
  final Map<int, int> counts;
}

/// Runs [executable] once, under Callgrind with [library] and natively for
/// its memory without.
///
/// With [core] it has that one alone, and its threads take turns in order: with
/// `dart:io` a new connection wakes several listeners, and how often they ask
/// for it in vain made two runs differ by a tenth. The parts with a database
/// server beside the client are steadier without.
Future<_Run> _measure(
  String executable,
  String? library,
  String outDirectory,
  String recording,
  String part,
  GateOptions options, {
  required bool isHead,
  int? core,
}) async {
  final out = Directory(outDirectory)..createSync(recursive: true);
  final args = [
    '--part=$part',
    '--scale=${options.scale}',
    '--recording=$recording',
    ..._plant(options, isHead: isHead),
  ];
  // The application's base path is a temporary directory: in the work
  // directory, it goes with it, also when Ctrl-C ends the workload.
  final environment = {'TMPDIR': out.path};
  if (library == null) {
    return _Run(
      _report(
        await _exec(
          executable,
          ['--memory', ...args],
          out.path,
          environment: {...environment, 'DART_VM_OPTIONS': memoryVmOptions},
        ),
      ),
      const {},
    );
  }
  final report = _report(
    await _exec(
      core == null ? options.valgrind : 'taskset',
      [
        if (core != null) ...['-c', '$core', options.valgrind],
        '--tool=callgrind',
        if (core != null) '--fair-sched=yes',
        '--instr-atstart=no',
        '--callgrind-out-file=${out.path}/callgrind.out',
        executable,
        ...args,
      ],
      out.path,
      environment: {
        ...environment,
        'DART_VM_OPTIONS': vmOptions,
        'PERF_GATE_CLIENT_REQUESTS': library,
        'PERF_GATE_PAUSE_US': pause,
      },
    ),
  );
  final dumps = [
    for (final file in out.listSync().whereType<File>())
      if (file.path.contains('callgrind.out')) file.readAsStringSync(),
  ];
  return _Run(report, parseCallgrindDumps(dumps));
}

/// The routes in the JSON that the workload prints last.
List<Map<String, Object?>> _report(String output) {
  try {
    return [
      for (final route
          in (jsonDecode(output.trim().split('\n').last) as Map)['routes']
              as List)
        (route as Map).cast<String, Object?>(),
    ];
  } on Object catch (error) {
    final cause = error is FormatException ? error.message : '$error';
    throw GateException(
      "the workload's output is not its JSON report ($cause)",
      details: output,
    );
  }
}

List<RouteCounts> _routes(List<_Run> runs, String part) => [
  for (final route in runs.first.report)
    RouteCounts(
      '${partLabel(part)}${route['route']}',
      route['requests']! as int,
      route['response_bytes']! as int,
      [
        for (final run in runs)
          run.counts[route['index']! as int] ??
              (throw GateException('no count for ${route['route']}')),
      ],
    ),
];

List<RouteMemory> _memoryRoutes(List<_Run> runs, String part) => [
  for (final (index, route) in runs.first.report.indexed)
    RouteMemory(
      '${partLabel(part)}${route['route']}',
      route['requests']! as int,
      [for (final run in runs) run.report[index]['allocated']! as int],
      [for (final run in runs) run.report[index]['held']! as int],
      [for (final run in runs) run.report[index]['held_native']! as int],
      part: part,
      index: index,
    ),
];

/// Builds `bench/perf_gate/client_requests.c` against the headers of
/// [valgrind]'s installation.
Future<String> _clientRequests(
  String root,
  String work,
  String valgrind,
) async {
  final resolved = (await _exec('sh', [
    '-c',
    'command -v "\$1"',
    'sh',
    valgrind,
  ], root)).trim();
  final include = File(resolved)
      .resolveSymbolicLinksSync()
      .replaceFirst(RegExp(r'/bin/[^/]+$'), '/include');
  final library = '$work/client_requests.so';
  await _exec(Platform.environment['CC'] ?? 'cc', [
    '-O2',
    '-shared',
    '-fPIC',
    '-I$include',
    '-o',
    library,
    '$root/bench/perf_gate/client_requests.c',
  ], root);
  return library;
}

/// The SQLite library package:sqlite3's build hook downloaded for the
/// head, for the base's hook, which checks its hash before using it
/// (`.github/actions/sqlite3-prebuilt`): one download less.
void _copySqliteDownloads(String root, String baseTree) {
  const shared = '.dart_tool/hooks_runner/shared/sqlite3/build';
  final from = Directory('$root/$shared');
  if (!from.existsSync()) {
    return;
  }
  for (final download in from.listSync().whereType<Directory>()) {
    final name = download.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
    if (!name.startsWith('download-')) {
      continue;
    }
    final target = Directory('$baseTree/$shared/$name')
      ..createSync(recursive: true);
    for (final file in download.listSync(recursive: true).whereType<File>()) {
      final relative = file.path.substring(download.path.length);
      File('${target.path}$relative')
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(file.readAsBytesSync());
    }
  }
}

Future<String> _git(List<String> args, String directory) =>
    _exec('git', args, directory);

/// Runs [executable] and returns its stdout; a [GateException] with its
/// output when it fails or cannot start.
Future<String> _exec(
  String executable,
  List<String> args,
  String directory, {
  Map<String, String>? environment,
}) async {
  final Process process;
  try {
    process = await Process.start(
      executable,
      args,
      workingDirectory: directory,
      environment: environment,
    );
  } on ProcessException catch (error) {
    throw GateException('cannot run $executable: ${error.message}');
  }
  _children.add(process);
  try {
    final (out, err, code) = await (
      process.stdout.transform(utf8.decoder).join(),
      process.stderr.transform(utf8.decoder).join(),
      process.exitCode,
    ).wait;
    if (code < 0) {
      // Ended by a signal (Ctrl-C): its output says nothing more.
      throw GateException('`$executable` was stopped by signal ${-code}');
    }
    if (code != 0) {
      throw GateException(
        '`$executable ${args.join(' ')}` ended with $code',
        details: '$out$err',
      );
    }
    return out;
  } finally {
    _children.remove(process);
  }
}

String _short(String sha) => sha.substring(0, 10);

void _log(String message) => stderr.writeln('perf gate: $message');
