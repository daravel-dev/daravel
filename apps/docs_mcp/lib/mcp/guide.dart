import 'dart:convert';

import 'package:dartisan_cli/dartisan_cli.dart' show guidePages;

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

List<GuidePage> _collect(String locale) {
  final pages = <GuidePage>[];
  for (final MapEntry(key: key, value: markdown) in guidePages.entries) {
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

/// The pages of each locale with their titles, read once per isolate.
final Map<String, List<GuidePage>> _pages = {
  for (final locale in guideLocales)
    locale: List<GuidePage>.unmodifiable(_collect(locale)),
};

final Map<String, Map<String, GuidePage>> _byName = {
  for (final MapEntry(key: locale, value: pages) in _pages.entries)
    locale: {for (final page in pages) page.name: page},
};

/// Every page of [locale], by name.
List<GuidePage> pagesOf(String locale) => _pages[locale] ?? const [];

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

/// The page [name] of [locale], or null.
GuidePage? findPage(String name, String locale) => _byName[locale]?[name];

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
