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
