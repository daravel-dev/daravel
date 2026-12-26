import 'dart:convert';
import 'dart:io';

/// Tests of the shell `.github/workflows/release.yml` and `soak.yml` run, in
/// CI: `dart run tool/release_workflows_selftest.dart`. Each step is taken from
/// the file as it is and run here:
///
/// - "Release notes from CHANGELOG.md", in a directory with a changelog of
///   this program's own;
/// - "Fast-forward the release line branch", with a `git` that only writes
///   down what it is called with;
/// - "Soak", with a `storm.sh` that only ends with the code it is told.
///
/// The workflows run on Linux, and so does this: elsewhere it says so and
/// passes.
Future<void> main() async {
  if (!Platform.isLinux) {
    stdout.writeln('skip: these workflows run on Linux');
    return;
  }
  var failures = 0;
  void check(String name, Object? actual, Object? expected) {
    if ('$actual' == '$expected') {
      stdout.writeln('ok   $name');
    } else {
      failures++;
      stderr.writeln('FAIL $name\n  expected: $expected\n  actual:   $actual');
    }
  }

  final tool = File.fromUri(Platform.script).parent.path;
  final temporary = Directory.systemTemp.createTempSync('release_workflows_');
  try {
    final workflow = File(
      '${Directory(tool).parent.path}/.github/workflows/release.yml',
    ).readAsStringSync();
    _releaseNotes(workflow, temporary, check);
    _releaseLine(workflow, temporary, check);
    _soak(
      File('${Directory(tool).parent.path}/.github/workflows/soak.yml')
          .readAsStringSync(),
      temporary,
      check,
    );
  } finally {
    temporary.deleteSync(recursive: true);
  }
  if (failures > 0) {
    stderr.writeln('$failures failure(s).');
    exitCode = 1;
  }
}

typedef _Check = void Function(String name, Object? actual, Object? expected);

/// The lines of the `run: |` of the step named [name] in [workflow].
String _stepScript(String workflow, String name) {
  final lines = const LineSplitter().convert(workflow);
  final step = lines.indexOf('      - name: $name');
  final run = lines.indexOf('        run: |', step);
  if (step < 0 || run < 0) {
    throw StateError('No step "$name" with a run block.');
  }
  final script = <String>[];
  for (final line in lines.skip(run + 1)) {
    if (line.trim().isNotEmpty && !line.startsWith('          ')) {
      break;
    }
    script.add(line.length > 10 ? line.substring(10) : '');
  }
  return '${script.join('\n')}\n';
}

void _releaseNotes(String workflow, Directory temporary, _Check check) {
  final script = File('${temporary.path}/release_notes.sh')
    ..writeAsStringSync(
      _stepScript(workflow, 'Release notes from CHANGELOG.md'),
    );
  final directory = Directory('${temporary.path}/notes')..createSync();
  final notes = File('${directory.path}/release_notes.md');

  /// The notes the step writes for [tag] from a changelog with [sections].
  String notesOf(String tag, Map<String, String> sections) {
    File('${directory.path}/CHANGELOG.md').writeAsStringSync(
      '# Changelog\n\n## Unreleased\n\n'
      '${[for (final MapEntry(:key, :value) in sections.entries) '## $key\n$value'].join()}',
    );
    if (notes.existsSync()) {
      notes.deleteSync();
    }
    // GitHub runs a step's script with `bash -e`.
    final result = Process.runSync(
      'bash',
      ['-e', script.path],
      workingDirectory: directory.path,
      environment: {
        // A locale with UTF-8, as the runner has: the limit is of bytes
        // there too.
        'LC_ALL': 'C.UTF-8',
        'GITHUB_REF_NAME': tag,
        'GITHUB_SERVER_URL': 'https://github.example',
        'GITHUB_REPOSITORY': 'owner/name',
      },
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (result.exitCode != 0) {
      return 'exit ${result.exitCode}: ${result.stderr}';
    }
    return notes.readAsStringSync();
  }

  const candidate = '\nThe candidate.\n\n';
  const release = '\nThe release.\n\n### Fixed\n\n- One thing.\n\n';
  const both = {
    '1.28.0': release,
    '1.28.0-rc.1': candidate,
    '1.27.15 (2026-12-06)': '\nA patch.\n',
  };
  check('the notes of a release', notesOf('v1.28.0', both), release);
  check('of its candidate', notesOf('v1.28.0-rc.1', both), candidate);
  check(
    'of a version with a date behind it',
    notesOf('v1.27.15', both),
    '\nA patch.\n',
  );
  check(
    'a version the changelog does not have',
    notesOf('v1.29.0', both),
    'Release v1.29.0.\n',
  );

  const first =
      'The notes of this release are long: their beginning follows, and all '
      'of them are in [CHANGELOG.md](https://github.example/owner/name/blob/'
      'v1.28.0/CHANGELOG.md).\n';
  const last = '\n…\n';
  // 99 characters and a line feed.
  final line = '- ${'x' * 97}\n';
  check(
    'notes of the limit and no more are whole',
    notesOf('v1.28.0', {'1.28.0': '${line * 999}- ${'x' * 96}\n\n'}).length,
    100000,
  );
  // With the empty line before them, 1,000 of these lines are a byte more
  // than the limit.
  check(
    'of longer notes: a first line with the link, the whole lines the '
    'limit holds, and the mark of the cut',
    notesOf('v1.28.0', {'1.28.0': '\n${line * 3000}'}) ==
        '$first\n${line * 999}$last',
    true,
  );
  // Here the empty line and the 1,000 lines behind it are the limit to the
  // byte.
  final exact = '\n${line * 998}- ${'x' * 96}\n$line';
  check(
    'lines that end at the limit are all there',
    notesOf('v1.28.0', {'1.28.0': '$exact${line * 2000}'}) ==
        '$first$exact$last',
    true,
  );
  // Two bytes a letter: 50 letters and a line feed are 101 bytes, 990 lines
  // with the empty line before them 99,991. The 1,500 lines are 151,501
  // bytes and 76,501 characters.
  final wide = '${'é' * 50}\n';
  check(
    'the limit is of bytes, not of characters',
    notesOf('v1.28.0', {'1.28.0': '\n${wide * 1500}'}) ==
        '$first\n${wide * 990}$last',
    true,
  );
  check(
    'nothing but the notes is left in the directory',
    (directory.listSync().map((e) => e.uri.pathSegments.last).toList()..sort())
        .join(' '),
    'CHANGELOG.md release_notes.md',
  );
}

void _releaseLine(String workflow, Directory temporary, _Check check) {
  final script = File('${temporary.path}/release_line.sh')
    ..writeAsStringSync(
      _stepScript(workflow, 'Fast-forward the release line branch'),
    );
  // A git that says yes to every question and writes down the call.
  final calls = File('${temporary.path}/git_calls');
  File('${temporary.path}/bin/git')
    ..createSync(recursive: true)
    ..writeAsStringSync('#!/usr/bin/env bash\necho "\$*" >> "${calls.path}"\n');
  Process.runSync('chmod', ['+x', '${temporary.path}/bin/git']);

  String pushes(String tag) {
    calls.writeAsStringSync('');
    // GitHub runs a step's script with `bash -e`.
    final result = Process.runSync(
      'bash',
      ['-e', script.path],
      environment: {
        'PATH': '${temporary.path}/bin:${Platform.environment['PATH']}',
        'GITHUB_REF_NAME': tag,
        'GITHUB_SHA': 'abc123',
      },
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    final pushed = [
      for (final call in const LineSplitter().convert(calls.readAsStringSync()))
        if (call.startsWith('push ')) call,
    ];
    return '${result.exitCode} $pushed';
  }

  check(
    'a release moves the branch of its major version',
    pushes('v1.28.0'),
    '0 [push origin abc123:refs/heads/1.x]',
  );
  check(
    'of another major version',
    pushes('v2.0.0'),
    '0 [push origin abc123:refs/heads/2.x]',
  );
  check('a release candidate does not', pushes('v1.28.0-rc.1'), '0 []');
  check('nor another pre-release', pushes('v1.28.0-beta-1'), '0 []');
}

void _soak(String workflow, Directory temporary, _Check check) {
  final directory = Directory('${temporary.path}/soak')..createSync();
  final script = File('${directory.path}/step.sh')
    ..writeAsStringSync(_stepScript(workflow, 'Soak'));
  final storm = File('${directory.path}/bench/storm/storm.sh')
    ..createSync(recursive: true)
    ..writeAsStringSync(
      '#!/usr/bin/env bash\n'
      'echo "| Scene | Promise |"\necho "\$*"\nexit "\$STORM_CODE"\n',
    );
  Process.runSync('chmod', ['+x', storm.path]);
  final summary = File('${directory.path}/summary.md');

  /// The code of the step when that of the storm is [code].
  int step(int code) {
    summary.writeAsStringSync('');
    return Process.runSync(
      'bash',
      // As GitHub calls it: only a workflow that names its shell gets
      // `pipefail`.
      workflow.contains('\ndefaults:\n  run:\n    shell: bash\n')
          ? ['--noprofile', '--norc', '-eo', 'pipefail', script.path]
          : ['-e', script.path],
      workingDirectory: directory.path,
      environment: {
        'STORM_CODE': '$code',
        'MINUTES': '60',
        'PLANT': '',
        'ENGINE': 'io',
        'WORK': '${directory.path}/work',
        'RUNNER_TEMP': directory.path,
        'GITHUB_STEP_SUMMARY': summary.path,
      },
    ).exitCode;
  }

  check('a soak that holds is green', step(0), 0);
  check('one that breaks a promise is red', step(1), 1);
  check(
    'and its summary has the table',
    summary.readAsStringSync().contains(
      '| Scene | Promise |\n--engine io --scenes 5 --soak-minutes 60 ',
    ),
    true,
  );
}
