import 'dart:io';

import 'native_notices.dart';

/// Tests of tool/native_notices.dart, run in CI:
/// `dart run tool/native_notices_selftest.dart`. What cargo and rustc
/// answer is checked in native-crates.yml, where they are.
void main() {
  var failures = 0;
  void check(String name, Object? actual, Object? expected) {
    if ('$actual' == '$expected') {
      stdout.writeln('ok   $name');
    } else {
      failures++;
      stderr.writeln('FAIL $name\n  expected: $expected\n  actual:   $actual');
    }
  }

  const mio = Component('mio', '1.2.6', texts: {'LICENSE': 'Terms\n of mio\n'});
  const adler = Component('adler2', null);
  const notices =
      '# Notices\n\n### elsewhere 1.0.0\n\n$coreHeading\n\n| a table |\n\n'
      '$notLinked\n`wasi 0.11.1` (WebAssembly only).\n\n'
      '### mio 1.2.6\n\n~~~~text\nTerms\nof mio\n~~~~\n\n'
      '### adler2 2.0.1\n\n~~~~text\nTerms of adler\n~~~~\n\n'
      '## Another part\n\n### other 1.0.0\n';
  List<String> problems(
    List<Component> required, {
    String text = notices,
    Set<String> unlinked = const {'wasi 0.11.1'},
  }) => noticeProblems(text, required, unlinked: unlinked);

  check(
    'every component has its section and its text',
    problems([mio, adler]),
    [
      // Nothing.
    ],
  );
  check(
    'a crate that is new in Cargo.lock and linked',
    problems([mio, adler, const Component('new', '1.0.0', texts: {})]),
    ['no section "### new 1.0.0"'],
  );
  check(
    'a crate that is new in Cargo.lock and not linked',
    problems([mio, adler], unlinked: {'wasi 0.11.1', 'new 1.0.0'}),
    ['"$notLinked" does not name `new 1.0.0`'],
  );
  check(
    'one that is named there and is linked now, or gone',
    problems([mio, adler], unlinked: {}),
    ['"$notLinked" names `wasi 0.11.1`, which is linked or gone'],
  );
  check(
    'a section of another version',
    problems([
      const Component('mio', '1.2.7', texts: {'LICENSE': 'Terms of mio'}),
      adler,
    ]),
    ['no section "### mio 1.2.7"', '"### mio 1.2.6" is linked into no library'],
  );
  check(
    'another text than the crate has',
    problems([
      const Component('mio', '1.2.6', texts: {'LICENSE': 'New terms'}),
      adler,
    ]),
    ['"### mio 1.2.6" holds none of its licence files whole: LICENSE'],
  );
  check(
    'no text at all',
    problems([
      mio,
      adler,
    ], text: notices.replaceAll('~~~~text\nTerms of adler', '')),
    ['"### adler2" has no licence text'],
  );
  check('no part on the core', problems([mio], text: '# Notices\n'), [
    'no part "$coreHeading"',
  ]);

  final directory = Directory.systemTemp.createTempSync('native_notices_');
  try {
    File('${directory.path}/LICENSE-MIT').writeAsStringSync('MIT');
    Map<String, Object?> dep(String id, String? kind) => {
      'pkg': id,
      'dep_kinds': [
        {'kind': kind},
      ],
    };
    Map<String, Object?> node(String id, List<Object?> deps) => {
      'id': id,
      'deps': deps,
    };
    final metadata = {
      'packages': [
        for (final id in ['root', 'a', 'b', 'build', 'dev'])
          {
            'id': id,
            'name': id,
            'version': '1.0.0',
            'manifest_path': '${directory.path}/Cargo.toml',
          },
      ],
      'resolve': {
        'root': 'root',
        'nodes': [
          node('root', [dep('a', null), dep('dev', 'dev')]),
          node('a', [dep('b', null), dep('build', 'build')]),
          node('b', []),
          node('build', []),
          node('dev', []),
        ],
      },
    };
    final crates = linkedCrates(metadata);
    check('linked is not what only builds or tests a crate', crates, [
      'a 1.0.0',
      'b 1.0.0',
    ]);
    check('with the licence files of the crate', crates.first.texts, {
      'LICENSE-MIT': 'MIT',
    });
    check('locked is all but the root', lockedCrates(metadata), {
      'a 1.0.0',
      'b 1.0.0',
      'build 1.0.0',
      'dev 1.0.0',
    });

    for (final name in ['std', 'cfg_if', 'windows_link']) {
      File(
        '${directory.path}/lib$name-0123456789abcdef.rlib',
      ).writeAsStringSync(r'x/rust/deps/cfg-if-1.0.4/src C:\rust\deps\b-2.0.0');
    }
    check(
      "the standard library's crates, with the version where it is told",
      standardLibraryCrates(directory),
      ['cfg-if 1.0.4', 'windows-link'],
    );
  } finally {
    directory.deleteSync(recursive: true);
  }

  if (failures > 0) {
    stderr.writeln('$failures check(s) failed.');
    exitCode = 1;
  }
}
