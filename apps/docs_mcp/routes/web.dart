import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:docs_mcp/mcp/docs_server.dart' show BuildInfo, docsMaxBatchSize;
import 'package:docs_mcp/web/home_page.dart';

import '../bootstrap/app.dart' show DocsMcpConfig;

/// `GET /`: what this server is and how to connect to it, as JSON, or as
/// a page for a browser (an `Accept` that prefers `text/html`, see
/// [prefersHtml]); `/mcp`: the guide server, stateless, at most
/// `DOCS_MCP_RATE_LIMIT` requests a minute per client (`throttle:docs`),
/// one JSON-RPC message per request ([docsMaxBatchSize]). The page is made
/// once per isolate, at the first request for it. Its stylesheet, script
/// and logo ([homeAssets]) are small routes linked with a hash of their
/// bytes, cached for good, so the page's `Content-Security-Policy` allows
/// no inline code. Both answers of `/` are `Cache-Control: no-cache`, so
/// a cache in front never answers one for the other.
void registerRoutes(Router router, McpServerDefinition docs, BuildInfo build) {
  String endpoint() {
    final url = Config.section<AppConfig>().url;
    return '${url.endsWith('/') ? url.substring(0, url.length - 1) : url}/mcp';
  }

  List<int>? page;
  final assets = homeAssets();
  const home = {'vary': 'Accept', 'cache-control': 'no-cache'};
  const forGood = {'cache-control': 'public, max-age=31536000, immutable'};

  router.get('/', (Request request) {
    if (prefersHtml(request)) {
      final html = page ??= utf8.encode(
        homePage(
          server: docs,
          build: build,
          endpoint: endpoint(),
          rateLimit: Config.section<DocsMcpConfig>().rateLimit,
          maxBatchSize: docsMaxBatchSize,
          assets: assets,
        ),
      );
      return Response.bytes(
        html,
        contentType: 'text/html; charset=utf-8',
        headers: {...home, 'content-security-policy': homePageCsp},
      );
    }
    final mcp = endpoint();
    return Response.json({
      'name': docs.name,
      'title': docs.title,
      'version': docs.version,
      if (build.revision.isNotEmpty) 'revision': build.revision,
      if (build.builtAt.isNotEmpty) 'built_at': build.builtAt,
      'mcp': mcp,
      'transport': 'streamable-http',
      'connect': {
        'claude_code':
            'claude mcp add --scope user --transport http ${docs.name} $mcp',
        'json': {
          'mcpServers': {
            docs.name: {'type': 'http', 'url': mcp},
          },
        },
      },
    }, headers: home);
  });
  // The current bytes whatever `?v=` asks for.
  for (final asset in [assets.css, assets.js, assets.logo]) {
    router.get(
      asset.path,
      (_) => Response.bytes(
        asset.bytes,
        contentType: asset.contentType,
        headers: forGood,
      ),
    );
  }
  // One message per request (docsMaxBatchSize).
  router
      .mcp(
        '/mcp',
        server: docs,
        stateless: true,
        maxBatchSize: docsMaxBatchSize,
      )
      .middleware(['throttle:docs'])
      .name('mcp');
}
