<!-- source: README.md -->
<!-- sha256:a4c17ba801ee -->
# Demo MCP

[English](README.md) · Bahasa Indonesia

Dua server Model Context Protocol dalam satu aplikasi, dengan
[`daravel_mcp`](../../packages/daravel_mcp):

- **`/mcp/public`**, server `knowledge`: stateless, read-only, tanpa akun.
  Sebuah tool pencarian (`search_articles`, dengan output terstruktur),
  resource indeks (`kb://index`), template artikel
  (`kb://articles/{slug}`), dan prompt (`explain_article`). Pola server
  dokumentasi di belakang CDN.
- **`/mcp`**, server `workspace`: personal access token (`auth:token`),
  paling banyak `MCP_RATE_LIMIT` request per menit per anggota
  (`throttle:mcp`), dan session stateful yang terikat ke anggota. Tool yang
  divalidasi dengan rule: `list_notes`, `create_note` (di dalam
  `DB.transaction`), `archive_notes` (semua atau tidak sama sekali, setiap
  catatan diperiksa oleh `NotePolicy`, dengan notifikasi progres), dan
  `delete_note` (destruktif, di belakang policy); resource
  `workspace://me`, template `notes://{id}` (catatan anggota lain tidak
  ditemukan), dan prompt `weekly_review`.

```bash
cp .env.example .env
dart run bin/dartisan.dart key:generate
dart run bin/dartisan.dart migrate --seed       # Ana dan Budi, "password"
dart run bin/dartisan.dart demo:token ana@example.com
dart run bin/server.dart                        # http://127.0.0.1:8000
```

Hubungkan client ke `http://127.0.0.1:8000/mcp/public`, atau ke
`http://127.0.0.1:8000/mcp` dengan header
`Authorization: Bearer <token>`. Dengan Claude Code:

```bash
claude mcp add --transport http knowledge http://127.0.0.1:8000/mcp/public
claude mcp add --transport http workspace http://127.0.0.1:8000/mcp \
  --header "Authorization: Bearer <token>"
```

Server publik juga berjalan lewat stdio, untuk client desktop:
`dart run bin/dartisan.dart mcp:app knowledge`.

`serve --isolates=4` membagi session workspace di antara isolate lewat
cache store `process` (`MCP_SESSION_STORE`). Bundle AOT dibangun seperti
server Daravel lainnya: `dart build cli -t bin/server.dart -o
build/server`.

`dart test` memeriksa kedua server lewat `McpTestClient`: error validasi,
policy dan rollback `archive_notes`, streaming progres, session yang dipakai
dengan token anggota lain (403), dan rate limit; juga dengan
`DARAVEL_TEST_TRANSPORT=socket`.
