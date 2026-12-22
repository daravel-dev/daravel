// Checks tool/docs/llms.dart: llms.txt lists each page of the sidebar with
// the line the guide's index has for it, a page without a line is
// reported, and a page is published without the generator's markers.
//
//   dart run tool/docs/llms_selftest.dart
import 'dart:io';

import 'llms.dart';
import 'site.dart';

const String index = '''
# Documentation

## Guides

1. [Routing](routing.md): routes and `groups`.
2. [Database](database.md): migrations; see [ORM](orm.md#definition).
3. [Mail](mail.md).
''';

const List<NavCategory> nav = [
  NavCategory('Prologue', ['index']),
  NavCategory('The basics', ['routing', 'mail']),
  NavCategory('Database', ['database']),
];

void main() {
  var failures = 0;
  void check(bool passed, String what) {
    if (!passed) {
      failures++;
      stderr.writeln('FAIL $what');
    }
  }

  final problems = checkIndexLines(index, nav);
  check(
    problems.length == 1 && problems.single.contains('mail.md'),
    'the page without a line is reported, the index itself is not: $problems',
  );

  final text = renderLlms(
    version: '1.x',
    nav: nav,
    titles: const {'routing': 'Routing', 'database': 'DB', 'mail': 'Mail'},
    index: index,
    conventions: true,
  );
  final lines = text.split('\n');
  check(lines.first == '# Daravel', 'the title comes first');
  check(lines[2].startsWith('> '), 'then the summary');
  for (final line in [
    '- [Routing](https://daravel.dev/docs/1.x/routing.md): routes and '
        '`groups`.',
    '- [Mail](https://daravel.dev/docs/1.x/mail.md)',
    '- [DB](https://daravel.dev/docs/1.x/database.md): migrations; see '
        '[ORM](https://daravel.dev/docs/1.x/orm.md#definition).',
  ]) {
    check(lines.contains(line), 'the line $line');
  }
  check(!text.contains('index.md'), 'the index page is not listed');
  check(!text.contains('## Prologue'), 'a category left empty is left out');
  check(
    lines.indexOf('## The basics') < lines.indexOf('## Database'),
    'the categories are in the order of the sidebar',
  );
  check(text.contains('https://mcp.daravel.dev/mcp'), 'the MCP endpoint');
  check(
    text.contains('(https://daravel.dev/conventions.md)'),
    'the conventions',
  );
  check(
    !renderLlms(
      version: '1.x',
      nav: nav,
      titles: const {},
      index: index,
      conventions: false,
    ).contains('conventions.md'),
    'no link to conventions the site does not have',
  );

  const page =
      '<!-- GENERATED from parity.yaml by tool/docs/generate.dart. -->\n'
      '\n'
      '# A page\n'
      '\n'
      '<!-- include: a/b_test.dart#region -->\n'
      '```html\n'
      '<!-- a comment of the reader -->\n'
      '```\n'
      '<!-- /include -->\n'
      '\n'
      'Release <!-- release -->1.2.3<!-- /release -->, '
      '![x](../brand/svg/x.svg), [ORM](orm.md).\n';
  check(
    publishedMarkdown(page) ==
        '# A page\n'
            '\n'
            '```html\n'
            '<!-- a comment of the reader -->\n'
            '```\n'
            '\n'
            'Release 1.2.3, ![x](https://daravel.dev/assets/brand/x.svg), '
            '[ORM](orm.md).\n',
    'a page keeps its own comments and loses the markers:\n'
    '${publishedMarkdown(page)}',
  );

  if (failures > 0) {
    stderr.writeln('$failures check(s) failed.');
    exitCode = 1;
  } else {
    stdout.writeln('llms.txt: every check passed.');
  }
}
