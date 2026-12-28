<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_mcp

English · [Bahasa Indonesia](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_mcp/README.id.md)

[Model Context Protocol](https://modelcontextprotocol.io) servers for
[Daravel](https://pub.dev/packages/daravel) applications, after
`laravel/mcp`: tools whose arguments are validated by Daravel rules,
resources, resource templates and prompts, served over Streamable HTTP
behind your middleware and over stdio, in the same AOT binary.

> **The Daravel guide is served by this package.** Give your coding agent
> the docs: `https://mcp.daravel.dev/mcp` is free, needs no account, and is
> read-only, in English and Indonesian, the latest guide, from the main branch.
> In Claude Code:
> `claude mcp add --scope user --transport http daravel-docs https://mcp.daravel.dev/mcp`.
> Other clients take the URL as a remote (Streamable HTTP) server;
> [mcp.daravel.dev](https://mcp.daravel.dev) shows the rest. Its source is
> [`apps/docs_mcp`](https://github.com/daravel-dev/daravel/tree/main/apps/docs_mcp).

```bash
dart pub add daravel_mcp
```

```dart
import 'package:daravel_mcp/daravel_mcp.dart';

final class SearchProducts extends McpServerTool {
  @override
  String get name => 'search_products';

  @override
  String get description => 'Finds products by name.';

  @override
  Map<String, Object> get rules => {
    'query': Rules.required().string().max(100),
  };

  @override
  Future<Object?> handle(ValidatedData input, McpContext context) async => {
    'products': await Product.search(input.string('query')),
  };
}

final catalog = McpServerDefinition(name: 'catalog', tools: [SearchProducts()]);

Application createApp() =>
    Application.configure(basePath: '.')
        .withMcp(servers: [catalog])
        .withRouting(
          api: (router) => router.mcp('/mcp', server: catalog).middleware([
            Mw.auth(['token']),
            Mw.throttle('mcp'),
          ]),
        )
        .create();
```

- **Rules are the schema.** `rules` become the tool's `inputSchema`
  (`rulesToJsonSchema`), and every call is validated before `handle` runs:
  a failure is a tool error naming the fields, which the model can correct.
- **Handlers run in the request zone.** `Auth.user()`, `Gate.authorize`,
  `DB.transaction`, `Cache` and `Log` work as in a controller; a tool's
  `authorize` hides it from users who may not call it.
- **Streamable HTTP** (2025-11-25, 2025-06-18, 2025-03-26, 2024-11-05):
  stateful sessions (`Mcp-Session-Id`, kept in the `process` cache store,
  so `serve --isolates=N` shares them) or `stateless: true`. A response
  becomes a server-sent event stream when the tool reports progress
  (`context.progress`) or logs (`context.log`); `GET` streams server
  messages with `Last-Event-ID` replay and `DELETE` ends the session.
- **2026-07-28**, which has no `initialize` and no session, on the same
  endpoints and over stdio: each request is answered on its own, behind the
  same middleware.
- **stdio**: `dartisan mcp:app [name]` with `mcpAppCommands` in
  `bootstrap/commands.dart`, for local clients such as Claude Desktop.
- **Security**: `Origin` checked against DNS rebinding, sessions bound to
  the authenticated user, bounded bodies, nesting, batches and stream
  replay, `notifications/cancelled` wired to `CancellationToken`, and no
  error details unless `APP_DEBUG=true`.
- **Testing**: `McpTestClient` (`package:daravel_mcp/testing.dart`) over a
  `TestClient`, also with `DARAVEL_TEST_TRANSPORT=socket`.

`MCP_ALLOWED_ORIGINS`, `MCP_SESSION_STORE` (`process`), `MCP_SESSION_TTL`
(`2h`), `MCP_MAX_BODY` (4 MiB), `MCP_MAX_JSON_DEPTH` (64), `MCP_MAX_BATCH`
(16), `MCP_STREAM_REPLAY` (100), `MCP_STREAM_POLL` (`1s`) and
`MCP_STREAM_AFTER` (`5s`) set the defaults of every endpoint.

This is your application's MCP server. `dartisan mcp:serve` (in
`dartisan_cli`) is the development one, which gives coding agents your
project's routes and schema; the two never share a class name.

Guide: [MCP servers](https://daravel.dev/mcp.html). Not covered yet:
sampling, elicitation, roots, completions and resource subscriptions, and
the optional extensions of 2026-07-28.
