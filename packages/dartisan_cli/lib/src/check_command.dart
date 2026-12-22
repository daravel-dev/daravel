/// `dartisan check`: everything a change must pass, in one command.
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart' show Application;
import 'package:daravel_lints/daravel_lints.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import 'generator.dart';
import 'global_runner.dart';
import 'lint_fix_command.dart';
import 'model_sync.dart';
import 'model_sync_entry.dart';
import 'project_commands.dart';
import 'request_sync.dart';

/// What a step found: where, what, and the command that fixes it.
typedef _Finding = ({String? file, int? line, String message, String? fix});

/// How a step ended. [note] is why it was skipped, or what else to know.
final class _Outcome {
  _Outcome.passed({this.note})
    : status = 'passed',
      findings = const [],
      compiles = true;

  _Outcome.skipped(String this.note)
    : status = 'skipped',
      findings = const [],
      compiles = true;

  _Outcome.failed(this.findings, {this.note, this.compiles = true})
    : status = 'failed';

  /// A command that failed without a report of its own: [output], its last
  /// lines, is all there is to show.
  factory _Outcome.said(String command, int code, String output) {
    final lines = const LineSplitter().convert(output.trim());
    final kept = lines.length <= _keptLines
        ? lines
        : ['...', ...lines.skip(lines.length - _keptLines)];
    return _Outcome.failed([
      (
        file: null,
        line: null,
        message: '$command exited with $code\n${kept.join('\n')}'.trim(),
        fix: null,
      ),
    ]);
  }

  static const int _keptLines = 60;

  final String status;
  final List<_Finding> findings;
  final String? note;

  /// False when the analyzer found an error: what runs the code is
  /// skipped then.
  final bool compiles;

  bool get failed => status == 'failed';
}

/// One step: [check] reads, [fix] writes the files of the findings that
/// name a fix (null when the step has no safe fixer) and returns why it
/// could not, or null.
typedef _Step = ({
  String name,
  Future<_Outcome> Function() check,
  Future<String?> Function()? fix,
});

typedef _Result = ({
  String name,
  _Outcome outcome,
  Duration duration,
  bool fixed,
});

/// `check [--json] [--fix [--force]] [--no-tests]` — what a change must pass: the
/// generated code (`request:sync`, `model:sync` and `names:sync` with
/// `--check`), the project's lints, `dart format`, `dart analyze
/// --fatal-infos` and the tests. A step that does not apply is named as
/// skipped, with the reason; the output of a step is shown only when it
/// fails. The exit code is 0 only when none failed.
///
/// The global `dartisan` runs it in the project's `dartisan_cli`, which
/// does not compile the application: code that does not compile is a
/// finding, not the end of the command.
final class CheckCommand extends Command<int> {
  /// The `dartisan check` command. With [createApp] `names:sync` runs in
  /// this process; without, in the project's `bin/dartisan.dart`. [dart]
  /// stands in for the `dart` executable (tests).
  CheckCommand({this.createApp, @visibleForTesting this.dart}) {
    argParser
      ..addFlag(
        'json',
        negatable: false,
        help:
            'One JSON document: each step with its status, duration and '
            'findings (file, line, message, and the command that fixes it).',
      )
      ..addFlag(
        'fix',
        negatable: false,
        help:
            'Run the safe fixer of a step that fails, then check it again: '
            'the sync commands, lint --fix and dart format. A step that '
            'would change a file with uncommitted changes is not fixed.',
      )
      ..addFlag(
        'force',
        negatable: false,
        help:
            'With --fix: also change files with uncommitted changes, or '
            'outside a git work tree (git checkout cannot undo that).',
      )
      ..addFlag('tests', defaultsTo: true, help: 'Run the tests.');
  }

  /// Builds the project's application, or null when it is not compiled in.
  final Application Function()? createApp;

  /// Runs `dart` with the arguments in the project's root.
  final Future<ProcessResult> Function(List<String> args, String root)? dart;

  @override
  String get name => 'check';

  @override
  String get description =>
      'Run what a change must pass: lints, format, analysis, tests.';

  late ProjectPaths _paths;

  String get _root => _paths.root;

  /// The files the fixers of this run changed: what is uncommitted in them
  /// is not the developer's.
  final Set<String> _fixed = {};

  @override
  Future<int> run() async {
    _paths = ProjectPaths.locate();
    final json = argResults!['json'] as bool;
    final fix = argResults!['fix'] as bool;
    if (argResults!['force'] as bool && !fix) {
      usageException('--force goes with --fix.');
    }
    final watch = Stopwatch()..start();
    final results = <_Result>[];
    void report(_Result result) {
      results.add(result);
      if (!json) {
        _print(result);
      }
    }

    // The generated code first, since the analyzer needs it; then what
    // rewrites sources, the formatter after the lints.
    var compiles = true;
    for (final _Step step in [
      (name: 'request:sync', check: _requests, fix: _fixRequests),
      (name: 'model:sync', check: _models, fix: _fixModels),
      (name: 'lint', check: _lint, fix: _fixLint),
      (name: 'format', check: _format, fix: _fixFormat),
      (name: 'analyze', check: _analyze, fix: null),
      (name: 'names:sync', check: _names, fix: _fixNames),
      (name: 'test', check: _test, fix: null),
    ]) {
      if (!compiles) {
        report((
          name: step.name,
          outcome: _Outcome.skipped('the code does not compile (analyze)'),
          duration: Duration.zero,
          fixed: false,
        ));
        continue;
      }
      final result = await _run(step, fix: fix);
      report(result);
      compiles = result.outcome.compiles;
      if (step.name == 'names:sync' && result.fixed) {
        // A name that went away may still be used: the analysis above read
        // the file as it was.
        final again = await _run((
          name: 'analyze',
          check: _analyze,
          fix: null,
        ), fix: false);
        if (again.outcome.failed) {
          results.removeWhere((r) => r.name == 'analyze');
          report(again);
          compiles = again.outcome.compiles;
        }
      }
    }

    final failed = [
      for (final result in results)
        if (result.outcome.failed) result.name,
    ];
    if (json) {
      stdout.writeln(
        jsonEncode({
          'passed': failed.isEmpty,
          'durationMs': watch.elapsedMilliseconds,
          'steps': [
            for (final result in results)
              {
                'step': result.name,
                'status': result.outcome.status,
                'durationMs': result.duration.inMilliseconds,
                'fixed': ?(result.fixed ? true : null),
                'note': ?result.outcome.note,
                'findings': [
                  for (final finding in result.outcome.findings)
                    {
                      'file': finding.file,
                      'line': finding.line,
                      'message': finding.message,
                      'fix': finding.fix,
                    },
                ],
              },
          ],
        }),
      );
    } else {
      stdout
        ..writeln()
        ..writeln(
          failed.isEmpty
              ? 'Check passed.'
              : 'Check failed: ${failed.join(', ')}.',
        );
    }
    return failed.isEmpty ? 0 : 1;
  }

  Future<_Result> _run(_Step step, {required bool fix}) async {
    final watch = Stopwatch()..start();
    var outcome = await _guarded(step);
    var fixed = false;
    // What the fixer would write: the files whose finding names a fix.
    final files = {
      for (final finding in outcome.findings)
        if (finding.fix != null) ?finding.file,
    };
    if (step.fix case final fixer? when fix && files.isNotEmpty) {
      var refused = await _uncommitted(files);
      if (refused == null) {
        refused = await fixer();
        _fixed.addAll(files);
        outcome = await _guarded(step);
        fixed = !outcome.failed;
      }
      if (outcome.failed && refused != null) {
        outcome = _Outcome.failed(
          outcome.findings,
          note: [?outcome.note, refused].join('; '),
          compiles: outcome.compiles,
        );
      }
    }
    return (
      name: step.name,
      outcome: outcome,
      duration: watch.elapsed,
      fixed: fixed,
    );
  }

  /// Why [files] are not to be changed, or null when they may be: git can
  /// bring each of them back, or `--force`. A fixer writes all its files or
  /// none, so one with uncommitted work keeps the step from running.
  Future<String?> _uncommitted(Set<String> files) async {
    final asked = files.difference(_fixed).toList();
    if (argResults!['force'] as bool || asked.isEmpty) {
      return null;
    }
    final found = await uncommittedFiles(_root, asked);
    if (found == null) {
      return 'not fixed: not a git work tree, so git checkout could not undo '
          'it; commit first, or pass --fix --force';
    }
    if (found.isEmpty) {
      return null;
    }
    // git names a file from the root of the repository, which may be above
    // the project.
    final named = [
      for (final file in asked)
        if (found.any((f) => f.$1 == file || f.$1.endsWith('/$file'))) file,
    ];
    return 'not fixed: git checkout could not bring back what is uncommitted '
        'in these files; commit or stash them, or pass --fix --force: '
        '${(named.isEmpty ? [for (final f in found) f.$1] : named).join(', ')}';
  }

  /// A step that cannot run has failed: nothing was checked.
  Future<_Outcome> _guarded(_Step step) async {
    try {
      return await step.check();
    } on Exception catch (error) {
      return _Outcome.failed([
        (file: null, line: null, message: '$error', fix: null),
      ]);
    }
  }

  void _print(_Result result) {
    final outcome = result.outcome;
    final seconds = (result.duration.inMilliseconds / 1000).toStringAsFixed(1);
    final status = result.fixed ? 'fixed' : outcome.status;
    final rest = [
      if (outcome.status != 'skipped') '${seconds}s',
      ?outcome.note,
    ].join('  ');
    stdout.writeln('${result.name.padRight(13)} ${status.padRight(8)} $rest');
    for (final finding in outcome.findings) {
      final at = [?finding.file, ?finding.line].join(':');
      final text = finding.message.replaceAll('\n', '\n    ');
      stdout.writeln('  ${at.isEmpty ? '' : '$at: '}$text');
    }
    for (final fix in {for (final f in outcome.findings) ?f.fix}) {
      stdout.writeln('  Fix: $fix');
    }
  }

  // -- The steps ------------------------------------------------------------

  Future<_Outcome> _requests() async {
    if (!Directory(_paths.requests).existsSync()) {
      return _Outcome.skipped('no form requests');
    }
    final (code, output) = await _command(RequestSyncCommand(), ['--check']);
    if (code == 0) {
      return _Outcome.passed();
    }
    final folder = _relative(_paths.requests);
    final findings = <_Finding>[
      for (final line in const LineSplitter().convert(output))
        if (RegExp(r'^(.+?\.dart): (.+)$').firstMatch(line) case final match?)
          if (match[2]!.startsWith('out of date'))
            (
              file: '$folder/${match[1]}',
              line: null,
              message: 'the typed input is out of date',
              fix: 'dartisan request:sync',
            )
          else if (match[2]!.contains(' has no getter: '))
            (
              file: '$folder/${match[1]}',
              line: null,
              message: match[2]!,
              fix: null,
            ),
    ];
    return findings.isEmpty
        ? _Outcome.said('request:sync --check', code, output)
        : _Outcome.failed(findings);
  }

  Future<String?> _fixRequests() async {
    await _command(RequestSyncCommand(), []);
    return null;
  }

  Future<_Outcome> _models() async {
    final files = {
      for (final file in _paths.modelFiles())
        ?ModelSource.parse(file.readAsStringSync())?.className: file.path,
    };
    if (files.isEmpty) {
      return _Outcome.skipped('no models');
    }
    final (code, output) = await _dart([
      'run',
      writeModelSyncEntry(_root),
      '--check',
    ]);
    final lines = const LineSplitter().convert(output);
    List<String> named(String said) => [
      for (final line in lines) ?RegExp('^(\\w+): $said').firstMatch(line)?[1],
    ];
    bool hasRegion(String model) =>
        files[model] != null &&
        File(files[model]!)
            .readAsStringSync()
            .contains('// <dartisan:accessors>');
    final noTable = named(r'table \[.*\] does not exist');
    final elsewhere = named(r'table \[.*\] is not on the default connection');
    final stale = named('out of date');
    // One that has its table but no region counts: the database is
    // migrated.
    final nothingThere =
        lines.contains('No models synced.') &&
        named('no // <dartisan:accessors> region').isEmpty;
    // Without the region model:sync writes nothing in a model, so it does
    // not need the table.
    final missing = {
      for (final line in lines)
        if (RegExp(r'^(\w+): table \[(.*)\] does not exist').firstMatch(line)
            case final match? when hasRegion(match[1]!))
          match[1]!: match[2]!,
    };
    final excused = [
      for (final model in noTable)
        if (nothingThere || !missing.containsKey(model)) model,
    ];
    final notes = [
      if (excused.isNotEmpty)
        'not compared, no table (run dartisan migrate): '
            '${excused.join(', ')}',
      if (elsewhere.isNotEmpty)
        'not compared, on a connection of its own: ${elsewhere.join(', ')}',
    ];
    final note = notes.isEmpty ? null : notes.join('; ');
    final stopped =
        (code != 0 && code != 1) ||
        lines.any((line) => line.startsWith('model:sync: '));
    if (stopped) {
      return _Outcome.said('model:sync --check', code, output);
    }
    // model:sync exits 1 for any missing table. When not one is there, it
    // is a database that has yet to be migrated, not a fault in the change.
    if (nothingThere && noTable.isNotEmpty) {
      return _Outcome.skipped(
        elsewhere.isEmpty
            ? 'the database has no table of the models; run dartisan migrate'
            : note!,
      );
    }
    if (code == 0) {
      return lines.contains('No models synced.')
          ? _Outcome.skipped(
              note ?? 'no model has a // <dartisan:accessors> region',
            )
          : _Outcome.passed(note: note);
    }
    final findings = <_Finding>[
      for (final model in stale)
        (
          file: files[model] == null ? null : _relative(files[model]!),
          line: null,
          message: '$model is out of date with the database schema',
          fix: 'dartisan model:sync',
        ),
      for (final MapEntry(key: model, value: table) in missing.entries)
        (
          file: files[model] == null ? null : _relative(files[model]!),
          line: null,
          message:
              '$model: table [$table] does not exist; run dartisan migrate, '
              'or check `table:`',
          fix: null,
        ),
    ];
    return findings.isEmpty
        ? _Outcome.said('model:sync --check', code, output)
        : _Outcome.failed(findings, note: note);
  }

  Future<String?> _fixModels() async {
    await _dart(['run', writeModelSyncEntry(_root)]);
    return null;
  }

  Future<_Outcome> _lint() async {
    final LintConfig config;
    try {
      config = lintConfig(_root);
    } on FormatException catch (error) {
      return _Outcome.failed([
        (
          file: 'analysis_options.yaml',
          line: null,
          message: error.message,
          fix: null,
        ),
      ]);
    }
    final warnings = [...config.warnings];
    final rules = config.rulesIn(_root, warn: warnings.add);
    final note = warnings.isEmpty ? null : warnings.join('; ');
    final issues = lintProject(
      _root,
      rules: rules,
      registries: config.registries,
    );
    if (issues.isEmpty) {
      return _Outcome.passed(note: note);
    }
    final plan = planLintFixes(_root, rules);
    _lintFixes = {for (final change in plan) change.path};
    // `path:line` of each finding `lint --fix` has a fix for.
    final fixable = {
      for (final change in plan)
        for (final message in change.messages)
          ?RegExp(r'^.+?:\d+(?=: )').firstMatch(message)?[0],
    };
    return _Outcome.failed([
      for (final issue in issues)
        (
          file: issue.path.replaceAll(r'\', '/'),
          line: issue.line,
          message: '${issue.message} (${issue.rule})',
          fix:
              fixable.contains(
                '${issue.path.replaceAll(r'\', '/')}:${issue.line}',
              )
              ? 'dartisan lint --fix'
              : null,
        ),
    ], note: note);
  }

  /// The files `lint --fix` would change.
  Set<String> _lintFixes = const {};

  /// `--force`: [_uncommitted] is asked here, and knows the files a step
  /// before this one wrote. Why `lint --fix` put its changes back is the
  /// note of the step.
  Future<String?> _fixLint() async {
    if (await _uncommitted(_lintFixes) case final why?) {
      return why;
    }
    final (_, output) = await _command(LintCommand(), ['--fix', '--force']);
    final refused = const LineSplitter()
        .convert(output)
        .where((line) => line.startsWith('lint --fix: '));
    return refused.isEmpty ? null : refused.join(' ');
  }

  Future<_Outcome> _format() async {
    final (code, output) = await _dart([
      'format',
      '--output=none',
      '--set-exit-if-changed',
      '.',
    ]);
    if (code == 0) {
      return _Outcome.passed();
    }
    final changed = [
      for (final match in RegExp(
        r'^Changed (.+\.dart)\s*$',
        multiLine: true,
      ).allMatches(output))
        match[1]!,
    ];
    return code != 1 || changed.isEmpty
        ? _Outcome.said('dart format', code, output)
        : _Outcome.failed([
            for (final file in changed)
              (
                file: file.replaceAll(r'\', '/'),
                line: null,
                message: 'not formatted',
                fix: 'dart format .',
              ),
          ]);
  }

  Future<String?> _fixFormat() async {
    await _dart(['format', '.']);
    return null;
  }

  Future<_Outcome> _analyze() async {
    final (code, output) = await _dart([
      'analyze',
      '--fatal-infos',
      '--format=json',
    ]);
    if (code == 0) {
      return _Outcome.passed();
    }
    final diagnostics = _diagnostics(output);
    if (diagnostics.isEmpty) {
      return _Outcome.said('dart analyze', code, output);
    }
    final fixes = await _analyzerFixes();
    return _Outcome.failed([
      for (final d in diagnostics)
        (
          file: d.file,
          line: d.line,
          message: '${d.message} (${d.code})',
          fix: fixes.contains('${d.file} ${d.code}')
              ? 'dart fix --apply --code=${d.code}'
              : null,
        ),
    ], compiles: diagnostics.every((d) => d.severity != 'ERROR'));
  }

  /// The findings of `dart analyze --format=json`: one JSON object on a
  /// line of its own.
  List<({String file, int? line, String code, String severity, String message})>
  _diagnostics(String output) {
    for (final text in const LineSplitter().convert(output)) {
      if (!text.startsWith('{')) {
        continue;
      }
      try {
        if (jsonDecode(text) case {'diagnostics': final List<Object?> all}) {
          return [
            for (final diagnostic in all)
              if (diagnostic case {
                'code': final String code,
                'severity': final String severity,
                'problemMessage': final String message,
                'location': {
                  'file': final String file,
                  'range': {'start': {'line': final int? line}},
                },
              })
                (
                  file: _relative(file),
                  line: line,
                  code: code,
                  severity: severity,
                  message: message,
                ),
          ];
        }
      } on FormatException {
        // Not the report.
      }
    }
    return const [];
  }

  /// `<file> <code>` of each finding `dart fix` can fix. It edits code
  /// people wrote, so `--fix` names the command and does not run it.
  Future<Set<String>> _analyzerFixes() async {
    final (_, output) = await _dart(['fix', '--dry-run']);
    final fixes = <String>{};
    String? file;
    for (final line in const LineSplitter().convert(output)) {
      if (RegExp(r'^\S.*\.dart$').hasMatch(line)) {
        file = line.replaceAll(r'\', '/');
      } else if (RegExp(r'^  (\w+) \W ').firstMatch(line)?[1] case final code?
          when file != null) {
        fixes.add('$file $code');
      }
    }
    return fixes;
  }

  Future<_Outcome> _names() async {
    const file = 'lib/app/names.dart';
    if (!File(p.join(_root, file)).existsSync()) {
      return _Outcome.skipped(
        'no $file (dartisan names:sync writes it from the routes)',
      );
    }
    final (code, output) = await _namesSync(['--check']);
    if (code == 0) {
      return _Outcome.passed();
    }
    final lines = const LineSplitter().convert(output);
    final at = lines.indexWhere((l) => l.startsWith('$file: out of date'));
    if (at == -1) {
      return _Outcome.said('names:sync --check', code, output);
    }
    final differs = lines.skip(at + 1).takeWhile((l) => l.startsWith('  '));
    return _Outcome.failed([
      (
        file: file,
        line: null,
        message: ['out of date', for (final l in differs) l.trim()].join('\n'),
        fix: 'dartisan names:sync',
      ),
    ]);
  }

  Future<String?> _fixNames() async {
    await _namesSync([]);
    return null;
  }

  Future<(int, String)> _namesSync(List<String> args) => createApp == null
      ? _dart(['run', p.join('bin', 'dartisan.dart'), 'names:sync', ...args])
      : _command(NamesSyncCommand(createApp!), args);

  Future<_Outcome> _test() async {
    if (!(argResults!['tests'] as bool)) {
      return _Outcome.skipped('--no-tests');
    }
    if (!Directory(p.join(_root, 'test')).existsSync()) {
      return _Outcome.skipped('no test directory');
    }
    // A relative path: `json:C:\...` has a second colon.
    final report = '.dart_tool/dartisan/check-tests-$pid.json';
    final file = File(p.joinAll([_root, ...p.posix.split(report)]))
      ..parent.createSync(recursive: true);
    try {
      final (code, output) = await _dart([
        ...TestCommand.dartArgs(),
        '--reporter=failures-only',
        '--file-reporter=json:$report',
      ]);
      if (code == 0) {
        return _Outcome.passed();
      }
      if (code == 79) {
        return _Outcome.skipped('no tests');
      }
      final findings = file.existsSync()
          ? _testFailures(file.readAsLinesSync())
          : const <_Finding>[];
      return findings.isEmpty
          ? _Outcome.said('dart test', code, output)
          : _Outcome.failed(findings);
    } finally {
      if (file.existsSync()) {
        file.deleteSync();
      }
    }
  }

  /// The errors in the events of `dart test --file-reporter=json`.
  List<_Finding> _testFailures(List<String> events) {
    final suites = <Object?, String>{};
    final tests = <Object?, ({String name, String? file, int? line})>{};
    final failures = <_Finding>[];
    for (final text in events) {
      final Object? event;
      try {
        event = jsonDecode(text);
      } on FormatException {
        continue; // The run was cut in the middle of a line.
      }
      switch (event) {
        case {
          'type': 'suite',
          'suite': {'id': final Object id, 'path': final String path},
        }:
          suites[id] = _relative(path);
        case {'type': 'testStart', 'test': final Map<String, Object?> test}:
          tests[test['id']] = (
            name: '${test['name']}',
            file: suites[test['suiteID']],
            // The line in the suite's file when the test is declared by a
            // helper in another one.
            line: (test['root_line'] ?? test['line']) as int?,
          );
        case {'type': 'error', 'testID': final Object id}:
          final test = tests[id];
          failures.add((
            file: test?.file,
            line: test?.line,
            message: '${test?.name}: ${'${event['error']}'.trim()}',
            fix: null,
          ));
      }
    }
    return failures;
  }

  // -- Running --------------------------------------------------------------

  String _relative(String path) =>
      (p.isAbsolute(path) ? p.relative(path, from: _root) : path).replaceAll(
        r'\',
        '/',
      );

  /// `dart` with [args] in the project: its exit code and what it said.
  Future<(int, String)> _dart(List<String> args) async {
    final result =
        await (dart?.call(args, _root) ??
            Process.run(
              dartExecutable(),
              args,
              workingDirectory: _root,
              environment: {
                ...TestCommand.testEnvironment(Platform.environment),
              }..remove(GlobalDartisanRunner.inProjectPackage),
              includeParentEnvironment: false,
              stdoutEncoding: const Utf8Codec(allowMalformed: true),
              stderrEncoding: const Utf8Codec(allowMalformed: true),
            ));
    return (result.exitCode, '${result.stdout}${result.stderr}');
  }

  /// [command] of this CLI with [args], in this process: its exit code and
  /// what it said.
  Future<(int, String)> _command(
    Command<int> command,
    List<String> args,
  ) async {
    // ignore: close_sinks (a buffer)
    final out = _Captured();
    final code = await IOOverrides.runZoned(
      () async {
        try {
          return await (CommandRunner<int>(
                'dartisan',
                '',
              )..addCommand(command)).run([command.name, ...args]) ??
              0;
        } on Object catch (error) {
          // An application that does not boot, a command that throws: a
          // finding, like any other failure.
          out.writeln(error);
          return 1;
        }
      },
      stdout: () => out,
      stderr: () => out,
    );
    return (code, out.text.toString());
  }
}

/// Standard output kept in [text] instead of printed.
final class _Captured implements Stdout {
  final StringBuffer text = StringBuffer();

  @override
  Encoding encoding = utf8;

  @override
  String lineTerminator = '\n';

  @override
  void write(Object? object) => text.write(object);

  @override
  void writeln([Object? object = '']) => text.writeln(object);

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      text.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => text.writeCharCode(charCode);

  @override
  void add(List<int> data) =>
      text.write(utf8.decode(data, allowMalformed: true));

  @override
  void addError(Object error, [StackTrace? stackTrace]) => text.writeln(error);

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.forEach(add);

  @override
  Future<void> flush() async {}

  @override
  Future<void> close() async {}

  @override
  Future<void> get done async {}

  @override
  IOSink get nonBlocking => this;

  @override
  bool get hasTerminal => false;

  @override
  bool get supportsAnsiEscapes => false;

  @override
  int get terminalColumns => throw const StdoutException('Not a terminal');

  @override
  int get terminalLines => throw const StdoutException('Not a terminal');
}
