import 'dart:io';

import 'i18n.dart';

/// The Markdown files outside `docs/guide` whose include blocks
/// `generate.dart` expands: the repository's `README.md`, every package's
/// and every app's ([readmes]), each with its `README.id.md` when there is
/// one.
List<String> includeReadmes() => [
  for (final readme in readmes()) ...[
    readme,
    if (File(readme.replaceFirst('README.md', 'README.id.md')).existsSync())
      readme.replaceFirst('README.md', 'README.id.md'),
  ],
];

// An opening tag ends its line; one inside a sentence is a mention of the
// syntax.
final RegExp _opening = RegExp(
  r'<!-- include: ([^#\s]+)#([\w-]+) -->(?=\r?\n|$)',
);
const String _closing = '<!-- /include -->';

/// Replaces include blocks with the referenced regions. Throws a
/// [StateError] that names the line of a block whose closing tag is
/// missing: up to the closing tag of the next block it would take the text
/// between the two. A block gets the line endings of its opening tag.
String expandIncludes(String markdown) {
  final out = StringBuffer();
  var end = 0;
  for (final opening in _opening.allMatches(markdown)) {
    final path = opening[1]!;
    final region = opening[2]!;
    final close = markdown.indexOf(_closing, opening.end);
    final next = _opening.allMatches(markdown, opening.end).firstOrNull;
    if (close == -1 || (next != null && next.start < close)) {
      final line =
          1 + '\n'.allMatches(markdown.substring(0, opening.start)).length;
      throw StateError(
        'The include of $path#$region on line $line has no closing '
        '$_closing${next == null ? '' : ' before the next include'}.',
      );
    }
    final code = extractRegion(File(path).readAsStringSync(), region, path);
    final newline = markdown.startsWith('\r', opening.end) ? '\r\n' : '\n';
    out
      ..write(markdown.substring(end, opening.end))
      ..write('\n```dart\n$code\n```\n$_closing'.replaceAll('\n', newline));
    end = close + _closing.length;
  }
  return '${out..write(markdown.substring(end))}';
}

/// Lines between `// #region name` and `// #endregion name`, dedented.
String extractRegion(String source, String region, String path) {
  final lines = source.split('\n');
  final start = lines.indexWhere((l) => l.trim() == '// #region $region');
  final end = lines.indexWhere((l) => l.trim() == '// #endregion $region');
  if (start == -1 || end <= start) {
    throw StateError('Region [$region] not found in $path.');
  }
  final body = lines
      .sublist(start + 1, end)
      .where((l) => !l.trim().startsWith('// #'))
      .toList();
  final indent = body
      .where((l) => l.trim().isNotEmpty)
      .map((l) => l.length - l.trimLeft().length)
      .fold<int>(1 << 30, (a, b) => a < b ? a : b);
  return body
      .map((l) => l.length >= indent ? l.substring(indent) : l.trimLeft())
      .join('\n')
      .trimRight();
}
