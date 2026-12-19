import 'dart:convert';
import 'dart:io';

/// The CPU-per-request gate: counts the instructions a set of HTTP + ORM +
/// JSON requests costs on two revisions, and fails when one route costs
/// more than [defaultThreshold] more on the head than on the base.
///
/// ```bash
/// dart run tool/perf_gate.dart                  # the working tree against
///                                               # its merge-base with origin/main
/// dart run tool/perf_gate.dart --base=HEAD^1    # CI: the merge commit against main
/// ```
///
/// The workload is `bench/bin/perf_gate.dart`: a Chirper-like application
/// in process, SQLite in memory, four routes driven through
/// `Application.handle`. The head's copy of it is built on both revisions
/// (a git worktree of the base, in the work directory), AOT, and each build
/// runs under Valgrind's Callgrind, which counts the instructions executed,
/// on whatever machine: no stored baseline, and the speed of the runner
/// does not matter. Only the measured requests are counted, not the boot or
/// the warm-up (`bench/perf_gate/client_requests.c`).
///
/// The Dart VM runs with `--deterministic` (no concurrent marking or
/// sweeping, no parallel scavenging, a fixed random seed, a heap growth
/// policy that does not read the clock), marking and compaction on the
/// mutator thread, and thread pool workers that stay. A count then
/// repeats from run to run to within 0.1% on Linux x64; what is left is
/// work the framework does once a second of wall time (the
/// maintenance-mode check), which each route's run is long enough to
/// dilute. Between revisions, a change of what is allocated can move
/// garbage collection from one route to another, by up to about 0.3%: a
/// result near the threshold can flip.
///
/// Options: `--base=<rev>`, `--threshold=0.02`, `--runs=1` (runs of each
/// revision; their median is compared), `--scale=1` (requests per route),
/// `--valgrind=valgrind`, `--work=<dir>` (the builds and Callgrind's
/// dumps stay there; by default a temporary directory, removed),
/// `--summary=<file>` (the Markdown report is appended, e.g.
/// `$GITHUB_STEP_SUMMARY`), `--json=<file>`,
/// `--report-only` (report a regression but end with 0; the
/// `perf-regression-accepted` label of a pull request).
///
/// Needs `valgrind` (its headers too, `valgrind/callgrind.h`, which
/// Ubuntu's package has) and a C compiler (`cc`, or `CC`). Linux only.
///
/// It ends with 0 when no route is over the threshold, 1 when one is, 2
/// when it could not measure (a build failed, valgrind is missing, or any
/// other error; the summary then says why), and 64 on an
/// unknown option; with `--report-only`, 0 instead of 1 or 2. The base's
/// worktree and a temporary work directory are removed also on an error
/// and on Ctrl-C or a SIGINT or SIGTERM sent to the gate alone.
Future<void> main(List<String> args) async {
  final GateOptions options;
  try {
    options = GateOptions.parse(args);
  } on FormatException catch (error) {
    stderr
      ..writeln(error.message)
      ..writeln(
        'Usage: dart run tool/perf_gate.dart [--base=<rev>] '
        '[--threshold=0.02] [--runs=1] [--scale=1] [--valgrind=valgrind] '
        '[--work=<dir>] [--summary=<file>] [--json=<file>] [--report-only]',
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

/// The step running now (git, the build, Callgrind), for [_interrupted].
Process? _child;

var _interrupting = false;

/// Stops [_child] and waits for it (a `git worktree add` still writes into
/// the directory that is about to be removed, and a child started with
/// `Process.start` does not get a signal sent to this process alone),
/// then removes what the gate made and exits with [code].
Future<void> _interrupted(int code) async {
  if (_interrupting) {
    return;
  }
  _interrupting = true;
  if (_child case final child?) {
    child.kill(ProcessSignal.sigint);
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
          failure.markdown(reportOnly: options.reportOnly),
          mode: FileMode.append,
        );
      } on Object catch (summaryError) {
        stderr.writeln('perf gate: cannot write $summary: $summaryError');
      }
    }
    return options.reportOnly ? 0 : 2;
  }
}

/// Removes what the running gate made (see [_run]); `null` when there is
/// nothing to remove.
void Function()? _cleanUp;

/// The relative increase of instructions per request above which a route
/// fails the gate: +2%.
const double defaultThreshold = 0.02;

/// The VM flags of every measured run (see the library comment).
const String vmOptions =
    '--deterministic,--marker_tasks=0,--compactor_tasks=0,'
    '--worker_timeout_millis=3600000';

/// What the gate was asked to do.
final class GateOptions {
  GateOptions({
    this.base,
    this.threshold = defaultThreshold,
    this.runs = 1,
    this.scale = 1,
    this.valgrind = 'valgrind',
    this.work,
    this.summary,
    this.json,
    this.reportOnly = false,
  });

  /// Reads `--name=value` options; a [FormatException] for anything else.
  factory GateOptions.parse(List<String> args) {
    String? base;
    var threshold = defaultThreshold;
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
      final match = RegExp(r'^--([a-z-]+)=(.+)$').firstMatch(arg);
      if (match == null) {
        throw FormatException('Unknown option: $arg');
      }
      final value = match[2]!;
      switch (match[1]) {
        case 'base':
          base = value;
        case 'threshold':
          threshold = _positive(arg, double.tryParse(value));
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
      threshold: threshold,
      runs: runs,
      scale: scale,
      valgrind: valgrind,
      work: work,
      summary: summary,
      json: json,
      reportOnly: reportOnly,
    );
  }

  static T _positive<T extends num>(String arg, T? value) =>
      value != null && value > 0
      ? value
      : throw FormatException('Not a positive number: $arg');

  final String? base;
  final double threshold;
  final int runs;
  final num scale;
  final String valgrind;
  final String? work;
  final String? summary;
  final String? json;
  final bool reportOnly;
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
      ..writeln('### CPU per request (instructions, Callgrind)')
      ..writeln()
      ..writeln(
        '**The gate could not measure**'
        '${reportOnly ? ' (passed: `perf-regression-accepted`)' : ''}: '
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
    'or add the label `perf-regression-accepted` to pass the gate for this '
    'pull request.';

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
        'above ${_percent(threshold)}.',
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
        '| ${_count(base[i].perRequest)} '
        '| ${_count(head[i].perRequest)} '
        '| ${over(i) ? '**${_percent(change(i))}**' : _percent(change(i))} '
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
        '(`perf-regression-accepted`): ${failed.join('; ')}.',
      );
    } else {
      out.writeln(
        '**${failed.length} route(s) over the threshold:** '
        '${failed.join('; ')}. If the cost is intended, say why in the pull '
        'request and add the label `perf-regression-accepted`.',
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

  static String _count(double value) {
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

  static String _percent(double value) =>
      '${value >= 0 ? '+' : '−'}${(value.abs() * 100).toStringAsFixed(2)}%';

  static String _spread(RouteCounts counts) => counts.runs.length < 2
      ? '–'
      : '${(counts.spread * 100).toStringAsFixed(3)}%';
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
  final valgrindVersion = (await _exec(options.valgrind, [
    '--version',
  ], root)).trim();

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
    final library = await _clientRequests(root, work.path, options.valgrind);
    _log('base ${_short(baseSha)}: a worktree in ${baseTree.path}');
    await _git(['worktree', 'add', '--detach', baseTree.path, baseSha], root);
    // The head's workload on both revisions: the same requests are counted.
    File('$root/bench/bin/perf_gate.dart')
        .copySync('${baseTree.path}/bench/bin/perf_gate.dart');
    _copySqliteDownloads(root, baseTree.path);
    await _exec(Platform.resolvedExecutable, ['pub', 'get'], baseTree.path);

    final builds = <String, String>{};
    for (final (name, tree) in [('base', baseTree.path), ('head', root)]) {
      _log('$name: dart build cli');
      final out = '${work.path}/build-$name';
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
      builds[name] = '$out/bundle/bin/perf_gate';
    }

    final results = <String, List<_Run>>{'base': [], 'head': []};
    for (var run = 1; run <= options.runs; run++) {
      for (final name in ['base', 'head']) {
        _log('$name: run $run of ${options.runs} under Callgrind');
        results[name]!.add(
          await _measure(
            builds[name]!,
            library,
            '${work.path}/callgrind-$name-$run',
            options,
          ),
        );
      }
    }

    final comparison = Comparison(
      _routes(results['base']!),
      _routes(results['head']!),
      options.threshold,
    );
    final elapsed = DateTime.now().difference(started);
    final report = comparison.markdown(
      baseLabel: '`${_short(baseSha)}`',
      headLabel:
          '`${_short(headSha)}`${dirty ? ' with uncommitted changes' : ''}',
      reportOnly: options.reportOnly,
      details:
          '<sub>$valgrindVersion, Dart ${Platform.version.split(' ').first}, '
          'VM flags `$vmOptions`, scale ${options.scale}; '
          '${elapsed.inSeconds} s in all. Locally: '
          '`dart run tool/perf_gate.dart` (CONTRIBUTING.md).</sub>',
    );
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
          ...comparison.toJson(),
        }),
      );
    }
    return comparison.regressions.isEmpty || options.reportOnly ? 0 : 1;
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

Future<_Run> _measure(
  String executable,
  String library,
  String outDirectory,
  GateOptions options,
) async {
  final out = Directory(outDirectory)..createSync(recursive: true);
  final stdoutText = await _exec(
    options.valgrind,
    [
      '--tool=callgrind',
      '--instr-atstart=no',
      '--callgrind-out-file=${out.path}/callgrind.out',
      executable,
      '--scale=${options.scale}',
    ],
    out.path,
    environment: {
      'DART_VM_OPTIONS': vmOptions,
      'PERF_GATE_CLIENT_REQUESTS': library,
      // The application's base path is a temporary directory: in the work
      // directory, it goes with it, also when Ctrl-C ends the workload.
      'TMPDIR': out.path,
    },
  );
  final List<Map<String, Object?>> report;
  try {
    report = [
      for (final route
          in (jsonDecode(stdoutText.trim().split('\n').last) as Map)['routes']
              as List)
        (route as Map).cast<String, Object?>(),
    ];
  } on Object catch (error) {
    final cause = error is FormatException ? error.message : '$error';
    throw GateException(
      "the workload's output is not its JSON report ($cause)",
      details: stdoutText,
    );
  }
  final dumps = [
    for (final file in out.listSync().whereType<File>())
      if (file.path.contains('callgrind.out')) file.readAsStringSync(),
  ];
  return _Run(report, parseCallgrindDumps(dumps));
}

List<RouteCounts> _routes(List<_Run> runs) {
  final first = runs.first.report;
  return [
    for (final route in first)
      RouteCounts(
        route['route']! as String,
        route['requests']! as int,
        route['response_bytes']! as int,
        [
          for (final run in runs)
            run.counts[route['index']! as int] ??
                (throw GateException('no count for ${route['route']}')),
        ],
      ),
  ];
}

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
  _child = process;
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
    if (identical(_child, process)) {
      _child = null;
    }
  }
}

String _short(String sha) => sha.substring(0, 10);

void _log(String message) => stderr.writeln('perf gate: $message');
