import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// Translations of the guide (`docs/guide/id/`) and the English pages they
/// follow (Blueprint #24, #873).
///
/// The stamp of a translated guide page is a companion file,
/// `docs/guide/id/.stamps/<page>.sha256`: one truncated hash per line of
/// the English page as it was when the translation was last brought up to
/// date ([sourceLines]: generated samples and the release number left
/// out). Line by line, so two pull requests that change different parts of
/// one English page, and of its translation, merge without a conflict in
/// the stamp: git merges the hashes as it merges the lines they stand for.
/// The same line changed on both sides still conflicts, as it should.
/// Equal lines have equal hashes, blank ones included, so git lines up a
/// stamp as it lines up its page (#873 measured it over random merges and
/// every diff algorithm). Were a stamp to merge otherwise, the merged
/// stamp is still compared with the merged page: the result is a conflict
/// or a translation to stamp again, never a stale one taken for up to
/// date. A merge conflict left in a translation, its English page or its
/// stamp is reported, and `--stamp` refuses to stamp over one.
///
/// When the English page changes, the hashes no longer match and the
/// translation is stale: `--check` fails, naming the first English line
/// and section that changed, until the translation is updated and stamped
/// again (`dart run tool/docs/generate.dart --stamp=id/routing.md`).
/// Generation never stamps. Pages without a translation are only reported;
/// the site shows them in English with a notice.
///
/// The `README.id.md` files keep their stamp in their first line:
///
/// ```markdown
/// <!-- source: README.md sha256:3f2a9c1b7d4e -->
/// ```

final RegExp _marker = RegExp(
  r'^<!-- source: ([\w./-]+\.md) sha256:([0-9a-f]{12}) -->\r?\n',
);
final RegExp _include = RegExp(
  r'(<!-- include: [^\n]+ -->)\n.*?<!-- /include -->',
  dotAll: true,
);

/// `<!-- release -->1.12.0<!-- /release -->` in the READMEs: the release
/// number, written by `generate.dart` from `daravelVersion`.
final RegExp releaseMarker = RegExp(r'<!-- release -->[^<]*<!-- /release -->');

/// The hash of a whole English page as a translator sees it: generated
/// code samples (`<!-- include: ... -->` blocks) and the release number
/// are left out, so a new sample or release does not make the
/// translations stale. The stamp of a `README.id.md`, and of a guide page
/// before #873 ([carryStamps]).
String sourceHash(String english) {
  final text = english
      .replaceAll('\r\n', '\n')
      .replaceAllMapped(_include, (m) => m[1]!)
      .replaceAll(releaseMarker, '<!-- release --><!-- /release -->');
  return sha256.convert(utf8.encode(text)).toString().substring(0, 12);
}

/// The marker line for a translation of [page] (`README.md`).
String sourceMarker(String page, String english) =>
    '<!-- source: $page sha256:${sourceHash(english)} -->\n';

final RegExp _includeStart = RegExp(r'<!-- include: [^\n]+ -->$');
const String _includeEnd = '<!-- /include -->';

/// The lines of an English page as a translator sees them, each with its
/// line number in the file (from 1): the lines of a generated sample
/// (between `<!-- include: ... -->` and `<!-- /include -->`) are left out,
/// the release number too, and CRLF counts as LF.
List<(int, String)> sourceLines(String english) {
  final lines = english.replaceAll('\r\n', '\n').split('\n');
  final out = <(int, String)>[];
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (_includeStart.hasMatch(line)) {
      final end = lines.indexWhere((l) => l.contains(_includeEnd), i + 1);
      if (end != -1) {
        // The marker, and what follows the closing tag on its line.
        final after = lines[end].substring(
          lines[end].indexOf(_includeEnd) + _includeEnd.length,
        );
        out.add((i + 1, _withoutRelease('$line$after')));
        i = end;
        continue;
      }
    }
    out.add((i + 1, _withoutRelease(line)));
  }
  return out;
}

String _withoutRelease(String line) =>
    line.replaceAll(releaseMarker, '<!-- release --><!-- /release -->');

String _lineHash(String line) =>
    sha256.convert(utf8.encode(line)).toString().substring(0, 12);

/// The companion file of the translation of [page] (`routing.md`).
File stampFile(Directory guide, String page) =>
    File('${guide.path}/id/.stamps/$page.sha256');

/// The first line of a companion file, the same for every version of it.
String _stampHeader(String page) =>
    '# docs/guide/id/$page follows docs/guide/$page: one hash per line. '
    'Written by `dart run tool/docs/generate.dart --stamp=id/$page`.';

/// The companion file of a translation of [page] made from [english].
String sourceStamp(String page, String english) {
  final out = StringBuffer()..writeln(_stampHeader(page));
  for (final (_, line) in sourceLines(english)) {
    out.writeln(_lineHash(line));
  }
  return out.toString();
}

/// Where the English page [english] departs from the [stamp] its
/// translation of [page] was made from: `line N (## Section)`, or null
/// when it does not.
String? stampDifference(String page, String english, String stamp) {
  final want = sourceStamp(page, english).split('\n');
  final got = stamp.replaceAll('\r\n', '\n').split('\n');
  final lines = sourceLines(english);
  final count = want.length < got.length ? want.length : got.length;
  var first = -1;
  for (var i = 0; i < count; i++) {
    if (want[i] != got[i]) {
      first = i;
      break;
    }
  }
  if (first == -1) {
    if (want.length == got.length) {
      return null;
    }
    first = count;
  }
  // Line 0 of the stamp is its header.
  if (first == 0) {
    return 'its stamp has no header';
  }
  final index = first - 1;
  String? section;
  var inFence = false;
  for (final (_, text) in lines.take(index + 1)) {
    if (text.startsWith('```')) {
      inFence = !inFence;
    } else if (!inFence && RegExp(r'^#{1,6} ').hasMatch(text)) {
      section = text;
    }
  }
  final where = index < lines.length
      ? 'from line ${lines[index].$1}'
      : 'from its end (line ${lines.isEmpty ? 1 : lines.last.$1 + 1})';
  return '$where${section == null ? '' : ' ($section)'}';
}

/// Headings (`##` and deeper) and code fences of a page, which a
/// translation keeps: the structure, not the words.
({List<int> headings, int fences}) structure(String markdown) {
  final headings = <int>[];
  var fences = 0;
  var inFence = false;
  for (final line in LineSplitter.split(
    markdown.replaceAllMapped(_include, (m) => m[1]!),
  )) {
    if (line.startsWith('```')) {
      fences++;
      inFence = !inFence;
      continue;
    }
    if (inFence) {
      continue;
    }
    final heading = RegExp(r'^(#{2,6}) ').firstMatch(line);
    if (heading != null) {
      headings.add(heading[1]!.length);
    }
  }
  return (headings: headings, fences: fences);
}

/// A problem with the translations: [stale] ones fail the check.
final class TranslationReport {
  final List<String> stale = [];
  final List<String> missing = [];
  final List<String> unstamped = [];
}

/// Checks every page under [guide]`/id/` against its English page, and
/// each `README.id.md` (the repository's, the packages' and the apps')
/// against its `README.md`.
TranslationReport checkTranslations(
  Directory guide, {
  bool includeReadmes = true,
}) {
  final report = TranslationReport();
  final english = [
    for (final file in guide.listSync().whereType<File>())
      if (file.path.endsWith('.md')) file.uri.pathSegments.last,
  ]..sort();
  for (final page in english) {
    // parity.md is generated from parity.yaml, in English.
    if (page == 'parity.md') {
      continue;
    }
    _checkGuidePage(report, guide, page);
  }
  // A stamp left from a translation that is gone.
  final stamps = Directory('${guide.path}/id/.stamps');
  if (stamps.existsSync()) {
    for (final file in stamps.listSync().whereType<File>()) {
      final name = file.uri.pathSegments.last;
      final page = name.replaceFirst(RegExp(r'\.sha256$'), '');
      if (!name.endsWith('.sha256') ||
          !File('${guide.path}/id/$page').existsSync()) {
        report.stale.add(
          'id/.stamps/$name: no translation id/$page; remove it',
        );
      }
    }
  }
  if (!includeReadmes) {
    return report;
  }
  for (final readme in readmes()) {
    _checkPair(
      report,
      source: File(readme),
      translation: File(readme.replaceFirst('README.md', 'README.id.md')),
      label: readme.replaceFirst('README.md', 'README.id.md'),
    );
  }
  return report;
}

/// The English READMEs that have an Indonesian counterpart: the
/// repository's, every package's and every app's, relative to the
/// repository root.
List<String> readmes() => [
  'README.md',
  for (final parent in ['packages', 'apps'])
    for (final dir in Directory(parent).listSync().whereType<Directory>())
      if (File('${dir.path}/README.md').existsSync())
        '${dir.path.replaceAll(r'\', '/')}/README.md',
]..sort();

void _checkGuidePage(TranslationReport report, Directory guide, String page) {
  final translation = File('${guide.path}/id/$page');
  final label = 'id/$page';
  if (!translation.existsSync()) {
    report.missing.add(label);
    return;
  }
  final text = translation.readAsStringSync();
  final lines = text.replaceAll('\r\n', '\n').split('\n');
  if (_topStamps(lines) case (final hashes, final end) when end > 0) {
    // A conflict of markers at the top is the old stamp's alone.
    final rest = conflictLine(lines.sublist(end).join('\n'));
    report.stale.add(
      rest == null || hashes.isEmpty
          ? '$label: its first line is a stamp of before #873; run '
                '`dart run tool/docs/generate.dart --carry-stamps`'
          : _conflictMessage(label, 'the page', end + rest),
    );
    return;
  }
  if (conflictLine(text) case final line?) {
    report.stale.add(_conflictMessage(label, 'the page', line));
    return;
  }
  final english = File('${guide.path}/$page').readAsStringSync();
  if (conflictLine(english) case final line?) {
    report.stale.add(_conflictMessage(label, 'docs/guide/$page', line));
    return;
  }
  final stamp = stampFile(guide, page);
  if (!stamp.existsSync()) {
    report.unstamped.add(label);
    return;
  }
  final stamped = stamp.readAsStringSync();
  if (conflictLine(stamped) case final line?) {
    report.stale.add(_conflictMessage(label, 'its stamp', line));
    return;
  }
  final difference = stampDifference(page, english, stamped);
  if (difference != null) {
    report.stale.add(
      '$label: docs/guide/$page changed since it was translated, '
      '$difference; update it, then run '
      '`dart run tool/docs/generate.dart --stamp=$label`',
    );
    return;
  }
  _checkStructure(report, label, page, english, text);
}

void _checkStructure(
  TranslationReport report,
  String label,
  String page,
  String english,
  String text,
) {
  final want = structure(english);
  final got = structure(text);
  if (want.headings.join(',') != got.headings.join(',') ||
      want.fences != got.fences) {
    report.stale.add(
      '$label: headings or code blocks differ from $page '
      '(${want.headings.length} headings and ${want.fences ~/ 2} code '
      'blocks there, ${got.headings.length} and ${got.fences ~/ 2} here)',
    );
  }
}

void _checkPair(
  TranslationReport report, {
  required File source,
  required File translation,
  required String label,
}) {
  final page = source.uri.pathSegments.last;
  if (!translation.existsSync()) {
    report.missing.add(label);
    return;
  }
  final text = translation.readAsStringSync();
  final english = source.readAsStringSync();
  for (final (what, content) in [
    ('the page', text),
    (source.path.replaceAll(r'\', '/'), english),
  ]) {
    if (conflictLine(content) case final line?) {
      report.stale.add(_conflictMessage(label, what, line));
      return;
    }
  }
  final marker = _marker.firstMatch(text);
  if (marker == null) {
    report.unstamped.add(label);
    return;
  }
  if (marker[1] != page) {
    report.stale.add('$label: its marker names ${marker[1]}');
    return;
  }
  if (marker[2] != sourceHash(english)) {
    report.stale.add(
      '$label: ${source.path.replaceAll(r'\', '/')} changed since it was '
      'translated; update it, then run '
      '`dart run tool/docs/generate.dart --stamp=$label`',
    );
    return;
  }
  _checkStructure(report, label, page, english, text.substring(marker.end));
}

/// Stamps a translation as up to date with its English page and returns
/// what it wrote: for a guide page (`id/routing.md`, under [guide]) its
/// companion file ([stampFile]), for a README (`README.id.md`,
/// `packages/daravel/README.id.md`, `apps/daravel_starter/README.id.md`)
/// the marker on its first line.
///
/// Throws an [ArgumentError] when either file is missing or holds a merge
/// conflict: a stamp says the translation was checked.
String stampTranslation(Directory guide, String path) {
  void refuseConflicts(File translation, File source) {
    if (!translation.existsSync() || !source.existsSync()) {
      throw ArgumentError('No ${translation.path} or ${source.path}.');
    }
    for (final file in [translation, source]) {
      if (conflictLine(file.readAsStringSync()) case final line?) {
        throw ArgumentError(
          '${file.path.replaceAll(r'\', '/')} has a merge conflict (line '
          '$line); resolve it before stamping.',
        );
      }
    }
  }

  if (path.endsWith('README.id.md')) {
    final translation = File(path);
    final source = File(path.replaceFirst('README.id.md', 'README.md'));
    refuseConflicts(translation, source);
    final marker = sourceMarker('README.md', source.readAsStringSync());
    final body = translation.readAsStringSync().replaceFirst(_marker, '');
    translation.writeAsStringSync('$marker$body');
    return marker.trim();
  }
  final page = path.replaceFirst(RegExp('^id/'), '');
  final translation = File('${guide.path}/id/$page');
  final source = File('${guide.path}/$page');
  refuseConflicts(translation, source);
  final stamp = sourceStamp(page, source.readAsStringSync());
  final file = stampFile(guide, page)..parent.createSync(recursive: true);
  file.writeAsStringSync(stamp);
  return '${file.path.replaceAll(r'\', '/')}: '
      '${'\n'.allMatches(stamp).length - 1} line(s) of $page';
}

/// A line of a merge conflict (`<<<<<<< `, `||||||| `, `=======`,
/// `>>>>>>> `).
final RegExp _conflictLine = RegExp(r'^(<{7} |\|{7}( |$)|={7}$|>{7} )');

/// The number (from 1) of the first line in [text] that opens or closes
/// a merge conflict (`<<<<<<<`, `>>>>>>>`), or null when there is none.
/// `=======` alone is not one: a line of `=` is Markdown.
int? conflictLine(String text) {
  final marker = RegExp(r'^(<{7}|>{7})( |$)');
  final lines = text.replaceAll('\r\n', '\n').split('\n');
  final index = lines.indexWhere(marker.hasMatch);
  return index == -1 ? null : index + 1;
}

/// The message for a merge conflict at [line] of [what], a file of the
/// translation [label].
String _conflictMessage(String label, String what, int line) =>
    '$label: $what has a merge conflict (line $line); resolve it, then run '
    '`dart run tool/docs/generate.dart --stamp=$label`';

/// The stamps of before #873 at the top of a translation's [lines]: the
/// marker on its first line, or a merge conflict made only of markers
/// (`(hashes, lines they take)`); `([], 0)` when there are none, and null
/// for a conflict at the top that holds more than markers.
(List<String>, int)? _topStamps(List<String> lines) {
  if (lines.isNotEmpty && lines.first.startsWith('<<<<<<< ')) {
    final close = lines.indexWhere((l) => l.startsWith('>>>>>>> '));
    if (close == -1) {
      return null;
    }
    final block = lines.sublist(0, close + 1);
    if (!block.every(
      (l) => _conflictLine.hasMatch(l) || _marker.hasMatch('$l\n'),
    )) {
      return null;
    }
    return (
      [
        for (final l in block)
          if (_marker.firstMatch('$l\n') case final m?) m[2]!,
      ],
      close + 1,
    );
  }
  final m = lines.isEmpty ? null : _marker.firstMatch('${lines.first}\n');
  return m == null ? (const [], 0) : ([m[2]!], 1);
}

/// Moves the stamps of the guide's translations that are still on their
/// first line (`<!-- source: x.md sha256:... -->`, before #873) to their
/// companion files, and returns what it did, page by page.
///
/// For a pull request opened before #873, after main is merged into it: a
/// first line that the pull request restamped while main removed it is a
/// merge conflict of stamps only, resolved here. A stamp is carried when
/// it matched its English page on one side: the working tree's, or the
/// commit of `HEAD`, `MERGE_HEAD`, `REBASE_HEAD` or `CHERRY_PICK_HEAD`
/// ([englishAt] reads them), since main's side of a merge is always up to
/// date. `HEAD` counts only while a merge, rebase or cherry-pick of the
/// page is under way: otherwise the working tree's English page is the
/// one the translation must follow. A stale stamp is removed and
/// reported: update that translation, then stamp it. A translation with a
/// conflict left below its stamp is not stamped, nor one whose English
/// page is gone; a page that fails is reported and the others are carried.
List<String> carryStamps(
  Directory guide, {
  String? Function(String ref, String path)? englishAt,
}) {
  final done = <String>[];
  final dir = Directory('${guide.path}/id');
  final pages = [
    for (final file in dir.listSync().whereType<File>())
      if (file.path.endsWith('.md')) file,
  ]..sort((a, b) => a.path.compareTo(b.path));
  for (final translation in pages) {
    final page = translation.uri.pathSegments.last;
    try {
      if (_carry(guide, translation, page, englishAt) case final line?) {
        done.add(line);
      }
    } on Object catch (e) {
      // One page that fails leaves the others to carry.
      done.add('id/$page: not carried ($e)');
    }
  }
  return done;
}

/// [carryStamps] for one [translation] of [page]: what it did, or null
/// when its first line is no stamp of before #873.
String? _carry(
  Directory guide,
  File translation,
  String page,
  String? Function(String ref, String path)? englishAt,
) {
  final label = 'id/$page';
  final lines = translation.readAsStringSync().split('\n');
  final top = _topStamps(lines);
  if (top == null) {
    return '$label: a conflict beyond its stamp; resolve it by hand';
  }
  final (hashes, end) = top;
  if (end == 0) {
    return null;
  }
  final source = File('${guide.path}/$page');
  if (!source.existsSync()) {
    return '$label: no docs/guide/$page; left as it is';
  }
  translation.writeAsStringSync(lines.sublist(end).join('\n'));
  if (conflictLine(lines.sublist(end).join('\n')) case final line?) {
    return '$label: conflicts remain in the body (line $line); resolve '
        'them, then run `dart run tool/docs/generate.dart --stamp=$label`';
  }
  final path = 'docs/guide/$page';
  final operations = [
    for (final ref in const ['MERGE_HEAD', 'REBASE_HEAD', 'CHERRY_PICK_HEAD'])
      ?englishAt?.call(ref, path),
  ];
  final englishes = [
    source.readAsStringSync(),
    ...operations,
    if (operations.isNotEmpty) ?englishAt?.call('HEAD', path),
  ];
  if (englishes.any((english) => hashes.contains(sourceHash(english)))) {
    return stampTranslation(guide, label);
  }
  return '$label: its old stamp was stale; update it, then run '
      '`dart run tool/docs/generate.dart --stamp=$label`';
}
