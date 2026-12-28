import 'dart:convert';
import 'dart:io';

import 'package:yaml/yaml.dart';

import 'docs_mcp_image_check.dart' as image;

/// Tests, in CI, of what `.github/workflows/docs-mcp-image.yml` relies on:
/// `dart run tool/docs_mcp_image_selftest.dart`. What starts it,
/// `docs_mcp_image_check.dart` against a server of this program's own, and
/// `ci/docs_mcp_versions.sh` (on Linux, where the workflow runs) in
/// repositories of its own.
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

  final temporary = Directory.systemTemp.createTempSync('docs_mcp_image_');
  try {
    _triggers(check);
    await _image(temporary, check);
    if (Platform.isLinux) {
      _versions(temporary, check);
    } else {
      stdout.writeln('skip: the workflow runs docs_mcp_versions.sh on Linux');
    }
  } finally {
    temporary.deleteSync(recursive: true);
  }
  if (failures > 0) {
    stderr.writeln('$failures failure(s).');
    exitCode = 1;
  }
}

typedef _Check = void Function(String name, Object? actual, Object? expected);

/// The image follows main and the releases by itself. GitHub neither starts
/// a workflow nor says so when `workflow_run` names one that is not there,
/// as after a new name for the one that publishes.
void _triggers(_Check check) {
  final root = File.fromUri(Platform.script).parent.parent.path;
  YamlMap workflow(String file) =>
      loadYaml(File('$root/.github/workflows/$file').readAsStringSync())
          as YamlMap;
  final on = workflow('docs-mcp-image.yml')['on'] as YamlMap;
  check('every push to main starts it', on['push'], {
    'branches': ['main'],
  });
  check('and every release', on['workflow_run'], {
    'workflows': [workflow('publish.yml')['name']],
    'types': ['completed'],
  });
}

Future<void> _image(Directory temporary, _Check check) async {
  final root = '${temporary.path}/image';
  void write(String path, String text) => File('$root/$path')
    ..createSync(recursive: true)
    ..writeAsStringSync(text);
  const stamped =
      '<!-- source: routing.md -->\n# Rute\n\n## Dasar\n'
      '<!-- sha256:0123456789ab -->\n\nTeks.\n';
  write('guide/routing.md', '# Routing\n');
  write('guide/id/routing.md', stamped);
  write('versions/1.29/routing.md', '# Old routing\n');
  write('versions/1.29/id/routing.md', stamped);

  // What a right image serves, by `<version> <locale>/<page>`: main's
  // translation without its stamps, a release's file as it is.
  final right = {
    'main en/routing': '# Routing\n',
    'main id/routing': '# Rute\n\n## Dasar\n\nTeks.\n',
    '1.29 en/routing': '# Old routing\n',
    '1.29 id/routing': stamped,
  };
  final revision = 'a' * 40;

  Future<String> problemsOf(
    Map<String, String> served, {
    String? built,
    int ready = 200,
    bool finds = true,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final body = await utf8.decodeStream(request);
      final path = request.uri.path;
      Object? answer = {'revision': built ?? revision};
      if (path == '/up/ready') {
        request.response.statusCode = ready;
      } else if (path == '/mcp') {
        final call = jsonDecode(body) as Map<String, Object?>;
        answer = {
          'jsonrpc': '2.0',
          'id': call['id'],
          'result': _result(call, served, finds: finds),
        };
      }
      request.response.write(jsonEncode(answer));
      await request.response.close();
    });
    try {
      final result = await image.checkImage(
        Uri.parse('http://127.0.0.1:${server.port}'),
        revision: revision,
        guide: Directory('$root/guide'),
        versions: Directory('$root/versions'),
      );
      return '${result.pages}: ${result.problems.join(' ')}';
    } finally {
      await server.close(force: true);
    }
  }

  check('a right image', await problemsOf(right), '4: ');
  check(
    'a page that differs',
    await problemsOf({...right, 'main en/routing': '# Other\n'}),
    '4: main en/routing differs from the source.',
  );
  check(
    'a release page that differs',
    await problemsOf({...right, '1.29 id/routing': '# Rute\n'}),
    '4: 1.29 id/routing differs from the source.',
  );
  check(
    'a missing page',
    await problemsOf({...right}..remove('main id/routing')),
    '3: main id/routing is missing.',
  );
  check(
    'a page the source does not have',
    await problemsOf({...right, 'main en/ghost': ''}),
    '4: main en/ghost is not in the source.',
  );
  check(
    'a missing version',
    await problemsOf({...right}..removeWhere((k, _) => k.startsWith('1.29'))),
    '2: Offers the versions main, not main, 1.29.',
  );
  check(
    'a version too many',
    await problemsOf({...right, '1.28 en/routing': ''}),
    '4: Offers the versions main, 1.29, 1.28, not main, 1.29.',
  );
  check(
    'another revision',
    await problemsOf(right, built: 'b' * 40),
    '4: Built from ${'b' * 40}, not from $revision.',
  );
  check(
    'a server that is not ready',
    await problemsOf(right, ready: 503),
    '4: /up/ready answers 503.',
  );
  check(
    'a search that finds nothing',
    await problemsOf(right, finds: false),
    '4: A search for "routing" finds nothing.',
  );
}

/// The `result` of an MCP [call] on a server of the pages [served].
Object? _result(
  Map<String, Object?> call,
  Map<String, String> served, {
  required bool finds,
}) {
  if (call['method'] == 'tools/list') {
    return {
      'tools': [
        {
          'name': 'docs_pages',
          'inputSchema': {
            'properties': {
              'version': {
                'enum': [
                  ...{for (final page in served.keys) page.split(' ').first},
                ],
              },
            },
          },
        },
      ],
    };
  }
  final params = call['params']! as Map<String, Object?>;
  final arguments = params['arguments']! as Map<String, Object?>;
  final prefix = '${arguments['version']} ${arguments['locale']}/';
  return {
    'structuredContent': switch (params['name']) {
      'docs_pages' => {
        'pages': [
          for (final page in served.keys)
            if (page.startsWith(prefix))
              {'page': page.substring(prefix.length)},
        ],
      },
      'docs_read' => {'markdown': served['$prefix${arguments['page']}']},
      _ => {
        'results': [if (finds) 'routing.md'],
      },
    },
  };
}

void _versions(Directory temporary, _Check check) {
  final script =
      '${File.fromUri(Platform.script).parent.path}/ci/docs_mcp_versions.sh';
  final repository = Directory('${temporary.path}/repository')..createSync();
  final guides = Directory('${temporary.path}/guides');

  ProcessResult run(String command, List<String> arguments) => Process.runSync(
    command,
    arguments,
    workingDirectory: repository.path,
    // Neither the machine's git settings nor a repository around it.
    environment: {
      'GIT_CONFIG_GLOBAL': '/dev/null',
      'GIT_CONFIG_SYSTEM': '/dev/null',
      for (final who in ['AUTHOR', 'COMMITTER']) ...{
        'GIT_${who}_NAME': 'Test',
        'GIT_${who}_EMAIL': 'test@example.com',
      },
    },
  );
  void git(List<String> arguments) {
    final result = run('git', arguments);
    if (result.exitCode != 0) {
      throw StateError('git ${arguments.join(' ')}: ${result.stderr}');
    }
  }

  git(['init', '-q']);
  check('without a stable tag it fails', run(script, []).exitCode, 1);

  // Out of order, two-digit numbers, a candidate and other tags.
  for (final tag in [
    'v1.10.0',
    'v1.9.0',
    'v1.9.10',
    'v1.9.9',
    'v1.8.3',
    'v1.7.0',
    'v1.11.0-rc.1',
    'vscode-1.2.3',
  ]) {
    File('${repository.path}/docs/guide/id/page.md')
      ..createSync(recursive: true)
      ..writeAsStringSync('id $tag');
    File('${repository.path}/docs/guide/page.md').writeAsStringSync(tag);
    git(['add', '.']);
    git(['commit', '-q', '-m', tag]);
    git(['tag', tag]);
  }
  const newest = '1.8=v1.8.3\n1.9=v1.9.10\n1.10=v1.10.0\n';
  check(
    'the last patch of the three newest stable minors',
    run(script, []).stdout,
    newest,
  );
  check('the same while it writes', run(script, [guides.path]).stdout, newest);
  String read(String path) => File('${guides.path}/$path').readAsStringSync();
  check(
    'the guides in both languages',
    [
      for (final minor in ['1.8', '1.9', '1.10'])
        '${read('$minor/page.md')}, ${read('$minor/id/page.md')}',
    ].join('; '),
    'v1.8.3, id v1.8.3; v1.9.10, id v1.9.10; v1.10.0, id v1.10.0',
  );
  check('and no other', guides.listSync().length, 3);
}
