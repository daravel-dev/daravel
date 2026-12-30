<!-- source: log-viewer.md -->
<!-- sha256:533b4b68ad4d -->
# Log viewer

`daravel_log_viewer` menyajikan sebuah halaman, dari aplikasi Anda, yang
membaca file log-nya: entri terbaru lebih dulu, bisa difilter berdasarkan
level atau teks, stack trace tinggal satu klik, dan entri baru muncul saat
ditulis. File dibaca dari ujungnya, sehingga entri terakhir dari file
500 MB kembali dalam waktu kurang dari satu milidetik, dengan memori yang
sama seperti file kecil.

```bash
dartisan pub:add log-viewer
```

`pub:add` menambahkan dependency, pemanggilan `.withLogViewer()` di bawah
(definisikan gate-nya, [di bawah](#siapa-yang-boleh-melihat), sebelum halaman
ini dipakai di luar local),
dan pengaturan `LOG_VIEWER_*` ke `.env.example`. Dengan
`dart pub add daravel_log_viewer`, daftarkan sendiri:

```dart
// bootstrap/app.dart
import 'package:daravel_log_viewer/daravel_log_viewer.dart';

Application createApp() =>
    Application.configure(basePath: basePath)
        .withLogViewer()
        // ...
        .create();
```

Halamannya ada di `/log-viewer` (`LOG_VIEWER_PATH`, atau
`withLogViewer(path: '/admin/logs')`). Halaman ini membaca folder tempat channel
log harian menulis (`LOG_PATH`, `storage/logs`), jadi tulis log ke file:

```dotenv
LOG_STACK=console,daily
```

## Siapa yang boleh melihat
<!-- sha256:df20fb323521 -->

Log mengungkap banyak hal tentang sebuah aplikasi. Viewer hanya terbuka di
`APP_ENV=local`. Di tempat lain (termasuk `testing` dan staging), setiap
route, termasuk unduh, hapus, dan tail langsung, menjawab 403 kecuali gate
`viewLogViewer` mengizinkan user yang login (dari guard default: dengan session,
set `AUTH_GUARD=web`):

```dart
// bootstrap/policies.dart
gate.define('viewLogViewer', (user, _) => user is User && user.isAdmin);
```

Tanpa session, `LogViewer.auth` memutuskan per request (opcodesio/log-viewer
punya `LogViewer::auth` yang sama); panggil di dalam `createApp` supaya
setiap worker isolate memilikinya. Berbeda dengan opcodesio/log-viewer,
environment selain local yang tidak punya keduanya tertutup, bukan
terbuka. Middleware tidak pernah membukanya: `withLogViewer(middleware:
[...])` hanya berjalan sebelum keputusan itu, dan bawaannya group `web` bila
aplikasi punya session.

`LOG_VIEWER_ENABLED=false` mematikannya (404) di mana pun.

## Yang ditampilkan
<!-- sha256:e5757bf8faf8 -->

- **File.** Semua file `.log` di folder tersebut, terbaru lebih dulu,
  beserta ukurannya; file `daravel-YYYY-MM-DD.log` dari Daravel dan
  `laravel.log` dari aplikasi Laravel yang berbagi server sama-sama
  terbaca.
- **Entri.** Waktu, level, pesan; satu klik menampilkan context (sebagai
  JSON), error, dan stack trace, dengan frame aplikasi ditonjolkan
  dibanding frame framework dan SDK.
- **Level dan pencarian.** Chip level (`emergency` sampai `debug`) dan
  pencarian di seluruh isi entri: request id, user id, nama class
  exception. Yang dicari adalah entri seperti yang ditampilkan, dengan
  data rahasianya disembunyikan.
- **Live.** Entri baru muncul saat ditulis, lewat server-sent events,
  dengan filter yang sama.
- **Entri lama.** Halaman berikutnya mundur menelusuri file tanpa
  membacanya dari awal.

Daravel menulis satu objek JSON per baris (`time`, `level`, `channel`,
`message`, `context`, `error`, `trace`); Laravel menulis baris Monolog
(`[2026-10-28 08:00:00] production.ERROR: ...`) diikuti stack trace.
Keduanya terbaca. Baris yang bukan kedua format itu ditampilkan apa
adanya: bersama entri di atasnya, atau, mulai 1 MB, sebagai entri
tersendiri. Baris yang lebih panjang dari 4 MB dipotong di situ.

## Data rahasia
<!-- sha256:555876219efb -->

Logger sudah mengganti nilai key `LOG_REDACT` saat entri ditulis. Viewer
juga menyembunyikan, sebelum entri keluar dari server, nilai key
`LOG_VIEWER_MASK_KEYS` (default `password`, `secret`, `token`,
`authorization`, `cookie`, `api_key`, `app_key`, `credit_card`, dicocokkan
sebagai bagian dari key, tanpa membedakan huruf besar-kecil dan tanpa
memperhitungkan `-` dan `_`, seperti `LOG_REDACT`: `api_key` mencakup
`X-Api-Key` dan `apiKey`): di context
pada kedalaman berapa pun, dan di teks seperti `password=...`,
`"token": "..."`, `Authorization: Bearer ...`, atau `Cookie: a=1; b=2`.
Password di dalam URL (`pgsql://app:...@db/shop`) juga disembunyikan.

Di dalam teks, nilai yang diapit tanda kutip atau kurung disembunyikan
sampai akhir, sedangkan nilai tanpa keduanya hanya sampai spasi, koma, atau
`;` pertama: sisa password yang mengandung spasi di `password: dua kata`
tetap terlihat. Taruh nilai di context, bukan di pesan. Download memberikan
file persis seperti saat ditulis; `LOG_VIEWER_ALLOW_DOWNLOAD=false`
mematikannya.

Halaman ini tidak memuat apa pun dari host lain: script dan style-nya
inline, diizinkan oleh nonce baru di `Content-Security-Policy` yang tidak
mengizinkan apa pun selain itu, dan teks log selalu disisipkan sebagai
teks, tidak pernah sebagai HTML. Request htmx untuk halaman ini
(`HX-Request: true`, yang dikirim link ber-`hx-boost`) dijawab `204` dengan
`HX-Redirect` ke URL yang sama, sehingga htmx memuatnya sebagai halaman
utuh: bila ditukar ke halaman lain, style-nya, yang ada di head, hilang
(htmx 1.x dan 2.x hanya mengambil body), dan di bawah policy halaman itu
script-nya tidak berjalan. Nama file harus file `.log` yang langsung
berada di folder tersebut: path, `..`, file tersembunyi, dan link yang
keluar dari folder dijawab 404.

## Pengaturan
<!-- sha256:d5962ca57f21 -->

| Variabel | Default | |
| :-- | :-- | :-- |
| `LOG_VIEWER_ENABLED` | `true` | `false` menjawab 404 |
| `LOG_VIEWER_PATH` | `/log-viewer` | URL halaman |
| `LOG_VIEWER_DIRECTORY` | `LOG_PATH` | folder file log |
| `LOG_VIEWER_PER_PAGE` | `50` | entri per halaman, maksimal 500 |
| `LOG_VIEWER_ALLOW_DOWNLOAD` | `true` | tombol Download |
| `LOG_VIEWER_ALLOW_DELETE` | `false` | tombol Delete (request `DELETE`) |
| `LOG_VIEWER_MASK_KEYS` | lihat di atas | key yang nilainya disembunyikan |
| `LOG_VIEWER_MAX_SCAN_MB` | `64` | seberapa banyak isi file yang dibaca satu halaman terfilter sebelum menawarkan untuk lanjut |

## API
<!-- sha256:0997cb06cc8f -->

Halaman ini memakai endpoint di bawah path-nya, yang juga bisa dipakai tool
lain (di balik gate yang sama):

| | |
| :-- | :-- |
| `GET /log-viewer/api/files` | daftar file, terbaru lebih dulu |
| `GET /log-viewer/api/entries?file=&levels=error,warning&search=&before=` | satu halaman entri, terbaru lebih dulu, dan `next`, nilai `before` untuk halaman yang lebih lama |
| `GET /log-viewer/api/tail?file=&levels=&search=` | event `entry` lewat server-sent events |
| `GET /log-viewer/api/download?file=` | file-nya |
| `DELETE /log-viewer/api/files?file=` | menghapus file (bila diizinkan) |

## File besar
<!-- sha256:59de8182857b -->

`bench/bin/log_viewer_bench.dart` (build AOT, Windows 11, Dart 3.13.4):

| File | 50 entri terbaru | Pencarian yang tidak menemukan apa pun (membaca 64 MB) | Puncak memori |
| --: | --: | --: | --: |
| 100 MB | 0,8 ms | 1,2 s | 17 MB |
| 500 MB | 0,6 ms | 0,9 s | 17 MB |

Angka memori adalah puncak seluruh proses, termasuk runtime. Membaca satu
halaman menyimpan satu blok 64 KB, satu entri setiap saat, dan entri-entri
halaman itu, yang penuh pada 16 MB teks meskipun isinya belum mencapai
`per_page` entri.
