# MCP demo

English · [Bahasa Indonesia](README.id.md)

Two Model Context Protocol servers in one application, with
[`daravel_mcp`](../../packages/daravel_mcp):

- **`/mcp/public`**, the `knowledge` server: stateless, read-only, no
  account. A search tool (`search_articles`, with structured output), an
  index resource (`kb://index`), an article template
  (`kb://articles/{slug}`) and a prompt (`explain_article`). The pattern
  of a documentation server behind a CDN.
- **`/mcp`**, the `workspace` server: a personal access token
  (`auth:token`), at most `MCP_RATE_LIMIT` requests a minute per member
  (`throttle:mcp`), stateful sessions bound to the member. Tools validated
  by rules: `list_notes`, `create_note` (in a `DB.transaction`),
  `archive_notes` (all or nothing, each note checked by `NotePolicy`,
  with progress notifications) and `delete_note` (destructive, behind the
  policy); the `workspace://me` resource, the `notes://{id}` template
  (another member's note is not found) and the `weekly_review` prompt.

```bash
cp .env.example .env
dart run bin/dartisan.dart key:generate
dart run bin/dartisan.dart migrate --seed       # Ana and Budi, "password"
dart run bin/dartisan.dart demo:token ana@example.com
dart run bin/server.dart                        # http://127.0.0.1:8000
```

Connect a client to `http://127.0.0.1:8000/mcp/public`, or to
`http://127.0.0.1:8000/mcp` with the header
`Authorization: Bearer <token>`. With Claude Code:

```bash
claude mcp add --transport http knowledge http://127.0.0.1:8000/mcp/public
claude mcp add --transport http workspace http://127.0.0.1:8000/mcp \
  --header "Authorization: Bearer <token>"
```

The public server also runs over stdio, for a desktop client:
`dart run bin/dartisan.dart mcp:app knowledge`.

`serve --isolates=4` shares the workspace sessions between the isolates
through the `process` cache store (`MCP_SESSION_STORE`). The AOT bundle
builds as any Daravel server: `dart build cli -t bin/server.dart -o
build/server`.

`dart test` checks both servers through `McpTestClient`: validation errors,
the policy and the rollback of `archive_notes`, progress streaming, a
session used with another member's token (403) and the rate limit; also
with `DARAVEL_TEST_TRANSPORT=socket`.
