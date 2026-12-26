/// What a gate says, and how the output of each tool is read into it.
///
/// The rule of every reader here: a pass needs the exit code 0 and the
/// text that says so. Whatever is not understood is "not run", so a tool
/// that changes its words cannot turn into a pass.
library;

import 'dart:convert';

import 'package:yaml/yaml.dart';

import 'test_runs.dart';

enum GateStatus {
  pass('pass'),
  fail('fail'),
  notRun('not-run');

  const GateStatus(this.label);

  final String label;
}

/// What one round of a gate found: the number of its condition, or, when
/// it could not run, the reason.
final class Outcome {
  const Outcome.pass(this.number, {this.tests, this.skipped = 0})
    : status = GateStatus.pass,
      begun = true,
      findings = const {};

  const Outcome.fail(this.number, [this.findings = const {}])
    : status = GateStatus.fail,
      begun = true,
      tests = null,
      skipped = 0;

  const Outcome.notRun(this.number)
    : status = GateStatus.notRun,
      begun = false,
      tests = null,
      skipped = 0,
      findings = const {};

  /// A round that began and gave no result. It is kept with the others, so
  /// that the passes after it do not hide it.
  const Outcome.lost(this.number)
    : status = GateStatus.notRun,
      begun = true,
      tests = null,
      skipped = 0,
      findings = const {};

  final GateStatus status;
  final String number;

  /// Whether the round began.
  final bool begun;

  /// The tests that passed and that were skipped, to add up over shards.
  final int? tests;
  final int skipped;

  /// What failed (a test, a file, a route), each with its error or ''.
  final Map<String, String> findings;
}

/// [what] ended as [ended] and gives no number.
Outcome unreadable(String what, Ended ended) => Outcome.lost(
  ended.code == null
      ? 'stopped at the time limit'
      : '$what ended with ${ended.code}: ${lastLine(ended.output)}',
);

/// Reads `Formatted 12 files (0 changed) in 1.00 seconds.`
Outcome formatOutcome(Ended ended) {
  final found = RegExp(
    r'^Formatted (\d+) files? \((\d+) changed\)',
    multiLine: true,
  ).firstMatch(ended.output);
  if (ended.code == null || found == null) {
    return unreadable('dart format', ended);
  }
  if (int.parse(found[2]!) > 0) {
    return Outcome.fail('${found[2]} of ${found[1]} files change', {
      for (final file in RegExp(
        r'^Changed (.+)$',
        multiLine: true,
      ).allMatches(ended.output))
        file[1]!: '',
    });
  }
  return ended.code == 0
      ? Outcome.pass('0 of ${found[1]} files change')
      : unreadable('dart format', ended);
}

/// Reads `No issues found!` or `3 issues found.`
Outcome analyzeOutcome(Ended ended) {
  if (ended.code == 0 && ended.output.contains('No issues found!')) {
    return const Outcome.pass('0 findings');
  }
  final found = RegExp(
    r'^(\d+) issues? found\.',
    multiLine: true,
  ).firstMatch(ended.output);
  if (ended.code == null || found == null) {
    return unreadable('dart analyze', ended);
  }
  return Outcome.fail('${found[1]} finding(s)', {
    for (final line in const LineSplitter().convert(ended.output))
      if (RegExp(r'^\s*(error|warning|info) - ').hasMatch(line))
        line.trim(): '',
  });
}

/// Why the [workflow] does not fail when `dart run` [command] does, or null
/// when it does: a step runs it on a line of its own, and nothing there
/// lets it fail.
String? reportOnly(String workflow, String command) {
  if (loadYaml(workflow) case {'jobs': final YamlMap jobs}) {
    for (final job in jobs.values.whereType<YamlMap>()) {
      for (final step in job['steps'] as YamlList? ?? const <Object?>[]) {
        if (step is! YamlMap ||
            !const LineSplitter()
                .convert('${step['run']}')
                .any((line) => line.trim() == 'dart run $command')) {
          continue;
        }
        for (final part in [job, step]) {
          final allowed = part['continue-on-error'];
          if (allowed != null && allowed != false) {
            return 'the step of `$command` has continue-on-error';
          }
          if (part['if'] == false) {
            return 'the step of `$command` is switched off';
          }
        }
        return null;
      }
    }
  }
  return 'no step runs `dart run $command` on a line of its own';
}

/// Reads what `tool/api/surface.dart --check` says.
Outcome surfaceOutcome(Ended ended) {
  final current = RegExp(r'(\d+) packages, \d+ lines, all up to date\.')
      .firstMatch(ended.output);
  if (ended.code == 0 && current != null) {
    return Outcome.pass('0 of ${current[1]} files differ');
  }
  final changed = RegExp(
    r'^The API surface changed \((\d+) file\(s\)\)',
    multiLine: true,
  ).firstMatch(ended.output);
  // 2: a package could not be listed, so nothing was compared.
  if (ended.code != 1 || changed == null) {
    return unreadable('tool/api/surface.dart', ended);
  }
  return Outcome.fail('${changed[1]} file(s) differ', {
    for (final line in RegExp(
      r'^api/\S+\.txt .*$',
      multiLine: true,
    ).allMatches(ended.output))
      line[0]!: '',
  });
}

/// Reads what `tool/docs/generate.dart --check` says.
Outcome docsOutcome(Ended ended) {
  if (ended.code == 0 && ended.output.contains('docs/guide is up to date.')) {
    return const Outcome.pass('0 differences');
  }
  if (ended.code != 1) {
    return unreadable('tool/docs/generate.dart', ended);
  }
  final lines = [
    for (final line in const LineSplitter().convert(ended.output))
      if (line.startsWith('  ')) line.trim(),
  ];
  return Outcome.fail('${lines.isEmpty ? 1 : lines.length} difference(s)', {
    if (lines.isEmpty) lastLine(ended.output): '',
    for (final line in lines) line: '',
  });
}

/// What a run of tests says. A skipped test has shown nothing, so none may
/// be, unless [skips] belong to the suite.
Outcome testOutcome(TestReport report, {bool skips = false}) {
  final total = report.passed + report.failures.length;
  final because = report.skipReason == null ? '' : ' (${report.skipReason})';
  if (report.failures.isNotEmpty) {
    return Outcome.fail(
      '${report.failures.length} of $total tests failed',
      report.failures,
    );
  }
  if (report.problem case final problem?) {
    return Outcome.lost(problem);
  }
  if (!report.clean) {
    return Outcome.notRun(
      report.skipped > 0
          ? 'all ${report.skipped} tests are skipped$because'
          : 'no test ran',
    );
  }
  if (report.skipped > 0 && !skips) {
    return Outcome.notRun(
      '${report.skipped} of ${total + report.skipped} tests are '
      'skipped$because',
    );
  }
  return Outcome.pass(
    testNumber(total, report.skipped),
    tests: total,
    skipped: report.skipped,
  );
}

/// The number of [tests] that passed, with those [skipped].
String testNumber(int tests, int skipped) =>
    '0 of $tests tests failed${skipped > 0 ? ', $skipped skipped' : ''}';

/// The warnings and errors `dart pub publish --dry-run` counts, or null
/// when it did not come so far.
int? dryRunWarnings(Ended ended) {
  final total = RegExp(
    r'^Package has (.+)\.$',
    multiLine: true,
  ).firstMatch(ended.output);
  if (ended.code == null || total == null) {
    return ended.code != null &&
            ended.output.contains('Package validation found the following')
        ? 1
        : null;
  }
  var count = 0;
  for (final found in RegExp(
    r'(\d+) (?:warning|error)',
  ).allMatches(total[1]!)) {
    count += int.parse(found[1]!);
  }
  // Refused, though it counts nothing this reads.
  return count == 0 && ended.code != 0 ? null : count;
}

/// Reads the document of `dartisan check --json`. The steps a new project
/// has to pass are named here: a skipped one has checked nothing.
Outcome checkOutcome(Ended ended) {
  Map<String, Object?>? document;
  for (final line in const LineSplitter().convert(ended.output)) {
    if (!line.startsWith('{')) {
      continue;
    }
    try {
      if (jsonDecode(line) case final Map<String, Object?> map) {
        document = map;
      }
    } on FormatException {
      // Another line that starts with a brace.
    }
  }
  final steps = document?['steps'];
  if (ended.code == null || steps is! List<Object?>) {
    return unreadable('dartisan check', ended);
  }
  final statuses = {
    for (final step in steps)
      if (step case {'step': final String name, 'status': final String status})
        name: status,
  };
  final failed = {
    for (final MapEntry(key: name, value: status) in statuses.entries)
      if (status == 'failed') 'dartisan check: $name': '',
  };
  if (failed.isNotEmpty) {
    return Outcome.fail(
      '${failed.length} of ${statuses.length} steps failed',
      failed,
    );
  }
  final missing = [
    for (final name in ['lint', 'format', 'analyze', 'test'])
      if (statuses[name] != 'passed') name,
  ];
  if (missing.isNotEmpty) {
    return Outcome.notRun('dartisan check did not run ${missing.join(', ')}');
  }
  if (ended.code != 0 || document?['passed'] != true) {
    return unreadable('dartisan check', ended);
  }
  final skipped = statuses.values.where((status) => status != 'passed').length;
  return Outcome.pass(
    '0 of ${statuses.length} steps failed'
    '${skipped > 0 ? ', $skipped skipped' : ''}',
  );
}

/// Reads the result of `tool/perf_gate.dart`: its exit code and [json],
/// the document it wrote. [base] is what it compared with.
Outcome perfOutcome(Ended ended, String? json, {required String base}) {
  // 2: it could not measure, and says why.
  if ((ended.code != 0 && ended.code != 1) || json == null) {
    final said = RegExp(
      r'^perf gate: (.+)$',
      multiLine: true,
    ).firstMatch(ended.output);
    return ended.code == null || said == null
        ? unreadable('tool/perf_gate.dart', ended)
        : Outcome.notRun(said[1]!);
  }
  final document = jsonDecode(json);
  final routes = <({String route, num change})>[
    if (document case {'routes': final List<Object?> list})
      for (final entry in list)
        if (entry case {
          'route': final String route,
          'change': final num change,
        })
          (route: route, change: change),
  ]..sort((a, b) => b.change.compareTo(a.change));
  if (routes.isEmpty) {
    return const Outcome.notRun('tool/perf_gate.dart measured no route');
  }
  String percent(num change) =>
      '${change < 0 ? '' : '+'}${(change * 100).toStringAsFixed(2)}%';
  final number =
      'the dearest of ${routes.length} routes ${percent(routes.first.change)} '
      'against $base (${routes.first.route})';
  final memory = [
    if (document case {
      'memory': {'regressions': final List<Object?> regressions},
    })
      ...regressions,
  ];
  return ended.code == 0
      ? Outcome.pass(number)
      : Outcome.fail(
          '$number${memory.isEmpty ? '' : ', '
                    '${memory.length} over a limit of memory'}',
          {
            for (final route in memory) '$route: memory': '',
            for (final (:route, :change) in routes)
              '$route ${percent(change)}': '',
          },
        );
}

/// The newest release among [tags] (`v1.30.0`), pre-releases aside. A
/// pre-release that is newer is a [problem]: the release it leads to has
/// no tag, and comparing with an older one would answer another question.
({String? tag, String? problem}) lastRelease(Iterable<String> tags) {
  final versions = [
    for (final tag in tags)
      if (RegExp(r'^v(\d+)\.(\d+)\.(\d+)(-.+)?$').firstMatch(tag)
          case final match?)
        (
          tag: tag,
          order: [for (var i = 1; i <= 3; i++) int.parse(match[i]!)],
          pre: match[4] != null,
        ),
  ];
  int compare(List<int> a, List<int> b) {
    for (var i = 0; i < 3; i++) {
      if (a[i] != b[i]) {
        return a[i].compareTo(b[i]);
      }
    }
    return 0;
  }

  final finals = [
    for (final version in versions)
      if (!version.pre) version,
  ]..sort((a, b) => compare(a.order, b.order));
  if (finals.isEmpty) {
    return (
      tag: null,
      problem: 'no tag of a release here: git fetch --tags, or --base=<rev>',
    );
  }
  final last = finals.last;
  for (final version in versions) {
    if (version.pre && compare(version.order, last.order) > 0) {
      return (
        tag: null,
        problem:
            '${version.tag} is newer than the last release ${last.tag}: '
            'name what to compare with, --base=<tag>',
      );
    }
  }
  return (tag: last.tag, problem: null);
}

/// Whether the test file [source] gives [tag] to the file or to a test.
bool hasTag(String source, String tag) => RegExp(
  r'(?:@Tags\(\s*(?:const\s*)?\[|\btags:\s*(?:const\s*)?\[?)'
  '''[^\\])]*?['"]$tag['"]''',
).hasMatch(source);
