import 'dart:io';

import 'shard_tests.dart';

/// Tests of tool/ci/shard_tests.dart and tool/ci/run_tests.sh, run in CI:
/// `dart run tool/ci/shard_tests_selftest.dart` (a plain program, as the
/// workspace root has no `package:test`). What it makes is in a temporary
/// directory, and it reads the repository it is part of.
void main() {
  final root = Directory.systemTemp.createTempSync('shard_tests_');
  final path = root.path.replaceAll(r'\', '/');
  try {
    _files(path);
    _clients(path);
    _dealing();
    _measuring();
    _thisRepository();
    _script(path);
  } finally {
    root.deleteSync(recursive: true);
  }
  if (_failures > 0) {
    stderr.writeln('$_failures failure(s).');
    exitCode = 1;
  }
}

int _failures = 0;

void check(String name, Object? actual, Object? expected) {
  if ('$actual' == '$expected') {
    stdout.writeln('ok   $name');
  } else {
    _failures++;
    stderr.writeln('FAIL $name\n  expected: $expected\n  actual:   $actual');
  }
}

/// Writes [files] below [root], by path.
void _write(String root, Map<String, String> files) {
  for (final MapEntry(key: path, value: text) in files.entries) {
    File('$root/$path')
      ..createSync(recursive: true)
      ..writeAsStringSync(text);
  }
}

void _files(String root) {
  _write('$root/files', {
    'test/b_test.dart': '',
    'test/a/c_test.dart': '',
    'test/a/support.dart': '',
    'lib/d_test.dart': '',
  });
  check(
    'the test files of a package, in every folder of its tests',
    testFiles('$root/files'),
    ['test/a/c_test.dart', 'test/b_test.dart'],
  );
  check('none without tests', testFiles('$root/files/lib'), <String>[]);
  check(
    'every member of the workspace is dealt, and not bench',
    members('''
name: root
workspace:
  - packages/one
  - packages/two_more
  - apps/three
  - bench

dev_dependencies:
  - packages/four
'''),
    ['packages/one', 'packages/two_more', 'apps/three'],
  );
}

void _clients(String root) {
  _write('$root/clients', {
    'itself_test.dart': 'final client = TestClient(app);',
    'database_test.dart': 'final harness = refreshDatabase(create);',
    'imports_test.dart': "import 'support/exports.dart';",
    'part_test.dart': "part 'support/made.dart';",
    'support/exports.dart': "export '../support/made.dart' show make;",
    'support/made.dart': 'TestClient make() => throw 0;',
    'circle_test.dart': "import 'circle_test.dart';\nimport 'gone.dart';",
    'package_test.dart':
        "import 'dart:io';\n"
        "import 'package:daravel_test/daravel_test.dart';",
  });
  for (final (name, makes) in [
    ('itself', true),
    ('database', true),
    ('imports', true),
    ('part', true),
    ('circle', false),
    ('package', false),
  ]) {
    check(
      '${makes ? 'a' : 'no'} client: $name',
      makesClient('$root/clients/${name}_test.dart'),
      makes,
    );
  }
}

/// The files of [package] by the seconds they take.
Map<String, double> _taking(String package, List<double> seconds) => {
  for (final (i, time) in seconds.indexed) '$package/test/${i}_test.dart': time,
};

void _dealing() {
  final seconds = {
    ..._taking('packages/large', [
      300, 40, 40, 200, 40, 40, 100, 40, 40, 100, 40, 40, 40, 40, 40, 40, //
      for (var i = 0; i < 40; i++) 20,
    ]),
    ..._taking('packages/small', [60, 20, 20]),
    ..._taking('packages/other', [30, 30]),
  };
  final files = <String, List<String>>{
    for (final package in [
      'packages/large',
      'packages/small',
      'packages/other',
      'packages/none',
    ])
      package: [
        for (final file in seconds.keys)
          if (file.startsWith('$package/')) file.substring(package.length + 1),
      ],
  };
  List<String> names(List<(String, String)> shard) => [
    for (final (package, file) in shard) '$package/$file',
  ];
  double load(List<(String, String)> shard) =>
      names(shard).fold(0, (sum, file) => sum + seconds[file]!);

  final dealt = deal(files, of: 4, seconds: seconds);
  check(
    'every file goes to one shard',
    dealt.expand(names).toList()..sort(),
    seconds.keys.toList()..sort(),
  );
  for (final package in ['packages/small', 'packages/other']) {
    check(
      'a small package stays whole: $package',
      dealt.where((shard) => shard.any((it) => it.$1 == package)).length,
      1,
    );
  }
  final loads = [for (final shard in dealt) load(shard)]..sort();
  check('the shards end together', loads.last - loads.first <= 40, true);
  check(
    'the slowest first',
    [
      for (final shard in dealt)
        [
          for (final (package, file) in shard)
            if (package == 'packages/large') seconds['$package/$file'],
        ],
    ].every((it) => '$it' == '${[...it]..sort((a, b) => b!.compareTo(a!))}'),
    true,
  );

  final busy = deal(files, of: 4, seconds: {...seconds, 'shard 3': 500});
  check(
    'who has much to do besides gets less',
    [for (final shard in busy) load(shard) < 300],
    [false, false, true, false],
  );
  check(
    'a file nobody has measured counts as well',
    [
      for (final shard in deal({
        'packages/new': ['test/a_test.dart', 'test/b_test.dart'],
      }, of: 2))
        shard.length,
    ],
    [1, 1],
  );
  check(
    'more shards than files',
    [
      for (final shard in deal({
        'packages/new': ['test/a_test.dart'],
      }, of: 3))
        shard.length,
    ],
    [1, 0, 0],
  );
}

void _measuring() {
  const log = r'''
2026-12-31T19:27:40.0000000Z Current runner version: '2.331.0'
2026-12-31T19:27:50.0000000Z ##[group]Run dart analyze --fatal-infos
2026-12-31T19:28:00.0000000Z ##[group]Run bash tool/ci/run_tests.sh
2026-12-31T19:28:01.0000000Z == packages/one (shard 2 of 4, 3 files)
2026-12-31T19:28:03.0000000Z 00:00 +0: loading test/a_test.dart
2026-12-31T19:28:04.0000000Z 00:01 +0: test/a_test.dart: one: takes long
2026-12-31T19:28:10.0000000Z 00:07 +1 ~1: test/sub/b_test.dart: two
2026-12-31T19:28:14.0000000Z 00:11 +2 ~1: test/a_test.dart: one: takes longer
2026-12-31T19:28:15.0000000Z something that a test printed: test/no_test.dart
2026-12-31T19:28:24.5000000Z 00:21 +3 ~1 -1: D:\a\x\packages\one\test\c_test.dart: three
2026-12-31T19:28:30.0000000Z == apps/two (shard 2 of 4,        1 files)
2026-12-31T19:28:31.0000000Z 00:00 +0: test/a_test.dart: a
2026-12-31T19:28:51.0000000Z ##[group]Run bash tool/ci/run_tests.sh --socket packages/one
2026-12-31T19:28:52.0000000Z == packages/one (shard 2 of 4, 1 files)
2026-12-31T19:28:53.0000000Z 00:00 +0: test/a_test.dart: one: takes long
2026-12-31T19:29:53.0000000Z 00:21 +1: All tests passed!''';
  final seconds = measured([
    '\uFEFF$log'.split('\n'),
    ['2026-12-31T19:27:40.0000000Z a log without tests'],
  ]);
  check('the seconds of each file, and of the shard besides', seconds, {
    // 133 in all, less the 51 of the step.
    'shard 2': 82.0,
    // From its first line to the next of another, that of `b` between them.
    'packages/one/test/a_test.dart': 21.5,
    'packages/one/test/sub/b_test.dart': 4.0,
    'packages/one/test/c_test.dart': 5.5,
    'apps/two/test/a_test.dart': 20.0,
  });
  check(
    'the list has who takes ten seconds or more, by name',
    written(seconds),
    '20\tapps/two/test/a_test.dart\n'
        '22\tpackages/one/test/a_test.dart\n'
        '82\tshard 2\n',
  );
  check('and is read as it was written', read(written(seconds).split('\n')), {
    'apps/two/test/a_test.dart': 20.0,
    'packages/one/test/a_test.dart': 22.0,
    'shard 2': 82.0,
  });
}

/// Every test file that git knows runs in one shard, on every system.
void _thisRepository() {
  for (final system in ['linux', 'macos', 'windows']) {
    for (final (what, isSocket) in [('the tests', false), ('a socket', true)]) {
      final shards = [
        for (final shard in shardsOf(
          members(File('pubspec.yaml').readAsStringSync()),
          of: 4,
          isSocket: isSocket,
          system: system,
        ))
          shard.length,
      ];
      check(
        'on $system no shard is without a file for $what: $shards',
        shards.contains(0),
        false,
      );
    }
  }
  final git = Process.runSync('git', [
    'ls-files',
    '-z',
    '--',
    'packages/*_test.dart',
    'apps/*_test.dart',
  ]);
  final inTests = RegExp('^(?:packages|apps)/[^/]+/test/');
  final tracked = [
    for (final file in '${git.stdout}'.split('\u0000'))
      if (inTests.hasMatch(file)) file,
  ]..sort();
  check('git names the test files', tracked.length > 1000, true);
  final files = {
    for (final package in members(File('pubspec.yaml').readAsStringSync()))
      package: testFiles(package),
  };
  for (final system in ['linux', 'macos', 'windows']) {
    final dealt = [
      for (final shard in deal(files, of: 4, seconds: secondsOf(system)))
        for (final (package, file) in shard) '$package/$file',
    ];
    check(
      'no test file runs twice on $system',
      dealt.length - dealt.toSet().length,
      0,
    );
    check(
      'no test file is left out on $system',
      tracked.toSet().difference(dealt.toSet()),
      <String>{},
    );
  }
}

/// What run_tests.sh does with what `dart` answers, by a stand-in for it.
void _script(String root) {
  if (Platform.isWindows) {
    stdout.writeln('skip run_tests.sh: `bash` may be that of WSL here');
    return;
  }
  final calls = File('$root/bin/calls');
  final script = File('tool/ci/run_tests.sh').absolute.path;

  /// Runs it where the tool gives [list], and `dart test` in a package runs
  /// the shell code [tests] has for it.
  (int, String, String) run(
    String list,
    Map<String, String> tests, {
    String tool = '',
    String? atOnce,
  }) {
    for (final package in ['packages/one', 'packages/two']) {
      Directory('$root/work/$package').createSync(recursive: true);
    }
    _write('$root/work', {
      'packages/one/dart_test.yaml': 'tags:\n  concurrency:\n',
      'packages/two/dart_test.yaml': 'concurrency: 1\ntags:\n',
    });
    _write('$root/bin', {
      'calls': '',
      'list': list,
      'dart':
          '#!/usr/bin/env bash\n'
          'echo "\${PWD#$root/work}: \$*" >> $root/bin/calls\n'
          'if [ "\$1" = tool/ci/shard_tests.dart ]; then\n'
          '  cat $root/bin/list; $tool\n'
          '  exit\n'
          'fi\n'
          'case "\$PWD" in\n'
          '${[for (final MapEntry(:key, :value) in tests.entries) '*/$key) $value ;;\n'].join()}'
          'esac\n',
    });
    Process.runSync('chmod', ['755', '$root/bin/dart']);
    final result = Process.runSync(
      'bash',
      [script, '--socket', 'packages/one', 'packages/two'],
      workingDirectory: '$root/work',
      environment: {
        'PATH': '$root/bin:${Platform.environment['PATH']}',
        'RUNNER_TEMP': '$root/bin',
        'DARAVEL_CI_SHARD': '2',
        'DARAVEL_CI_SHARDS': '4',
        // Not that of the job in which this runs.
        'DARAVEL_CI_AT_ONCE': atOnce ?? '',
      },
    );
    return (
      result.exitCode,
      calls.readAsStringSync(),
      '${result.stdout}${result.stderr}',
    );
  }

  const list =
      'packages/one\ttest/b_test.dart\n'
      'packages/one\ttest/a_test.dart\n'
      'packages/two\ttest/c_test.dart\n';
  const asked =
      ': tool/ci/shard_tests.dart --shard=2 --of=4 --socket packages/one '
      'packages/two\n';
  const one =
      '/packages/one: test --reporter=expanded test/b_test.dart '
      'test/a_test.dart\n';
  const two = '/packages/two: test --reporter=expanded test/c_test.dart\n';

  final (green, ran, _) = run(list, const {});
  check('green when every package is', green, 0);
  check('the files of each package, in its folder', ran, '$asked$one$two');

  final (_, sooner, _) = run(list, const {}, atOnce: '3');
  check(
    'several files at once, unless the package says how many',
    sooner,
    '$asked${one.replaceFirst('test/b', '--concurrency=3 test/b')}$two',
  );

  final (red, all, said) = run(list, {
    'one': "echo '00:01 +0 -1: a test [E]'; echo '  50% of it'; exit 1",
  });
  check('red when one package is', red, 1);
  check('and the others run all the same', all, '$asked$one$two');
  check(
    'with the names of the failed tests, and of the package',
    [
      said.contains(
        '::error title=packages/one::00:01 +0 -1: a test [E]%0A  50%25 of it',
      ),
      said.contains('::error::failed: packages/one\n'),
    ],
    [true, true],
  );

  final (again, twice, _) = run(list, {
    'one':
        'if [ ! -f $root/bin/crashed ]; then touch $root/bin/crashed; '
        'echo "  pc 0x1 dart::bin::Directory::ListNext" >&2; exit 134; fi',
  });
  check('once more after a crash of the SDK', again, 0);
  check('of that package', twice, '$asked$one$one$two');
  final (always, thrice, _) = run(list, {
    'one': 'echo "  pc 0x1 dart::bin::Directory::ListNext" >&2; exit 134',
  });
  check('and not for ever', (always, thrice), (1, '$asked$one$one$two'));

  final (none, nothing, _) = run('', const {});
  check('no file at all is an error', (none, nothing), (1, asked));
  final (broken, untested, _) = run(list, const {}, tool: 'exit 3');
  check('so is a list that broke off', (broken, untested), (3, asked));
}
