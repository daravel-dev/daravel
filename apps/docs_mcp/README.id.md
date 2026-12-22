<!-- source: README.md -->
<!-- sha256:45278c95e187 -->
# MCP dokumentasi Daravel

[English](README.md) · Bahasa Indonesia

Server Model Context Protocol publik untuk panduan Daravel, yang dilayani
di `https://mcp.daravel.dev/mcp`. Client MCP apa pun dapat mencari dan
membaca panduan terbaru, dari branch main, dalam bahasa Inggris dan
Indonesia, tanpa akun. Server ini dibangun dengan
[`daravel_mcp`](../../packages/daravel_mcp) dan memakai ulang panduan serta
pencarian `dartisan mcp:serve` dari
[`dartisan_cli`](../../packages/dartisan_cli) (`guidePages`, `searchGuide`,
`daravelConventions`).

```bash
claude mcp add --scope user --transport http daravel-docs https://mcp.daravel.dev/mcp
```

Client lain menerima endpoint dalam JSON:

```json
{ "mcpServers": { "daravel-docs": { "type": "http", "url": "https://mcp.daravel.dev/mcp" } } }
```

## Yang ditawarkan
<!-- sha256:af5b5a2d407b -->

Server `daravel-docs` di `/mcp` bersifat stateless (Streamable HTTP,
`stateless: true`) dan read-only. Setiap tool diberi anotasi read-only dan
idempoten, memvalidasi argumennya dengan rule Daravel, dan mengembalikan
output terstruktur:

- `docs_search`: `query` (2 sampai 100 karakter, paling banyak 8 kata
  berbeda), `limit` (1 sampai 10, default 5), `locale` (`en` atau `id`,
  default `en`). Bagian panduan yang paling cocok, masing-masing dipotong
  menjadi 4 000 karakter (ditambah `[...]` di tempat yang dipotong), seperti
  yang dikembalikan `dartisan mcp:serve`.
  Panduan dipotong menjadi bagian-bagian dan diubah ke huruf kecil sekali,
  saat server mulai, bukan pada setiap pencarian.
- `docs_read`: `page`, `locale`, dan `section` opsional. Satu halaman dalam
  Markdown; `page` adalah nama dari `docs_pages` (`routing`) atau halaman
  seperti yang dikembalikan `docs_search` (`routing.md`, `id/routing.md`).
  Dengan `section` (sebuah heading di halaman itu), hanya heading tersebut
  dan isi sesudahnya sampai heading berikutnya dengan level yang sama atau
  lebih tinggi.
  Halaman atau heading yang tidak dikenal menjadi error tool yang
  menjelaskan cara menemukan yang benar.
- `docs_pages`: `locale`. Setiap halaman beserta judulnya.
- `conventions`: cara proyek Daravel disusun, untuk agent yang akan
  menulis kode.

Resource: `daravel://guide/index` (halaman berbahasa Inggris, dalam
Markdown) dan template `daravel://guide/{locale}/{page}`.

`GET /` menjawab dengan nama server, versi, endpoint, dan baris-baris di
atas, dalam JSON. Browser, yang `Accept`-nya lebih memilih `text/html`,
mendapat sebuah halaman dengan tampilan Aurora: endpoint dengan tombol
salin, cara menghubungkan Claude Code, Claude (custom connector), dan
client lain, tool dan resource beserta judulnya, asal panduan (main),
batas-batasnya, dan kotak "Try a search" yang memanggil `docs_search` di
`/mcp` milik server itu sendiri (origin halaman adalah origin `APP_URL`,
yang diterima endpoint; pencarian ini ikut dihitung dalam rate limit).
Apa yang dikatakan halaman tentang server (judul, batas, panjang query,
locale) dibaca dari definisi dan konstanta yang sama yang dipakai server.
Kedua jawaban dikirim dengan `Vary: Accept` dan `Cache-Control: no-cache`.
Halaman dibuat sekali per isolate, pada request pertama yang memintanya.
Stylesheet, script, dan logonya dilayani dari `/assets/`, sehingga
`Content-Security-Policy` halaman tidak mengizinkan
apa pun yang inline maupun dari situs lain (`default-src 'none'`,
`script-src 'self'`, `style-src 'self'`, `connect-src 'self'`). Berkas
itu ditautkan dengan hash dari byte-nya (`?v=`) dan di-cache selama
setahun sebagai immutable. Hasil pencarian ditulis sebagai teks, tidak
pernah sebagai HTML. Tanpa
JavaScript semuanya berfungsi kecuali kotak pencarian dan tombol salin.
`/up` dan `/up/ready` adalah health check dari framework.

## Menjalankan
<!-- sha256:51a6b2c12b74 -->

```bash
cp .env.example .env
dart run bin/dartisan.dart key:generate
dart run bin/server.dart                        # http://127.0.0.1:8080
```

Tanpa `.env`, server tetap mendengarkan di `127.0.0.1:8080` (diubah dengan
`APP_HOST`, `APP_PORT`, atau `PORT` dari platform), membatasi body request
sampai 64 KiB (`HTTP_MAX_BODY`, `MCP_MAX_BODY`), memakai queue di memori
(tidak ada yang diantrekan), satu isolate hashing (tidak ada yang
di-hash), dan membuka SQLite di memori hanya untuk readiness check: tidak
ada yang disimpan dan tidak ada session. `dart run bin/dartisan.dart doctor
--production` lolos dengan `APP_ENV=production` dan `APP_KEY` yang
dibangkitkan. Panduan ini juga berjalan lewat stdio:
`dart run bin/dartisan.dart mcp:app daravel-docs`.

## Perlindungan
<!-- sha256:b8b0049d070b -->

- Paling banyak `DOCS_MCP_RATE_LIMIT` request per menit (120) per client
  di `/mcp` (`throttle:docs`), sesudahnya 429. Client IPv4 dihitung per
  alamat, client IPv6 per prefiks /64.
- Satu pesan JSON-RPC per request: batch (MCP 2025-03-26 dan lebih lama)
  berisi dua pesan atau lebih menjadi 400, sehingga rate limit menghitung
  setiap panggilan.
- Satu-satunya proxy tepercaya adalah host yang sama (`127.0.0.1`, `::1`),
  tempat cloudflared berjalan: alamat client adalah alamat paling kanan di
  `X-Forwarded-For` yang bukan proxy tepercaya (`TrustProxiesMiddleware`
  dari framework), sehingga alamat yang ditulis client sendiri di depannya
  tidak mengubah batasnya. `CF-Connecting-IP` tidak dibaca.
- Body di atas 64 KiB menjadi 413; request browser dari origin selain
  origin `APP_URL` (atau `MCP_ALLOWED_ORIGINS`) menjadi 403.
- `LOG_STACK=json` di container: satu objek JSON per baris, di stdout
  (channel `json` dari framework).

## Docker
<!-- sha256:a2faf0ad158a -->

Aplikasi ini bagian dari pub workspace Daravel, jadi image dibangun dari
root repositori. Image berisi server dan `dartisan` yang dikompilasi AOT
(dibangun dengan `dart:3.14.2`) di atas `debian:bookworm-slim`, dan berjalan
sebagai user tanpa hak istimewa yang hanya boleh menulis di bawah
`storage/`:

```bash
docker build -f apps/docs_mcp/Dockerfile -t daravel-docs-mcp .
docker run --network host -e APP_KEY=base64:... daravel-docs-mcp
```

Jalankan dengan `--network host`: server mendengarkan di `127.0.0.1:8080`
milik host, di samping cloudflared, dan melihatnya di `127.0.0.1`, proxy
yang dipercayainya. Di jaringan bridge Docker, server yang terikat ke
`127.0.0.1` sama sekali tidak dapat dijangkau; di sana server memerlukan
`APP_HOST=0.0.0.0` dan `TrustProxiesMiddleware` yang memercayai gateway
bridge, atau semua client berbagi satu rate limit.

`dart test` memeriksa setiap tool dan resource lewat `McpTestClient`
(`initialize`, `tools/list`, `tools/call`, `resources/read`), argumen yang
tidak valid, kata yang terlalu banyak, halaman dan heading yang tidak
dikenal, rate limit di belakang proxy (IPv6 per /64), batch, batas body,
`GET /` sebagai JSON dan sebagai halaman (endpoint, tool, batas,
policy, aset ber-hash, dan `HEAD`-nya), pencarian halaman lewat `/mcp` dari origin-nya sendiri
(juga di production), serta bahwa pencarian yang disiapkan menjawab sama
seperti `searchGuide`; juga dengan `DARAVEL_TEST_TRANSPORT=socket`.
