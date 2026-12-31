<!-- source: benchmarks.md -->
<!-- sha256:02cc5944e3d2 -->
# Benchmark

Daravel hanya memublikasikan angka bersama skrip yang menghasilkannya,
mesin tempat skrip itu dijalankan, dan data pengukuran mentahnya. Halaman
ini membandingkan Daravel dengan Laravel 12, dan dengan framework Laravel
untuk Go dan untuk Rust, yang mengerjakan hal yang sama. Harness dan target
internalnya ada di [Performa](performance.md).

## Yang dibandingkan
<!-- sha256:b89df37f68f4 -->

Setiap server menjawab tujuh endpoint yang sama, di database yang sama dan di
core yang sama:

- **Daravel**: build AOT di kedua mesin HTTP-nya: `dart:io`, yang menjadi
  bawaan, dan [native](deployment.md#engine-http-native-eksperimental)
  (`DARAVEL_ENGINE=native`). Satu worker adalah satu isolate.
- **Daravel versi sebelumnya**, bila run menyebutnya: build AOT dari tag-nya,
  sehingga dua versi dibandingkan di satu mesin, dalam satu run.
- **Laravel Octane**: Laravel 12 di PHP 8.4 dengan OPcache, di worker mode
  FrankenPHP (aplikasi tetap di memori di antara request).
- **Laravel klasik**: Laravel yang sama di FrankenPHP tanpa worker mode,
  yang mem-boot aplikasi di setiap request, seperti php-fpm. Ia tidak punya
  pengaturan worker dan memakai semua core yang dimiliki server.
- **Laravel Go** dan **Laravel Rust**: framework Laravel sendiri untuk kedua
  bahasa itu, keduanya masih beta saat halaman ini ditulis, pada versi yang
  di-pin di `bench/laravel-go/` dan `bench/laravel-rust/`. Satu worker adalah
  satu thread yang menjalankan kode Go (`GOMAXPROCS`) atau satu worker thread
  Tokio (`TOKIO_WORKER_THREADS`): kedua framework tidak punya pengaturan
  sendiri untuk itu.

Masing-masing diukur dengan satu worker, dan dengan jumlah worker yang
diberikan pada run itu (empat bila tidak disebut).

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
<!-- sha256:8523a28199c1 -->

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
2. **Beberapa run** untuk setiap skenario, lima kali 10 detik bila
   pengaturannya tidak menyebut lain, setelah pemanasan 2 detik, dengan 64
   koneksi keep-alive. Setiap run dimulai dari server yang berbeda, sehingga
   tidak ada yang selalu menjadi yang pertama di mesin yang masih dingin.
   Tabelnya memuat median,
   dengan run terendah dan tertinggi di sampingnya, sehingga satu run yang
   bising terlihat sebagai rentang alih-alih menggeser angkanya. Tabel kedua
   memuat jumlah core yang disibukkan setiap server: waktu CPU-nya dibagi
   lamanya beban.
3. **Noise**: satu server diukur sekali lagi di awal dan di akhir setiap run.
   Laporannya menyebut seberapa jauh server itu berbeda dari dirinya sendiri,
   dan selisih dua server yang tidak lebih besar dari itu tidak berarti
   apa-apa.
4. **PostgreSQL**: skenario yang menjalankan query (2 sampai 4, serta
   overload dari skenario 11 dan 12), sebanyak run yang sama, terhadap server
   PostgreSQL 17 yang baru.
5. **Overload**: Daravel saja (Laravel tidak punya padanannya) dibanjiri
   512 koneksi pada endpoint skenario 2, tanpa batas, tanpa setelan apa pun
   (yang dilakukan server dengan sendirinya di production; run di bawah ini
   dibuat sebelum server ini ditambahkan), dengan
   `HTTP_MAX_IN_FLIGHT`, dan dengan tambahan `HTTP_MAX_QUEUE_DELAY`
   ([load shedding](deployment.md#load-shedding)): goodput, p99 dari request
   yang berhasil, dan porsi yang ditolak dengan `503`, di setiap run. Dua kali:
   dengan client yang langsung mencoba ulang (closed loop, skenario 11), dan
   pada laju kedatangan tetap 1,5 kali kapasitas dari client yang tidak
   mencoba ulang (open loop, skenario 12), beban yang memang menjadi tujuan
   load shedding.
6. **Kurva saturasi**: `/ping` dan skenario JSON pada 16, 64, 256, dan
   1 024 koneksi, dengan `dart:io` polos di sampingnya untuk `/ping`.
7. **Load generator kedua**: [oha](https://github.com/hatoo/oha), ditulis
   dalam Rust (versinya di-pin, checksum diverifikasi), mengukur Daravel,
   Octane, Laravel Go, dan Laravel Rust pada skenario GET. Jika angkanya sejalan dengan harness,
   hasilnya bukan berasal dari load generator Dart.
8. **Data mentah**: JSON setiap run disimpan di samping `report.md` dan
   `summary.json`.

Server (dan PostgreSQL) mendapat core fisik sebanyak jumlah worker yang
lebih besar, satu thread dari tiap core, dan load generator mendapat semua
thread dari core lainnya, sehingga keduanya tidak pernah berebut core, dan
empat worker punya empat core apa pun yang dijalankan server di luar
worker-nya.

Load generator menulis request yang sudah disiapkan langsung ke socket, dan
dari setiap jawaban hanya membaca status dan akhirnya. Bila core-nya sudah
habis sementara server masih punya sisa, angkanya diberi tanda `≥`: server itu
sanggup sebanyak itu, dan mungkin lebih.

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
<!-- sha256:d9fad91ae1c6 -->

**2026-12-31, di runner Arm milik GitHub**: [laporan](https://github.com/daravel-dev/daravel/blob/main/bench/results/2026-12-31-github/report.md)
dan data mentah di
[`bench/results/2026-12-31-github/`](https://github.com/daravel-dev/daravel/tree/main/bench/results/2026-12-31-github),
diukur oleh workflow yang bisa dibaca dan diulangi siapa saja
([run](https://github.com/daravel-dev/daravel/actions/runs/52888190773)).
Daravel 1.36.2 di kedua engine, di samping Daravel 1.27.15, serta Laravel Go
dan Laravel Rust 0.2.0, keduanya beta. Mesin virtual dengan empat core
Neoverse-V3: server di satu core, pembangkit beban di tiga core lainnya. Lima
run 5 detik per skenario.

Satu worker, 64 koneksi, request per detik, median dari lima run:

| Skenario | Daravel, native | Daravel, `dart:io` | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| :-- | --: | --: | --: | --: | --: | --: | --: |
| `GET /ping` | 146 500 | 40 802 | 27 310 | 2 236 | 812 | 41 558 | 100 466 |
| JSON + satu query | 53 053 | 24 816 | 17 296 | 1 522 | 454 | 17 133 | 47 708 |
| validasi + insert | 16 092 | 11 546 | 9 580 | 992 | 368 | 6 951 | 13 056 |
| eager loading (20 post) | 2 994 | 2 894 | 1 608 | 292 | 197 | 1 650 | 1 764 |
| route dengan rate limit | 98 652 | 33 479 | 24 513 | 1 712 | 701 | 33 106 | 70 931 |
| token + rate limit + cache | 24 783 | 15 044 | – | 936 | 360 | 10 371 | 26 808 |
| login (bcrypt) | 18 | 18 | 18 | 18 | 18 | 17 | 19 |
| PostgreSQL: JSON + satu query | 26 738 | 10 046 | 6 051 | 1 097 | 199 | 14 287 | 26 781 |
| PostgreSQL: validasi + insert | 6 499 | 5 004 | 2 751 | 707 | 178 | 4 408 | 5 502 |
| PostgreSQL: eager loading | 2 499 | 1 740 | 648 | 255 | 114 | 1 738 | 1 221 |

Yang ditunjukkan run ini:

- Di `dart:io`, engine bawaan, throughput Daravel 6,8 sampai 19,6 kali
  Octane, kecuali login, yang dibatasi hashing.
- Dibandingkan 1.27.15 di engine yang sama, 1.36.2 melayani 1,2 sampai 1,8
  kali sebanyak itu di SQLite, di luar login, dan 1,7 sampai 2,7 kali di
  PostgreSQL.
- Engine native, yang masih eksperimental, melayani 1,4 sampai 3,5 kali
  Laravel Go, di luar login. Dari sembilan skenario selain login, ia 11%
  sampai 105% di depan Laravel Rust pada tujuh skenario dan setara dengannya
  pada JSON + satu query di PostgreSQL; Laravel Rust 8% lebih cepat pada token
  + rate limit + cache.
- Daravel di `dart:io` 14% sampai 75% lebih cepat daripada Laravel Go pada
  lima dari sembilan skenario itu dan setara dengannya pada tiga; Laravel Go
  42% lebih cepat pada JSON + satu query di PostgreSQL. Laravel Rust lebih
  cepat daripada Daravel di `dart:io` pada tujuh.
- Dengan request 1,5 kali kemampuannya di PostgreSQL (skenario 12),
  `HTTP_MAX_IN_FLIGHT` menahan p99 request yang berhasil di 5,6 ms pada engine
  native dan 9,0 ms pada `dart:io`; tanpa batas p99-nya 2,4 dan 3,3 detik,
  disertai error. Untuk itu 47% dan 35% ditolak: 21 007 request per detik
  berhasil, dibanding 36 379, di engine native, dan 9 724, dibanding 10 936, di
  `dart:io`.
- Server yang sama, diukur di awal dan di akhir setiap run, berbeda sampai 3%.
  Dalam 15 perbandingan, oha memberi 4% lebih rendah sampai 2% lebih tinggi
  daripada tabel.

**2026-12-31, di laptop**: [laporan](https://github.com/daravel-dev/daravel/blob/main/bench/results/2026-12-31/report.md)
dan data mentah di
[`bench/results/2026-12-31/`](https://github.com/daravel-dev/daravel/tree/main/bench/results/2026-12-31).
Versi yang sama dengan dua worker. Laptop dengan Intel Core i7 (8 core / 16
thread), Linux di WSL2, tanpa container lain; server di dua core, pembangkit
beban di enam core lainnya. Lima run 6 detik per skenario. Angka-angka ini
milik mesin itu: bacalah rasionya.

Dua worker, 64 koneksi, request per detik, median dari lima run:

| Skenario | Daravel, native | Daravel, `dart:io` | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| :-- | --: | --: | --: | --: | --: | --: | --: |
| `GET /ping` | 29 886 | 13 895 | 8 931 | 1 268 | 582 | 14 925 | 23 687 |
| JSON + satu query | 17 799 | 9 253 | 6 626 | 994 | 388 | 7 138 | 12 107 |
| validasi + insert | 4 624 | 3 068 | 2 611 | 716 | 295 | 2 653 | 2 636 |
| eager loading (20 post) | 2 395 | 2 045 | 1 134 | 225 | 162 | 1 226 | 1 496 |
| route dengan rate limit | 24 710 | 13 924 | 9 885 | 1 016 | 516 | 12 341 | 17 393 |
| token + rate limit + cache | 9 828 | 6 462 | – | 664 | 308 | 4 729 | 7 732 |
| login (bcrypt) | 36 | 36 | 36 | 35 | 34 | 32 | 31 |
| PostgreSQL: JSON + satu query | 9 707 | 5 047 | 3 228 | 593 | 163 | 5 734 | 7 394 |
| PostgreSQL: validasi + insert | 2 268 | 2 115 | 1 194 | 336 | 141 | 1 943 | 2 294 |
| PostgreSQL: eager loading | 1 374 | 1 052 | 449 | 155 | 94 | 957 | 1 481 |

Yang ditunjukkan run ini:

- Di `dart:io`, engine bawaan, throughput Daravel 4,3 sampai 13,7 kali
  Octane, kecuali login, yang dibatasi hashing.
- Dibandingkan 1.27.15 di engine yang sama, 1.36.2 melayani 1,2 sampai 1,8
  kali sebanyak itu di SQLite, di luar login, dan 1,6 sampai 2,3 kali di
  PostgreSQL.
- Engine native, yang masih eksperimental, melayani 1,7 sampai 2,5 kali
  Laravel Go dan 1,3 sampai 1,8 kali Laravel Rust di SQLite, di luar login.
  Di PostgreSQL ia 1,2 sampai 1,7 kali Laravel Go, lebih cepat daripada
  Laravel Rust pada JSON + satu query, dan setara dengannya pada dua skenario
  lainnya, dengan p99 yang lebih lama pada eager loading (74 ms dibanding 51).
- Daravel di `dart:io` 9% sampai 67% lebih cepat daripada Laravel Go pada
  delapan dari sepuluh skenario dan setara dengannya pada `GET /ping`;
  Laravel Go 14% lebih cepat pada JSON + satu query di PostgreSQL. Laravel
  Rust lebih cepat daripada Daravel di `dart:io` pada tujuh dari sepuluh.
- Dengan satu worker di PostgreSQL, validasi + insert adalah titik lemah
  Daravel: 1 329 request per detik di engine native dan 1 303 di `dart:io`,
  sedangkan Laravel Go 1 834 dan Laravel Rust 2 320.
- Di SQLite, yang hanya punya satu penulis pada satu saat, dua worker
  memasukkan lebih sedikit data daripada satu: 4 624 dibanding 6 476 di
  engine native.
- Load shedding di PostgreSQL, satu worker, 1,5 kali kapasitas dari klien
  yang tidak mencoba lagi (skenario 12): dengan kedua batas 73% ditolak di
  engine native dan 47% di `dart:io`, tidak ada request lain yang gagal, dan
  p99 request yang berhasil 22 dan 16 ms; tanpa batas p99-nya lebih dari 4
  detik, disertai error. Menolak request mengurangi throughput, dan di
  engine native lebih dari yang perlu: 4 162 request per detik berhasil,
  dibanding 8 906 tanpa batas. Di sana, request yang datang bersamaan
  dihitung sedang berjalan bersamaan, juga yang sebenarnya akan selesai satu
  demi satu. Di SQLite dengan dua worker di `dart:io`, p99-nya masih 2,7
  detik, disertai error: ke-512 koneksi pembangkit beban semuanya menunggu,
  masing-masing di dalam 50 ms yang dibolehkan batas itu, dan request
  berikutnya menunggu salah satunya. Klien yang langsung mencoba lagi
  (skenario 11) menyisakan sedikit: dengan satu worker di PostgreSQL, 157
  request berhasil per detik di engine native dan 118 di `dart:io`,
  dibanding 8 797 dan 3 714 tanpa batas.
- Server yang sama, diukur di awal dan di akhir setiap run, berbeda sampai
  8,3%, sehingga selisih yang lebih kecil tidak berarti apa-apa. Dalam 15
  perbandingan, oha memberi 4% sampai 18% lebih tinggi daripada tabel, paling
  besar untuk `GET /ping` di engine native.

**2026-12-07**: [laporan](https://github.com/daravel-dev/daravel/blob/main/bench/results/2026-12-07/report.md)
dan data mentah di
[`bench/results/2026-12-07/`](https://github.com/daravel-dev/daravel/tree/main/bench/results/2026-12-07).
Daravel 1.27.15 dengan empat worker di AMD EPYC (24 core / 48 thread, bare
metal). Jangan bandingkan angkanya dengan yang di atas: mesinnya lain, dan
pembangkit beban saat itu lebih lambat sehingga bisa menahan server yang
cepat. Di run itu `GET /ping` Daravel memberi 47 914 request per detik,
Octane 5 244, Laravel Go 72 078, dan Laravel Rust 174 270.

### Benchmark Chirper milik Laravel
<!-- sha256:8c81279d3655 -->

Tulisan Laravel
[Laravel Rust: 18× the throughput of Laravel PHP](https://laravel.com/blog/laravel-rust-benchmark)
mengukur satu API JSON kecil, "Chirper", dengan MySQL dan k6. `bench/chirper/`
adalah API itu yang ditulis dengan Daravel, dan `bench/chirper-run/`
menjalankan skrip dari tulisan itu terhadapnya dan terhadap ketiga aplikasi
milik Laravel sendiri, masing-masing di satu core di belakang proxy yang sama:
[laporan](https://github.com/daravel-dev/daravel/blob/main/bench/results/2026-12-31-chirper/report.md)
dan data mentah di
[`bench/results/2026-12-31-chirper/`](https://github.com/daravel-dev/daravel/tree/main/bench/results/2026-12-31-chirper),
[diukur](https://github.com/daravel-dev/daravel/actions/runs/52888195245) di
tiga runner Arm milik GitHub, median dari ketiganya.

Skrip itu menaikkan beban sampai 2 000 request per detik selama 20 menit. Yang
dihitung adalah 10 detik terbaik tanpa request yang gagal:

| Aplikasi | Request per detik | p50 | p99 | Core-nya sibuk | Memori |
| :-- | --: | --: | --: | --: | --: |
| Daravel 1.36.2, native | 1 992 | 1 ms | 10 ms | 21% | 30 MiB |
| Daravel 1.36.2, `dart:io` | 1 991 | 1 ms | 11 ms | 28% | 51 MiB |
| Laravel Rust | 1 991 | 1 ms | 15 ms | 38% | 11 MiB |
| Laravel Go | 1 991 | 1 ms | 14 ms | 59% | 11 MiB |
| Laravel PHP (Octane) | 188 | 760 ms | 1 512 ms | 100% | 228 MiB |

Semua kecuali PHP mencapai ujung skrip, sehingga throughput-nya sama: yang
membedakan mereka adalah seberapa sibuk core-nya. Satu dari ketiga mesin itu
memakai prosesor yang lebih lama. Di sana Laravel Go dan Laravel Rust sampai di
batas core-nya: jendela terbaik mereka memuat 1 703 dan 1 808 request per
detik, sedangkan Daravel 1 983 di `dart:io` dan 1 993 di engine native.
Aplikasi milik Laravel adalah yang dipakai tulisan itu, di atas Laravel Go
0.1.1, Laravel Rust 0.1.0, dan Laravel 13.42. Dalam run lama dari 2026-12-13,
di mesin lain, Daravel 1.28.2 menahan 259 request per detik.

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
