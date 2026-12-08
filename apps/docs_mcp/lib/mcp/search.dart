import 'dart:convert';
import 'dart:typed_data';

import 'package:dartisan_cli/dartisan_cli.dart' show guidePages;

/// The most distinct words of a query `docs_search` looks for: every word
/// is counted in every section of the guide.
const int maxQueryWords = 8;

/// The fewest characters of a `docs_search` query.
const int minQueryLength = 2;

/// The most characters of a `docs_search` query.
const int maxQueryLength = 100;

/// The words [query] is searched for, as `searchGuide` (dartisan_cli)
/// splits it: lower case, letters, digits, `_`, `:` and `.`, two
/// characters or more, each once.
Set<String> queryWords(String query) => query
    .toLowerCase()
    .split(RegExp(r'[^a-z0-9_:.]+'))
    .where((w) => w.length > 1)
    .toSet();

/// One section of the guide as `searchGuide` cuts it (at `#` to `###`
/// headings outside code), with its lower-case text and heading.
typedef _Section = ({
  String page,
  String heading,
  String text,
  String body,
  String title,
});

List<_Section> _sections(String locale) {
  final sections = <_Section>[];
  for (final MapEntry(key: page, value: content) in guidePages.entries) {
    if (page.startsWith('id/') && locale != 'id') {
      continue;
    }
    var heading = page;
    final buffer = StringBuffer();
    void flush() {
      final text = buffer.toString().trim();
      buffer.clear();
      if (text.isEmpty) {
        return;
      }
      sections.add((
        page: page,
        heading: heading,
        text: text,
        body: text.toLowerCase(),
        title: heading.toLowerCase(),
      ));
    }

    var inCode = false;
    for (final line in const LineSplitter().convert(content)) {
      if (line.startsWith('```')) {
        inCode = !inCode;
      }
      if (!inCode && RegExp(r'^#{1,3} ').hasMatch(line)) {
        flush();
        heading = line.replaceFirst(RegExp(r'^#+ '), '');
        continue;
      }
      buffer.writeln(line);
    }
    flush();
  }
  return List.unmodifiable(sections);
}

/// Whether [c] can be part of a query word (`[a-z0-9_:.]`).
bool _wordChar(int c) =>
    (c >= 0x61 && c <= 0x7a) || // a-z
    (c >= 0x30 && c <= 0x3a) || // 0-9 and :
    c == 0x5f || // _
    c == 0x2e; // .

/// Texts (the sections' bodies, or their headings) joined with NUL, which
/// no query word holds, with where each starts and, for every pair of
/// word characters, the ascending positions where it stands: a word is
/// found by checking the positions of its rarest pair instead of reading
/// every text.
final class _Corpus {
  _Corpus(List<String> texts) : starts = Int32List(texts.length + 1) {
    final buffer = StringBuffer();
    for (var i = 0; i < texts.length; i++) {
      starts[i] = buffer.length;
      buffer
        ..write(texts[i])
        ..write('\u0000');
    }
    starts[texts.length] = buffer.length;
    text = buffer.toString();
    final sizes = <int, int>{};
    for (var i = 0; i + 1 < text.length; i++) {
      final a = text.codeUnitAt(i);
      final b = text.codeUnitAt(i + 1);
      if (_wordChar(a) && _wordChar(b)) {
        final key = a << 8 | b;
        sizes[key] = (sizes[key] ?? 0) + 1;
      }
    }
    final filled = <int, int>{};
    for (final MapEntry(:key, :value) in sizes.entries) {
      pairs[key] = Int32List(value);
      filled[key] = 0;
    }
    for (var i = 0; i + 1 < text.length; i++) {
      final a = text.codeUnitAt(i);
      final b = text.codeUnitAt(i + 1);
      if (_wordChar(a) && _wordChar(b)) {
        final key = a << 8 | b;
        final at = filled[key]!;
        pairs[key]![at] = i;
        filled[key] = at + 1;
      }
    }
  }

  late final String text;
  final Int32List starts;
  final Map<int, Int32List> pairs = {};

  /// How often [word] (two or more word characters) stands in each text,
  /// by index, counted as `word.allMatches(text)` counts it: matches do
  /// not overlap.
  Map<int, int> count(String word) {
    Int32List? rarest;
    var offset = 0;
    for (var k = 0; k + 1 < word.length; k++) {
      final positions = pairs[word.codeUnitAt(k) << 8 | word.codeUnitAt(k + 1)];
      if (positions == null) {
        return const {};
      }
      if (rarest == null || positions.length < rarest.length) {
        rarest = positions;
        offset = k;
      }
    }
    final counts = <int, int>{};
    var index = 0;
    var end = -1;
    for (final position in rarest!) {
      final start = position - offset;
      if (start < 0 || start < end || !text.startsWith(word, start)) {
        continue;
      }
      while (starts[index + 1] <= start) {
        index++;
      }
      end = start + word.length;
      counts[index] = (counts[index] ?? 0) + 1;
    }
    return counts;
  }
}

/// The sections of a locale with their bodies' and headings' corpora.
typedef _Locale = ({List<_Section> sections, _Corpus bodies, _Corpus titles});

_Locale _prepare(String locale) {
  final sections = _sections(locale);
  return (
    sections: sections,
    bodies: _Corpus([for (final section in sections) section.body]),
    titles: _Corpus([for (final section in sections) section.title]),
  );
}

/// The sections of each locale (`en`: the English pages; `id`: those and
/// the Indonesian ones), cut, lower-cased and indexed once per isolate
/// instead of read on every search.
final Map<String, _Locale> _index = {
  'en': _prepare('en'),
  'id': _prepare('id'),
};

/// Prepares the search now rather than at the first search.
void prepareSearch() => _index.length;

/// The answer of `searchGuide(query, limit: limit, locale: locale)` from
/// dartisan_cli, computed on the sections prepared once ([_index]): the
/// same ranking, excerpts and `missing` words.
List<Map<String, Object?>> searchSections(
  String query, {
  int limit = 5,
  String locale = 'en',
}) {
  final words = queryWords(query);
  if (words.isEmpty) {
    return const [];
  }
  final prepared = _index[locale == 'id' ? 'id' : 'en']!;
  final all = prepared.sections;
  final read = all.length;
  final inBodies = {
    for (final word in words) word: prepared.bodies.count(word),
  };
  final inTitles = {
    for (final word in words) word: prepared.titles.count(word),
  };
  // The sections that have a word, in the order of the guide.
  final found = {
    for (final counts in [...inBodies.values, ...inTitles.values])
      ...counts.keys,
  }.toList()..sort();
  final sections = <({_Section section, Map<String, int> counts})>[];
  for (final index in found) {
    final counts = <String, int>{};
    for (final word in words) {
      final count =
          (inBodies[word]![index] ?? 0) + 3 * (inTitles[word]![index] ?? 0);
      if (count > 0) {
        counts[word] = count;
      }
    }
    sections.add((section: all[index], counts: counts));
  }
  int score(Map<String, int> counts) =>
      counts.values.fold(0, (sum, count) => sum + count);
  Map<String, Object?> hit(
    ({_Section section, Map<String, int> counts}) entry, {
    List<String>? missing,
  }) => {
    'page': entry.section.page,
    'section': entry.section.heading,
    'text': _excerpt(entry.section, entry.counts),
    'missing': ?missing,
  };

  final complete = [
    for (final entry in sections)
      if (entry.counts.length == words.length) entry,
  ]..sort((a, b) => score(b.counts).compareTo(score(a.counts)));
  if (complete.isNotEmpty) {
    return [for (final entry in complete.take(limit)) hit(entry)];
  }

  final holders = <String, int>{};
  for (final entry in sections) {
    for (final word in entry.counts.keys) {
      holders[word] = (holders[word] ?? 0) + 1;
    }
  }
  double tells(Map<String, int> counts) =>
      counts.keys.fold(0, (sum, word) => sum + 1 - holders[word]! / read);
  final partial =
      [for (final entry in sections) (entry: entry, tells: tells(entry.counts))]
        ..sort((a, b) {
          final byTelling = b.tells.compareTo(a.tells);
          return byTelling != 0
              ? byTelling
              : score(b.entry.counts).compareTo(score(a.entry.counts));
        });
  if (partial.isEmpty || partial.first.tells <= 0) {
    return const [];
  }
  final least = partial.first.tells / 2;
  return [
    for (final ranked in partial.where((e) => e.tells >= least).take(limit))
      hit(
        ranked.entry,
        missing: [
          for (final word in words)
            if (!ranked.entry.counts.containsKey(word)) word,
        ]..sort(),
      ),
  ];
}

/// At most [excerptLength] characters of a section, cut where
/// `searchGuide` cuts it: from the line of the word the section has least
/// often, when that word first stands beyond the start.
String _excerpt(_Section section, Map<String, int> counts) {
  final text = section.text;
  if (text.length <= excerptLength) {
    return text;
  }
  final lower = section.body;
  final words = counts.keys.toList()
    ..sort((a, b) {
      final byCount = counts[a]!.compareTo(counts[b]!);
      if (byCount != 0) {
        return byCount;
      }
      final byLength = b.length.compareTo(a.length);
      return byLength != 0 ? byLength : a.compareTo(b);
    });
  var start = 0;
  for (final word in words) {
    final at = lower.indexOf(word);
    if (at < 0) {
      continue; // in the heading only
    }
    if (at + word.length > excerptLength) {
      start = lower.lastIndexOf('\n', at) + 1;
    }
    break;
  }
  final end = start + excerptLength < text.length
      ? start + excerptLength
      : text.length;
  return '${start > 0 ? '[...]\n' : ''}${text.substring(start, end)}'
      '${end < text.length ? '\n[...]' : ''}';
}

/// The longest excerpt of one section, as `searchGuide`'s.
const int excerptLength = 4000;
