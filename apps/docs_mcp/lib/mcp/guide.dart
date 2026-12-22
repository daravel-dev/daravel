import 'dart:convert';
import 'dart:io';

import 'package:dartisan_cli/dartisan_cli.dart' show guidePages;

import 'search.dart';

/// The languages of the guide: English and the Indonesian translations.
const List<String> guideLocales = ['en', 'id'];

/// The name of [locale] in a sentence.
String localeName(String locale) => locale == 'id' ? 'Indonesian' : 'English';

/// One page of the guide: its [name] (`routing`), [locale], [title] (the
/// first `# ` heading) and [markdown].
typedef GuidePage = ({
  String name,
  String locale,
  String title,
  String markdown,
});

GuidePage _page(String name, String locale, String markdown) => (
  name: name,
  locale: locale,
  title: pageTitle(markdown) ?? name,
  markdown: markdown,
);

List<GuidePage> _collect(Map<String, String> files, String locale) {
  final pages = <GuidePage>[];
  for (final MapEntry(key: key, value: markdown) in files.entries) {
    final inId = key.startsWith('id/');
    if (inId != (locale == 'id') || !key.endsWith('.md')) {
      continue;
    }
    final name = key.substring(inId ? 3 : 0, key.length - 3);
    if (name.contains('/')) {
      continue;
    }
    pages.add(_page(name, locale, markdown));
  }
  return pages..sort((a, b) => a.name.compareTo(b.name));
}

/// One immutable snapshot, including the search index of both locales.
final class Guide {
  Guide(this.version, Map<String, String> files)
    : search = GuideSearch(files),
      _byName = {
        for (final locale in guideLocales)
          locale: {for (final page in _collect(files, locale)) page.name: page},
      };

  final String version;
  final GuideSearch search;
  final Map<String, Map<String, GuidePage>> _byName;

  Iterable<GuidePage> pagesOf(String locale) =>
      _byName[locale]?.values ?? const [];

  GuidePage? findPage(String name, String locale) => _byName[locale]?[name];
}

final mainGuide = Guide('main', guidePages);

/// Read release data only at startup. Never follow links or let a directory
/// override the compiled guide. Limit both the Markdown and the number of
/// files across all releases (each page adds overhead to the indexes).
Map<String, Guide> loadGuides(String? path) {
  final guides = {'main': mainGuide};
  if (path == null ||
      path.isEmpty ||
      FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.directory) {
    return guides;
  }
  final line = RegExp(r'^[0-9]+\.[0-9]+$');
  final page = RegExp(r'^[a-zA-Z0-9_-]{1,100}\.md$');
  var bytesLeft = 16 * 1024 * 1024;
  var filesLeft = 2048;

  String nameOf(FileSystemEntity entry) =>
      entry.uri.pathSegments.lastWhere((part) => part.isNotEmpty);

  List<FileSystemEntity> entries(Directory dir) =>
      dir.listSync(followLinks: false)
        ..sort((a, b) => a.path.compareTo(b.path));

  for (final dir in entries(Directory(path)).whereType<Directory>()) {
    final version = nameOf(dir);
    if (!line.hasMatch(version)) continue;
    final files = <String, String>{};
    void collect(Directory folder, String prefix) {
      for (final entry in entries(folder)) {
        final name = nameOf(entry);
        if (entry is Directory && prefix.isEmpty && name == 'id') {
          collect(entry, 'id/');
        }
        if (entry is! File || !page.hasMatch(name)) continue;
        final stat = entry.statSync();
        if (stat.type != FileSystemEntityType.file) continue;
        bytesLeft -= stat.size;
        if (--filesLeft < 0 || bytesLeft < 0 || stat.size > 512 * 1024) {
          throw StateError(
            'DOCS_MCP_VERSIONS_DIR exceeds the size limit at ${entry.path}',
          );
        }
        // Bound the read even if a file grows while the worker starts.
        final file = entry.openSync();
        try {
          files['$prefix$name'] = utf8.decode(file.readSync(stat.size));
        } finally {
          file.closeSync();
        }
      }
    }

    collect(dir, '');
    if (files.isNotEmpty) guides[version] = Guide(version, files);
  }
  return guides;
}

/// [page] as a page name and locale: `routing`, or `routing.md` and
/// `id/routing.md` as `docs_search` returns them (the `id/` prefix chooses
/// Indonesian, whatever [locale] says).
({String name, String locale}) resolvePageName(String page, String locale) {
  var name = page.trim();
  var inLocale = locale;
  if (name.startsWith('id/')) {
    name = name.substring(3);
    inLocale = 'id';
  }
  if (name.endsWith('.md')) {
    name = name.substring(0, name.length - 3);
  }
  return (name: name, locale: inLocale);
}

/// A heading outside code blocks: its [level] (1 to 6) and [text].
typedef Heading = ({int level, String text, int line});

final RegExp _heading = RegExp(r'^(#{1,6})\s+(.*?)(?:\s+#+)?\s*$');

/// The headings of [markdown], skipping those in fenced code blocks.
List<Heading> headingsOf(String markdown) {
  final headings = <Heading>[];
  var inCode = false;
  final lines = const LineSplitter().convert(markdown);
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (line.trimLeft().startsWith('```')) {
      inCode = !inCode;
      continue;
    }
    if (inCode) {
      continue;
    }
    final match = _heading.firstMatch(line);
    if (match != null) {
      headings.add((level: match[1]!.length, text: match[2]!, line: i));
    }
  }
  return headings;
}

/// The first `# ` heading of [markdown], or null.
String? pageTitle(String markdown) {
  for (final heading in headingsOf(markdown)) {
    if (heading.level == 1) {
      return heading.text;
    }
  }
  return null;
}

String _normalise(String heading) => heading
    .replaceFirst(RegExp(r'^#+\s*'), '')
    .trim()
    .replaceAll(RegExp(r'\s+'), ' ')
    .toLowerCase();

/// The section of [markdown] under the first heading whose text is
/// [section] (case and spacing aside; leading `#`s may be given): the
/// heading and every line up to the next heading of the same or a higher
/// level. Null when no heading has that text.
String? sectionOf(String markdown, String section) {
  final wanted = _normalise(section);
  if (wanted.isEmpty) {
    return null;
  }
  final headings = headingsOf(markdown);
  for (var i = 0; i < headings.length; i++) {
    final heading = headings[i];
    if (_normalise(heading.text) != wanted) {
      continue;
    }
    final lines = const LineSplitter().convert(markdown);
    var end = lines.length;
    for (final next in headings.skip(i + 1)) {
      if (next.level <= heading.level) {
        end = next.line;
        break;
      }
    }
    return lines.sublist(heading.line, end).join('\n').trimRight();
  }
  return null;
}
