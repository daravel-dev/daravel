/// The few XML shapes S3 answers with (`ListBucketResult`, `Error`,
/// `DeleteResult`, `InitiateMultipartUploadResult`) are flat, so a small
/// tag reader replaces an XML dependency.
library;

/// The text of every `<tag>…</tag>` in [xml], in order and unescaped.
List<String> xmlValues(String xml, String tag) => [
  for (final block in _blocks(xml, tag)) xmlUnescape(block),
];

/// The first `<tag>` of [xml], or `null`.
String? xmlValue(String xml, String tag) {
  final block = _blocks(xml, tag).firstOrNull;
  return block == null ? null : xmlUnescape(block);
}

/// The raw inner XML of every `<tag>…</tag>` block (for repeated groups
/// such as `<Contents>` or `<Error>`), not unescaped.
List<String> xmlBlocks(String xml, String tag) => _blocks(xml, tag).toList();

final RegExp _nameEnd = RegExp(r'[\s>]');

/// Goes through [xml] once: when a tag has no end, no later one has.
Iterable<String> _blocks(String xml, String tag) sync* {
  final open = '<$tag';
  final close = '</$tag>';
  var at = xml.indexOf(open);
  while (at >= 0) {
    final name = at + open.length;
    // Not the beginning of a longer name.
    if (xml.startsWith(_nameEnd, name)) {
      final start = xml.indexOf('>', name) + 1;
      final end = start == 0 ? -1 : xml.indexOf(close, start);
      if (end < 0) {
        return;
      }
      yield xml.substring(start, end);
      at = xml.indexOf(open, end + close.length);
    } else {
      at = xml.indexOf(open, name);
    }
  }
}

/// [xml] with every element under its local name: a server may write
/// `<s3:Error xmlns:s3="...">` for `<Error xmlns="...">`.
String xmlWithoutPrefixes(String xml) => xml.replaceAllMapped(
  RegExp(r'<(/?)[\w.-]+:'),
  (match) => '<${match.group(1)}',
);

/// The name of the root element of [xml], and whether [xml] goes on to the end
/// of that element; `null` when it starts with none.
({String name, bool isWhole})? xmlRoot(String xml) {
  var at = xml.indexOf(_notBlank);
  // Behind the declaration and the comments, each read once.
  while (at >= 0) {
    final (open, close) = xml.startsWith('<!--', at)
        ? ('<!--', '-->')
        : ('<?', '?>');
    if (!xml.startsWith(open, at)) {
      break;
    }
    final end = xml.indexOf(close, at + open.length);
    at = end < 0 ? -1 : xml.indexOf(_notBlank, end + close.length);
  }
  final start = at < 0 ? null : _startTag.matchAsPrefix(xml, at);
  if (start == null) {
    return null;
  }
  final name = start.group(1)!;
  return (
    name: name,
    isWhole: start.group(2) == '/'
        ? xml.substring(start.end).trim().isEmpty
        : xml.trimRight().endsWith('</$name>'),
  );
}

final RegExp _notBlank = RegExp(r'\S');
final RegExp _startTag = RegExp(r'<([\w.-]+)(?:\s[^>]*?)?(/?)>');

/// Escapes text for an element body.
String xmlEscape(String text) => text
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');

/// Resolves the five predefined entities and numeric references.
String xmlUnescape(String text) => text.replaceAllMapped(
  RegExp(r'&(#x[0-9A-Fa-f]+|#[0-9]+|amp|lt|gt|quot|apos);'),
  (match) => switch (match.group(1)!) {
    'amp' => '&',
    'lt' => '<',
    'gt' => '>',
    'quot' => '"',
    'apos' => "'",
    final ref when ref.startsWith('#x') => String.fromCharCode(
      int.parse(ref.substring(2), radix: 16),
    ),
    final ref => String.fromCharCode(int.parse(ref.substring(1))),
  },
);
