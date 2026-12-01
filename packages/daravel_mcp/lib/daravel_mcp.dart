/// Model Context Protocol servers for Daravel applications, after
/// `laravel/mcp`: tools whose arguments are validated by Daravel rules,
/// resources, resource templates and prompts, served over Streamable HTTP
/// (`router.mcp`) behind the application's middleware and over stdio
/// (`dartisan mcp:app`).
///
/// ```dart
/// final catalog = McpServerDefinition(
///   name: 'catalog',
///   tools: [SearchProducts()],
/// );
///
/// Application.configure(basePath: '.')
///     .withMcp(servers: [catalog])
///     .withRouting(api: (r) => r.mcp('/mcp', server: catalog))
/// ```
///
/// This is the application's MCP server, for the application's users and
/// their agents. `dartisan mcp:serve` (in `dartisan_cli`) is the
/// development one, which gives coding agents the project's routes and
/// schema; the two never share a name.
library;

export 'src/config.dart';
export 'src/content.dart';
export 'src/http_transport.dart';
export 'src/primitives.dart';
export 'src/protocol.dart';
export 'src/server.dart';
export 'src/session_store.dart';
export 'src/setup.dart';
export 'src/stdio_transport.dart';
export 'src/uri_template.dart';
