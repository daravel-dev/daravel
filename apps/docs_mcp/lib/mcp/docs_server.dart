import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:dartisan_cli/dartisan_cli.dart' show daravelConventions;

import '../build_info.dart';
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

/// The `locale` argument of the guide tools.
final Rule _locale = Rules.inList(guideLocales);

typedef BuildInfo = ({String revision, String builtAt});

String _unknownVersion(Map<String, Guide> guides) =>
    'Unknown guide version. Choose one of: ${guides.keys.join(', ')}.';

abstract base class _GuideTool extends McpServerTool {
  _GuideTool(this.guides);

  final Map<String, Guide> guides;

  @override
  Map<String, Object> get rules => {
    'locale': _locale,
    'version': Rules.sometimes().required().string().inList(
      guides.keys.toList(),
    ),
  };

  @override
  Map<String, String> get messages => {
    for (final rule in ['required', 'string', 'in'])
      'version.$rule': _unknownVersion(guides),
  };

  Guide guideFor(ValidatedData input) =>
      guides[input.maybeString('version') ?? 'main']!;

  McpToolResult answer(
    Guide guide,
    Map<String, Object?> data, {
    required String text,
  }) => McpToolResult.structured({
    'version': guide.version,
    ...data,
  }, text: 'Daravel guide (${guide.version})\n\n$text');
}

/// `docs_search`: the sections of the guide that best match a query, as
/// `dartisan mcp:serve` returns them, from sections prepared once
/// ([GuideSearch]). A query has at most [maxQueryWords] words, and an
/// answer at most 10 sections of at most [excerptLength] characters.
final class DocsSearch extends _GuideTool {
  DocsSearch(super.guides);

  @override
  String get name => 'docs_search';

  @override
  String get title => 'Search the Daravel guide';

  @override
  String get description =>
      'Searches the Daravel guide (by default from the main branch) and returns the '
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
    ...super.rules,
  };

  @override
  McpToolAnnotations get annotations => _readOnly;

  @override
  Map<String, Object?> get outputSchema => rulesToJsonSchema({
    'version': 'required|string',
    'results': 'required|array',
    'results.*.page': 'required|string',
    'results.*.section': 'required|string',
    'results.*.text': 'required|string',
    'results.*.missing': 'array',
  });

  @override
  Object? handle(ValidatedData input, McpContext context) {
    final guide = guideFor(input);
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
    final results = guide.search(
      query,
      limit: input.maybeInteger('limit') ?? 5,
      locale: input.maybeString('locale') ?? 'en',
    );
    return answer(
      guide,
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
final class DocsRead extends _GuideTool {
  DocsRead(super.guides);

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
    ...super.rules,
    'section': Rules.string().max(200),
  };

  @override
  McpToolAnnotations get annotations => _readOnly;

  @override
  Map<String, Object?> get outputSchema => rulesToJsonSchema({
    'version': 'required|string',
    'page': 'required|string',
    'locale': 'required|string',
    'title': 'required|string',
    'section': 'string',
    'markdown': 'required|string',
  });

  @override
  Object? handle(ValidatedData input, McpContext context) {
    final guide = guideFor(input);
    final asked = input.string('page');
    final resolved = resolvePageName(
      asked,
      input.maybeString('locale') ?? 'en',
    );
    final page = guide.findPage(resolved.name, resolved.locale);
    if (page == null) {
      return McpToolResult.error(_unknownPage(guide, asked, resolved));
    }
    final section = input.maybeString('section');
    String markdown = page.markdown;
    if (section != null && section.trim().isNotEmpty) {
      final found = sectionOf(page.markdown, section);
      if (found == null) {
        return McpToolResult.error(
          [
            'The page "${page.name}" (${localeName(page.locale)}, ${guide.version}) has no '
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
    return answer(guide, {
      'page': page.name,
      'locale': page.locale,
      'title': page.title,
      if (section != null && section.trim().isNotEmpty) 'section': section,
      'markdown': markdown,
    }, text: markdown);
  }

  static String _unknownPage(
    Guide guide,
    String asked,
    ({String name, String locale}) resolved,
  ) {
    final language = localeName(resolved.locale);
    final english = resolved.locale == 'id'
        ? guide.findPage(resolved.name, 'en')
        : null;
    return [
      'There is no page "$asked" in the $language guide (${guide.version}).',
      if (english != null)
        'It has no Indonesian translation yet: read it in English with page '
            '"${resolved.name}" and locale "en".',
      'Call docs_pages with locale "${resolved.locale}" for the page names, '
          'or docs_search to find the page that answers a question.',
    ].join(' ');
  }
}

/// `docs_pages`: every page of a locale with its title.
final class DocsPages extends _GuideTool {
  DocsPages(super.guides);

  @override
  String get name => 'docs_pages';

  @override
  String get title => 'List the pages of the Daravel guide';

  @override
  String get description =>
      'Lists every page of the Daravel guide in a locale (en, the default, '
      'or id) with its title. Read one with docs_read.';

  @override
  McpToolAnnotations get annotations => _readOnly;

  @override
  Map<String, Object?> get outputSchema => rulesToJsonSchema({
    'version': 'required|string',
    'locale': 'required|string',
    'pages': 'required|array',
    'pages.*.page': 'required|string',
    'pages.*.title': 'required|string',
  });

  @override
  Object? handle(ValidatedData input, McpContext context) {
    final guide = guideFor(input);
    final locale = input.maybeString('locale') ?? 'en';
    final pages = guide.pagesOf(locale);
    return answer(
      guide,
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
  Object? read(McpContext context) => indexOf(mainGuide);

  static String indexOf(Guide guide) {
    final suffix = guide.version == 'main' ? '' : '?version=${guide.version}';
    return [
      '# Daravel guide (${guide.version})',
      '',
      for (final page in guide.pagesOf('en'))
        '- [${page.title}](daravel://guide/en/${page.name}$suffix) (`${page.name}`)',
      '',
      'Indonesian translations: daravel://guide/id/{page}$suffix.',
    ].join('\n');
  }
}

Guide _resourceGuide(Map<String, Guide> guides, ValidatedData params) =>
    guides[params.maybeString('version') ?? 'main'] ??
    (throw McpError.invalidParams(_unknownVersion(guides)));

final class GuideVersionIndex extends McpServerResourceTemplate {
  GuideVersionIndex(this.guides);

  final Map<String, Guide> guides;

  @override
  String get uriTemplate => 'daravel://guide/index?version={version}';

  @override
  String get name => 'guide-version-index';

  @override
  String get title => 'Daravel guide index by version';

  @override
  String get mimeType => 'text/markdown';

  @override
  Map<String, Object> get rules => {'version': Rules.required().string()};

  @override
  Object? read(String uri, ValidatedData params, McpContext context) =>
      GuideIndex.indexOf(_resourceGuide(guides, params));
}

/// `daravel://guide/{locale}/{page}`: one page in Markdown.
final class GuidePageResource extends McpServerResourceTemplate {
  GuidePageResource(this.guides, {this.versioned = false});

  final Map<String, Guide> guides;
  final bool versioned;

  @override
  String get uriTemplate =>
      'daravel://guide/{locale}/{page}${versioned ? '?version={version}' : ''}';

  @override
  String get name => versioned ? 'guide-version-page' : 'guide-page';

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
    if (versioned) 'version': Rules.required().string(),
    'locale': Rules.required().inList(guideLocales),
    'page': Rules.required().alphaDash().max(100),
  };

  @override
  Object? read(String uri, ValidatedData params, McpContext context) {
    final guide = _resourceGuide(guides, params);
    final page = guide.findPage(params.string('page'), params.string('locale'));
    if (page == null) {
      throw McpError.resourceNotFound(uri);
    }
    return 'Daravel guide (${guide.version})\n\n${page.markdown}';
  }
}

/// The public server of `/mcp`: the Daravel guide, read-only and stateless.
/// Prepares the search index of this isolate first, so the first search
/// does not wait for it.
McpServerDefinition docsServer({
  String? versionsDir,
  BuildInfo build = buildInfo,
}) {
  final guides = loadGuides(versionsDir);
  return McpServerDefinition(
    name: docsServerName,
    version: daravelVersion,
    title: 'Daravel documentation',
    instructions: [
      'Daravel is a Laravel-style backend framework for Dart. By default '
          'you get the guide from its main branch in English '
          'and Indonesian (locale "id").',
      if (build.revision.isNotEmpty) 'Revision: ${build.revision}.',
      if (build.builtAt.isNotEmpty) 'Built at ${build.builtAt}.',
      'Search first with docs_search, then use docs_read for the page or '
          'section it points to. docs_pages lists the pages.',
      'Pass the same version to all three tools. Match the project to one '
          'of ${guides.keys.join(', ')} (default main).',
      'Call conventions before writing Daravel code.',
    ].join(' '),
    tools: [
      DocsSearch(guides),
      DocsRead(guides),
      DocsPages(guides),
      Conventions(),
    ],
    resources: [GuideIndex()],
    resourceTemplates: [
      GuidePageResource(guides),
      GuideVersionIndex(guides),
      GuidePageResource(guides, versioned: true),
    ],
  );
}
