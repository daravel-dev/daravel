<!-- source: README.md -->
<!-- sha256:acdfa8db976d -->
<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_mcp

[English](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_mcp/README.md) · Bahasa Indonesia

Server [Model Context Protocol](https://modelcontextprotocol.io) untuk
aplikasi [Daravel](https://pub.dev/packages/daravel), mengikuti
`laravel/mcp`: tool yang argumennya divalidasi dengan rule Daravel,
resource, resource template, dan prompt, yang dilayani lewat Streamable
HTTP di belakang middleware Anda dan lewat stdio, di dalam binary AOT yang
sama.

> **Panduan Daravel dilayani oleh paket ini.** Berikan dokumentasinya ke
> coding agent Anda: `https://mcp.daravel.dev/mcp` gratis, tanpa akun, dan
> read-only, dalam bahasa Inggris dan Indonesia, panduan terbaru, dari branch main. Di
> Claude Code:
> `claude mcp add --scope user --transport http daravel-docs https://mcp.daravel.dev/mcp`.
> Client lain menerima URL-nya sebagai server remote (Streamable HTTP);
> [mcp.daravel.dev](https://mcp.daravel.dev) menjelaskan sisanya. Source-nya
> ada di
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

- **Rule adalah schema.** `rules` menjadi `inputSchema` tool
  (`rulesToJsonSchema`), dan setiap pemanggilan divalidasi sebelum
  `handle` berjalan: kegagalan menjadi tool error yang menyebut field-nya,
  sehingga model bisa memperbaikinya.
- **Handler berjalan di zone request.** `Auth.user()`, `Gate.authorize`,
  `DB.transaction`, `Cache`, dan `Log` bekerja seperti di controller;
  `authorize` sebuah tool menyembunyikannya dari user yang tidak boleh
  memanggilnya.
- **Streamable HTTP** (2025-11-25, 2025-06-18, 2025-03-26, 2024-11-05):
  session stateful (`Mcp-Session-Id`, disimpan di cache store `process`,
  sehingga `serve --isolates=N` berbagi session) atau `stateless: true`.
  Respons berubah menjadi stream server-sent event saat tool melaporkan
  progres (`context.progress`) atau log (`context.log`); `GET` mengalirkan
  pesan server dengan replay `Last-Event-ID`, dan `DELETE` mengakhiri
  session.
- **2026-07-28**, yang tidak punya `initialize` maupun session, di endpoint
  yang sama dan lewat stdio: setiap request dijawab sendiri, di belakang
  middleware yang sama.
- **stdio**: `dartisan mcp:app [name]` dengan `mcpAppCommands` di
  `bootstrap/commands.dart`, untuk client lokal seperti Claude Desktop.
- **Keamanan**: `Origin` diperiksa untuk mencegah DNS rebinding, session
  terikat ke user yang terautentikasi, ukuran body, nesting, batch, dan
  replay stream dibatasi, `notifications/cancelled` tersambung ke
  `CancellationToken`, dan detail error tidak dikirim kecuali
  `APP_DEBUG=true`.
- **Testing**: `McpTestClient` (`package:daravel_mcp/testing.dart`) di atas
  `TestClient`, juga dengan `DARAVEL_TEST_TRANSPORT=socket`.

`MCP_ALLOWED_ORIGINS`, `MCP_SESSION_STORE` (`process`), `MCP_SESSION_TTL`
(`2h`), `MCP_MAX_BODY` (4 MiB), `MCP_MAX_JSON_DEPTH` (64), `MCP_MAX_BATCH`
(16), `MCP_STREAM_REPLAY` (100), `MCP_STREAM_POLL` (`1s`), dan
`MCP_STREAM_AFTER` (`5s`) menentukan default setiap endpoint.

Ini adalah server MCP aplikasi Anda. `dartisan mcp:serve` (di
`dartisan_cli`) adalah server untuk development, yang memberi coding agent
route dan schema project Anda; keduanya tidak pernah memakai nama class
yang sama.

Panduan: [Server MCP](https://daravel.dev/mcp.html). Belum didukung:
sampling, elicitation, roots, completions, dan subscription resource, serta
extension opsional dari 2026-07-28.
