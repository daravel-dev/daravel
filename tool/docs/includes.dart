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

final RegExp _include = RegExp(
  r'<!-- include: ([^#\s]+)#([\w-]+) -->\n.*?<!-- /include -->',
  dotAll: true,
);

/// Replaces include blocks with the referenced regions.
String expandIncludes(String markdown) => markdown.replaceAllMapped(_include, (
  match,
) {
  final path = match.group(1)!;
  final region = match.group(2)!;
  final code = extractRegion(File(path).readAsStringSync(), region, path);
  return '<!-- include: $path#$region -->\n```dart\n$code\n```\n<!-- /include -->';
});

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
