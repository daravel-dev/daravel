// The check that THIRD_PARTY_NOTICES.md names all that is linked into the
// core. What cargo and rustc say is checked in CI (native-crates.yml).
import 'dart:io';

import 'package:test/test.dart';

import '../../tool/core_notices.dart';

void main() {
  const mio = Component('mio', '1.2.6', texts: {'LICENSE': 'Terms\n of mio\n'});
  const adler = Component('adler2', null);
  const notices =
      '# Notices\n\n### elsewhere 1.0.0\n\n$coreHeading\n\n| a table |\n\n'
      '### mio 1.2.6\n\n~~~~text\nTerms\nof mio\n~~~~\n\n'
      '### adler2 2.0.1\n\n~~~~text\nTerms of adler\n~~~~\n\n'
      '## Another part\n\n### other 1.0.0\n';

  test('complete: every component has its section and its text', () {
    expect(noticeProblems(notices, [mio, adler]), isEmpty);
  });

  test('a crate without a section, or with that of another version', () {
    const next = Component('mio', '1.2.7', texts: {'LICENSE': 'Terms of mio'});
    expect(noticeProblems(notices, [next, adler]), [
      'no section "### mio 1.2.7"',
      '"### mio 1.2.6" is linked into no released library',
    ]);
  });

  test('a section with another text than the crate has, or with none', () {
    expect(
      noticeProblems(notices, [
        const Component('mio', '1.2.6', texts: {'LICENSE': 'New terms'}),
        adler,
      ]),
      ['"### mio 1.2.6" holds none of its licence files whole: LICENSE'],
    );
    expect(
      noticeProblems(notices.replaceAll('~~~~text\nTerms of adler', ''), [
        mio,
        adler,
      ]),
      ['"### adler2" has no licence text'],
    );
    expect(noticeProblems('# Notices\n', [mio]), hasLength(1));
  });

  test('what is linked: not what only builds or tests a crate', () {
    final directory = Directory.systemTemp.createTempSync('notices_test_');
    addTearDown(() => directory.deleteSync(recursive: true));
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
    final crates = linkedCrates({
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
    });
    expect('$crates', '[a 1.0.0, b 1.0.0]');
    expect(crates.first.texts, {'LICENSE-MIT': 'MIT'});
  });
}
