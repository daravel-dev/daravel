import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:dartisan_cli/dartisan_cli.dart' show daravelConventions;

import 'guide.dart';
import 'search.dart';

/// The name the server introduces itself with, and the one clients add it
/// under.
const String docsServerName = 'daravel-docs';

/// The most JSON-RPC messages a request to `/mcp` may hold: one, so the
/// rate limit counts every call (a batch, MCP 2025-03-26 and older, of
/// several searches would be one request to it).
const int docsMaxBatchSize = 1;

const McpToolAnnotations _readOnly = McpToolAnnotations(
  readOnlyHint: true,
  idempotentHint: true,
  openWorldHint: false,
);

/// The `locale` argument of every tool.
final Rule _locale = Rules.inList(guideLocales);

/// `docs_search`: the sections of the guide that best match a query, as
/// `dartisan mcp:serve` returns them, from sections prepared once
/// ([searchSections]). A query has at most [maxQueryWords] words, and an
/// answer at most 10 sections of at most [excerptLength] characters.
final class DocsSearch extends McpServerTool {
  @override
  String get name => 'docs_search';

  @override
  String get title => 'Search the Daravel guide';

  @override
  String get description =>
      'Searches the latest Daravel guide (from the main branch) and returns the '
      'best matching sections: their page, heading and text. When no '
      'section has every word, the closest sections are returned with the '
      'words they lack under "missing": read those as not found, not as '
      'absent from Daravel. locale "id" also searches the Indonesian pages. '
      'A query has at most $maxQueryWords words; each section is cut to '
      '$excerptLength characters. Read a whole page or one section with '
      'docs_read.';

  @override
  Map<String, Object> get rules => {
    'query': Rules.required().string().min(minQueryLength).max(maxQueryLength),
    'limit': Rules.integer().between(1, 10),
    'locale': _locale,
  };

  @override
  McpToolAnnotations get annotations => _readOnly;

  @override
  Map<String, Object?> get outputSchema => rulesToJsonSchema({
    'results': 'required|array',
    'results.*.page': 'required|string',
    'results.*.section': 'required|string',
    'results.*.text': 'required|string',
    'results.*.missing': 'array',
  });

  @override
  Object? handle(ValidatedData input, McpContext context) {
    final query = input.string('query');
    final words = queryWords(query).length;
    if (words > maxQueryWords) {
      throw ValidationException({
        'query': [
          'The query has $words words; at most $maxQueryWords are searched. '
              'Keep the words that tell what you look for.',
        ],
      });
    }
    final results = searchSections(
      query,
      limit: input.maybeInteger('limit') ?? 5,
      locale: input.maybeString('locale') ?? 'en',
    );
    return McpToolResult.structured(
      {'results': results},
      text: results.isEmpty
          ? 'Nothing in the guide matches. Try other words, or list the '
                'pages with docs_pages.'
          : [
              for (final result in results)
                [
                  '## ${result['page']}: ${result['section']}',
                  if (result['missing'] case final List<Object?> missing)
                    '(missing: ${missing.join(', ')})',
                  '',
                  '${result['text']}',
                ].join('\n'),
            ].join('\n\n'),
    );
  }
}

/// `docs_read`: one page of the guide, or one section of it, in Markdown.
final class DocsRead extends McpServerTool {
  @override
  String get name => 'docs_read';

  @override
  String get title => 'Read a page of the Daravel guide';

  @override
  String get description =>
      'Returns a page of the Daravel guide in Markdown. page is a name from '
      'docs_pages ("routing") or a page as docs_search returns it '
      '("routing.md", "id/routing.md"). Long pages can be read one section '
      'at a time: section is a heading of the page (as docs_search returns '
      'it), and the answer is that heading and what follows it up to the '
      'next heading of the same or a higher level.';

  @override
  Map<String, Object> get rules => {
    'page': Rules.required().string().max(100),
    'locale': _locale,
    'section': Rules.string().max(200),
  };

  @override
  McpToolAnnotations get annotations => _readOnly;

  @override
  Map<String, Object?> get outputSchema => rulesToJsonSchema({
    'page': 'required|string',
    'locale': 'required|string',
    'title': 'required|string',
    'section': 'string',
    'markdown': 'required|string',
  });

  @override
  Object? handle(ValidatedData input, McpContext context) {
    final asked = input.string('page');
    final resolved = resolvePageName(
      asked,
      input.maybeString('locale') ?? 'en',
    );
    final page = findPage(resolved.name, resolved.locale);
    if (page == null) {
      return McpToolResult.error(_unknownPage(asked, resolved));
    }
    final section = input.maybeString('section');
    String markdown = page.markdown;
    if (section != null && section.trim().isNotEmpty) {
      final found = sectionOf(page.markdown, section);
      if (found == null) {
        return McpToolResult.error(
          [
            'The page "${page.name}" (${localeName(page.locale)}) has no '
                'heading "$section". Its headings:',
            for (final heading in headingsOf(page.markdown))
              if (heading.level <= 3)
                '${'  ' * (heading.level - 1)}- ${heading.text}',
            'Leave section out to read the whole page.',
          ].join('\n'),
        );
      }
      markdown = found;
    }
    return McpToolResult.structured({
      'page': page.name,
      'locale': page.locale,
      'title': page.title,
      if (section != null && section.trim().isNotEmpty) 'section': section,
      'markdown': markdown,
    }, text: markdown);
  }

  static String _unknownPage(
    String asked,
    ({String name, String locale}) resolved,
  ) {
    final language = localeName(resolved.locale);
    final english = resolved.locale == 'id'
        ? findPage(resolved.name, 'en')
        : null;
    return [
      'There is no page "$asked" in the $language guide.',
      if (english != null)
        'It has no Indonesian translation yet: read it in English with page '
            '"${resolved.name}" and locale "en".',
      'Call docs_pages with locale "${resolved.locale}" for the page names, '
          'or docs_search to find the page that answers a question.',
    ].join(' ');
  }
}

/// `docs_pages`: every page of a locale with its title.
final class DocsPages extends McpServerTool {
  @override
  String get name => 'docs_pages';

  @override
  String get title => 'List the pages of the Daravel guide';

  @override
  String get description =>
      'Lists every page of the Daravel guide in a locale (en, the default, '
      'or id) with its title. Read one with docs_read.';

  @override
  Map<String, Object> get rules => {'locale': _locale};

  @override
  McpToolAnnotations get annotations => _readOnly;

  @override
  Map<String, Object?> get outputSchema => rulesToJsonSchema({
    'locale': 'required|string',
    'pages': 'required|array',
    'pages.*.page': 'required|string',
    'pages.*.title': 'required|string',
  });

  @override
  Object? handle(ValidatedData input, McpContext context) {
    final locale = input.maybeString('locale') ?? 'en';
    final pages = pagesOf(locale);
    return McpToolResult.structured(
      {
        'locale': locale,
        'pages': [
          for (final page in pages) {'page': page.name, 'title': page.title},
        ],
      },
      text: [for (final page in pages) '- ${page.name}: ${page.title}']
          .join('\n'),
    );
  }
}

/// `conventions`: what an agent must know before writing Daravel code.
final class Conventions extends McpServerTool {
  @override
  String get name => 'conventions';

  @override
  String get title => 'Daravel conventions';

  @override
  String get description =>
      'How a Daravel project is organised: explicit registries, generators, '
      'the model pattern, time, Laravel-compatible formats and lint rules. '
      'Read it before writing Daravel code.';

  @override
  McpToolAnnotations get annotations => _readOnly;

  @override
  Map<String, Object?> get outputSchema =>
      rulesToJsonSchema({'markdown': 'required|string'});

  @override
  Object? handle(ValidatedData input, McpContext context) =>
      McpToolResult.structured({
        'markdown': daravelConventions,
      }, text: daravelConventions);
}

/// `daravel://guide/index`: the English pages, as a Markdown list.
final class GuideIndex extends McpServerResource {
  @override
  String get uri => 'daravel://guide/index';

  @override
  String get name => 'guide-index';

  @override
  String get title => 'Daravel guide index';

  @override
  String get description =>
      'Every page of the English guide, with its resource URI.';

  @override
  String get mimeType => 'text/markdown';

  @override
  Object? read(McpContext context) => [
    '# Daravel guide (the latest, from the main branch)',
    '',
    for (final page in pagesOf('en'))
      '- [${page.title}](daravel://guide/en/${page.name}) (`${page.name}`)',
    '',
    'Indonesian translations: daravel://guide/id/{page}.',
  ].join('\n');
}

/// `daravel://guide/{locale}/{page}`: one page in Markdown.
final class GuidePageResource extends McpServerResourceTemplate {
  @override
  String get uriTemplate => 'daravel://guide/{locale}/{page}';

  @override
  String get name => 'guide-page';

  @override
  String get title => 'A page of the Daravel guide';

  @override
  String get description =>
      'One page of the Daravel guide in Markdown; locale is en or id, page '
      'a name from daravel://guide/index.';

  @override
  String get mimeType => 'text/markdown';

  @override
  Map<String, Object> get rules => {
    'locale': Rules.required().inList(guideLocales),
    'page': Rules.required().alphaDash().max(100),
  };

  @override
  Object? read(String uri, ValidatedData params, McpContext context) {
    final page = findPage(params.string('page'), params.string('locale'));
    if (page == null) {
      throw McpError.resourceNotFound(uri);
    }
    return page.markdown;
  }
}

/// The public server of `/mcp`: the Daravel guide, read-only and stateless.
/// Prepares the search index of this isolate first, so the first search
/// does not wait for it.
McpServerDefinition docsServer() {
  prepareSearch();
  return _docsServer();
}

McpServerDefinition _docsServer() => McpServerDefinition(
  name: docsServerName,
  version: daravelVersion,
  title: 'Daravel documentation',
  instructions:
      'The latest guide of Daravel, a Laravel-style backend framework for '
      'Dart, from its main branch, in English and Indonesian (locale "id"). '
      'Answer questions about Daravel from it: search first with '
      'docs_search, then read the page or the section it points to with '
      'docs_read. docs_pages lists the pages; call conventions before '
      'writing Daravel code.',
  tools: [DocsSearch(), DocsRead(), DocsPages(), Conventions()],
  resources: [GuideIndex()],
  resourceTemplates: [GuidePageResource()],
);
