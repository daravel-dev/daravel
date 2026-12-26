# Daravel docs MCP

English · [Bahasa Indonesia](README.id.md)

The public Model Context Protocol server of the Daravel guide, served at
`https://mcp.daravel.dev/mcp`. Any MCP client can search and read the
guide in English and Indonesian without an account. The default is the
guide from the main branch at build time. The server uses
[`daravel_mcp`](../../packages/daravel_mcp) and
reuses the guide and the search of `dartisan mcp:serve` from
[`dartisan_cli`](../../packages/dartisan_cli) (`guidePages`, `searchGuide`,
`daravelConventions`).

```bash
claude mcp add --scope user --transport http daravel-docs https://mcp.daravel.dev/mcp
```

Other clients take the endpoint as JSON:

```json
{ "mcpServers": { "daravel-docs": { "type": "http", "url": "https://mcp.daravel.dev/mcp" } } }
```

## What it offers

The `daravel-docs` server at `/mcp` is stateless (Streamable HTTP,
`stateless: true`) and read-only. Every tool is annotated read-only and
idempotent, validates its arguments with Daravel rules and returns
structured output:

- `docs_search`: `query` (2 to 100 characters, at most 8 distinct words),
  `limit` (1 to 10, default 5), `locale` (`en` or `id`, default `en`). The
  best matching sections of the guide, each cut to 4 000 characters (plus
  `[...]` where it was cut), as
  `dartisan mcp:serve` returns them. The guide is cut into sections and
  lower-cased once, when the server starts, not on every search.
- `docs_read`: `page`, `locale`, optional `section`. A page in Markdown;
  `page` is a name from `docs_pages` (`routing`) or a page as `docs_search`
  returns it (`routing.md`, `id/routing.md`). With `section` (a heading of
  the page), only that heading and what follows it up to the next heading
  of the same or a higher level. An unknown page or heading is a tool
  error that says how to find the right one.
- `docs_pages`: `locale`. Every page with its title.
- `conventions`: how a Daravel project is organised, for an agent about to
  write code.

Resources: `daravel://guide/index` (the English pages, in Markdown) and the
template `daravel://guide/{locale}/{page}`.

Pass `version` to `docs_search`, `docs_read` and `docs_pages`. Keep the same
version when following a search hit. For example, use `"version": "1.29"`
for a project on 1.29 if the server offers it. Append `?version=1.29` to
either resource URI. The default is `main`. The tool schemas list the
available versions, as does the error for an unknown version. Both text
and structured results identify the guide version. `conventions` always
uses the compiled CLI.

`GET /` answers with the server's name, version, endpoint and the lines
above, as JSON. A browser, whose `Accept` prefers `text/html`, gets a
page instead, in the Aurora look: the endpoint with a copy button, how to
connect Claude Code, Claude (a custom connector) and other clients, the
tools and resources with their titles, where the guide comes from, the
limits, and a "Try a search" box that calls `docs_search` on the
server's own `/mcp` (the page's origin is `APP_URL`'s, which the endpoint
accepts; the search counts towards the rate limit). What the page says
of the server (titles, limits, query length, locales) is read from the
same definitions and constants the server uses. Both answers are sent
with `Vary: Accept` and `Cache-Control: no-cache`. The page is made once
per isolate, at the first request for it. Its stylesheet, script and logo
are served from `/assets/`, so the page's `Content-Security-Policy`
allows nothing inline and nothing from another
site (`default-src 'none'`, `script-src 'self'`, `style-src 'self'`,
`connect-src 'self'`). They are linked with a hash of their bytes
(`?v=`) and cached for a year as immutable. Search results are written as
text, never as HTML. Without JavaScript everything but the search box and the copy
buttons works. `/up` and `/up/ready` are the framework's health checks.

## Running it

```bash
cp .env.example .env
dart run bin/dartisan.dart key:generate
dart run bin/server.dart                        # http://127.0.0.1:8080
```

Without `.env`, the server still listens on `127.0.0.1:8080` (`APP_HOST`,
`APP_PORT`, or a platform's `PORT`, change it), limits request bodies to
64 KiB (`HTTP_MAX_BODY`, `MCP_MAX_BODY`), uses the in-memory queue
(nothing is queued), one hashing isolate (nothing is hashed) and opens
SQLite in memory only for the readiness check: nothing is stored and there
are no sessions. `dart run bin/dartisan.dart doctor --production` passes with
`APP_ENV=production` and a generated `APP_KEY`. The guide also runs over
stdio: `dart run bin/dartisan.dart mcp:app daravel-docs`.

To serve release guides, set `DOCS_MCP_VERSIONS_DIR` to a directory with
files such as `1.29/routing.md` and `1.29/id/routing.md`. Use numeric
`major.minor` directories. With no directory, only `main` is available.
Each worker reads and indexes the Markdown once at startup, skipping
symbolic links. Requests only look up data in memory. Restart after
replacing files. Startup fails above 512 KiB per file, 16 MiB total or 2,048 files.

## Protection

- At most `DOCS_MCP_RATE_LIMIT` requests a minute (120) per client on
  `/mcp` (`throttle:docs`), then 429. An IPv4 client is counted by its
  address, an IPv6 client by its /64 prefix.
- One JSON-RPC message per request: a batch (MCP 2025-03-26 and older) of
  two or more is a 400, so the rate limit counts every call.
- The only trusted proxy is the same host (`127.0.0.1`, `::1`), where
  cloudflared runs: the client address is the rightmost address of
  `X-Forwarded-For` that is not a trusted proxy (the framework's
  `TrustProxiesMiddleware`), so addresses a client writes in front of it do
  not change its limit. `CF-Connecting-IP` is not read.
- Bodies above 64 KiB are a 413; browser requests from another origin than
  `APP_URL`'s (or `MCP_ALLOWED_ORIGINS`) are a 403.
- `LOG_STACK=json` in the container: one JSON object per line, on stdout
  (the framework's `json` channel).

## Docker

The application is part of the Daravel pub workspace, so the image is built
from the repository root. It holds the AOT-compiled server and `dartisan`
(built with `dart:3.14.2`) on `debian:bookworm-slim`, and runs as a user
without privileges that may write only under `storage/`:

```bash
docker build -f apps/docs_mcp/Dockerfile -t daravel-docs-mcp \
  --build-arg DARAVEL_REVISION="$(git rev-parse HEAD)" \
  --build-arg DARAVEL_BUILT_AT="$(date -u +%FT%TZ)" .
docker run --network host -e APP_KEY=base64:... daravel-docs-mcp
```

Put optional release directories under `apps/docs_mcp/versions/` before
building. Docker copies them to `/app/versions`. Dart 3.14.2's
`dart build cli` does not pass defines to the compiler, so Docker writes
the two constants before compiling both binaries. For local runs use
`dart run --define=DARAVEL_REVISION=... --define=DARAVEL_BUILT_AT=... bin/server.dart`.

`GET /` includes the full commit (`revision`) and UTC build time
(`built_at`) in JSON. The HTML page links the short SHA to GitHub and
shows the date. MCP instructions give both values. Each is omitted if
unset. The hourly **Docs MCP freshness** workflow also runs on demand.
It fails if it cannot verify the revision or if any change to
`docs/guide` on main has been missing for over an hour. Run
`dart tool/docs_mcp_fresh_selftest.dart` at the repository root for the
offline fixtures.

The **Docs MCP image** workflow builds this image for `linux/amd64` and
`linux/arm64`. It is started by hand only: after a change of what it
contains, and after a stable release, for its guide. `tool/ci/docs_mcp_versions.sh`
adds the guides of the three newest stable minors. The workflow starts the
image, compares every page it serves with the source
(`tool/docs_mcp_image_check.dart`), and only then pushes it to
`ghcr.io/daravel-dev/docs-mcp`, tagged with the full commit and `latest`,
with a build provenance attestation. Run
`dart tool/docs_mcp_image_selftest.dart` at the repository root to test
both programs.

Run it with `--network host`: the server listens on `127.0.0.1:8080` of
the host, next to cloudflared, and sees it at `127.0.0.1`, the proxy it
trusts. On Docker's bridge network a server bound to `127.0.0.1` cannot be
reached at all; there it needs `APP_HOST=0.0.0.0` and a
`TrustProxiesMiddleware` that trusts the bridge's gateway, or every client
shares one rate limit.

`dart test` checks every tool and resource through `McpTestClient`
(`initialize`, `tools/list`, `tools/call`, `resources/read`), invalid
arguments, too many words, unknown pages and headings, the rate limit
behind the proxy (IPv6 by /64), batches, the body limit, `GET /` as
JSON and as the page (its endpoint, tools, limits, policy and hashed
assets, and `HEAD`), the page's
search through `/mcp` from its own origin (in production too), and that
the prepared search answers as `searchGuide`; also with
`DARAVEL_TEST_TRANSPORT=socket`.
