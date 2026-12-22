<!-- source: README.md -->
<!-- sha256:180e63353d55 -->
<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_relic_native

[English](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_relic_native/README.md) · Bahasa Indonesia

Engine HTTP native eksperimental untuk [Daravel](https://pub.dev/packages/daravel),
di atas [`relic_native`](https://pub.dev/packages/relic_native) dari
Serverpod: koneksi, parsing HTTP/1.1, dan framing respons berjalan di
sebuah library native, sedangkan aplikasi tetap berjalan di Dart seperti
biasa. `dart:io` tetap menjadi engine bawaan Daravel.

```bash
dart pub add daravel_relic_native
```

Daftarkan engine-nya di aplikasi, lalu pilih dengan `DARAVEL_ENGINE=relic`:

```dart
Application createApp() => Application.configure(basePath: '.')
    .withRelicEngine()
    .withRouting(api: apiRoutes)
    .create();
```

```bash
dart run bin/dartisan.dart build   # dart build cli: membundel library-nya
DARAVEL_ENGINE=relic build/server/bundle/bin/server
```

- Jalankan hanya di belakang reverse proxy yang membingkai ulang body
  request (nginx dengan buffering request bawaannya, Caddy, HAProxy),
  jangan pernah dengan klien yang terhubung langsung: framing request oleh
  relic_native berbeda dari `dart:io` dengan cara yang belum tentu sama
  dengan proxy di depannya. Body request chunked ditolak dengan `411`
  kecuali `HTTP_RELIC_CHUNKED_BODIES=true`, yang hanya untuk proxy seperti
  itu.
- Build dengan `dart build cli` (atau jalankan dengan `dart run`).
  `dart compile exe` menolak package yang punya build hook, dan
  relic_native punya.
- Linux (glibc 2.28 atau lebih baru), macOS, dan Windows, di x64 atau
  arm64. Di musl (Alpine), glibc yang lebih lama, target lain, atau CPU
  tanpa instruksi yang dipakai saat library di-build, server mencatat
  alasannya dan melayani dengan `dart:io`. Di Windows pemeriksaan CPU
  butuh Windows 10 2004 atau yang lebih baru (Windows yang lebih lama
  melayani dengan `dart:io`) dan tidak bisa melihat AES: di CPU dengan AVX
  tetapi tanpa AES-NI, set `DARAVEL_ENGINE=io`.
- Route WebSocket dijawab 501 di engine ini: layani dengan
  `DARAVEL_ENGINE=io`. `dartisan reverb:start` melayani dengan `dart:io`,
  apa pun isi `DARAVEL_ENGINE`.
- Dengan beberapa isolate, worker yang hilang (misalnya karena
  `OutOfMemoryError`) mengakhiri server dengan exit code 1, bukan diganti:
  relic_native akan terus memberinya koneksi. Jalankan server di bawah
  sesuatu yang menyalakannya lagi setelah gagal (`Restart=on-failure` di
  systemd, `--restart unless-stopped` di Docker).

Perbedaan dengan `dart:io` (framing request, batas header, `Expect`,
method, body yang tidak dibaca, header `Date`, drain saat shutdown) dan
setelan `HTTP_RELIC_*` ada di panduan:
<https://github.com/daravel-dev/daravel/blob/main/docs/guide/id/deployment.md#engine-http-relic-eksperimental>.

## Lisensi
<!-- sha256:0a73ff8f896f -->

daravel_relic_native berlisensi MIT, seperti bagian Daravel lainnya.
Package ini dibangun di atas relic_native (BSD-3-Clause), bagian dari
Relic milik Serverpod, dan merupakan package Daravel yang independen,
tidak berafiliasi dengan, tidak disponsori, dan tidak didukung oleh
Serverpod AB maupun penulis Relic.

`dart build cli` menambahkan library native prebuilt dari relic_native ke
bundle Anda. Library itu secara statis memuat AWS-LC (Apache-2.0/ISC,
dengan bagian MIT dan MIT-0), zlib (lisensi Zlib), zio dan ztls (MIT),
runtime Zig (MIT, dengan kode dari musl), dan, di Windows, sebagian mingw-w64. Tidak satu pun bersifat copyleft, dan
tidak ada yang meminta pencantuman dalam iklan (gdtoa, di mingw-w64,
hanya melarang nama Lucent dipakai di dalamnya). Di Linux library itu juga memuat
beberapa objek `libc_nonshared` dari glibc (LGPL-2.1-or-later, dengan
pengecualian glibc yang mengizinkannya di-link ke program apa pun). Jika
Anda mendistribusikan aplikasi (image Docker, installer, server
pelanggan), sertakan
[THIRD_PARTY_NOTICES.md](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_relic_native/THIRD_PARTY_NOTICES.md)
milik package ini bersama library-nya: file itu memuat lisensi dan NOTICE
AWS-LC yang diwajibkan Apache-2.0. Aplikasi berlisensi GPL-2.0-only
sebaiknya tidak mendistribusikan library ini, karena Apache-2.0 tidak
cocok dengan GPL-2.0.

"Laravel" adalah merek dagang Laravel Holdings Inc.; "Dart" adalah merek
dagang Google LLC. Daravel adalah proyek independen, tidak berafiliasi
dengan atau didukung oleh pihak mana pun di atas.
