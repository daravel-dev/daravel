import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';

/// The two MCP endpoints:
///
/// - `/mcp/public`: the knowledge server, stateless and open to anyone
///   (a documentation server's pattern, fine behind a CDN);
/// - `/mcp`: the workspace server, a personal access token
///   (`auth:token`), at most `MCP_RATE_LIMIT` requests a minute per member
///   (`throttle:mcp`), sessions bound to the member.
void registerRoutes(
  Router router, {
  required McpServerDefinition knowledge,
  required McpServerDefinition workspace,
}) {
  router
    ..get(
      '/',
      (_) => {
        'name': 'MCP demo',
        'endpoints': {
          '/mcp/public': 'knowledge (stateless, public)',
          '/mcp': 'workspace (Bearer token)',
        },
      },
    )
    ..mcp('/mcp/public', server: knowledge, stateless: true).name('mcp.public')
    ..mcp(
      '/mcp',
      server: workspace,
    ).middleware(['auth:token', 'throttle:mcp']).name('mcp.workspace');
}
