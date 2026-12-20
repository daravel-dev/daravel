// Checks the translation stamps of tool/docs/i18n.dart (#873): one hash
// per English line in a companion file, written by --stamp only; a stale
// translation is reported with the first English line and section that
// changed; two branches that change different sections of one page and
// of its translation merge without a conflict and stay up to date; the
// stamps of before #873 are carried over.
//
//   dart run tool/docs/i18n_selftest.dart
import 'dart:io';

import 'i18n.dart';

const String english = '''
# Guide

Intro line.

## One

First section.

## Two

Second section.

```dart
code();
```

## Three

Third section.
''';

const String indonesian = '''
# Panduan

Baris pembuka.

## Satu

Bagian pertama.

## Dua

Bagian kedua.

```dart
code();
```

## Tiga

Bagian ketiga.
''';

void main() {
  var failures = 0;
  void check(bool ok, String what) {
    if (!ok) {
      failures++;
      stderr.writeln('FAIL $what');
    }
  }

  final temp = Directory.systemTemp.createTempSync('i18n_selftest_');
  try {
    // Lines as a translator sees them.
    final lines = sourceLines(
      'a\r\n<!-- include: x.dart#r -->\n```dart\nsample();\n```\n'
      '<!-- /include -->\nv<!-- release -->1.2.3<!-- /release -->\nb\n',
    );
    check(
      lines.map((l) => '${l.$1}:${l.$2}').join('|') ==
          '1:a|2:<!-- include: x.dart#r -->'
              '|7:v<!-- release --><!-- /release -->|8:b|9:',
      'sourceLines leaves out samples and the release, keeps line numbers '
      '(got ${lines.map((l) => '${l.$1}:${l.$2}').join('|')})',
    );

    final guide = Directory('${temp.path}/guide')..createSync(recursive: true);
    final source = File('${guide.path}/page.md')..writeAsStringSync(english);
    final translation = File('${guide.path}/id/page.md')
      ..createSync(recursive: true)
      ..writeAsStringSync(indonesian);
    List<String> stale() =>
        checkTranslations(guide, includeReadmes: false).stale;
    final report = checkTranslations(guide, includeReadmes: false);
    check(
      report.unstamped.contains('id/page.md'),
      'a translation without a stamp is unstamped',
    );

    stampTranslation(guide, 'id/page.md');
    final stamp = stampFile(guide, 'page.md');
    check(stamp.existsSync(), '--stamp writes the companion file');
    check(
      stamp.readAsStringSync() == sourceStamp('page.md', english),
      'the companion file is the stamp of the English page',
    );
    check(
      '\n'.allMatches(stamp.readAsStringSync()).length ==
          1 + sourceLines(english).length,
      'one header line and one hash per English line',
    );
    check(!translation.readAsStringSync().contains('sha256'), 'no marker');
    check(stale().isEmpty, 'a stamped translation is up to date: ${stale()}');

    // A change in section Two.
    source.writeAsStringSync(
      english.replaceFirst('Second section.', 'Second section, changed.'),
    );
    check(
      stale().length == 1 &&
          stale().single.contains('from line 11 (## Two)') &&
          stale().single.contains('--stamp=id/page.md'),
      'a changed English line is reported with its line and section: '
      '${stale()}',
    );
    // Lines removed at the end.
    source.writeAsStringSync(english.replaceFirst('\nThird section.\n', ''));
    check(
      stale().length == 1 &&
          stale().single.contains('from its end (line 19) (## Three)'),
      'lines removed at the end are reported: ${stale()}',
    );
    // A generated sample changes nothing.
    const sampled =
        '$english\n<!-- include: x.dart#r -->\n```dart\na();\n```\n'
        '<!-- /include -->\n';
    source.writeAsStringSync(sampled);
    translation.writeAsStringSync(
      '$indonesian\n<!-- include: x.dart#r -->\n```dart\na();\n```\n'
      '<!-- /include -->\n',
    );
    stampTranslation(guide, 'id/page.md');
    source.writeAsStringSync(sampled.replaceFirst('a();', 'b();'));
    check(stale().isEmpty, 'a new sample does not stale it: ${stale()}');
    source.writeAsStringSync(english);
    translation.writeAsStringSync(indonesian);
    stampTranslation(guide, 'id/page.md');

    // The structure is still checked.
    translation.writeAsStringSync(indonesian.replaceFirst('## Tiga\n', ''));
    check(
      stale().length == 1 && stale().single.contains('headings'),
      'a heading missing from the translation is reported: ${stale()}',
    );
    translation.writeAsStringSync(indonesian);

    // A stamp left from a translation that is gone.
    File('${guide.path}/id/.stamps/gone.md.sha256').writeAsStringSync('x\n');
    check(
      stale().any((s) => s.contains('gone.md.sha256')),
      'a stamp without its translation is reported: ${stale()}',
    );
    File('${guide.path}/id/.stamps/gone.md.sha256').deleteSync();

    // Stamps of before #873.
    stamp.deleteSync();
    translation.writeAsStringSync(
      '${sourceMarker('page.md', english)}$indonesian',
    );
    check(
      stale().length == 1 && stale().single.contains('--carry-stamps'),
      'a stamp on the first line is reported: ${stale()}',
    );
    var carried = carryStamps(guide);
    check(
      carried.length == 1 &&
          translation.readAsStringSync() == indonesian &&
          stamp.existsSync() &&
          stale().isEmpty,
      'an up-to-date first-line stamp is carried: $carried ${stale()}',
    );
    stamp.deleteSync();
    translation.writeAsStringSync(
      '<<<<<<< HEAD\n${sourceMarker('page.md', english)}=======\n'
      '>>>>>>> origin/main\n$indonesian',
    );
    carried = carryStamps(guide);
    check(
      translation.readAsStringSync() == indonesian &&
          stamp.existsSync() &&
          stale().isEmpty,
      'a conflict of stamps is resolved and carried: $carried',
    );
    stamp.deleteSync();
    translation.writeAsStringSync(
      '<!-- source: page.md sha256:000000000000 -->\n$indonesian',
    );
    carried = carryStamps(guide);
    check(
      !stamp.existsSync() &&
          carried.single.contains('stale') &&
          translation.readAsStringSync() == indonesian,
      'a stale first-line stamp is removed, not carried: $carried',
    );
    carried = carryStamps(
      guide,
      englishAt: (ref, path) => ref == 'HEAD' ? english : null,
    );
    check(carried.isEmpty, 'nothing to carry twice: $carried');
    translation.writeAsStringSync(
      '<!-- source: page.md sha256:${sourceHash(english)} -->\n$indonesian',
    );
    source.writeAsStringSync(english.replaceFirst('Intro', 'New intro'));
    carried = carryStamps(
      guide,
      englishAt: (ref, path) => ref == 'HEAD' ? english : null,
    );
    check(
      stamp.existsSync() && !carried.single.contains('stale'),
      'a stamp up to date on the branch (HEAD) is carried: $carried',
    );
    source.writeAsStringSync(english);
    stampTranslation(guide, 'id/page.md');
    translation.writeAsStringSync(
      '<<<<<<< HEAD\n# Panduan lain\n=======\n>>>>>>> origin/main\n'
      '$indonesian',
    );
    carried = carryStamps(guide);
    check(
      carried.single.contains('by hand') &&
          translation.readAsStringSync().startsWith('<<<<<<<'),
      'a conflict beyond the stamp is left to resolve by hand: $carried',
    );
    translation.writeAsStringSync(indonesian);

    _merges(temp, check);
  } finally {
    temp.deleteSync(recursive: true);
  }
  if (failures > 0) {
    stderr.writeln('$failures check(s) failed.');
    exitCode = 1;
  } else {
    stdout.writeln('i18n stamps: all checks passed.');
  }
}

/// Two branches change different sections of the English page and of its
/// translation, each stamping it: they merge without a conflict and the
/// result is up to date. The same line changed on both conflicts.
void _merges(Directory temp, void Function(bool ok, String what) check) {
  final repo = Directory('${temp.path}/repo')..createSync();
  ProcessResult git(List<String> args) => Process.runSync('git', [
    '-c',
    'user.name=selftest',
    '-c',
    'user.email=selftest@example.invalid',
    '-c',
    'commit.gpgsign=false',
    '-c',
    'core.autocrlf=false',
    ...args,
  ], workingDirectory: repo.path);
  final guide = Directory('${repo.path}/docs/guide')
    ..createSync(recursive: true);
  final source = File('${guide.path}/page.md');
  final translation = File('${guide.path}/id/page.md')
    ..createSync(recursive: true);
  void edit(String from, String to, String dari, String ke) {
    source.writeAsStringSync(source.readAsStringSync().replaceFirst(from, to));
    translation.writeAsStringSync(
      translation.readAsStringSync().replaceFirst(dari, ke),
    );
    stampTranslation(guide, 'id/page.md');
    git(['commit', '-qam', 'edit']);
  }

  List<String> stale() => checkTranslations(guide, includeReadmes: false).stale;
  git(['init', '-q', '-b', 'main']);
  source.writeAsStringSync(english);
  translation.writeAsStringSync(indonesian);
  stampTranslation(guide, 'id/page.md');
  git(['add', '.']);
  git(['commit', '-qm', 'base']);

  git(['checkout', '-qb', 'one']);
  edit(
    'First section.',
    'First, changed.',
    'Bagian pertama.',
    'Pertama, ubah.',
  );
  git(['checkout', '-q', 'main']);
  git(['checkout', '-qb', 'three']);
  edit('Third section.', 'Third, changed.', 'Bagian ketiga.', 'Ketiga, ubah.');
  final merged = git(['merge', '-q', '--no-edit', 'one']);
  check(
    merged.exitCode == 0,
    'different sections merge cleanly: ${merged.stdout}${merged.stderr}',
  );
  check(stale().isEmpty, 'the merge is up to date: ${stale()}');
  check(
    source.readAsStringSync().contains('First, changed.') &&
        source.readAsStringSync().contains('Third, changed.'),
    'both English changes are in',
  );

  // An English change without its translation is still caught.
  final before = source.readAsStringSync();
  source.writeAsStringSync(
    before.replaceFirst('Second section.', 'Second, new.'),
  );
  check(
    stale().length == 1 && stale().single.contains('(## Two)'),
    'a section changed without its translation is stale: ${stale()}',
  );
  source.writeAsStringSync(before);

  // The same line on both sides conflicts.
  git(['checkout', '-qb', 'other', 'one']);
  edit('First, changed.', 'First, again.', 'Pertama, ubah.', 'Pertama, lagi.');
  git(['checkout', '-q', 'three']);
  edit('First, changed.', 'First, too.', 'Pertama, ubah.', 'Pertama, juga.');
  final clash = git(['merge', '-q', '--no-edit', 'other']);
  check(clash.exitCode != 0, 'the same line changed on both sides conflicts');
  git(['merge', '--abort']);
}
