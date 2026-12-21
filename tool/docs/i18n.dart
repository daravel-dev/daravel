/// Indonesian guide pages and READMEs name their English source on line 1.
/// Line 2 records the hash of the opening (including the title). Each
/// heading from ## to ###### has its own stamp immediately below it.
///
/// ```markdown
/// <!-- source: routing.md -->
/// <!-- sha256:3f2a9c1b7d4e -->
/// # Routing
///
/// ## Parameter
/// <!-- sha256:34abcd561234 -->
/// ```
///
/// `--check` names each stale English section. After updating the translation,
/// run `dart run tool/docs/generate.dart --stamp=id/routing.md`. Independent
/// section edits then update independent lines, as long as a heading is not
/// written directly under the previous one: keep a blank line between them
/// (a stamp and the heading below it would otherwise be adjacent lines, one
/// conflict for git). Stamping never adds or moves any other line.
/// Headings are ATX (`## Title`); setext headings are not supported.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

final RegExp _marker = RegExp(
  r'^<!-- source: ([\w./-]+\.md)( sha256:[0-9a-f]{12})? -->(?:\r?\n|$)',
);
// Only this exact line is a stamp: anything else that looks like one (an
// indented code line, a comment followed by text) is the translation's own
// text and is kept.
final RegExp _stamp = RegExp(r'^<!-- sha256:([0-9a-f]{12}) -->$');
// The grammar `includes.dart` expands, so a block the generator leaves
// alone is hashed like any other text.
final RegExp _include = RegExp(
  r'(<!-- include: [^#\s]+#[\w-]+ -->)\r?\n.*?<!-- /include -->',
  dotAll: true,
);

/// `<!-- release -->1.12.0<!-- /release -->` in the READMEs: the release
/// number, written by `generate.dart` from `daravelVersion`.
final RegExp releaseMarker = RegExp(r'<!-- release -->[^<]*<!-- /release -->');

String _normalize(String markdown) => markdown
    .replaceAll('\r\n', '\n')
    .replaceAllMapped(_include, (m) => m[1]!)
    .replaceAll(releaseMarker, '<!-- release --><!-- /release -->');

String _hash(String section) =>
    sha256.convert(utf8.encode(section)).toString().substring(0, 12);

String _sourceMarker(String page) => '<!-- source: $page -->';

// Keep line endings and treat a generated include as one opaque line so
// writing a translation preserves its samples and all other text verbatim.
// An include may start anywhere on its line (indented, after a list
// marker), as the generator allows.
final RegExp _line = RegExp(
  r'[^\n]*?' + _include.pattern + r'[^\n]*\n?|[^\n]*\n|[^\n]+$',
  dotAll: true,
);
final RegExp _ending = RegExp(r'\r?\n$');
// ATX headings as CommonMark reads them: up to three spaces of indent, an
// empty heading, closing `#`s. Setext headings (a line of `---` or `===`
// under the text) are not supported: the guide does not use them.
final RegExp _heading = RegExp(
  r'^ {0,3}(#{2,6})(?:[ \t]+(.*?))?(?:[ \t]+#+)?[ \t]*$',
);
final RegExp _fence = RegExp(r'^ {0,3}(`{3,}|~{3,})(.*)$');
// The opening, base and closing lines git writes into a conflicted file;
// `=======` alone is left out, as it is also a setext underline.
final RegExp _conflict = RegExp(r'^(<{7}|\|{7}|>{7})( |$)');

/// Section boundaries and metadata in a page without its source marker.
final class _Page {
  _Page(String text) {
    String? fence;
    for (final match in _line.allMatches(text)) {
      final raw = match[0]!;
      // An include block is one entry, but what Markdown sees on its line
      // (a heading, a list marker) is its first line, as on the English
      // side, where the block is reduced to that line.
      final line = raw
          .replaceFirst(_ending, '')
          .split('\n')
          .first
          .replaceFirst(RegExp(r'\r$'), '');
      final index = lines.length;
      lines.add(raw);
      final delimiter = _fence.firstMatch(line);
      if (fence != null) {
        if (delimiter != null &&
            delimiter[1]!.startsWith(fence) &&
            delimiter[2]!.trim().isEmpty) {
          fences++;
          fence = null;
        }
        continue;
      }
      // A backtick fence's info string has no backtick: "```code```" on a
      // line of its own is inline code, not a fence.
      if (delimiter != null &&
          !(delimiter[1]!.startsWith('`') && delimiter[2]!.contains('`'))) {
        fences++;
        fence = delimiter[1]!;
        continue;
      }
      if (_conflict.hasMatch(line)) {
        conflicts.add(index);
      }
      final heading = _heading.firstMatch(line);
      final stamp = _stamp.firstMatch(line);
      if (heading != null) {
        sections.add((
          line: index,
          level: heading[1]!.length,
          title: heading[2] ?? '',
        ));
      } else if (stamp != null) {
        stamps[index] = stamp[1]!;
      }
    }
  }

  final lines = <String>[];
  final sections = <({int line, int level, String title})>[
    (line: -1, level: 0, title: 'the opening'),
  ];
  final stamps = <int, String>{};
  // Entries outside code blocks that start a git conflict marker.
  final conflicts = <int>[];
  int fences = 0;

  /// The line number of entry [index] in the text given to the
  /// constructor, counted from 1 (an include block spans several lines).
  int lineNumber(int index) =>
      1 + '\n'.allMatches(lines.take(index).join()).length;

  /// Why this page cannot be stamped or trusted yet: a conflict marker
  /// left by a merge, the first one named by its line ([offset] lines
  /// precede the text given to the constructor).
  String? unresolved(String name, {int offset = 0}) => conflicts.isEmpty
      ? null
      : '$name has an unresolved merge conflict (a conflict marker on '
            'line ${lineNumber(conflicts.first) + offset})';

  String hash(int i) {
    final start = i == 0 ? 0 : sections[i].line;
    final end = i + 1 < sections.length ? sections[i + 1].line : lines.length;
    return _hash(lines.sublist(start, end).join());
  }

  String? difference(_Page source, String page) {
    final message = 'headings or code blocks differ from $page';
    if (sections.length != source.sections.length) {
      return '$message (expected ${source.sections.length - 1} headings, '
          'found ${sections.length - 1})';
    }
    for (final (i, section) in sections.indexed) {
      final expected = source.sections[i];
      if (section.level != expected.level) {
        return '$message (expected level ${expected.level} for '
            '"${expected.title}", found level ${section.level})';
      }
    }
    if (fences != source.fences) {
      return '$message (expected ${source.fences} fences, found $fences)';
    }
    return null;
  }
}

/// Removes translation metadata before publishing, including the old page
/// marker on versions built from an earlier branch.
String stripTranslationMarkers(String text) {
  final page = _Page(text.replaceFirst(_marker, ''));
  return [
    for (final (i, line) in page.lines.indexed)
      if (!page.stamps.containsKey(i)) line,
  ].join();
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
TranslationReport checkTranslations(Directory guide) {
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
    _checkPair(
      report,
      source: File('${guide.path}/$page'),
      translation: File('${guide.path}/id/$page'),
      label: 'id/$page',
    );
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
  // A conflict on the marker line is a conflict, not a missing marker.
  if (_marker.firstMatch(text) == null && _Page(text).conflicts.isEmpty) {
    report.unstamped.add(label);
    return;
  }
  const command = 'dart run tool/docs/generate.dart';
  for (final (:message, :restamp) in translationProblems(
    page,
    source.readAsStringSync(),
    text,
  )) {
    report.stale.add(
      restamp
          ? '$label: $message; run `$command --stamp=$label`'
          : '$label: $message',
    );
  }
}

/// What keeps [text], a translation of the English page [page] whose text
/// is [english], from being current: nothing when it is. [restamp] tells
/// whether `--stamp` (after updating the words) is the remedy; a structure
/// that differs has to be fixed by hand first.
List<({String message, bool restamp})> translationProblems(
  String page,
  String english,
  String text,
) {
  final problems = <({String message, bool restamp})>[];
  void problem(String message) =>
      problems.add((message: message, restamp: true));

  // A merge left half done: neither the stamps nor the words can be
  // trusted until it is resolved by hand.
  final unresolved =
      _Page(english).unresolved('The English page') ??
      _Page(text).unresolved('The translation');
  if (unresolved != null) {
    problems.add((message: unresolved, restamp: false));
    return problems;
  }
  final marker = _marker.firstMatch(text);
  if (marker == null) {
    problem('no source marker');
    return problems;
  }
  if (marker[2] != null) {
    problem('old marker');
    return problems;
  }
  if (marker[1] != page) {
    problem('its marker names ${marker[1]} instead of $page');
    return problems;
  }
  final source = _Page(_normalize(english));
  final translated = _Page(text.substring(marker.end));
  final difference = translated.difference(source, page);
  if (difference != null) {
    problems.add((message: difference, restamp: false));
    return problems;
  }
  final stamps = {...translated.stamps};
  for (final (i, section) in translated.sections.indexed) {
    final line = section.line + 1;
    final title = source.sections[i].title;
    final name = title.isEmpty ? 'heading ${'#' * section.level}' : title;
    final hash = stamps.remove(line);
    if (hash == null) {
      problem('missing stamp for $name');
    } else if (hash != source.hash(i)) {
      problem('stale translation of $name. Update it');
    }
  }
  for (final line in stamps.keys) {
    // A generated include occupies one entry but can span many lines.
    final preceding = translated.lines.take(line).join();
    final number = 2 + '\n'.allMatches(preceding).length;
    problem('extra or misplaced stamp on line $number');
  }
  // A stamp with the next heading right under it: an edit of the first
  // section (its stamp) and of the second (its heading) touch adjacent
  // lines, which git reports as one conflict.
  final sections = translated.sections;
  for (var i = 0; i + 1 < sections.length; i++) {
    final stamp = sections[i].line + 1;
    if (translated.stamps.containsKey(stamp) &&
        sections[i + 1].line == stamp + 1) {
      final title = sections[i + 1].title;
      problems.add((
        message:
            'put a blank line above "${title.isEmpty ? '#' * sections[i + 1].level : title}" '
            '(line ${translated.lineNumber(stamp + 1) + 1}), so that edits '
            'of it and of the section before it merge independently',
        restamp: false,
      ));
    }
  }
  return problems;
}

/// Refreshes every section stamp using the corresponding English section.
/// A release can validate and stamp its planned pages before writing files.
String stampedTranslation(String page, String english, String text) {
  final unresolved =
      _Page(english).unresolved('The English page') ??
      _Page(text).unresolved('The translation');
  if (unresolved != null) {
    throw StateError('Cannot stamp translation: $unresolved');
  }
  final source = _Page(_normalize(english));
  final marker = _marker.firstMatch(text);
  final body = _Page(text.substring(marker?.end ?? 0));
  final difference = body.difference(source, page);
  if (difference != null) {
    throw StateError('Cannot stamp translation: $difference');
  }
  // Reuse existing line endings, including on a page with mixed LF and CRLF.
  final newline = RegExp(r'\r?\n').firstMatch(text)?[0] ?? '\n';
  final out = StringBuffer('${_sourceMarker(page)}$newline');
  void stamp(int i) {
    final line = body.sections[i].line + 1;
    final stamped = body.stamps.containsKey(line);
    final ending = stamped
        ? _ending.firstMatch(body.lines[line])?.group(0) ?? ''
        : newline;
    out.write('<!-- sha256:${source.hash(i)} -->$ending');
  }

  stamp(0);
  var next = 1;
  for (final (index, line) in body.lines.indexed) {
    if (body.stamps.containsKey(index)) {
      continue;
    }
    out.write(line);
    if (next < body.sections.length && index == body.sections[next].line) {
      if (!line.endsWith('\n')) {
        out.write(newline);
      }
      stamp(next++);
    }
  }
  return out.toString();
}

/// Writes (or refreshes) the source marker of a translation and returns
/// it: a guide page (`id/routing.md`, under [guide]) or a README
/// (`README.id.md`, `packages/daravel/README.id.md`,
/// `apps/daravel_starter/README.id.md`).
String stampTranslation(Directory guide, String path) {
  final File translation;
  final File source;
  if (path.endsWith('README.id.md')) {
    translation = File(path);
    source = File(path.replaceFirst('README.id.md', 'README.md'));
  } else {
    final page = path.replaceFirst(RegExp('^id/'), '');
    translation = File('${guide.path}/id/$page');
    source = File('${guide.path}/$page');
  }
  if (!translation.existsSync() || !source.existsSync()) {
    throw ArgumentError('No ${translation.path} or ${source.path}.');
  }
  final page = source.uri.pathSegments.last;
  final stamped = stampedTranslation(
    page,
    source.readAsStringSync(),
    translation.readAsStringSync(),
  );
  translation.writeAsStringSync(stamped);
  return _sourceMarker(page);
}
