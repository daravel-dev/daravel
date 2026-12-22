/// Runs a program under a time limit, runs `dart test` and reads its JSON
/// report, and counts what failed over repeated runs: the parts
/// `repeat.dart` and `gates.dart` share.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A command line that cannot be read, or a run that cannot start; the
/// message says why.
final class UsageError implements Exception {
  const UsageError(this.message);

  final String message;

  @override
  String toString() => message;
}

/// How a program ended: its exit code (null when it was stopped at the time
/// limit) and what it wrote to stdout and stderr together.
typedef Ended = ({int? code, String output});

/// The program that runs now, for [stopRunning].
Process? _running;

/// Processes that keep the machine busy (see [withLoad]).
final List<Process> _burners = [];

/// Directories to remove when the script ends early.
final Set<Directory> _temporary = {};

/// Runs [body] with a directory of its own, removed afterwards.
Future<T> withTemporaryDirectory<T>(
  Future<T> Function(Directory directory) body,
) async {
  final directory = Directory.systemTemp.createTempSync('daravel_gates_');
  _temporary.add(directory);
  try {
    return await body(directory);
  } finally {
    _temporary.remove(directory);
    _remove(directory);
  }
}

void _remove(Directory directory) {
  try {
    directory.deleteSync(recursive: true);
  } on FileSystemException {
    // Windows can hold a file a moment longer; it is a temporary one.
  }
}

/// On Ctrl-C and SIGTERM: stops what runs, removes what was made and ends
/// with 130 or 143. (Not SIGHUP: listening to it would undo `nohup`.) The caller cancels the subscriptions when it is done.
List<StreamSubscription<ProcessSignal>> stopOnSignals() => [
  for (final (signal, code) in [
    (ProcessSignal.sigint, 130),
    // Windows has no SIGTERM to listen to.
    if (!Platform.isWindows) (ProcessSignal.sigterm, 143),
  ])
    signal.watch().listen((_) async {
      _stopBurners();
      if (_running case final running?) {
        await _stopTree(running);
      }
      _temporary.toList().forEach(_remove);
      exit(code);
    }),
];

/// Runs [command] in [directory] and stops it, with every process it
/// started, when it takes longer than [limit] or when [hangs], asked every
/// second, says so; [onStop] runs before that.
Future<Ended> runLimited(
  List<String> command, {
  required String directory,
  required Duration limit,
  Map<String, String> environment = const {},
  bool Function()? hangs,
  void Function()? onStop,
}) async {
  if (limit <= Duration.zero) {
    return (code: null, output: '');
  }
  final Process process;
  try {
    process = await Process.start(
      command.first,
      command.sublist(1),
      workingDirectory: directory,
      environment: environment,
    );
  } on ProcessException catch (error) {
    return (code: 127, output: '${command.first}: ${error.message}');
  }
  _running = process;
  final output = StringBuffer();
  final read = Future.wait([
    for (final stream in [process.stdout, process.stderr])
      stream
          .transform(const Utf8Decoder(allowMalformed: true))
          .forEach(output.write),
  ]);
  final gone = Completer<void>();
  final over = Timer(limit, () => gone.isCompleted ? null : gone.complete());
  final watch = Timer.periodic(const Duration(seconds: 1), (_) {
    if (!gone.isCompleted && (hangs?.call() ?? false)) {
      gone.complete();
    }
  });
  try {
    final code = await Future.any<int?>([
      process.exitCode,
      gone.future.then((_) => null),
    ]);
    if (code == null) {
      onStop?.call();
      await _stopTree(process);
    }
    // A process it left behind can hold the pipes open for ever.
    await read.timeout(const Duration(seconds: 5), onTimeout: () => const []);
    return (code: code, output: '$output');
  } finally {
    over.cancel();
    watch.cancel();
    _running = null;
  }
}

/// Asks [process] to end (`dart test` runs its teardowns, the performance
/// gate removes its worktree), and kills what is left of it and of the
/// processes below it after 15 seconds.
Future<void> _stopTree(Process process) async {
  if (Platform.isWindows) {
    // No signal to ask with, and the tree is lost once its root is gone.
    await Process.run('taskkill', ['/T', '/F', '/PID', '${process.pid}']);
    process.kill();
    return;
  }
  final tree = await _descendants(process.pid);
  process.kill(ProcessSignal.sigint);
  final ended = await process.exitCode
      .then((_) => true)
      .timeout(const Duration(seconds: 15), onTimeout: () => false);
  if (!ended) {
    // Those started meanwhile too.
    tree.addAll(await _descendants(process.pid));
    process.kill(ProcessSignal.sigkill);
  }
  // Not a process that got the number of one that ended.
  final now = tree.isEmpty ? const <int, (int, String)>{} : await _processes();
  for (final MapEntry(key: pid, value: started) in tree.entries) {
    if (now[pid]?.$2 == started) {
      Process.killPid(pid, ProcessSignal.sigkill);
    }
  }
}

/// The processes below [root], with the time each started.
Future<Map<int, String>> _descendants(int root) async {
  final all = await _processes();
  final found = <int, String>{};
  final parents = [root];
  while (parents.isNotEmpty) {
    final parent = parents.removeLast();
    for (final MapEntry(key: pid, value: (ppid, started)) in all.entries) {
      if (ppid == parent && !found.containsKey(pid)) {
        found[pid] = started;
        parents.add(pid);
      }
    }
  }
  return found;
}

/// Every process: its parent and when it started.
Future<Map<int, (int, String)>> _processes() async {
  final listed = await Process.run('ps', ['-axo', 'pid=,ppid=,lstart=']);
  return {
    for (final line in const LineSplitter().convert('${listed.stdout}'))
      if (RegExp(r'^\s*(\d+)\s+(\d+)\s+(.+)$').firstMatch(line)
          case final match?)
        int.parse(match[1]!): (int.parse(match[2]!), match[3]!.trim()),
  };
}

/// Runs [body] while [count] processes keep a processor busy each. They
/// run on the processors of [prefix] (`taskset -c ...`), or on those this
/// process may use, and end by themselves when this process is gone.
/// `lost` are those that ended before [body] did: it had another load.
Future<({T result, int lost})> withLoad<T>(
  int count,
  Future<T> Function() body, {
  List<String> prefix = const [],
}) async {
  if (count > 0 && Platform.isWindows) {
    throw const UsageError('A load needs sh; Windows has none.');
  }
  // `kill -0` is built into the shell: no process is started per round.
  const burn =
      r'while kill -0 "$0" 2>/dev/null; do '
      r'i=0; while [ "$i" -lt 100000 ]; do i=$((i+1)); done; done';
  var stopped = false;
  var lost = 0;
  try {
    for (var i = 0; i < count; i++) {
      final command = [...prefix, 'sh', '-c', burn, '$pid'];
      final burner = await Process.start(command.first, command.sublist(1));
      _burners.add(burner);
      unawaited(burner.exitCode.then((_) => stopped ? 0 : lost++));
    }
    final result = await body();
    stopped = true;
    return (result: result, lost: lost);
  } finally {
    _stopBurners();
  }
}

void _stopBurners() {
  for (final burner in _burners) {
    burner.kill(ProcessSignal.sigkill);
  }
  _burners.clear();
}

/// The processors this process may use. `Platform.numberOfProcessors` does
/// not see `taskset`, so on a part of a large machine `dart test` would
/// start as many suites as for all of it.
List<int> allowedProcessors() {
  final status = File('/proc/self/status');
  if (status.existsSync()) {
    final list = RegExp(
      r'^Cpus_allowed_list:\s*(\S+)$',
      multiLine: true,
    ).firstMatch(status.readAsStringSync());
    if (list != null) {
      return parseProcessorList(list[1]!);
    }
  }
  return [for (var i = 0; i < Platform.numberOfProcessors; i++) i];
}

/// `0-3,8` as `[0, 1, 2, 3, 8]`.
List<int> parseProcessorList(String list) => [
  for (final part in list.split(','))
    if (part.split('-') case [final first, final last])
      for (var i = int.parse(first); i <= int.parse(last); i++) i
    else
      int.parse(part),
];

/// The suites `dart test` runs at once on [processors] processors: half of
/// them, its own default.
int defaultJobs(int processors) => processors < 4 ? 1 : processors ~/ 2;

/// Whether the `dart_test.yaml` of the package in [directory] says how many
/// suites run at once: packages whose test files share one server do.
bool _setsConcurrency(String directory) {
  final settings = File('$directory/dart_test.yaml');
  return settings.existsSync() &&
      RegExp(
        r'^concurrency:',
        multiLine: true,
      ).hasMatch(settings.readAsStringSync());
}

/// One part of the test files: `2/4` is the second of four.
final class Shard {
  const Shard(this.index, this.count);

  /// Reads `2/4`; a [UsageError] for anything else.
  factory Shard.parse(String text) {
    final match = RegExp(r'^(\d+)/(\d+)$').firstMatch(text);
    final index = int.tryParse(match?[1] ?? '') ?? 0;
    final count = int.tryParse(match?[2] ?? '') ?? 0;
    if (index < 1 || index > count) {
      throw UsageError('Not a shard: $text (the second of four is 2/4).');
    }
    return Shard(index, count);
  }

  static const Shard whole = Shard(1, 1);

  final int index;
  final int count;

  /// The files of this shard, dealt in turn as ci.yml deals them.
  List<String> of(List<String> files) {
    final sorted = [...files]..sort();
    return [for (var i = index - 1; i < sorted.length; i += count) sorted[i]];
  }

  @override
  String toString() => '$index/$count';
}

/// The test files of the package in [directory], relative to it, with `/`.
List<String> testFiles(String directory) {
  final tests = Directory('$directory/test');
  if (!tests.existsSync()) {
    return const [];
  }
  return [
    for (final file in tests.listSync(recursive: true).whereType<File>())
      if (file.path.endsWith('_test.dart'))
        file.path.substring(directory.length + 1).replaceAll(r'\', '/'),
  ]..sort();
}

/// What `dart test` reported.
final class TestReport {
  const TestReport({
    required this.passed,
    required this.skipped,
    required this.failures,
    required this.finished,
    this.problem,
    this.skipReason,
  });

  /// Reads the lines of `--file-reporter=json:<file>`. A line cut in the
  /// middle (the run was stopped) is left out.
  factory TestReport.parse(
    Iterable<String> lines, {
    String directory = '',
    String? problem,
  }) {
    final paths = <int, String>{};
    final names = <int, String>{};
    final done = <int>{};
    final errors = <int, String>{};
    final failures = <String, String>{};
    var passed = 0;
    var skipped = 0;
    String? skipReason;
    var finished = false;
    void fail(int id) => failures.putIfAbsent(
      names[id] ?? 'test $id',
      () => errors[id] ?? 'no error was reported',
    );
    for (final line in lines) {
      final Map<String, Object?> event;
      try {
        if (jsonDecode(line) case final Map<String, Object?> map) {
          event = map;
        } else {
          continue;
        }
      } on FormatException {
        continue;
      }
      switch (event) {
        case {
          'type': 'suite',
          'suite': {'id': final int id, 'path': final path},
        }:
          paths[id] = _relative('${path ?? ''}', directory);
        case {
          'type': 'testStart',
          'test': {
            'id': final int id,
            'name': final String name,
            'suiteID': final int suite,
          },
        }:
          names[id] = '${paths[suite] ?? 'suite $suite'}: $name';
          if (event['test'] case {
            'metadata': {'skipReason': final String reason},
          }) {
            skipReason ??= reason;
          }
        case {'type': 'error', 'testID': final int id, 'error': final error}:
          errors.putIfAbsent(id, () => '$error');
          // After its end: it had passed.
          if (done.contains(id)) {
            fail(id);
          }
        case {
          'type': 'testDone',
          'testID': final int id,
          'result': final String result,
        }:
          done.add(id);
          if (result != 'success') {
            fail(id);
          } else if (event['skipped'] == true) {
            skipped++;
          } else if (event['hidden'] != true) {
            passed++;
          }
        case {'type': 'done', 'success': true || false}:
          finished = true;
      }
    }
    return TestReport(
      passed: passed,
      skipped: skipped,
      failures: failures,
      finished: finished,
      problem: problem,
      skipReason: skipReason,
    );
  }

  /// One report of several [reports], the first [problem] kept.
  factory TestReport.merge(Iterable<TestReport> reports) => TestReport(
    passed: reports.fold(0, (sum, r) => sum + r.passed),
    skipped: reports.fold(0, (sum, r) => sum + r.skipped),
    failures: {for (final r in reports) ...r.failures},
    finished: reports.isNotEmpty && reports.every((r) => r.finished),
    problem: [for (final r in reports) ?r.problem].firstOrNull,
    skipReason: [for (final r in reports) ?r.skipReason].firstOrNull,
  );

  final int passed;
  final int skipped;

  /// Why the first of the [skipped] tests is skipped, when it says so.
  final String? skipReason;

  /// The first error of each test that failed, by `<file>: <name>`.
  final Map<String, String> failures;

  /// Whether the run came to its end.
  final bool finished;

  /// Why there is no whole result: the time limit, a program that did not
  /// start.
  final String? problem;

  /// Every test ran to its end, at least one ran and none failed. A run in
  /// which nothing ran has not passed: `dart test` itself reports success
  /// when no test matches a tag.
  bool get clean =>
      finished && problem == null && failures.isEmpty && passed > 0;

  static String _relative(String path, String directory) {
    final normal = path.replaceAll(r'\', '/');
    final base = '${directory.replaceAll(r'\', '/')}/';
    return directory.isNotEmpty && normal.startsWith(base)
        ? normal.substring(base.length)
        : normal;
  }
}

/// How long a run can be silent before it hangs: longer than the longest
/// timeout of a single test (30 minutes).
const Duration silence = Duration(minutes: 35);

/// The name of a failure that is of the run and not of one test.
const String theRun = 'dart test itself';

/// Runs `dart test` in [directory] with [arguments] (files, options) and
/// reads its report. [jobs] are the suites at once; when null, what the
/// package sets, or half of the processors this process may use.
///
/// A run that crashes, or that hangs (no test began or ended for
/// [hangsAfter]: it is stopped then), has failed; one that was stopped at
/// the limit has a [TestReport.problem]. [prefix] goes before the command (`taskset -c 0-3`);
/// [test] is the command itself, for the self-test. With [name], the
/// package's, the failures and the problem say it.
Future<TestReport> runTests(
  String directory, {
  required Duration limit,
  int? jobs,
  List<String> arguments = const [],
  List<String> prefix = const [],
  List<String>? test,
  String? name,
  Duration hangsAfter = silence,
  Map<String, String> environment = const {},
}) => withTemporaryDirectory((temporary) async {
  final report = File('${temporary.path}/report.json');
  final absolute = Directory(directory).absolute.path;
  List<String> lines() => report.existsSync()
      ? const LineSplitter().convert(
          utf8.decode(report.readAsBytesSync(), allowMalformed: true),
        )
      : const [];
  // What fails because the run is being stopped is not a failure.
  List<String>? before;
  var silent = Duration.zero;
  var written = 0;
  final ended = await runLimited(
    [
      ...prefix,
      ...test ?? [Platform.resolvedExecutable, 'test'],
      if (jobs != null || !_setsConcurrency(absolute))
        '--concurrency=${jobs ?? defaultJobs(allowedProcessors().length)}',
      '--reporter=failures-only',
      '--file-reporter=json:${report.path}',
      ...arguments,
    ],
    directory: absolute,
    limit: limit,
    environment: environment,
    hangs: () {
      // Counted in the seconds this is asked, not by the clock: a machine
      // that slept, or a Ctrl-Z, is no hang.
      final now = _length(report);
      silent = now == written
          ? silent + const Duration(seconds: 1)
          : Duration.zero;
      written = now;
      return silent >= hangsAfter;
    },
    onStop: () => before = lines(),
  );
  final read = TestReport.parse(before ?? lines(), directory: absolute);
  // 79: no test ran (all of them are for another platform, or have another
  // tag). That is no problem of the run; `clean` is false without a test.
  String? problem;
  String? failure;
  switch (ended.code) {
    case null when silent >= hangsAfter:
      failure = 'hung: silent for ${silent.inMinutes} min, then stopped';
    case null:
      problem =
          'stopped at the time limit'
          '${silent.inMinutes > 0 ? ', silent for ${silent.inMinutes} min' : ''}';
    case 79:
    case 0 when read.finished:
    case 1 when read.failures.isNotEmpty:
      break;
    case 0 || 127:
      problem = 'dart test gave no result: ${lastLine(ended.output)}';
    case final code:
      failure = 'ended with $code: ${lastLine(ended.output)}';
  }
  return TestReport(
    passed: read.passed,
    skipped: read.skipped,
    failures: {
      for (final MapEntry(key: test, value: error) in read.failures.entries)
        '${name == null ? '' : '$name/'}$test': error,
      '${name == null ? '' : '$name: '}$theRun': ?failure,
    },
    finished: read.finished || ended.code == 79,
    problem: problem == null || name == null ? problem : '$name: $problem',
    skipReason: read.skipReason,
  );
});

/// The length of [file], 0 when it is not there. Asked of the open file:
/// for one another program writes, Windows keeps an old size and time in
/// the directory.
int _length(File file) {
  if (!file.existsSync()) {
    return 0;
  }
  final open = file.openSync();
  try {
    return open.lengthSync();
  } finally {
    open.closeSync();
  }
}

/// The last line of [output] with text on it, for a one-line reason.
String lastLine(String output) => const LineSplitter()
    .convert(output)
    .map((line) => line.trim())
    .lastWhere((line) => line.isNotEmpty, orElse: () => 'no output');

/// How often each test failed over repeated runs of the same tests.
final class FailureCount {
  /// The rounds so far, those without a result included.
  int rounds = 0;

  /// Rounds in which every test passed.
  int clean = 0;

  /// The rounds (from 1) each test failed in, and its first error.
  final Map<String, ({List<int> rounds, String error})> failures = {};

  /// Why a round gave no result, the last one.
  String? problem;

  /// Adds the next round.
  void add(TestReport report) {
    rounds++;
    if (report.clean) {
      clean++;
    } else if (report.failures.isEmpty) {
      problem = report.problem ?? 'no test ran';
    }
    for (final MapEntry(key: name, value: error) in report.failures.entries) {
      failures
          .putIfAbsent(name, () => (rounds: <int>[], error: error))
          .rounds
          .add(rounds);
    }
  }

  /// Rounds with a failure.
  int get failed => {for (final f in failures.values) ...f.rounds}.length;

  /// The failing tests, the most frequent first.
  List<MapEntry<String, ({List<int> rounds, String error})>> get ranked =>
      failures.entries.toList()..sort((a, b) {
        final byCount = b.value.rounds.length.compareTo(a.value.rounds.length);
        return byCount != 0 ? byCount : a.key.compareTo(b.key);
      });
}
