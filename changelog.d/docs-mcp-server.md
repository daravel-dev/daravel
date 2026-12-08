### Added

- `apps/docs_mcp`, the public MCP server of the Daravel guide (to be served at `https://mcp.daravel.dev/mcp`): stateless and read-only, with the tools `docs_search` (the search of `dartisan mcp:serve`, on sections prepared once, at most 8 words and 10 results), `docs_read` (a page, or one section of it), `docs_pages` and `conventions`, the resource `daravel://guide/index` and the template `daravel://guide/{locale}/{page}`, in English and Indonesian; a rate limit per client behind a trusted proxy on the same host (`DOCS_MCP_RATE_LIMIT`, IPv6 clients by their /64), one JSON-RPC message per request, 64 KiB request bodies, and a Dockerfile built from the repository root. A browser that opens `/` gets a page with the endpoint, how to connect, the tools and limits and a search box, under a strict `Content-Security-Policy`; other clients still get JSON.
- `dartisan_cli` exports `guidePages`, the guide pages `dartisan mcp:serve` searches (Indonesian ones under `id/`), from `package:dartisan_cli/dartisan_cli.dart`.

### Upgrade notes

- `dartisan_cli`: `guidePages` is a new public name in `package:dartisan_cli/dartisan_cli.dart`; in a file that also imports another library's `guidePages`, the two imports clash where the name is used.
