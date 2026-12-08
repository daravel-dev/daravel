import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';

/// `GET /`: what this server is and how to connect to it; `/mcp`: the
/// guide server, stateless, at most `DOCS_MCP_RATE_LIMIT` requests a
/// minute per client (`throttle:docs`), one JSON-RPC message per request.
void registerRoutes(Router router, McpServerDefinition docs) {
  router
    ..get('/', (_) {
      final url = Config.section<AppConfig>().url;
      final endpoint =
          '${url.endsWith('/') ? url.substring(0, url.length - 1) : url}/mcp';
      return {
        'name': docs.name,
        'title': docs.title,
        'version': docs.version,
        'mcp': endpoint,
        'transport': 'streamable-http',
        'connect': {
          'claude_code':
              'claude mcp add --transport http ${docs.name} $endpoint',
          'json': {
            'mcpServers': {
              docs.name: {'type': 'http', 'url': endpoint},
            },
          },
        },
      };
    })
    // One message per request: a JSON-RPC batch (MCP 2025-03-26 and
    // older) of several searches would be one request to the throttle.
    ..mcp(
      '/mcp',
      server: docs,
      stateless: true,
      maxBatchSize: 1,
    ).middleware(['throttle:docs']).name('mcp');
}
