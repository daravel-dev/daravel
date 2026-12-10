import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';

/// One article of the public knowledge base.
typedef Article = ({String slug, String title, List<String> tags, String body});

/// The knowledge base: in code here; a real one reads a table or files.
const List<Article> articles = [
  (
    slug: 'getting-started',
    title: 'Getting started',
    tags: ['install', 'cli'],
    body:
        'Install the CLI with `dart pub global activate dartisan_cli`, create '
        'a project with `dartisan new blog`, then `dartisan serve`.',
  ),
  (
    slug: 'validation',
    title: 'Validation',
    tags: ['rules', 'requests'],
    body:
        'Validate input with Laravel rules: '
        "`await request.validate({'email': 'required|email'})`. A failure is "
        "a 422 with Laravel's error body.",
  ),
  (
    slug: 'mcp-servers',
    title: 'MCP servers',
    tags: ['ai', 'mcp'],
    body:
        'daravel_mcp serves tools, resources and prompts to AI clients over '
        'Streamable HTTP (`router.mcp`) and stdio (`dartisan mcp:app`).',
  ),
  (
    slug: 'deployment',
    title: 'Deployment',
    tags: ['aot', 'docker'],
    body:
        'Build a native bundle with `dart build cli -t bin/server.dart`, copy '
        'the whole bundle folder and run its bin/server behind a reverse '
        'proxy; `--isolates=N` uses every core.',
  ),
];

/// [articles] whose title, tags or body contain [query], case-insensitive.
List<Article> searchArticles(String query) {
  final needle = query.toLowerCase();
  return [
    for (final article in articles)
      if (article.title.toLowerCase().contains(needle) ||
          article.tags.contains(needle) ||
          article.body.toLowerCase().contains(needle))
        article,
  ];
}

/// `search_articles`: a read-only search, safe for anyone.
final class SearchArticles extends McpServerTool {
  @override
  String get name => 'search_articles';

  @override
  String get title => 'Search the knowledge base';

  @override
  String get description =>
      'Finds knowledge base articles whose title, tags or text contain the '
      'query. Returns their slugs; read one with the kb://articles/{slug} '
      'resource.';

  @override
  Map<String, Object> get rules => {
    'query': Rules.required().string().min(2).max(100),
    'limit': Rules.integer().between(1, 20),
  };

  @override
  McpToolAnnotations get annotations => const McpToolAnnotations(
    readOnlyHint: true,
    idempotentHint: true,
    openWorldHint: false,
  );

  @override
  Map<String, Object?> get outputSchema => rulesToJsonSchema({
    'results': 'required|array',
    'results.*.slug': 'required|string',
    'results.*.title': 'required|string',
  });

  @override
  Object? handle(ValidatedData input, McpContext context) {
    final found = searchArticles(input.string('query'))
        .take(input.maybeInteger('limit') ?? 5)
        .map((a) => {'slug': a.slug, 'title': a.title})
        .toList();
    return McpToolResult.structured(
      {'results': found},
      text: found.isEmpty
          ? 'No article matches.'
          : found.map((a) => '- ${a['title']} (${a['slug']})').join('\n'),
    );
  }
}

/// `kb://index`: every article, as a list.
final class ArticleIndex extends McpServerResource {
  @override
  String get uri => 'kb://index';

  @override
  String get name => 'index';

  @override
  String get title => 'Knowledge base index';

  @override
  String get description => 'Every article with its slug.';

  @override
  String get mimeType => 'text/markdown';

  @override
  Object? read(McpContext context) => [
    '# Knowledge base',
    for (final article in articles)
      '- [${article.title}](kb://articles/${article.slug})',
  ].join('\n');
}

/// `kb://articles/{slug}`: one article.
final class ArticlePage extends McpServerResourceTemplate {
  @override
  String get uriTemplate => 'kb://articles/{slug}';

  @override
  String get name => 'article';

  @override
  String get description => 'One knowledge base article, in Markdown.';

  @override
  String get mimeType => 'text/markdown';

  @override
  Map<String, Object> get rules => {
    'slug': Rules.required().alphaDash().max(60),
  };

  @override
  Object? read(String uri, ValidatedData params, McpContext context) {
    final slug = params.string('slug');
    for (final article in articles) {
      if (article.slug == slug) {
        return '# ${article.title}\n\n${article.body}';
      }
    }
    throw McpError.resourceNotFound(uri);
  }
}

/// `explain_article`: a prompt that asks the model to explain an article.
final class ExplainArticle extends McpServerPrompt {
  @override
  String get name => 'explain_article';

  @override
  String get title => 'Explain an article';

  @override
  String get description => 'Explains a knowledge base article for a level.';

  @override
  Map<String, Object> get rules => {
    'slug': Rules.required().alphaDash().max(60),
    'level': Rules.inList(const ['beginner', 'expert']),
  };

  @override
  Map<String, String> get argumentDescriptions => const {
    'slug': 'The article, as search_articles returns it.',
    'level': 'beginner (default) or expert.',
  };

  @override
  Object? handle(ValidatedData arguments, McpContext context) {
    final slug = arguments.string('slug');
    final level = arguments.maybeString('level') ?? 'beginner';
    return McpPromptResult([
      McpPromptMessage(
        McpRole.user,
        McpContent.resourceLink(
          'kb://articles/$slug',
          name: slug,
          mimeType: 'text/markdown',
        ),
      ),
      McpPromptMessage.user(
        'Explain this article to a $level, with one short example.',
      ),
    ], description: 'Explain $slug for a $level');
  }
}

/// The public server of `/mcp/public`: read-only, stateless, no account.
/// The pattern of a documentation server such as a framework's own.
McpServerDefinition knowledgeServer() => McpServerDefinition(
  name: 'knowledge',
  version: daravelVersion,
  title: 'MCP demo knowledge base',
  instructions:
      'Search the knowledge base with search_articles, then read an article '
      'with the kb://articles/{slug} resource.',
  tools: [SearchArticles()],
  resources: [ArticleIndex()],
  resourceTemplates: [ArticlePage()],
  prompts: [ExplainArticle()],
);
