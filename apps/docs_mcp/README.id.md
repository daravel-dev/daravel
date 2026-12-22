<!-- source: README.md -->
<!-- sha256:c239260ae5bc -->
# MCP dokumentasi Daravel

[English](README.md) · Bahasa Indonesia

Server Model Context Protocol publik untuk panduan Daravel, yang dilayani
di `https://mcp.daravel.dev/mcp`. Client MCP apa pun dapat mencari dan
membaca panduan dalam bahasa Inggris dan Indonesia tanpa akun. Secara
bawaan, server menyajikan panduan dari branch main saat build. Server ini
dibangun dengan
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
<!-- sha256:30116de97843 -->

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

Gunakan parameter `version` pada `docs_search`, `docs_read`, dan `docs_pages`.
Saat membuka halaman dari hasil pencarian, gunakan versi yang sama.
Misalnya, jika proyek Anda memakai Daravel 1.29 dan panduannya tersedia,
kirim `"version": "1.29"`. Untuk kedua resource, tambahkan `?version=1.29`
di akhir URI. Jika versi tidak disebutkan, server memakai `main`.
Skema ketiga tool mencantumkan versi yang tersedia. Jika versi tidak
dikenal, pesan error juga menampilkan daftar ini. Hasil dalam bentuk teks
maupun data terstruktur mencantumkan versi panduan. Isi `conventions`
selalu berasal dari CLI yang dikompilasi.

`GET /` menjawab dengan nama server, versi, endpoint, dan baris-baris di
atas, dalam JSON. Browser, yang `Accept`-nya lebih memilih `text/html`,
mendapat sebuah halaman dengan tampilan Aurora: endpoint dengan tombol
salin, cara menghubungkan Claude Code, Claude (custom connector), dan
client lain, tool dan resource beserta judulnya, asal panduan,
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
<!-- sha256:5350f0545af7 -->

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

Untuk menyediakan panduan versi rilis, arahkan `DOCS_MCP_VERSIONS_DIR`
ke direktori yang berisi berkas seperti `1.29/routing.md` dan
`1.29/id/routing.md`. Gunakan angka dengan format `mayor.minor` untuk nama
direktori versi. Tanpa direktori ini, hanya `main` yang tersedia. Saat
mulai, setiap worker membaca dan mengindeks berkas Markdown satu kali.
Tautan simbolis diabaikan. Saat melayani request, server hanya mencari
data di memori. Mulai ulang server setelah mengganti berkas. Server gagal
dijalankan jika ukuran satu berkas melebihi 512 KiB, ukuran keseluruhan
melebihi 16 MiB, atau jumlah berkas melebihi 2.048.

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
<!-- sha256:4a54a132b99b -->

Aplikasi ini bagian dari pub workspace Daravel, jadi image dibangun dari
root repositori. Image berisi server dan `dartisan` yang dikompilasi AOT
(dibangun dengan `dart:3.14.2`) di atas `debian:bookworm-slim`, dan berjalan
sebagai user tanpa hak istimewa yang hanya boleh menulis di bawah
`storage/`:

```bash
docker build -f apps/docs_mcp/Dockerfile -t daravel-docs-mcp \
  --build-arg DARAVEL_REVISION="$(git rev-parse HEAD)" \
  --build-arg DARAVEL_BUILT_AT="$(date -u +%FT%TZ)" .
docker run --network host -e APP_KEY=base64:... daravel-docs-mcp
```

Jika ingin menyertakan panduan versi rilis, letakkan direktori tiap versi
di `apps/docs_mcp/versions/` sebelum membuat image. Docker menyalinnya ke
`/app/versions`. Pada Dart 3.14.2, `dart build cli` tidak meneruskan nilai
`--define` ke compiler. Karena itu, Docker menulis kedua konstanta sebelum
mengompilasi server dan `dartisan`. Untuk menjalankan server secara lokal,
gunakan `dart run --define=DARAVEL_REVISION=... --define=DARAVEL_BUILT_AT=... bin/server.dart`.

Respons JSON dari `GET /` memuat SHA lengkap commit (`revision`) dan waktu
build dalam UTC (`built_at`). Halaman HTML menampilkan tanggal dan SHA
singkat yang tertaut ke commit di GitHub. Instruksi MCP juga memuat kedua
nilai tersebut. Jika salah satu nilai tidak diisi, server menghilangkannya
dari respons. Workflow **Docs MCP freshness** berjalan setiap jam dan bisa
dijalankan secara manual. Pemeriksaan gagal jika revisi tidak dapat
diverifikasi atau jika ada perubahan pada `docs/guide` di branch main yang
sudah lebih dari satu jam belum tersedia di server. Untuk menguji
pemeriksaan ini secara luring, jalankan `dart tool/docs_mcp_fresh_selftest.dart`
dari root repositori.

Workflow **Docs MCP image** membuat image ini untuk `linux/amd64` dan
`linux/arm64` setiap kali push ke main mengubah isinya. Workflow ini juga
bisa dijalankan secara manual, misalnya setelah rilis stabil agar
panduannya ikut tersedia. `tool/ci/docs_mcp_versions.sh` menambahkan
panduan dari tiga versi minor stabil terbaru. Workflow menjalankan image
tersebut dan membandingkan setiap halaman yang disajikan dengan sumbernya
(`tool/docs_mcp_image_check.dart`). Setelah semuanya cocok, barulah image
dikirim ke `ghcr.io/daravel-dev/docs-mcp` dengan tag SHA lengkap commit dan
`latest`, disertai atestasi asal-usul build. Untuk menguji kedua program
itu, jalankan `dart tool/docs_mcp_image_selftest.dart` dari root
repositori.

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
