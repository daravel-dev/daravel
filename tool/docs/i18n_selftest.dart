// dart run tool/docs/i18n_selftest.dart
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'guide_pages.dart';
import 'i18n.dart';
import 'site.dart';

const english = '''# Example

## First
One.

### Second
Two.

###### Third
Three.
''';
const translation = '''# Contoh

## Pertama
Satu.

### Kedua
Dua.

###### Ketiga
Tiga.
''';
const page = 'id/example.md';
const marker = '<!-- source: example.md -->\n';

String hash(String text) =>
    sha256.convert(utf8.encode(text)).toString().substring(0, 12);

String oldFormat(String text) =>
    '<!-- source: example.md sha256:${hash(text)} -->\n$translation';

void check(bool ok, String message) {
  if (!ok) {
    throw StateError(message);
  }
}

void main() {
  final root = Directory.systemTemp.createTempSync('i18n_selftest_');
  final original = Directory.current;
  try {
    for (final old in [true, false]) {
      final repo = Directory('${root.path}/${old ? 'old' : 'new'}')
        ..createSync();
      Directory.current = repo;
      final guide = Directory('guide')..createSync();
      Directory('guide/id').createSync();
      final source = File('guide/example.md');
      final target = File('guide/$page');
      _merge(guide, source, target, old: old);
      if (!old) {
        // checkTranslations also looks for READMEs under the current directory.
        Directory('packages').createSync();
        Directory('apps').createSync();
        File('README.md').writeAsStringSync('# Test\n');
        File('README.id.md').writeAsStringSync('# Uji\n');
        stampTranslation(guide, 'README.id.md');
        _checks(guide, source, target);
        Directory.current = original;
        _outputs(
          Directory('${repo.path}/guide'),
          Directory('${root.path}/site'),
        );
      }
    }
    stdout.writeln('Translation merges, stamps, checks and outputs passed.');
  } finally {
    Directory.current = original;
    root.deleteSync(recursive: true);
  }
}

void _merge(Directory guide, File source, File target, {required bool old}) {
  String git(List<String> args, {int expected = 0}) {
    final result = Process.runSync('git', [
      '-c',
      'user.name=Docs test',
      '-c',
      'user.email=docs@example.org',
      '-c',
      'commit.gpgSign=false',
      '-c',
      'core.autocrlf=false',
      ...args,
    ]);
    check(
      result.exitCode == expected,
      'git $args: ${result.stdout}${result.stderr}',
    );
    return (result.stdout as String).trim();
  }

  void commit(String text, String message) {
    source.writeAsStringSync(text);
    if (old) {
      target.writeAsStringSync(oldFormat(text));
    } else {
      stampTranslation(guide, page);
    }
    git(['add', 'guide']);
    git(['commit', '-m', message]);
  }

  git(['init', '-b', 'base']);
  target.writeAsStringSync(translation);
  commit(english, 'Original');
  git(['checkout', '-b', 'a']);
  commit(english.replaceFirst('One.', 'Edited one.'), 'Edit first section');
  git(['checkout', '-b', 'b', 'base']);
  commit(english.replaceFirst('Three.', 'Edited three.'), 'Edit third section');
  git(['merge', '--no-edit', 'a'], expected: old ? 1 : 0);
  if (old) {
    check(
      git(['diff', '--name-only', '--diff-filter=U']) == target.path &&
          target.readAsStringSync().startsWith('<<<<<<<'),
      'Expected a conflict on the old marker',
    );
  }
}

void _checks(Directory guide, File source, File target) {
  void fresh() {
    final report = checkTranslations(guide);
    check(
      report.stale.isEmpty &&
          report.missing.isEmpty &&
          report.unstamped.isEmpty,
      'Expected a fresh translation: ${report.stale}',
    );
  }

  fresh();
  check(
    source.readAsStringSync().contains('Edited one.') &&
        source.readAsStringSync().contains('Edited three.'),
    'Merge lost an edit',
  );
  source.writeAsStringSync(english);
  stampTranslation(guide, page);
  final before = target.readAsStringSync();
  check(
    before.startsWith(
          '$marker<!-- sha256:${hash('# Example\n\n')} -->\n# Contoh',
        ) &&
        stripTranslationMarkers(before) == translation,
    'Opening or translation changed',
  );

  source.writeAsStringSync(english.replaceFirst('Two.', 'New.'));
  final problem = checkTranslations(guide).stale.single;
  check(
    problem.contains('Second') &&
        problem.contains('--stamp=$page') &&
        !problem.contains('First') &&
        !problem.contains('Third'),
    problem,
  );
  stampTranslation(guide, page);
  check(
    target.readAsStringSync() ==
            before.replaceFirst(
              '### Kedua\n<!-- sha256:${hash('### Second\nTwo.\n\n')} -->',
              '### Kedua\n<!-- sha256:${hash('### Second\nNew.\n\n')} -->',
            ) &&
        target.readAsStringSync() != before,
    'Expected only the second stamp to change',
  );
  fresh();

  source.writeAsStringSync(english.replaceFirst('Example', 'Changed'));
  final stale = checkTranslations(guide).stale;
  check(
    stale.length == 2 &&
        stale.first.contains('the opening') &&
        stale.last.contains('Second'),
    'Expected both stale sections, got $stale',
  );

  source.writeAsStringSync(english);
  void reported(String text, String expected) {
    target.writeAsStringSync(text);
    final errors = checkTranslations(guide).stale;
    check(
      errors.any((e) => e.contains(expected)),
      'Expected $expected, got $errors',
    );
    stampTranslation(guide, page);
    check(target.readAsStringSync() == before, 'Failed to repair $expected');
  }

  check(
    stripTranslationMarkers(oldFormat(english)) == translation,
    'Old page marker leaked into another version of the guide',
  );
  reported(oldFormat(english), 'old marker');
  reported(before.replaceFirst('example.md', 'wrong.md'), 'wrong.md');
  final opening = before.split('\n')[1];
  reported(
    before.replaceFirst(opening, '<!-- sha256:bad -->'),
    'invalid stamp',
  );
  reported(before.replaceFirst('$opening\n', ''), 'missing stamp');
  reported('$before$opening\n', 'extra');
  reported(
    before.replaceFirst('$opening\n# Contoh', '# Contoh\n$opening'),
    'misplaced',
  );
  target.writeAsStringSync(translation);
  check(checkTranslations(guide).unstamped.single == page, 'Missing marker');

  target.writeAsStringSync('$before```dart\n```\n');
  check(
    checkTranslations(guide).stale.single.contains('fences'),
    'Code fences',
  );
  final mismatch = before.replaceFirst('## Pertama', '### Pertama');
  target.writeAsStringSync(mismatch);
  check(
    checkTranslations(guide).stale.single.contains('headings'),
    'Structure',
  );
  try {
    stampTranslation(guide, page);
    throw StateError('Stamped a different structure');
  } on StateError catch (error) {
    check(
      error.message.contains('headings') &&
          target.readAsStringSync() == mismatch,
      'Structure mismatch must leave the file untouched',
    );
  }
  target.writeAsStringSync(before);

  const sample =
      '# Title\n<!-- release -->1<!-- /release -->\n'
      '<!-- include: sample#one -->\n## Generated\n<!-- /include -->\n'
      '```md\n## Code\n```\n~~~\n## More code\n~~~\n## Section\nBody';
  final crlf = sample.replaceAll('\n', '\r\n');
  final changed = sample
      .replaceFirst('Generated', 'Other')
      .replaceFirst('1', '2');
  final stamped = stampedTranslation('example.md', changed, crlf);
  check(
    stripTranslationMarkers(stamped) == crlf &&
        '<!-- sha256:'.allMatches(stamped).length == 2 &&
        stampedTranslation('example.md', crlf, stamped) == stamped,
    'CRLF, release, include or fenced heading changed the stamps',
  );
}

void _outputs(Directory guide, Directory out) {
  final text = File('${guide.path}/$page').readAsStringSync();
  final dart = renderGuidePage(page, text);
  check(dart == renderGuidePage(page, translation), 'Generated Dart changed');
  buildSite(
    guide: guide,
    out: out,
    version: 'test',
    defaultVersion: 'test',
    versions: const [DocsVersion('test', 'Test')],
    nav: const [
      NavCategory('Guide', ['example']),
    ],
    releaseVersion: '1',
  );
  for (final output in [
    dart,
    File('${out.path}/docs/test/id/example.html').readAsStringSync(),
    File('${out.path}/docs/test/search-index.json').readAsStringSync(),
  ]) {
    check(
      output.contains('Contoh') &&
          !output.contains('<!-- source:') &&
          !output.contains('<!-- sha256:'),
      'Generated output missing text or carrying stamps',
    );
  }
}
