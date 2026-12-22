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
    _adjacentMerge(root);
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
  void reported(String text, String expected, {String? repaired}) {
    target.writeAsStringSync(text);
    final errors = checkTranslations(guide).stale;
    check(
      errors.any((e) => e.contains(expected)),
      'Expected $expected, got $errors',
    );
    stampTranslation(guide, page);
    check(
      target.readAsStringSync() == (repaired ?? before),
      'Failed to repair $expected',
    );
  }

  check(
    stripTranslationMarkers(oldFormat(english)) == translation,
    'Old page marker leaked into another version of the guide',
  );
  reported(oldFormat(english), 'old marker');
  reported(before.replaceFirst('example.md', 'wrong.md'), 'wrong.md');
  final opening = before.split('\n')[1];
  // A line that only looks like a stamp is the translation's text: the
  // stamp is reported missing, and stamping keeps the line.
  reported(
    before.replaceFirst(opening, '<!-- sha256:bad -->'),
    'missing stamp',
    repaired: before.replaceFirst(
      '$opening\n',
      '$opening\n<!-- sha256:bad -->\n',
    ),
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

  // Text that looks like a stamp but is not one exactly is kept, by
  // stamping and by the published output.
  const lookalike =
      '# T\n\n    <!-- sha256:abc123def456 -->\n\n'
      '<!-- sha256:abc123def456 --> Kalimat. <!-- note -->\n\n## S\nBody\n';
  final kept = stampedTranslation('example.md', lookalike, lookalike);
  check(
    stripTranslationMarkers(kept) == lookalike &&
        translationProblems('example.md', lookalike, kept).isEmpty,
    'A line that looks like a stamp was dropped: $kept',
  );

  // An indented include is one block on both sides, like the generator
  // reads it; a malformed include is ordinary text, hashed as such.
  const indented =
      '# T\n\n- Item\n\n  <!-- include: a.dart#one -->\n  ```dart\n'
      '  ## Not a heading\n  ```\n  <!-- /include -->\n\n## S\nBody\n';
  final withInclude = stampedTranslation('example.md', indented, indented);
  check(
    stripTranslationMarkers(withInclude) == indented &&
        '<!-- sha256:'.allMatches(withInclude).length == 2,
    'An indented include changed the structure',
  );
  const prose = '# T\n<!-- include: prose -->\n## H\nOld\n<!-- /include -->\n';
  final proseStamped = stampedTranslation('example.md', prose, prose);
  check(
    translationProblems(
      'example.md',
      prose.replaceFirst('Old', 'New'),
      proseStamped,
    ).any((p) => p.message.contains('H')),
    'An edit inside a malformed include went unnoticed',
  );

  // "```code```" on its own line is inline code, not a fence: the heading
  // after it counts, and a stamp-like line in the real fence stays.
  const inline =
      '# T\n\n```code```\n\n## Heading\n\n```\n<!-- sha256:abc123def456 -->\n```\n';
  final inlineStamped = stampedTranslation('example.md', inline, inline);
  check(
    stripTranslationMarkers(inlineStamped) == inline &&
        '<!-- sha256:'.allMatches(inlineStamped).length == 3,
    'Inline code opened a fence: $inlineStamped',
  );

  // Indented and empty ATX headings are sections too.
  const atx = '# T\n\n   ## Indented ##\nA\n\n##\nB\n';
  final atxStamped = stampedTranslation('example.md', atx, atx);
  check(
    '<!-- sha256:'.allMatches(atxStamped).length == 3 &&
        stripTranslationMarkers(atxStamped) == atx,
    'Indented or empty heading missed: $atxStamped',
  );

  // Stamping adds stamps and nothing else, whatever the Markdown around a
  // heading: a fenced example in a list item, a raw HTML block, headings
  // with no line between them, an include after a list marker.
  const listInclude =
      '# T\n\n- <!-- include: a.dart#one -->\n  ```dart\n  ## Code\n  ```\n'
      '  <!-- /include -->\n\n## S\nBody\n';
  for (final text in [
    '# T\n\n- ```markdown\n  ## Contoh\n  ### Anak\n  ```\n',
    '# T\n\n<div>\n## Contoh\n### Anak\n[Catatan]: Penting\n</div>\n',
    '# T\n\n## Induk\n### Anak\nIsi\n',
    listInclude,
    '# T\n\n## Demo <!-- include: a.dart#one -->\n```dart\n## Code\n```\n'
        '<!-- /include -->\nBody\n',
  ]) {
    final stamped = stampedTranslation('example.md', text, text);
    check(
      stripTranslationMarkers(stamped) == text &&
          stampedTranslation('example.md', text, stamped) == stamped &&
          translationProblems('example.md', text, stamped).isEmpty,
      'Stamping changed the text: $stamped',
    );
  }
  check(
    '<!-- sha256:'
            .allMatches(
              stampedTranslation('example.md', listInclude, listInclude),
            )
            .length ==
        2,
    'An include after a list marker was not one block',
  );

  // A merge left half done, in the translation (also on its marker line,
  // after a fence in a list item, between a sample and the end of its
  // include, with CRLF) or in the English page: the check says so and
  // stamping refuses.
  const page2 = '# T\n\n## S\nBody\n';
  final fresh2 = stampedTranslation('example.md', page2, page2);
  const conflict = '<<<<<<< HEAD\nBody\n=======\nIsi\n>>>>>>> main';
  const listFence = '# T\n\n- ```text\n  x\n  ```\n\n## S\nBody\n';
  const include =
      '# T\n\n## S\n<!-- include: a.dart#one -->\n```dart\nx\n```\n'
      '<!-- /include -->\nBody\n';
  for (final (english, text) in [
    (page2, fresh2.replaceFirst('Body', conflict)),
    (
      page2,
      '<<<<<<< HEAD\n${fresh2.replaceFirst('# T', '=======\n>>>>>>> main\n# T')}',
    ),
    (page2.replaceFirst('Body', conflict), fresh2),
    (
      listFence,
      stampedTranslation(
        'example.md',
        listFence,
        listFence,
      ).replaceFirst('Body', conflict),
    ),
    (
      include,
      stampedTranslation('example.md', include, include)
          .replaceFirst('```\n<!--', '```\n$conflict\n<!--')
          .replaceAll('\n', '\r\n'),
    ),
  ]) {
    check(
      translationProblems('example.md', english, text).any(
        (p) => p.message.contains('unresolved merge conflict') && !p.restamp,
      ),
      'A conflict marker went unnoticed: $text',
    );
    try {
      stampedTranslation('example.md', english, text);
      throw StateError('Stamped a page with a conflict marker');
    } on StateError catch (error) {
      check(error.message.contains('unresolved merge conflict'), error.message);
    }
  }
  // A deeply nested blockquote is not a conflict: git always writes both
  // the opening and the closing line.
  const quote = '# T\n\n>>>>>>> Kutipan\n';
  check(
    translationProblems(
      'example.md',
      quote,
      stampedTranslation('example.md', quote, quote),
    ).isEmpty,
    'A blockquote was taken for a conflict',
  );

  // The closing marker counts at the start of a line only, wherever that
  // line is: with a diff3 base between the two, or as the last bytes of the
  // file.
  bool unresolved(String text) => translationProblems(
    'example.md',
    page2,
    text,
  ).any((p) => p.message.contains('unresolved merge conflict'));
  for (final (what, lines, expected) in [
    ('An opener alone', '<<<<<<< HEAD\nBody', false),
    ('An opener and a closer on one line', '<<<<<<< >>>>>>>', false),
    ('A closer inside a later line', '<<<<<<< HEAD\nx >>>>>>> main', false),
    ('A closer before its opener', '>>>>>>> main\n<<<<<<< HEAD', false),
    (
      'A diff3 conflict',
      '<<<<<<< HEAD\nBody\n||||||| base\nOld\n=======\nIsi\n>>>>>>> main',
      true,
    ),
    ('A conflict without labels', '<<<<<<<\nBody\n=======\n>>>>>>>', true),
    (
      'A closer below a line with both markers',
      '<<<<<<< >>>>>>>\n>>>>>>> main',
      true,
    ),
  ]) {
    final text = fresh2.replaceFirst('Body', lines);
    for (final version in [
      text,
      text.trimRight(),
      text.replaceAll('\n', '\r\n'),
    ]) {
      check(
        unresolved(version) == expected,
        '$what ${expected ? 'went unnoticed' : 'was taken for a conflict'}: '
        '$version',
      );
    }
  }
}

/// A section with no body, its heading and the next one a blank line apart
/// as CONTRIBUTING.md asks: one pull request changes the parent's English
/// (its stamp only), the other renames the child in both languages. The
/// merge must be clean.
void _adjacentMerge(Directory root) {
  final repo = Directory('${root.path}/adjacent')..createSync();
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
    ], workingDirectory: repo.path);
    check(
      result.exitCode == expected,
      'git $args: ${result.stdout}${result.stderr}',
    );
    return (result.stdout as String).trim();
  }

  final guide = Directory('${repo.path}/guide')..createSync();
  Directory('${guide.path}/id').createSync();
  final source = File('${guide.path}/example.md');
  final target = File('${guide.path}/$page');
  void commit(String english, String translated, String message) {
    source.writeAsStringSync(english);
    target.writeAsStringSync(translated);
    stampTranslation(guide, page);
    git(['add', 'guide']);
    git(['commit', '-m', message]);
  }

  const en = '# E\n\n## Parent\n\n### Child\nBody\n';
  const id = '# I\n\n## Induk\n\n### Anak\nIsi\n';
  git(['init', '-b', 'base']);
  commit(en, id, 'Original');
  final base = target.readAsStringSync();
  git(['checkout', '-b', 'a']);
  commit(en.replaceFirst('Parent', 'Parent section'), base, 'Parent');
  git(['checkout', '-b', 'b', 'base']);
  commit(
    en.replaceFirst('Child', 'Kid'),
    base.replaceFirst('### Anak', '### Anak-anak'),
    'Child',
  );
  git(['merge', '--no-edit', 'a']);
  check(
    target.readAsStringSync().contains('### Anak-anak') &&
        source.readAsStringSync().contains('## Parent section') &&
        source.readAsStringSync().contains('### Kid'),
    'Adjacent sections lost an edit',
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
  // For AI agents: a page by its title on one line, and its Markdown.
  check(
    File('${out.path}/llms.txt')
        .readAsStringSync()
        .split('\n')
        .contains('- [Example](https://daravel.dev/docs/test/example.md)'),
    'llms.txt does not list the page',
  );
  check(
    File('${out.path}/docs/test/example.md').existsSync() &&
        !File('${out.path}/conventions.md').existsSync(),
    'The page is not published as Markdown, or conventions that do not exist '
    'are',
  );
}
