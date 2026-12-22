<!-- source: benchmarks.md -->
<!-- sha256:02cc5944e3d2 -->
# Benchmark

Daravel hanya memublikasikan angka bersama skrip yang menghasilkannya,
mesin tempat skrip itu dijalankan, dan data pengukuran mentahnya. Halaman
ini membandingkan Daravel dengan Laravel 12, dan dengan framework Laravel
untuk Go dan untuk Rust, yang mengerjakan hal yang sama. Harness dan target
internalnya ada di [Performa](performance.md).

## Yang dibandingkan
<!-- sha256:78f07360f7d6 -->

Lima server menjawab tujuh endpoint yang sama, di database yang sama dan di
core yang sama:

- **Daravel**: build AOT, dengan 1 dan 4 worker isolate.
- **Laravel Octane**: Laravel 12 di PHP 8.4 dengan OPcache, di worker mode
  FrankenPHP (aplikasi tetap di memori di antara request), dengan 1 dan 4
  worker.
- **Laravel klasik**: Laravel yang sama di FrankenPHP tanpa worker mode,
  yang mem-boot aplikasi di setiap request, seperti php-fpm. Ia tidak punya
  pengaturan worker dan memakai semua core yang dimiliki server.
- **Laravel Go** dan **Laravel Rust**: framework Laravel sendiri untuk kedua
  bahasa itu, keduanya masih beta saat halaman ini ditulis, pada versi yang
  di-pin di `bench/laravel-go/` dan `bench/laravel-rust/`, dengan 1 dan 4
  worker. Satu worker adalah satu thread yang menjalankan kode Go
  (`GOMAXPROCS`) atau satu worker thread Tokio (`TOKIO_WORKER_THREADS`):
  kedua framework tidak punya pengaturan sendiri untuk itu.

| Skenario | Endpoint | Pekerjaan |
| :-- | :-- | :-- |
| overhead framework | `GET /ping` | respons teks, tanpa database |
| JSON + satu query | `GET /api/users/42` | `findOrFail`, model sebagai JSON |
| validasi + insert | `POST /api/users` | dua rule, satu insert di dalam transaksi |
| eager loading | `GET /api/posts` | 20 post beserta author dan masing-masing 10 komentar |
| route dengan rate limit | `GET /api/throttled` | `throttle` dengan batas yang tidak pernah tercapai |
| token + rate limit + cache | `GET /api/session` | bearer token dari tabel Sanctum, `throttle`, satu pembacaan dari cache |
| login | `POST /api/login` | mencari user, memverifikasi hash bcrypt (cost 10) |

Endpoint Laravel di `bench/laravel/overlay/` mengikuti
`bench/lib/bench_app.dart`: route, rule validasi, query, dan respons yang
sama. Konfigurasi, route, dan event Laravel di-cache, seperti di production.
Daravel mengisi database (1 000 user, 200 post, 2 000 komentar), dan Laravel
memverifikasi hash `$2y$`-nya apa adanya.

Aplikasi Go dan aplikasi Rust memuat endpoint yang sama, ditulis dengan
router, model, validasi, rate limiter, hashing, dan cache milik
masing-masing framework, dan membaca database yang sama. Kedua framework
tidak punya paket seperti Sanctum, sehingga pemeriksaan tokennya adalah
kode aplikasi di atas antarmuka guard framework, yang menjalankan
langkah-langkah Sanctum.

## Cara run publik dibuat
<!-- sha256:f5fd3c75012c -->

`bench/public.sh` menjalankan semuanya di satu mesin Linux dengan Docker,
lalu menulis hasilnya ke `bench/results/<tanggal>-<host>/`:

1. **Lingkungan**: model CPU, jumlah core dan thread per core, memori,
   virtualisasi, CPU governor, kernel, Docker, digest image Dart, PHP,
   FrankenPHP, Laravel, Octane, Laravel Go, Laravel Rust, PostgreSQL, oha,
   commit, serta beban dan container yang berjalan di mesin sebelum run.
   Salinan yang dipublikasikan di repositori ini hanya diberi nama
   tanggalnya dan memuat perangkat lunak, pengaturan, dan CPU tiap sisi;
   CPU disebut dengan keluarga, jumlah core, dan jumlah thread-nya, beserta
   apakah mesinnya tervirtualisasi, tanpa memori, governor, kernel, versi
   Docker, serta beban dan container sebelum run.
2. **Lima run** untuk setiap skenario, masing-masing 10 detik setelah
   pemanasan 2 detik, dengan 64 koneksi keep-alive. Tabelnya memuat median,
   dengan run terendah dan tertinggi di sampingnya, sehingga satu run yang
   bising terlihat sebagai rentang alih-alih menggeser angkanya. Tabel kedua
   memuat jumlah core yang disibukkan setiap server: waktu CPU-nya dibagi
   lamanya beban.
3. **PostgreSQL**: skenario yang menjalankan query (2 sampai 4, serta
   overload dari skenario 11 dan 12), juga lima run, terhadap server PostgreSQL 17
   yang baru.
4. **Overload**: Daravel saja (Laravel tidak punya padanannya) dibanjiri
   512 koneksi pada endpoint skenario 2, tanpa batas, dengan
   `HTTP_MAX_IN_FLIGHT`, dan dengan tambahan `HTTP_MAX_QUEUE_DELAY`
   ([load shedding](deployment.md#load-shedding)): goodput, p99 dari request
   yang berhasil, dan porsi yang ditolak dengan `503`, lima run. Dua kali:
   dengan client yang langsung mencoba ulang (closed loop, skenario 11), dan
   pada laju kedatangan tetap 1,5 kali kapasitas dari client yang tidak
   mencoba ulang (open loop, skenario 12), beban yang memang menjadi tujuan
   load shedding.
5. **Kurva saturasi**: `/ping` dan skenario JSON pada 16, 64, 256, dan
   1 024 koneksi, dengan `dart:io` polos sebagai batas atas untuk `/ping`.
6. **Load generator kedua**: [oha](https://github.com/hatoo/oha), ditulis
   dalam Rust (versinya di-pin, checksum diverifikasi), mengukur Daravel,
   Octane, Laravel Go, dan Laravel Rust pada skenario GET. Jika angkanya sejalan dengan harness,
   hasilnya bukan berasal dari load generator Dart.
7. **Data mentah**: JSON setiap run disimpan di samping `report.md` dan
   `summary.json`.

Server (dan PostgreSQL) mendapat core fisik sebanyak jumlah worker yang
lebih besar, satu thread dari tiap core, dan load generator mendapat semua
thread dari core lainnya, sehingga keduanya tidak pernah berebut core, dan
empat worker punya empat core apa pun yang dijalankan server di luar
worker-nya.

### Perbedaan yang tersisa
<!-- sha256:659b23bca61d -->

- Rate limiter Laravel memakai cache `array`, sehingga setiap worker Octane
  menghitung sendiri-sendiri; batas di Daravel dibagi oleh semua isolate
  lewat coordinator, yang memerlukan satu pesan per request.
- `/ping` didaftarkan di luar grup middleware `web` Laravel (tanpa session
  dan CSRF), karena `/ping` di Daravel juga tidak memakainya.
- Di PostgreSQL, Daravel menyimpan pool 4 koneksi per isolate, sedangkan PHP
  memegang satu koneksi per worker Octane, dan versi klasik membuka koneksi
  di setiap request. Laravel Go dan Laravel Rust memakai pool bawaannya, 10
  koneksi untuk satu proses. Masing-masing adalah pengaturan normal
  runtime-nya.
- Dengan satu worker, sebuah server tetap bisa memakai lebih dari satu core.
  Daravel meng-hash password di isolate di luar isolate request-nya, Laravel
  Rust di blocking pool Tokio, driver SQLite Laravel Rust menjalankan
  setiap koneksi pool di thread tersendiri, dan FrankenPHP punya thread di
  samping worker-nya. Tabel core menunjukkan berapa yang dipakai setiap
  server.
- Sanctum menyimpan `last_used_at` token di setiap request, yang sampai ke
  database bila detiknya berbeda dari detik di baris yang dibacanya;
  aplikasi Go dan aplikasi Rust mengikuti aturan yang sama, dan Daravel
  menulisnya bila baris itu belum punya waktu atau waktunya sudah satu menit
  atau lebih. Request yang membaca baris itu pada saat yang sama
  masing-masing menulisnya: dengan 64 koneksi pada satu token milik
  benchmark ini, di PostgreSQL, Laravel menulisnya satu sampai lima kali per
  detik, sedangkan aplikasi Go dan aplikasi Rust 30 sampai 60 kali per
  detik.
- Skenario 5 dan 14 menghitung setiap request pada satu key rate limit
  (satu alamat, satu user).
- SQLite adalah file di disk yang sama untuk setiap server: driver Daravel
  dan Laravel sama-sama memakai WAL, `busy_timeout` 5000, dan
  `synchronous=NORMAL`, dan aplikasi Go dan aplikasi Rust diatur sama.

Dua perbedaan pertama menguntungkan Laravel.

## Hasil
<!-- sha256:10ed80fa9ba2 -->

### Run yang dipublikasikan
<!-- sha256:982fd442be80 -->

**2026-12-07**: [laporan](https://github.com/daravel-dev/daravel/blob/main/bench/results/2026-12-07/report.md)
dan data mentah di
[`bench/results/2026-12-07/`](https://github.com/daravel-dev/daravel/tree/main/bench/results/2026-12-07).
AMD EPYC, 24 core / 48 thread, bare metal; server di CPU 4–7, pembangkit
beban di CPU 8–23 dan 32–47. Mesinnya tidak dipakai khusus untuk run ini:
proses lain bisa berjalan di core yang sama. Daravel 1.27.15, lima run
10 detik per skenario.

Empat worker, 64 koneksi, median dari lima run:

| Skenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| :-- | --: | --: | --: | --: | --: |
| `GET /ping` | 47 914 req/s | 5 244 req/s | 2 153 req/s | 72 078 req/s | 174 270 req/s |
| JSON + satu query | 27 425 req/s | 3 894 req/s | 1 368 req/s | 27 417 req/s | 62 004 req/s |
| validasi + insert | 3 374 req/s | 2 412 req/s | 1 090 req/s | 6 565 req/s | 8 246 req/s |
| eager loading (20 post) | 3 887 req/s | 908 req/s | 594 req/s | 4 122 req/s | 1 605 req/s |
| route dengan rate limit | 39 985 req/s | 4 140 req/s | 1 896 req/s | 59 909 req/s | 123 083 req/s |
| token + rate limit + cache | 13 825 req/s | 2 499 req/s | 1 065 req/s | 17 626 req/s | 31 904 req/s |
| login (bcrypt) | 80 req/s | 78 req/s | 75 req/s | 70 req/s | 68 req/s |
| PostgreSQL: JSON + satu query | 13 605 req/s | 3 193 req/s | 491 req/s | 25 695 req/s | 37 659 req/s |
| PostgreSQL: validasi + insert | 5 978 req/s | 2 055 req/s | 444 req/s | 8 349 req/s | 10 242 req/s |
| PostgreSQL: eager loading | 1 006 req/s | 804 req/s | 311 req/s | 3 843 req/s | 7 043 req/s |

Yang ditunjukkan run ini:

- Dengan empat worker di SQLite, throughput Daravel 4,3 sampai 9,7 kali Octane, kecuali
  validasi + insert (1,4 kali) dan login, yang dibatasi hashing.
- Dengan empat worker, Laravel Go dan Laravel Rust, keduanya beta, lebih
  cepat daripada Daravel di sebagian besar skenario. Di SQLite, Laravel Go setara pada JSON + satu
  query, Laravel Rust lebih lambat pada eager loading, dan keduanya lebih
  lambat pada login; di PostgreSQL keduanya 1,4 sampai 7 kali Daravel, dan
  eager loading Daravel 1,3 kali Octane.
- Load shedding pada laju kedatangan tetap di atas kapasitas (skenario
  12), di PostgreSQL dengan satu worker: di setiap run 60% sampai 65% dari
  request yang dijawab ditolak dengan `503` dan tidak ada yang gagal, dan
  p99 request yang berhasil 19 sampai 42 ms di empat dari lima run serta
  1,2 sampai 1,3 detik di run kelima; tanpa batas, median p99-nya 6,5
  detik. Dengan empat worker, 53% sampai 54% dari request yang dijawab
  ditolak, median p99 masih sekitar 3,5 detik, dan setiap run mencatat
  17 000 sampai 20 000 error. Di SQLite tidak ada run yang menolak lebih
  dari 1,8%, dan setiap run mencatat lebih dari 20 000 error: request yang
  masih menunggu koneksi di pembangkit beban saat run berakhir. Dengan satu
  worker hanya sedikit yang ditolak karena `GET` yang ditolak dengan `503`
  menutup koneksi keep-alive-nya (diperbaiki setelah run ini), sehingga
  klien menyambung ulang dan antrean worker tidak pernah terlihat penuh;
  dengan empat worker, masing-masing sekitar 128 koneksi, antrean satu
  worker tetap di bawah batas 50 ms
  ([Load shedding](deployment.md#load-shedding)).
- Setiap titik kurva saturasi adalah satu run. `GET /ping` Daravel pada
  1 024 koneksi memberi 17 792 req/s; tiga ulangan titik itu saja
  sesudahnya, dari pohon yang sama, memberi 29 530 sampai 29 939 req/s.

### Run indikatif
<!-- sha256:5a7c9b6cd6da -->

Satu run pada 2026-10-26: WSL2 di laptop 16 thread, dengan container lain
ikut berjalan, 10 detik per skenario, 64 koneksi, empat worker, SQLite.
Karena hanya satu run di mesin yang dipakai bersama, bacalah rasionya,
bukan angka absolutnya.

| Skenario | Daravel | Laravel Octane | Laravel klasik |
| :-- | --: | --: | --: |
| `GET /ping` | 12 160 req/s | 2 254 req/s | 983 req/s |
| JSON + satu query | 9 594 req/s | 1 843 req/s | 720 req/s |
| validasi + insert | 2 918 req/s | 1 079 req/s | 551 req/s |
| eager loading (20 post) | 1 876 req/s | 440 req/s | 300 req/s |
| route dengan rate limit | 10 494 req/s | 1 721 req/s | 902 req/s |
| login (bcrypt, cost 10) | 35 req/s (61 sejak 1.10) | 72 req/s | 68 req/s |

Dengan satu worker, Daravel melayani 6 sampai 10 kali throughput Octane di
lima skenario pertama. Login adalah pengecualian: `package:bcrypt` di Dart
murni butuh 124 ms per hash, sedangkan bcrypt C di PHP butuh 70 ms. Sejak
1.10 Daravel menjalankan bcrypt C dari sistem di Linux (lihat
[Hashing](auth.md#hashing)); run kedua skenario login di mesin yang sama
memberi Daravel 61 req/s, Octane 55, dan klasik 47, sehingga biaya login
kini sama dengan di Laravel.

Untuk koneksi WebSocket (10 000 client Laravel Echo di satu server), lihat
[Broadcasting](broadcasting.md#kapasitas).

## Membaca angkanya
<!-- sha256:21a112aca93f -->

- **Throughput dan p99 bersama-sama.** Request per detik menunjukkan
  seberapa banyak yang bisa dikerjakan server; p99 menunjukkan berapa lama
  satu dari seratus user yang paling lambat menunggu. Dengan jumlah koneksi
  tetap, latensi sebagian besar adalah waktu di antrean, sehingga server
  yang lebih cepat juga punya p99 yang lebih rendah.
- **Kurva saturasi.** Saat koneksi bertambah, throughput mula-mula naik,
  lalu mendatar sementara p99 terus naik: dari titik itu, client tambahan
  hanya menunggu lebih lama. Error di kurva adalah respons 400 ke atas dan
  koneksi yang gagal.
- **Per core.** Setiap server mendapat core yang sama. Empat worker di empat
  core adalah perbandingan yang adil; satu worker menunjukkan biaya satu
  jalur request, selama tabel core menunjukkan tidak lebih dari satu core
  yang terpakai.
- **Perangkat Anda sendiri.** Skripnya butuh Linux, Docker, dan core fisik
  yang lebih banyak daripada jumlah worker (lima atau lebih secara bawaan). Jalankan sendiri sebelum mengandalkan angka apa pun di sini.

## Menjalankannya sendiri
<!-- sha256:750f70b29bf0 -->

```bash
git clone https://github.com/daravel-dev/daravel && cd daravel
bash bench/public.sh                                  # jauh di atas satu jam
RUNS=1 DURATION=3 CURVE=16,64 bash bench/public.sh    # dry run singkat
cat bench/results/*/report.md
```

`bench/laravel/compare.sh` menjalankan satu perbandingan (`DB=pgsql` untuk
PostgreSQL, `CONNECTIONS=16,64,256` untuk beberapa jumlah koneksi,
`CONTENDERS=` tanpa Laravel Go dan Laravel Rust). Pengaturan keduanya ada di
[bench/README.md](https://github.com/daravel-dev/daravel/blob/main/bench/README.md).
