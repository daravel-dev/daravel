import 'dart:convert';
import 'dart:io';

/// Tests of the shell the release workflows run, in CI:
/// `dart run tool/release_workflows_selftest.dart`.
///
/// - `tool/ci/workspace_dependencies_on_pub.sh` and its place in
///   `tool/ci/pub_publish.sh`, against a server of this program's own in
///   place of pub.dev (`PUB_HOSTED_URL`);
/// - the step of `.github/workflows/release.yml` that moves the release
///   line branch, taken from the file as it is and run with a `git` that
///   only writes down what it is called with.
///
/// The workflows run on Linux, and so does this: elsewhere it says so and
/// passes.
Future<void> main() async {
  if (!Platform.isLinux) {
    stdout.writeln('skip: the release workflows run on Linux');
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
    await _dependencies(tool, temporary, check);
    _releaseLine(tool, temporary, check);
  } finally {
    temporary.deleteSync(recursive: true);
  }
  if (failures > 0) {
    stderr.writeln('$failures failure(s).');
    exitCode = 1;
  }
}

typedef _Check = void Function(String name, Object? actual, Object? expected);

Future<void> _dependencies(
  String tool,
  Directory temporary,
  _Check check,
) async {
  void package(String name, String rest) {
    File('${temporary.path}/packages/$name/pubspec.yaml')
      ..createSync(recursive: true)
      ..writeAsStringSync('name: $name\nversion: 1.28.0-rc.1\n$rest');
  }

  // alpha depends on beta (of the workspace), on http (not of it) and, for
  // its tests only, on delta (of the workspace).
  package(
    'alpha',
    'environment:\n'
        '  sdk: ^3.14.0\n'
        'dependencies:\n'
        '  beta: ^1.28.0-rc.1\n'
        '  http: ^1.0.0\n'
        'dev_dependencies:\n'
        '  delta: ^1.28.0-rc.1\n',
  );
  package('beta', '');
  package('delta', 'dependencies:\n  http: ^1.0.0\n');

  final published = <String>{};
  final asked = <String>[];
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) {
    asked.add(request.uri.path);
    request.response
      ..statusCode = published.contains(request.uri.path) ? 200 : 404
      ..close();
  });
  final host = 'http://127.0.0.1:${server.port}';

  Future<ProcessResult> run(String script, String name, {String? at}) =>
      Process.run(
        'bash',
        ['$tool/ci/$script'],
        workingDirectory: '${temporary.path}/packages/$name',
        environment: {'PUB_HOSTED_URL': at ?? host},
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );

  const script = 'workspace_dependencies_on_pub.sh';
  const beta = '/api/packages/beta/versions/1.28.0-rc.1';

  var result = await run(script, 'alpha');
  check('a workspace dependency that is not there: 1', result.exitCode, 1);
  check(
    'the error names the package, its version and the dependency',
    '${result.stdout}'.contains(
      '::error::alpha 1.28.0-rc.1 is not published: not on pub.dev at '
      '1.28.0-rc.1: beta.',
    ),
    true,
  );
  check('asked for the workspace dependency alone, at this version', asked, [
    beta,
  ]);

  asked.clear();
  result = await run('pub_publish.sh', 'alpha');
  check(
    'pub_publish.sh stops there, before it asks for a token',
    '${result.exitCode} ${'${result.stdout}'.contains('is not published')} '
        '${'${result.stderr}'.contains('ACTIONS_ID_TOKEN')}',
    '1 true false',
  );

  published.add(beta);
  asked.clear();
  result = await run(script, 'alpha');
  check(
    'the dependency is there: 0, nothing said',
    '${result.exitCode} [${result.stdout}${result.stderr}]',
    '0 []',
  );
  check('asked once', asked, [beta]);

  asked.clear();
  result = await run(script, 'delta');
  check(
    'no workspace dependency: 0, pub.dev not asked',
    '${result.exitCode} $asked',
    '0 []',
  );

  await server.close(force: true);
  result = await run(script, 'alpha');
  check('pub.dev does not answer: 1', result.exitCode, 1);
}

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

void _releaseLine(String tool, Directory temporary, _Check check) {
  final workflow = File(
    '${Directory(tool).parent.path}/.github/workflows/release.yml',
  ).readAsStringSync();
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
