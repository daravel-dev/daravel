// Checks the include blocks of tool/docs/includes.dart: a region is cut
// out and dedented, a stale block is refreshed, a missing region is
// refused, and no tracked Markdown file holds an include block that
// `generate.dart` would leave alone (one outside docs/guide and the
// READMEs it expands would never be refreshed nor checked).
//
//   dart run tool/docs/includes_selftest.dart
import 'dart:io';

import 'conventions.dart';
import 'includes.dart';

const String self = 'tool/docs/includes_selftest.dart';

/// Holds the regions the checks cut out, two levels deep, so that they are
/// dedented.
String sample(String name) {
  if (name.isNotEmpty) {
    // #region selftest-sample
    const greeting = 'Hello';
    // #region selftest-inner
    if (name.length > 1) {
      return '$greeting, $name';
    }
    // #endregion selftest-inner
    // #endregion selftest-sample
  }
  return '';
}

void main() {
  var failures = 0;
  void check(bool ok, String what) {
    if (!ok) {
      failures++;
      stderr.writeln('FAIL $what');
    }
  }

  final source = File(self).readAsStringSync();
  const expected =
      "const greeting = 'Hello';\n"
      'if (name.length > 1) {\n'
      "  return '\$greeting, \$name';\n"
      '}';
  check(sample('Ana') == 'Hello, Ana', 'the sample runs');
  check(
    extractRegion(source, 'selftest-sample', self) == expected,
    'a region is cut out and dedented',
  );
  check(
    extractRegion(source, 'selftest-inner', self) ==
        "if (name.length > 1) {\n  return '\$greeting, \$name';\n}",
    'a nested region is a region of its own',
  );
  try {
    extractRegion(source, 'selftest-missing', self);
    check(false, 'a missing region is refused');
  } on StateError catch (error) {
    check(
      error.message.contains('selftest-missing'),
      'the refusal names the region',
    );
  }

  // A stale block is refreshed; the text around it and a second block too.
  const stale =
      'Before.\n\n'
      '<!-- include: $self#selftest-inner -->\n'
      '```dart\nold code\n```\n'
      '<!-- /include -->\n\n'
      'Between.\n\n'
      '<!-- include: $self#selftest-sample -->\n'
      '<!-- /include -->\n'
      'After.\n';
  check(
    expandIncludes(stale) ==
        'Before.\n\n'
            '<!-- include: $self#selftest-inner -->\n'
            "```dart\nif (name.length > 1) {\n  return '\$greeting, \$name';\n}\n```\n"
            '<!-- /include -->\n\n'
            'Between.\n\n'
            '<!-- include: $self#selftest-sample -->\n'
            '```dart\n$expected\n```\n'
            '<!-- /include -->\n'
            'After.\n',
    'stale blocks are refreshed and the text around them kept',
  );
  check(
    expandIncludes(expandIncludes(stale)) == expandIncludes(stale),
    'expanding twice changes nothing',
  );

  // The READMEs generate.dart expands: the package README whose code is
  // tested, and its translation. readmes() also lists the apps' READMEs,
  // whose translations generate.dart --check compares with them.
  final expanded = includeReadmes();
  for (final readme in [
    'packages/daravel/README.md',
    'packages/daravel/README.id.md',
    'apps/daravel_starter/README.md',
    'apps/daravel_starter/README.id.md',
  ]) {
    check(expanded.contains(readme), '$readme is expanded');
  }

  // No include block where generate.dart does not look (a mention of the
  // syntax inside a sentence is not one).
  final includeLine = RegExp(r'^<!-- include: ', multiLine: true);
  final listed = Process.runSync('git', ['ls-files', '-z', '*.md']);
  if (listed.exitCode != 0) {
    stderr.writeln('git ls-files failed: ${listed.stderr}');
    exitCode = 2;
    return;
  }
  for (final path in '${listed.stdout}'.split('\x00')) {
    if (path.isEmpty ||
        path.startsWith('docs/guide/') ||
        path == conventionsSource ||
        expanded.contains(path) ||
        !File(path).existsSync()) {
      continue;
    }
    check(
      !includeLine.hasMatch(File(path).readAsStringSync()),
      '$path has an include block that generate.dart does not expand',
    );
  }

  if (failures > 0) {
    stderr.writeln('$failures check(s) failed.');
    exitCode = 1;
  } else {
    stdout.writeln('Include blocks: every check passed.');
  }
}
