/// `llms.txt` (https://llmstxt.org): the documentation as an AI agent
/// finds it, from the guide's own index. It lists every English page with
/// the line `docs/guide/index.md` has for it, in the order of the sidebar,
/// and links the page's Markdown, which the site publishes next to the
/// HTML. There is no `llms-full.txt`: the guide is over a megabyte, more
/// than an agent can read at once; it takes the pages it needs, or asks
/// the MCP server.
library;

import 'site.dart' show NavCategory;

const String _site = 'https://daravel.dev';

/// The line of each page (`routing`) in the numbered list of [index]
/// (`docs/guide/index.md`), as Markdown: `routes, groups, middleware.`
Map<String, String> indexLines(String index) => {
  for (final match in RegExp(
    r'^\d+\. \[[^\]]+\]\(([\w-]+)\.md\): (\S.*)$',
    multiLine: true,
  ).allMatches(index))
    match[1]!: match[2]!,
};

/// The pages of [nav] the guide's [index] has no line for.
List<String> checkIndexLines(String index, List<NavCategory> nav) {
  final lines = indexLines(index);
  return [
    for (final category in nav)
      for (final page in category.pages)
        if (page != 'index' && !lines.containsKey(page))
          'docs/guide/index.md has no line "1. [Title]($page.md): what it is '
              'about." for $page.md (llms.txt is made of them)',
  ];
}

/// `llms.txt` for [version]: [titles] are the pages' titles, [index] the
/// text of the guide's index page. A page without a line there (an older
/// branch) is listed by its title. [conventions]: whether the site has
/// `conventions.md`.
String renderLlms({
  required String version,
  required List<NavCategory> nav,
  required Map<String, String> titles,
  required String index,
  required bool conventions,
}) {
  final lines = indexLines(index);
  final out = StringBuffer()
    ..writeln('# Daravel')
    ..writeln()
    ..writeln(
      '> A Laravel-style backend framework for Dart: routes, form requests, '
      'models, migrations, queues and a CLI, compiled to a native bundle.',
    )
    ..writeln()
    ..writeln(
      'This is the documentation of Daravel $version. Each link is the '
      'Markdown of a page; the same address with `.html` is the page for '
      'people.',
    )
    ..writeln()
    ..writeln('## For AI agents')
    ..writeln();
  if (conventions) {
    out.writeln(
      '- [Conventions]($_site/conventions.md): read this before writing '
      'Daravel code.',
    );
  }
  out
    ..writeln(
      '- [MCP server](https://mcp.daravel.dev/mcp): the guide over '
      'Streamable HTTP, without an account: `docs_search`, `docs_read`, '
      '`docs_pages` and `conventions`.',
    )
    ..writeln(
      '- In a project, `dartisan mcp:install` adds an MCP server that also '
      'knows its routes, schema and models, and writes `AGENTS.md`.',
    );
  for (final category in nav) {
    final pages = category.pages.where((page) => page != 'index');
    if (pages.isEmpty) {
      continue;
    }
    out
      ..writeln()
      ..writeln('## ${category.title}')
      ..writeln();
    for (final page in pages) {
      final line = lines[page];
      out.writeln(
        '- [${titles[page] ?? page}]($_site/docs/$version/$page.md)'
        '${line == null ? '' : ': ${_absolute(line, version)}'}',
      );
    }
  }
  return out.toString();
}

/// The Markdown of a page of [version] as the site publishes it: without
/// the generator's markers, and with its images from the site. Links to
/// other pages stay relative: their Markdown is in the same directory.
String publishedMarkdown(String markdown) =>
    '${markdown.replaceAll(RegExp(r'^<!-- (?:include: \S+|/include|GENERATED .*) -->\n', multiLine: true), '').replaceAll(RegExp('<!-- /?release -->'), '').replaceAll(RegExp(r'\]\((?:\.\./)+brand/svg/'), ']($_site/assets/brand/').trim()}\n';

String _absolute(String line, String version) => line.replaceAllMapped(
  RegExp(r'\]\(([\w-]+\.md)'),
  (match) => ']($_site/docs/$version/${match[1]}',
);
