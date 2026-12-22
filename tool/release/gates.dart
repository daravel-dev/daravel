import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../publish_checks.dart' show publishOrder, publishProblems;
import 'outcomes.dart';
import 'repeat.dart' show positive;
import 'test_runs.dart';

/// The gates of a minor release: every condition a program can check, each
/// with its number.
///
/// ```bash
/// dart run tool/release/gates.dart                    # all of them
/// dart run tool/release/gates.dart --only=format,docs
/// dart run tool/release/gates.dart --only=suite-linux --shard=2/4 --rounds=1
/// dart run tool/release/gates.dart --report           # what is known so far
/// dart run tool/release/gates.dart --list
/// ```
///
/// A gate gives `pass`, `fail` or `not-run`. Not run is what could not
/// measure, whatever the reason: a program that is missing, tests that are
/// not written yet or are skipped, the time limit, output this script does
/// not understand. It is never a pass.
///
/// **In parts.** Each result of a clean tree is a line in
/// `build/gates/<commit>.jsonl`, and a gate that has its result for this
/// commit is not run again: run the same command until everything is
/// there, on one machine or on several (copy the `.jsonl` files of the
/// others into `build/gates/`, under another name; the suites have to run
/// on Linux, macOS and Windows). `--shard` runs a part of the test files,
/// dealt as in ci.yml, and a round counts when every shard of the same
/// number has it. A failure stays: a suite that failed once in six rounds
/// is not stable because the other five passed. `--fresh` sets the results
/// of the chosen gates aside, those of other shards too, and the report
/// says how many failures that hides. A round that began and gave no
/// result (stopped at the limit, interrupted) is no failure, but the report
/// counts it. Tests that crash, or are silent for [silence], have failed. With
/// uncommitted changes nothing is stored or read.
///
/// **What the suites leave out.** The tests that need a server are skipped
/// without its variable (`DARAVEL_TEST_PG` and the others in ci.yml); the
/// number says how many. CI also runs them over a real socket and
/// `daravel_reverb_client` in a browser; no gate does.
///
/// Options: `--only=<gate>,...`, `--report` (run nothing), `--fresh`,
/// `--shard=<i>/<n>`, `--rounds=<n>` (at most so many rounds of a repeated
/// gate now; what it needs stays), `--limit=<minutes>` (of each gate, in
/// place of its own), `--jobs=<n>` (suites at once; by default half of the
/// processors this process may use), `--base=<rev>` (what the performance
/// gate compares with; the last release by default), `--evidence=<dir>`,
/// `--json` (one document on stdout, the progress on stderr), `--list`.
///
/// It ends with 0 only when every gate passes (with `--only`, every chosen
/// one: the report says that the others were not looked at), 1 when one
/// fails, 2 when none fails but one did not run, or when all of them pass
/// on a tree with uncommitted changes, 64 for a wrong command line.
Future<void> main(List<String> args) async {
  final signals = stopOnSignals();
  try {
    exitCode = await gatesCommand(args);
  } finally {
    for (final subscription in signals) {
      await subscription.cancel();
    }
  }
}

/// What a gate runs with.
final class GateContext {
  GateContext({
    required this.root,
    this.shard = Shard.whole,
    this.jobs,
    this.base,
    this.limit = const Duration(days: 1),
  });

  final String root;
  final Shard shard;

  /// The suites at once, or null for what [runTests] chooses.
  final int? jobs;

  /// The commit the performance gate compares with, by name.
  final String? base;

  final Duration limit;
  final Stopwatch _watch = Stopwatch()..start();

  /// What is left of the gate's time.
  Duration get left => limit - _watch.elapsed;

  /// Runs `dart` with [arguments] within the time left.
  Future<Ended> dart(List<String> arguments, {String? directory}) => runLimited(
    [Platform.resolvedExecutable, ...arguments],
    directory: directory ?? root,
    limit: left,
  );
}

/// One condition.
final class Gate {
  const Gate(
    this.name,
    this.condition,
    this.run, {
    required this.minutes,
    this.rounds = 1,
    this.os,
    this.sharded = false,
    this.basis,
  });

  final String name;

  /// What has to hold, in one line.
  final String condition;

  /// One round.
  final Future<Outcome> Function(GateContext context) run;

  /// The time limit of one call of the script, for all rounds it runs.
  final int minutes;

  /// The rounds that have to pass, with none failing.
  final int rounds;

  /// The operating system it has to run on; null for any.
  final String? os;

  /// Whether `--shard` divides it.
  final bool sharded;

  /// What a result depends on beside the commit (the commit compared
  /// with), or why that is not known. A result against something else is
  /// not evidence.
  final Future<({String? key, String? problem})> Function(GateContext context)?
  basis;
}

/// The gates, the quick ones first.
const List<Gate> gates = [
  Gate('format', 'dart format changes no file', _format, minutes: 10),
  Gate(
    'analyze',
    'dart analyze --fatal-infos finds nothing',
    _analyze,
    minutes: 15,
  ),
  Gate(
    'api-surface',
    'api/*.txt list the public API, and CI fails when they do not',
    _apiSurface,
    minutes: 10,
  ),
  Gate(
    'docs',
    'the guide is what its generator writes, its translations up to date',
    _docs,
    minutes: 10,
  ),
  Gate(
    'conventions',
    'the examples of the conventions text compile and pass',
    _conventions,
    minutes: 10,
  ),
  Gate(
    'publish',
    'dart pub publish --dry-run warns about no package',
    _publish,
    minutes: 30,
  ),
  Gate(
    'new-project',
    'dartisan check passes in a project dartisan new just made',
    _newProject,
    minutes: 20,
  ),
  Gate(
    'idempotent',
    '50 identical POST requests at once to an idempotent route make one row',
    _idempotent,
    minutes: 10,
  ),
  Gate(
    'perf',
    'no route costs over 2% more instructions than in the last release',
    _perf,
    minutes: 30,
    basis: _perfBase,
  ),
  Gate(
    'storm',
    'the tests tagged storm pass: overload and lost backends',
    _storm,
    minutes: 60,
  ),
  Gate(
    'swap',
    '20 swaps to new code under load fail no request',
    _swap,
    minutes: 90,
    rounds: 20,
  ),
  Gate(
    'loaded-core',
    'the suite of packages/daravel passes on $loadedProcessors processors '
        'that $machineLoad threads want',
    _loadedCore,
    minutes: 180,
    sharded: true,
  ),
  Gate(
    'suite-linux',
    'every suite passes 5 times in a row on Linux',
    _suites,
    minutes: 360,
    rounds: 5,
    os: 'linux',
    sharded: true,
  ),
  Gate(
    'suite-macos',
    'every suite passes 5 times in a row on macOS',
    _suites,
    minutes: 360,
    rounds: 5,
    os: 'macos',
    sharded: true,
  ),
  Gate(
    'suite-windows',
    'every suite passes 5 times in a row on Windows',
    _suites,
    minutes: 360,
    rounds: 5,
    os: 'windows',
    sharded: true,
  ),
];

/// The threads that want a processor while `loaded-core` runs, its own
/// suites included.
const int machineLoad = 35;

/// The processors `loaded-core` runs on.
const int loadedProcessors = 4;

/// The commit under test, and whether the tree has other changes.
typedef Revision = ({String commit, bool dirty});

/// A stored round: one line of an evidence file.
final class Evidence {
  const Evidence({
    required this.gate,
    required this.commit,
    required this.os,
    required this.at,
    required this.outcome,
    this.shard = Shard.whole,
    this.key,
    this.cores = 0,
    this.seconds = 0,
    this.round = '',
    this.began = false,
  });

  /// Reads one [line]; a [FormatException] or a [UsageError] when it is
  /// not a whole one.
  factory Evidence.parse(String line) {
    final Object? map = jsonDecode(line);
    if (map case {
      'gate': final String gate,
      'commit': final String commit,
      'os': final String os,
      'at': final String at,
      'status': final String status,
      'number': final String number,
      'shard': final String shard,
      'key': final String? key,
      'cores': final int cores,
      'seconds': final int seconds,
      'findings': final Map<String, Object?> findings,
      'tests': final int? tests,
      'skipped': final int skipped,
      'round': final String round,
    }) {
      return Evidence(
        gate: gate,
        commit: commit,
        os: os,
        at: DateTime.parse(at),
        shard: Shard.parse(shard),
        key: key,
        cores: cores,
        seconds: seconds,
        round: round,
        began: status == 'began',
        outcome: switch (status) {
          'pass' => Outcome.pass(number, tests: tests, skipped: skipped),
          'began' || 'lost' => Outcome.lost(number),
          'none' => Outcome.notRun(number),
          'fail' => Outcome.fail(number, {
            for (final MapEntry(key: name, value: error) in findings.entries)
              name: '$error',
          }),
          'fresh' => null,
          _ => throw FormatException('unknown status $status'),
        },
      );
    }
    throw const FormatException('a field is missing');
  }

  final String gate;
  final String commit;
  final String os;
  final DateTime at;

  /// Null for `--fresh`: what is older does not count.
  final Outcome? outcome;

  final Shard shard;
  final String? key;
  final int cores;
  final int seconds;

  /// The round this line is of: one line when it begins, one when it ends.
  final String round;

  /// Whether this is the line of its beginning. A round without the other
  /// one was interrupted, or runs still.
  final bool began;

  Map<String, Object?> toJson() => {
    'gate': gate,
    'commit': commit,
    'os': os,
    'at': at.toUtc().toIso8601String(),
    'status': switch (outcome) {
      null => 'fresh',
      _ when began => 'began',
      Outcome(status: GateStatus.notRun, :final begun) =>
        begun ? 'lost' : 'none',
      Outcome(:final status) => status.label,
    },
    'round': round,
    'number': outcome?.number ?? '',
    'shard': '$shard',
    'key': key,
    'cores': cores,
    'seconds': seconds,
    'findings': outcome?.findings ?? const <String, String>{},
    'tests': outcome?.tests,
    'skipped': outcome?.skipped ?? 0,
  };
}

/// A gate judged by all its rounds.
typedef Judged = ({
  Gate gate,
  GateStatus status,
  String number,
  List<String> details,
});

/// Judges [gate] by [evidence] (of any gate, in any order). [key] is what a
/// result has to be against ([Gate.basis]), and [notRun] why the last
/// round did not run.
Judged judge(
  Gate gate,
  Iterable<Evidence> evidence, {
  String? key,
  String? notRun,
}) {
  final (:rounds, :aside, :asideLost) = _rounds(gate, evidence, key);
  final failed = [
    for (final round in rounds)
      if (round.outcome!.status == GateStatus.fail) round,
  ];
  final lost = <String, int>{};
  for (final round in rounds) {
    if (round.outcome!.status == GateStatus.notRun) {
      lost.update(round.outcome!.number, (n) => n + 1, ifAbsent: () => 1);
    }
  }
  final details = [
    if (aside > 0) '$aside failure(s) set aside by --fresh',
    if (asideLost > 0)
      '$asideLost round(s) without a result set aside by --fresh',
    for (final MapEntry(key: reason, value: count) in lost.entries)
      '$count round(s) without a result: $reason',
  ];
  if (failed.isNotEmpty) {
    details.addAll(_findings(failed, counted: gate.rounds > 1));
    return (
      gate: gate,
      status: GateStatus.fail,
      number: rounds.length == 1
          ? failed.first.outcome!.number
          : '${failed.length} of ${rounds.length} rounds failed',
      details: details,
    );
  }

  final (:shards, :passes) = _progress(rounds);
  if (passes >= gate.rounds) {
    return (
      gate: gate,
      status: GateStatus.pass,
      number: [
        if (gate.rounds > 1) '$passes of ${gate.rounds} rounds passed',
        _passedNumber(rounds, shards),
      ].join('; '),
      details: details,
    );
  }
  if (rounds.isNotEmpty) {
    final todo = [
      for (var i = 1; i <= shards; i++)
        if (_passes(rounds, Shard(i, shards)) <= passes) i,
    ];
    details.add(
      '$passes of ${gate.rounds} rounds passed'
      '${shards > 1 ? '; the next one lacks shard ${ranges(todo)} of $shards' : ''}',
    );
  }
  return (
    gate: gate,
    status: GateStatus.notRun,
    number: notRun ?? (rounds.isEmpty ? 'no result yet' : 'not all rounds yet'),
    details: details,
  );
}

/// `[1, 2, 3, 5]` as `1-3, 5`.
String ranges(List<int> numbers) {
  final out = <String>[];
  for (var i = 0; i < numbers.length; i++) {
    final first = numbers[i];
    while (i + 1 < numbers.length && numbers[i + 1] == numbers[i] + 1) {
      i++;
    }
    out.add(first == numbers[i] ? '$first' : '$first-${numbers[i]}');
  }
  return out.join(', ');
}

/// The number of the last round that passed, added up over its [shards].
String _passedNumber(List<Evidence> rounds, int shards) {
  final last = [
    for (var i = 1; i <= shards; i++)
      rounds
          .lastWhere(
            (round) =>
                round.shard.index == i &&
                round.shard.count == shards &&
                round.outcome!.status == GateStatus.pass,
          )
          .outcome!,
  ];
  if (shards == 1) {
    return last.single.number;
  }
  final tests = last.fold(0, (sum, outcome) => sum + (outcome.tests ?? 0));
  final skipped = last.fold(0, (sum, outcome) => sum + outcome.skipped);
  return '${testNumber(tests, skipped)} in $shards shards';
}

/// What the [failed] rounds found, the most frequent first, with the first
/// lines of its first error.
List<String> _findings(List<Evidence> failed, {required bool counted}) {
  final errors = <String, String>{};
  final times = <String, int>{};
  for (final round in failed) {
    for (final MapEntry(key: name, value: error)
        in round.outcome!.findings.entries) {
      errors.putIfAbsent(name, () => error);
      times[name] = (times[name] ?? 0) + 1;
    }
  }
  final names = errors.keys.toList()
    ..sort((a, b) => times[b]!.compareTo(times[a]!));
  return [
    for (final name in names) ...[
      if (counted) '${times[name]}x $name' else name,
      for (final line
          in const LineSplitter().convert(errors[name]!.trim()).take(3))
        '  $line',
    ],
  ];
}

/// The rounds of [gate] that count, oldest first, and how many a `--fresh`
/// set aside: failed ones, and those without a result.
({List<Evidence> rounds, int aside, int asideLost}) _rounds(
  Gate gate,
  Iterable<Evidence> evidence,
  String? key,
) {
  final own = [
    for (final round in evidence)
      if (round.gate == gate.name &&
          (gate.os == null || round.os == gate.os) &&
          round.key == key)
        round,
  ]..sort((a, b) => a.at.compareTo(b.at));
  final ended = {
    for (final round in own)
      if (!round.began) round.round,
  };
  own.removeWhere(
    (round) =>
        (round.began && ended.contains(round.round)) ||
        round.outcome?.begun == false,
  );
  final from = own.lastIndexWhere((round) => round.outcome == null) + 1;
  int aside(GateStatus status) =>
      own.take(from).where((r) => r.outcome?.status == status).length;
  return (
    rounds: own.sublist(from),
    aside: aside(GateStatus.fail),
    asideLost: aside(GateStatus.notRun),
  );
}

/// The passed rounds of [shard].
int _passes(List<Evidence> rounds, Shard shard) => rounds
    .where(
      (round) =>
          round.shard.index == shard.index &&
          round.shard.count == shard.count &&
          round.outcome!.status == GateStatus.pass,
    )
    .length;

/// The most whole rounds that passed. A round in shards is whole when
/// every shard of the same number passed.
({int shards, int passes}) _progress(List<Evidence> rounds) {
  ({int shards, int passes})? best;
  // Of the same progress, the number of shards used last.
  for (final count in {for (final r in rounds.reversed) r.shard.count}) {
    final passes = [
      for (var i = 1; i <= count; i++) _passes(rounds, Shard(i, count)),
    ].reduce((a, b) => a < b ? a : b);
    if (best == null || passes > best.passes) {
      best = (shards: count, passes: passes);
    }
  }
  return best ?? (shards: 1, passes: 0);
}

/// The evidence in the `.jsonl` files of [directory], of [commit] only. A
/// line that cannot be read is an error, since it can be a failure. The
/// same line in two files counts once.
List<Evidence> readEvidence(Directory directory, String commit) {
  if (!directory.existsSync()) {
    return [];
  }
  final seen = <String>{};
  final found = <Evidence>[];
  for (final file in directory.listSync().whereType<File>()) {
    if (!file.path.endsWith('.jsonl')) {
      continue;
    }
    final lines = file.readAsLinesSync();
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (line.isEmpty || !seen.add(line)) {
        continue;
      }
      try {
        // Another commit's script may have written other fields.
        if (jsonDecode(line) case {'commit': final String other}
            when other != commit) {
          continue;
        }
        found.add(Evidence.parse(line));
      } on Exception catch (error) {
        throw UsageError(
          '${file.path}:${i + 1} is not a result ($error). Remove the line '
          'if it was cut in the middle, and run its gate again.',
        );
      }
    }
  }
  return found;
}

/// The command line of `gates.dart`.
final class _Options {
  List<Gate> chosen;
  bool json = false;
  bool list = false;
  bool report = false;
  bool fresh = false;
  Shard shard = Shard.whole;
  int? rounds;
  int? jobs;
  Duration? limit;
  String? base;
  Directory evidence;

  /// Reads [args]; a [UsageError] for what is not known.
  _Options(List<String> args, List<Gate> all, this.evidence) : chosen = all {
    for (final arg in args) {
      final split = arg.indexOf('=');
      final value = split < 0 ? null : arg.substring(split + 1);
      switch ((split < 0 ? arg : arg.substring(0, split), value)) {
        case ('--json', null):
          json = true;
        case ('--list', null):
          list = true;
        case ('--report', null):
          report = true;
        case ('--fresh', null):
          fresh = true;
        case ('--only', final String value):
          final names = value.split(',').toSet();
          final unknown = names.difference({for (final g in all) g.name});
          if (unknown.isNotEmpty) {
            throw UsageError(
              'No gate "${unknown.join('", "')}". The gates: '
              '${all.map((g) => g.name).join(', ')}.',
            );
          }
          chosen = [
            for (final gate in all)
              if (names.contains(gate.name)) gate,
          ];
        case ('--shard', final String value):
          shard = Shard.parse(value);
        case ('--rounds', final String value):
          rounds = positive(arg, value);
        case ('--jobs', final String value):
          jobs = positive(arg, value);
        case ('--limit', final String value):
          limit = Duration(minutes: positive(arg, value));
        case ('--base', final String value) when value.isNotEmpty:
          base = value;
        case ('--evidence', final String value) when value.isNotEmpty:
          evidence = Directory(value);
        default:
          throw UsageError('Unknown option: $arg');
      }
    }
    if (report && fresh) {
      throw const UsageError('--report runs nothing: not with --fresh.');
    }
  }
}

/// `gates.dart` with [args] in the repository under [root]; the exit code.
/// [available], [revision] and [os] are for the self-test.
Future<int> gatesCommand(
  List<String> args, {
  String root = '.',
  StringSink? out,
  StringSink? err,
  List<Gate> available = gates,
  Future<Revision> Function()? revision,
  String? os,
}) async {
  final output = out ?? stdout;
  final errors = err ?? stderr;
  final path = Directory(root).resolveSymbolicLinksSync();
  final currentRevision = revision ?? () => _gitRevision(path);
  final _Options options;
  final Revision tree;
  final List<Evidence> evidence;
  try {
    options = _Options(args, available, Directory('$path/build/gates'));
    if (options.list) {
      _list(options.chosen, json: options.json, out: output);
      return 0;
    }
    tree = await currentRevision();
    evidence = tree.dirty ? [] : readEvidence(options.evidence, tree.commit);
  } on UsageError catch (error) {
    errors.writeln(
      '$error\n'
      'Usage: dart run tool/release/gates.dart [--only=<gate>,...] '
      '[--report] [--fresh] [--shard=<i>/<n>] [--rounds=<n>] '
      '[--limit=<minutes>] [--jobs=<n>] [--base=<rev>] [--evidence=<dir>] '
      '[--json] [--list]',
    );
    return 64;
  }

  void store(Evidence line) {
    evidence.add(line);
    if (!tree.dirty) {
      options.evidence.createSync(recursive: true);
      File('${options.evidence.path}/${tree.commit}.jsonl').writeAsStringSync(
        '${jsonEncode(line.toJson())}\n',
        mode: FileMode.append,
        flush: true,
      );
    }
  }

  final system = os ?? Platform.operatingSystem;
  final progress = options.json ? errors : output;

  /// Runs the rounds [gate] still needs; why it stopped early, or null.
  Future<String?> run(Gate gate, GateContext context, String? key) async {
    if (gate.os != null && gate.os != system) {
      return 'needs ${gate.os}: run it there and copy its '
          'build/gates/${tree.commit}.jsonl here';
    }
    Evidence line(
      Outcome? outcome, {
      String round = '',
      bool began = false,
      int seconds = 0,
    }) => Evidence(
      gate: gate.name,
      commit: tree.commit,
      os: system,
      at: DateTime.now().toUtc(),
      outcome: outcome,
      shard: context.shard,
      key: key,
      cores: allowedProcessors().length,
      seconds: seconds,
      round: round,
      began: began,
    );
    if (options.fresh && _rounds(gate, evidence, key).rounds.isNotEmpty) {
      store(line(null));
    }
    for (var ran = 0; ran < (options.rounds ?? gate.rounds); ran++) {
      final passed = _passes(
        _rounds(gate, evidence, key).rounds,
        context.shard,
      );
      if (passed >= gate.rounds ||
          judge(gate, evidence, key: key).status != GateStatus.notRun) {
        break;
      }
      progress.writeln(
        '...      ${gate.name}'
        '${gate.rounds > 1 ? ', round ${passed + 1} of ${gate.rounds}' : ''}'
        '${context.shard.count > 1 ? ', shard ${context.shard}' : ''}',
      );
      final watch = Stopwatch()..start();
      // Its end can be a Ctrl-C, or the machine's: then this line stays.
      final round = '$pid-${DateTime.now().microsecondsSinceEpoch}';
      store(
        line(
          const Outcome.lost('began and never ended'),
          round: round,
          began: true,
        ),
      );
      Outcome outcome;
      try {
        outcome = await gate.run(context);
      } on Object catch (error) {
        // Whatever it is, the other gates still have an answer to give.
        outcome = Outcome.lost('$error');
      }
      // The result has to be of the tree it is stored for.
      if (await currentRevision() != tree) {
        outcome = Outcome.lost(
          'the tree changed while it ran (${outcome.number})',
        );
      }
      store(line(outcome, round: round, seconds: watch.elapsed.inSeconds));
      if (outcome.status == GateStatus.notRun) {
        return outcome.number;
      }
    }
    return null;
  }

  final results = <Judged>[];
  for (final gate in options.chosen) {
    final context = GateContext(
      root: path,
      shard: gate.sharded ? options.shard : Shard.whole,
      jobs: options.jobs,
      base: options.base,
      limit: options.limit ?? Duration(minutes: gate.minutes),
    );
    final basis = await gate.basis?.call(context);
    final notRun =
        basis?.problem ??
        (options.report ? null : await run(gate, context, basis?.key));
    final judged = judge(gate, evidence, key: basis?.key, notRun: notRun);
    results.add(judged);
    progress.writeln(
      '${judged.status.label.padRight(8)} ${gate.name.padRight(14)} '
      '${judged.number}',
    );
    const shown = 40;
    for (final detail in judged.details.take(shown)) {
      progress.writeln('${' ' * 24}$detail');
    }
    if (judged.details.length > shown) {
      progress.writeln(
        '${' ' * 24}... and ${judged.details.length - shown} more (--json)',
      );
    }
  }
  return _summary(
    results,
    tree: tree,
    others: available.length - options.chosen.length,
    json: options.json,
    out: output,
  );
}

/// Writes how many of the [results] pass, with [others] gates not chosen;
/// the exit code.
int _summary(
  List<Judged> results, {
  required Revision tree,
  required int others,
  required bool json,
  required StringSink out,
}) {
  int count(GateStatus status) =>
      results.where((result) => result.status == status).length;
  final pass = count(GateStatus.pass);
  final fail = count(GateStatus.fail);
  final notRun = count(GateStatus.notRun);
  // A release is cut from a commit, not from a tree with other changes.
  final ready = others == 0 && !tree.dirty && fail == 0 && notRun == 0;
  if (json) {
    out.writeln(
      jsonEncode({
        'commit': tree.commit,
        'uncommitted_changes': tree.dirty,
        'ready': ready,
        'pass': pass,
        'fail': fail,
        'not_run': notRun,
        'not_chosen': others,
        'gates': [
          for (final result in results)
            {
              'gate': result.gate.name,
              'condition': result.gate.condition,
              'status': result.status.label,
              'number': result.number,
              'details': result.details,
            },
        ],
      }),
    );
  } else {
    out.writeln(
      '\n${tree.commit.length > 9 ? tree.commit.substring(0, 9) : tree.commit}'
      '${tree.dirty ? ' with uncommitted changes (nothing is stored)' : ''}: '
      '$pass pass, $fail fail, $notRun not run'
      '${others > 0 ? ', $others other gates not looked at' : ''}. '
      '${ready ? 'Every gate passes.' : 'This is not enough for a release.'}',
    );
  }
  return fail > 0
      ? 1
      : notRun > 0 || (others == 0 && !ready)
      ? 2
      : 0;
}

void _list(List<Gate> chosen, {required bool json, required StringSink out}) {
  if (json) {
    out.writeln(
      jsonEncode([
        for (final gate in chosen)
          {
            'gate': gate.name,
            'condition': gate.condition,
            'rounds': gate.rounds,
            'limit_minutes': gate.minutes,
            'os': gate.os,
            'sharded': gate.sharded,
          },
      ]),
    );
    return;
  }
  for (final gate in chosen) {
    out.writeln(
      '${gate.name.padRight(14)} ${gate.condition} '
      '(limit ${gate.minutes} min${gate.sharded ? ', --shard' : ''})',
    );
  }
}

Future<Revision> _gitRevision(String root) async {
  Future<String> git(List<String> args) async {
    final result = await Process.run('git', args, workingDirectory: root);
    if (result.exitCode != 0) {
      throw UsageError('git ${args.join(' ')}: ${result.stderr}');
    }
    return '${result.stdout}'.trim();
  }

  return (
    commit: await git(['rev-parse', 'HEAD']),
    dirty: (await git(['status', '--porcelain'])).isNotEmpty,
  );
}

// -- What each gate runs ----------------------------------------------------

Future<Outcome> _format(GateContext context) async => formatOutcome(
  await context.dart(['format', '--output=none', '--set-exit-if-changed', '.']),
);

Future<Outcome> _analyze(GateContext context) async =>
    analyzeOutcome(await context.dart(['analyze', '--fatal-infos']));

Future<Outcome> _apiSurface(GateContext context) async {
  const command = 'tool/api/surface.dart --check';
  final reported = reportOnly(
    File('${context.root}/.github/workflows/ci.yml').readAsStringSync(),
    command,
  );
  return reported != null
      ? Outcome.fail('CI does not enforce it', {'ci.yml: $reported': ''})
      : surfaceOutcome(await context.dart(command.split(' ')));
}

Future<Outcome> _docs(GateContext context) async =>
    docsOutcome(await context.dart(['tool/docs/generate.dart', '--check']));

/// Runs the test [files] (from the root), each in its package; not run
/// when one of them is not there.
Future<Outcome> _namedTests(GateContext context, List<String> files) async {
  final missing = [
    for (final file in files)
      if (!File('${context.root}/$file').existsSync()) file,
  ];
  if (missing.isNotEmpty) {
    return Outcome.notRun('not there yet: ${missing.join(', ')}');
  }
  final outcomes = <TestReport>[];
  for (final file in files) {
    final cut = file.indexOf('/test/');
    outcomes.add(
      await runTests(
        '${context.root}/${file.substring(0, cut)}',
        arguments: [file.substring(cut + 1)],
        jobs: context.jobs,
        limit: context.left,
      ),
    );
  }
  // Each of them has to have run, not one for all.
  for (final report in outcomes) {
    final outcome = testOutcome(report);
    if (outcome.status == GateStatus.notRun &&
        outcomes.every((other) => other.failures.isEmpty)) {
      return outcome;
    }
  }
  return testOutcome(TestReport.merge(outcomes));
}

Future<Outcome> _conventions(GateContext context) => _namedTests(context, [
  'packages/daravel/test/docs/conventions_examples_test.dart',
  'packages/dartisan_cli/test/conventions_test.dart',
]);

Future<Outcome> _idempotent(GateContext context) => _namedTests(context, [
  'packages/daravel/test/server/idempotent_isolates_test.dart',
]);

/// One swap, and one to code that never gets ready; its test fails when a
/// single request does.
Future<Outcome> _swap(GateContext context) async => Platform.isWindows
    ? const Outcome.notRun('a swap is asked for with SIGHUP: not on Windows')
    : _namedTests(context, [
        'packages/daravel/test/server/serve_swap_test.dart',
      ]);

Future<Outcome> _publish(GateContext context) async {
  final problems = publishProblems(context.root);
  if (problems.isNotEmpty) {
    return Outcome.fail('${problems.length} problem(s) before the dry-run', {
      for (final problem in problems) problem: '',
    });
  }
  final packages = publishOrder(
    File('${context.root}/.github/workflows/publish.yml').readAsStringSync(),
  );
  final findings = <String, String>{};
  var warnings = 0;
  Outcome? unread;
  for (final package in packages) {
    final ended = await context.dart([
      'pub',
      'publish',
      '--dry-run',
    ], directory: '${context.root}/$package');
    final found = dryRunWarnings(ended);
    if (found == null) {
      unread = unreadable('$package: the dry-run', ended);
      break;
    }
    if (found > 0) {
      warnings += found;
      findings[package] = ended.output
          .split('Package validation found the following')
          .last;
    }
  }
  if (findings.isNotEmpty) {
    return Outcome.fail(
      '$warnings warning(s) in ${findings.length} of ${packages.length} '
      'packages',
      findings,
    );
  }
  return unread ?? Outcome.pass('0 warnings in ${packages.length} packages');
}

/// A new project on this checkout, made and checked as its own CI file
/// does it.
Future<Outcome> _newProject(GateContext context) async {
  const command = 'packages/dartisan_cli/lib/src/check_command.dart';
  if (!File('${context.root}/$command').existsSync()) {
    return const Outcome.notRun('not there yet: dartisan check ($command)');
  }
  return withTemporaryDirectory((temporary) async {
    final project = '${temporary.path}/gate_app';
    Outcome? stopped(String what, Ended ended) => switch (ended.code) {
      0 => null,
      null => unreadable(what, ended),
      final code => Outcome.fail('$what ended with $code', {
        what: _tail(ended.output),
      }),
    };
    final made = stopped(
      'dartisan new',
      await context.dart([
        'packages/dartisan_cli/bin/dartisan.dart',
        'new',
        project,
        '--path-deps',
      ]),
    );
    if (made != null) {
      return made;
    }
    final environment = File('$project/.env');
    if (!environment.existsSync()) {
      File('$project/.env.example').copySync(environment.path);
    }
    const dartisan = ['run', 'bin/dartisan.dart'];
    return stopped(
          'dartisan migrate',
          await context.dart([...dartisan, 'migrate'], directory: project),
        ) ??
        checkOutcome(
          await context.dart([
            ...dartisan,
            'check',
            '--json',
          ], directory: project),
        );
  });
}

String _tail(String output) {
  final lines = const LineSplitter().convert(output.trim());
  return lines.skip(lines.length > 3 ? lines.length - 3 : 0).join('\n');
}

/// The commit to compare with: `--base`, or the last release.
Future<({String? key, String? problem})> _perfBase(GateContext context) async {
  Future<String?> git(List<String> args) async {
    final result = await Process.run(
      'git',
      args,
      workingDirectory: context.root,
    );
    return result.exitCode == 0 ? '${result.stdout}'.trim() : null;
  }

  var name = context.base;
  if (name == null) {
    final tags = await git(['tag', '--list', 'v*']) ?? '';
    // The release this commit became is not the one before it.
    final here = await git(['tag', '--points-at', 'HEAD']) ?? '';
    final (:tag, :problem) = lastRelease(
      tags.split('\n').toSet().difference(here.split('\n').toSet()),
    );
    if (problem != null) {
      return (key: null, problem: problem);
    }
    name = tag;
  }
  final commit = await git(['rev-parse', '--verify', '$name^{commit}']);
  return commit == null
      ? (key: null, problem: 'git does not know $name: fetch it')
      : (key: '$name $commit', problem: null);
}

Future<Outcome> _perf(GateContext context) async {
  final (:key, :problem) = await _perfBase(context);
  if (key == null) {
    return Outcome.notRun(problem!);
  }
  final [name, commit] = key.split(' ');
  return withTemporaryDirectory((temporary) async {
    final json = File('${temporary.path}/result.json');
    final ended = await context.dart([
      'tool/perf_gate.dart',
      '--base=$commit',
      '--runs=3',
      '--json=${json.path}',
    ]);
    return perfOutcome(
      ended,
      json.existsSync() ? json.readAsStringSync() : null,
      base: name,
    );
  });
}

/// The packages and applications under [root] that have tests.
List<String> testedPackages(String root) => [
  for (final parent in ['packages', 'apps'])
    for (final entry in Directory('$root/$parent').listSync())
      if (Directory('${entry.path}/test').existsSync() &&
          File('${entry.path}/pubspec.yaml').existsSync())
        '$parent/${entry.path.split(RegExp(r'[/\\]')).last}',
]..sort();

Future<Outcome> _storm(GateContext context) async {
  final reports = <TestReport>[];
  for (final package in testedPackages(context.root)) {
    final directory = '${context.root}/$package';
    if (!testFiles(directory).any(
      (file) => hasTag(File('$directory/$file').readAsStringSync(), 'storm'),
    )) {
      continue;
    }
    reports.add(
      await runTests(
        directory,
        // Not --run-skipped: it would also run, and pass, the empty bodies
        // of tests that are skipped because their server is not there.
        arguments: const ['--tags=storm'],
        // Each loads the machine by itself.
        jobs: 1,
        limit: context.left,
      ),
    );
  }
  return reports.isEmpty
      ? const Outcome.notRun('not there yet: no test is tagged storm')
      : testOutcome(TestReport.merge(reports));
}

Future<Outcome> _suites(GateContext context) async {
  const e2e = 'DARAVEL_E2E';
  final reports = <TestReport>[];
  for (final package in testedPackages(context.root)) {
    final directory = '${context.root}/$package';
    final files = context.shard.of(testFiles(directory));
    if (files.isEmpty) {
      continue;
    }
    final report = await runTests(
      directory,
      name: package,
      // Every file by name is too long a command line for Windows.
      arguments: context.shard.count == 1 ? const [] : files,
      jobs: context.jobs,
      limit: context.left,
      environment: {
        // As in CI: `dartisan new` end to end, on Linux.
        if (Platform.isLinux && !Platform.environment.containsKey(e2e))
          e2e: '1',
      },
    );
    reports.add(report);
    if (report.problem != null) {
      break;
    }
    if (package == 'packages/daravel' && context.shard.index == 1) {
      // They load the machine, so the run above skips them (dart_test.yaml)
      // and CI, too, runs them alone.
      final memory = await runTests(
        directory,
        name: '$package (memory)',
        arguments: const ['--tags=memory', '--run-skipped'],
        jobs: 1,
        limit: context.left,
      );
      reports.add(memory);
      if (memory.passed + memory.failures.length == 0 &&
          memory.problem == null) {
        reports.add(
          TestReport(
            passed: 0,
            skipped: 0,
            failures: const {},
            finished: false,
            problem: '$package: no test tagged memory ran',
          ),
        );
      }
    }
  }
  return testOutcome(TestReport.merge(reports), skips: true);
}

Future<Outcome> _loadedCore(GateContext context) async {
  if (!Platform.isLinux) {
    return const Outcome.notRun('needs taskset: Linux only');
  }
  final processors = allowedProcessors();
  if (processors.length < loadedProcessors) {
    return Outcome.notRun(
      'needs $loadedProcessors processors, may use ${processors.length}',
    );
  }
  final prefix = ['taskset', '-c', processors.take(loadedProcessors).join(',')];
  // What `dart test` chooses on such a machine.
  final jobs = defaultJobs(loadedProcessors);
  final directory = '${context.root}/packages/daravel';
  final (:result, :lost) = await withLoad(
    machineLoad - jobs,
    prefix: prefix,
    () => runTests(
      directory,
      arguments: context.shard.count == 1
          ? const []
          : context.shard.of(testFiles(directory)),
      prefix: prefix,
      jobs: jobs,
      limit: context.left,
    ),
  );
  final outcome = testOutcome(result, skips: true);
  // A failure under less than the load is one all the same.
  return lost > 0 && outcome.status == GateStatus.pass
      ? Outcome.lost('$lost of the busy processes ended too early')
      : outcome;
}
