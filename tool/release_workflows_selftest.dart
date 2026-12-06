import 'dart:convert';
import 'dart:io';

/// Tests of the shell `.github/workflows/release.yml` runs, in CI:
/// `dart run tool/release_workflows_selftest.dart`. Each step is taken from
/// the file as it is and run here:
///
/// - "Release notes from CHANGELOG.md", in a directory with a changelog of
///   this program's own;
/// - "Fast-forward the release line branch", with a `git` that only writes
///   down what it is called with.
///
/// The workflow runs on Linux, and so does this: elsewhere it says so and
/// passes.
Future<void> main() async {
  if (!Platform.isLinux) {
    stdout.writeln('skip: the release workflow runs on Linux');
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

  const link =
      '\n…\n\nThese notes are longer than a GitHub release holds: the rest '
      'is in [CHANGELOG.md](https://github.example/owner/name/blob/v1.28.0/'
      'CHANGELOG.md).\n';
  // 1,000 lines of 99 characters and a line feed: 100,000 bytes, with the
  // empty line before them 100,001.
  final line = '- ${'x' * 97}\n';
  check(
    'notes of the limit and no more are whole',
    notesOf('v1.28.0', {'1.28.0': '${line * 999}- ${'x' * 96}\n\n'}).length,
    100000,
  );
  final long = notesOf('v1.28.0', {'1.28.0': '\n${line * 3000}'});
  check('longer notes end with the link', long.endsWith(link), true);
  check(
    'before it they are whole lines, as many as the limit holds',
    long.substring(0, long.length - link.length) == '\n${line * 999}',
    true,
  );
  check('and stay below what GitHub takes', long.length < 125000, true);

  final open = notesOf('v1.28.0', {
    '1.28.0': '\n  ```dart\n${'final x = 1;\n' * 20000}  ```\n',
  });
  check(
    'a code block the cut leaves open is closed before the link',
    open.endsWith('final x = 1;\n```\n$link'),
    true,
  );
  final closed = notesOf('v1.28.0', {
    '1.28.0': '\n```dart\nfinal x = 1;\n```\n${line * 3000}',
  });
  check(
    'one that was closed is left',
    closed.endsWith('${line * 2}$link'),
    true,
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
